import AVFoundation
import CallKit
import Foundation

/// 通话与第三方 App 打断后的四重监听与指数退避自动恢复管理器。
///
/// 监听矩阵：
/// 1. `AVAudioSession.interruptionNotification`
///    - `.began`：封存切片、记下打断开始时间、记录中断事件。
///    - `.ended`：**不依赖 `shouldResume` 标志位**，始终触发退避重连 `[0.5, 1.5, 3, 5, 10, 20, 30]s`。
/// 2. `CXCallObserver`（CallKit 只读监听）
///    - 检测所有通话 `hasEnded == true` 且当前等待恢复时，主动延迟 1 秒触发重连。
/// 3. `AVAudioSession.routeChangeNotification`
///    - 平滑处理蓝牙耳机 / CarPlay / 外放切换，防止静默断录。
/// 4. `AVAudioSession.mediaServicesWereResetNotification`
///    - 系统音频守护进程重启时彻底重建 `AVAudioSession` 与 `AVAudioRecorder`。
@MainActor
final class InterruptionRecoveryManager {
    private let engine: AudioCaptureEngine
    private let store: RecordingStoreActor
    private let settingsProvider: @MainActor () -> Bool

    var onRouteChanged: (@MainActor (String) -> Void)?
    var onRecoveryLogUpdated: (@MainActor () -> Void)?

    /// 退避重试间隔序列（秒）
    static let retryScheduleSeconds: [TimeInterval] = [0.5, 1.5, 3.0, 5.0, 10.0, 20.0, 30.0]

    private let callObserver = CXCallObserver()
    private var callDelegateProxy: CallObserverProxy?
    private let callQueue = DispatchQueue(label: "com.echokeep.callkit.observer", qos: .utility)

    private nonisolated(unsafe) var notificationTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var retryTask: Task<Void, Never>?
    private var isMonitoring = false

    private var activeInterruptionID: UUID?
    private var interruptionBeganAt: Date?
    private var lastInterruptionReason: String = ""
    private var currentRetryAttempts: Int = 0

    init(
        engine: AudioCaptureEngine,
        store: RecordingStoreActor,
        autoRecoverEnabledProvider: @escaping @MainActor () -> Bool
    ) {
        self.engine = engine
        self.store = store
        self.settingsProvider = autoRecoverEnabledProvider
    }

    deinit {
        retryTask?.cancel()
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
    }

    // MARK: - 生命周期

    func startMonitoring() {
        guard !isMonitoring else { return }
        isMonitoring = true

        let center = NotificationCenter.default

        let interruptionToken = center.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            guard let userInfo = notification.userInfo else { return }
            let rawType = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt
            let rawOptions = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt
            let rawReason = userInfo[AVAudioSessionInterruptionReasonKey] as? UInt
            let wasSuspended = rawReason.flatMap { AVAudioSession.InterruptionReason(rawValue: $0) } == .builtInMicMuted
            Task { @MainActor [weak self] in
                self?.handleInterruptionNotification(
                    rawType: rawType,
                    rawOptions: rawOptions,
                    wasSuspended: wasSuspended
                )
            }
        }

        let routeToken = center.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] notification in
            let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
            Task { @MainActor [weak self] in
                self?.handleRouteChange(rawReason: rawReason)
            }
        }

        let resetToken = center.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: AVAudioSession.sharedInstance(),
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleMediaServicesReset()
            }
        }

        notificationTokens = [interruptionToken, routeToken, resetToken]

        let proxy = CallObserverProxy { [weak self] hasActiveCall in
            Task { @MainActor [weak self] in
                self?.handleCallStateChanged(hasActiveCall: hasActiveCall)
            }
        }
        self.callDelegateProxy = proxy
        callObserver.setDelegate(proxy, queue: callQueue)
    }

    func stopMonitoring() {
        guard isMonitoring else { return }
        isMonitoring = false
        cancelPendingRetry()
        let center = NotificationCenter.default
        for token in notificationTokens {
            center.removeObserver(token)
        }
        notificationTokens.removeAll()
        callObserver.setDelegate(nil, queue: nil)
        callDelegateProxy = nil
    }

    /// 当用户主动点击「停止录音」时调用，清理未决恢复任务。
    func resetOnUserStop() {
        cancelPendingRetry()
        if let interruptionID = activeInterruptionID {
            let now = Date()
            let attempts = currentRetryAttempts
            let store = self.store
            Task(priority: .utility) {
                _ = try? await store.completeInterruption(
                    id: interruptionID,
                    recoveredAt: now,
                    recoverySource: "用户手动停止",
                    retryAttempts: attempts,
                    wasSuccessful: false
                )
            }
        }
        activeInterruptionID = nil
        interruptionBeganAt = nil
        currentRetryAttempts = 0
        lastInterruptionReason = ""
    }

    /// 供引擎在切片轮转失败/编码错误时触发退避恢复。
    func requestRecovery(reason: String, source: String, initialDelay: TimeInterval = 0.5) {
        guard engine.isUserRecordingActive, settingsProvider() else { return }
        if activeInterruptionID == nil {
            beginInterruptionTracking(at: Date(), reason: reason)
        }
        scheduleBackoffRecovery(source: source, initialDelay: initialDelay)
    }

    /// 是否有未挂断的通话（运营商电话 / 微信 VoIP / FaceTime 等）。
    var hasActiveCall: Bool {
        callObserver.calls.contains { !$0.hasEnded }
    }

    // MARK: - 监听处理

    private func handleInterruptionNotification(
        rawType: UInt?,
        rawOptions: UInt?,
        wasSuspended: Bool
    ) {
        guard let rawType, let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
        guard engine.isUserRecordingActive else { return }

        switch type {
        case .began:
            cancelPendingRetry()
            let now = Date()
            let reason: String
            if hasActiveCall {
                reason = "电话 / VoIP 通话打断"
            } else if wasSuspended {
                reason = "麦克风静音 / 系统中断"
            } else {
                reason = "音频会话被系统或其他 App 打断"
            }
            beginInterruptionTracking(at: now, reason: reason)
            EKLog.warning(.recovery, "音频会话打断开始", meta: "reason=\(reason), hasCall=\(hasActiveCall)")
            engine.handleInterruptionBegan(at: now, reason: reason)

        case .ended:
            // 关键策略：即使 options 不含 `.shouldResume` 也强制尝试恢复！
            let options = rawOptions.map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
            let hasShouldResume = options.contains(.shouldResume)
            let source = hasShouldResume
                ? "InterruptionEnded (shouldResume=true)"
                : "InterruptionEnded (无 shouldResume 强制退避恢复)"
            EKLog.info(.recovery, "音频会话打断结束", meta: "shouldResume=\(hasShouldResume), autoRecover=\(settingsProvider())")
            guard settingsProvider() else { return }
            scheduleBackoffRecovery(source: source, initialDelay: 0.5)

        @unknown default:
            break
        }
    }

    private func handleCallStateChanged(hasActiveCall: Bool) {
        guard engine.isUserRecordingActive else { return }
        if hasActiveCall {
            EKLog.warning(.recovery, "CallKit 检测到通话接通中")
            // 通话接通中，若尚未进入打断跟踪状态则补记
            if engine.state.isRecording {
                let now = Date()
                beginInterruptionTracking(at: now, reason: "CallKit 检测到通话进入")
                engine.handleInterruptionBegan(at: now, reason: "CallKit 检测到通话进入")
            }
            return
        }

        // 所有通话已结束且当前处于等待恢复状态：主动延迟 1 秒发起一次恢复
        if engine.state.isWaitingOrRecovering, settingsProvider() {
            EKLog.info(.recovery, "CallKit 检测到通话结束，计划 1s 后触发恢复")
            scheduleBackoffRecovery(source: "CallKit 通话结束触发", initialDelay: 1.0)
        }
    }

    private func handleRouteChange(rawReason: UInt?) {
        let routeLabel = AudioSessionConfigurator.currentInputRouteSummary()
        onRouteChanged?(routeLabel)

        guard engine.isUserRecordingActive else { return }
        guard let rawReason, let reason = AVAudioSession.RouteChangeReason(rawValue: rawReason) else { return }

        let relevantReasons: Set<AVAudioSession.RouteChangeReason> = [
            .newDeviceAvailable,
            .oldDeviceUnavailable,
            .categoryChange,
            .override,
            .routeConfigurationChange
        ]
        guard relevantReasons.contains(reason) else { return }

        let label = Self.routeReasonDescription(reason)
        EKLog.info(.audio, "检测到音频路由变化", meta: "reason=\(label), route=\(routeLabel)")
        Task { [weak self] in
            // 给予 iOS 底层音频路由切换 0.25s 稳定窗口
            try? await Task.sleep(for: .milliseconds(250))
            guard let self else { return }
            let healthy = await self.engine.verifyRecordingHealth(reason: label)
            if !healthy, !self.hasActiveCall, self.settingsProvider() {
                self.scheduleBackoffRecovery(source: "路由变更自愈 (\(label))", initialDelay: 0.5)
            }
        }
    }

    private func handleMediaServicesReset() {
        guard engine.isUserRecordingActive else { return }
        EKLog.error(.recovery, "系统媒体服务重启 (mediaServicesWereReset)，准备重建录音引擎")
        cancelPendingRetry()
        let now = Date()
        beginInterruptionTracking(at: now, reason: "系统媒体服务重启 (mediaServicesWereReset)")
        engine.handleMediaServicesReset()
        if settingsProvider() {
            scheduleBackoffRecovery(source: "媒体服务重启自动重建", initialDelay: 1.0)
        }
    }

    // MARK: - 退避重连状态机

    private func beginInterruptionTracking(at date: Date, reason: String) {
        if activeInterruptionID == nil {
            let id = UUID()
            activeInterruptionID = id
            interruptionBeganAt = date
            lastInterruptionReason = reason
            currentRetryAttempts = 0
            let store = self.store
            Task(priority: .utility) {
                _ = try? await store.insertInterruptionStart(id: id, beganAt: date, reason: reason)
                await MainActor.run { [weak self] in
                    self?.onRecoveryLogUpdated?()
                }
            }
        }
    }

    private func scheduleBackoffRecovery(source: String, initialDelay: TimeInterval) {
        cancelPendingRetry()

        retryTask = Task { [weak self] in
            guard let self else { return }
            var delays = Self.retryScheduleSeconds
            if !delays.isEmpty {
                delays[0] = max(0.2, initialDelay)
            }

            let maxAttempts = delays.count
            for (index, delay) in delays.enumerated() {
                do {
                    try await Task.sleep(for: .seconds(delay))
                } catch {
                    return
                }
                guard !Task.isCancelled, self.engine.isUserRecordingActive else { return }

                // 如果 CallKit 显示仍在通话中，暂缓本次重试并等待通话结束回调
                if self.hasActiveCall {
                    continue
                }

                let attemptNumber = index + 1
                self.currentRetryAttempts = attemptNumber
                self.engine.markRecovering(attempt: attemptNumber, maxAttempts: maxAttempts)
                EKLog.info(.recovery, "执行退避恢复尝试", meta: "attempt=\(attemptNumber)/\(maxAttempts), source=\(source)")

                if let interruptionID = self.activeInterruptionID {
                    let store = self.store
                    Task(priority: .utility) {
                        try? await store.updateInterruptionProgress(
                            id: interruptionID,
                            attempts: attemptNumber,
                            recoverySource: "\(source) - 第 \(attemptNumber) 次尝试"
                        )
                    }
                }

                let resumed = await self.engine.attemptResumeFromInterruption()
                if resumed {
                    EKLog.info(.recovery, "自动恢复成功", meta: "attempt=\(attemptNumber), source=\(source)")
                    self.completeActiveInterruption(
                        recoverySource: source,
                        attempts: attemptNumber,
                        wasSuccessful: true
                    )
                    return
                }
            }

            // 所有退避尝试均失败，保持 waiting 状态以便下次 CallKit/前台/路由事件继续触发
            EKLog.error(.recovery, "本轮退避恢复全部失败，保持等待状态", meta: "attempts=\(maxAttempts), source=\(source)")
            if self.engine.isUserRecordingActive {
                self.engine.handleInterruptionBegan(
                    at: self.interruptionBeganAt ?? Date(),
                    reason: self.lastInterruptionReason.isEmpty ? "恢复超时，等待系统释放麦克风" : self.lastInterruptionReason
                )
            }
        }
    }

    private func completeActiveInterruption(recoverySource: String, attempts: Int, wasSuccessful: Bool) {
        let now = Date()
        let beganAt = interruptionBeganAt ?? now
        let interruptionID = activeInterruptionID
        let reason = lastInterruptionReason.isEmpty ? "音频打断" : lastInterruptionReason

        activeInterruptionID = nil
        interruptionBeganAt = nil
        currentRetryAttempts = 0
        lastInterruptionReason = ""

        let store = self.store
        Task(priority: .utility) {
            if let interruptionID {
                _ = try? await store.completeInterruption(
                    id: interruptionID,
                    recoveredAt: now,
                    recoverySource: recoverySource,
                    retryAttempts: attempts,
                    wasSuccessful: wasSuccessful
                )
            }
            // 仅在漏录超过 1 秒时写入时间轴中断空窗块，避免微小抖动污染时间轴
            if now.timeIntervalSince(beganAt) >= 1.0 {
                _ = try? await store.insertGapSegment(
                    startDate: beganAt,
                    endDate: now,
                    reason: reason
                )
            }
            await MainActor.run { [weak self] in
                self?.onRecoveryLogUpdated?()
            }
        }
    }

    private func cancelPendingRetry() {
        retryTask?.cancel()
        retryTask = nil
    }

    private static func routeReasonDescription(_ reason: AVAudioSession.RouteChangeReason) -> String {
        switch reason {
        case .newDeviceAvailable: return "新音频设备接入"
        case .oldDeviceUnavailable: return "音频设备断开"
        case .categoryChange: return "音频分类变更"
        case .override: return "音频路由覆盖"
        case .routeConfigurationChange: return "音频配置变更"
        default: return "音频路由变化"
        }
    }
}

// MARK: - CXCallObserverDelegate 代理

private final class CallObserverProxy: NSObject, CXCallObserverDelegate, @unchecked Sendable {
    let onCallStateChanged: (Bool) -> Void

    init(onCallStateChanged: @escaping (Bool) -> Void) {
        self.onCallStateChanged = onCallStateChanged
    }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        let hasActiveCall = callObserver.calls.contains { !$0.hasEnded }
        onCallStateChanged(hasActiveCall)
    }
}
