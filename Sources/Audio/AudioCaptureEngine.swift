import AVFoundation
import Foundation
import UIKit

/// 录音引擎运行状态（`Sendable` + `Equatable`）。
enum CaptureState: Equatable, Sendable {
    case idle
    case recording(segmentID: UUID, sliceStartedAt: Date)
    case interruptedWaitingResume(since: Date, reason: String)
    case recovering(attempt: Int, maxAttempts: Int)
    case error(String)

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var isWaitingOrRecovering: Bool {
        switch self {
        case .interruptedWaitingResume, .recovering: return true
        default: return false
        }
    }

    var isActiveSession: Bool {
        switch self {
        case .recording, .interruptedWaitingResume, .recovering: return true
        default: return false
        }
    }

    var activeSegmentID: UUID? {
        if case .recording(let id, _) = self { return id }
        return nil
    }

    var statusTitle: String {
        switch self {
        case .idle: return "已暂停"
        case .recording: return "录音中"
        case .interruptedWaitingResume: return "通话打断，等待恢复"
        case .recovering(let attempt, let maxAttempts): return "正在恢复录音 (\(attempt)/\(maxAttempts))"
        case .error: return "录音异常"
        }
    }
}

/// 极低功耗全天候硬件编码后台录音引擎。
///
/// 核心原则：
/// 1. 仅使用 `AVAudioRecorder` 硬件编码直写 `.m4a` (`kAudioFormatMPEG4AAC`)，
///    **严禁后台安装 `AVAudioEngine` inputNode tap 或实时 PCM 回调**。
/// 2. 切片切换使用单次 `DispatchSourceTimer`（`leeway: 2s`），无高频轮询。
/// 3. 后台默认强制关闭 `isMeteringEnabled = false`，零 UI/CPU 额外开销。
/// 4. 切片轮转支持内置麦克风「先启新、后停旧」零缝重叠交接；
///    蓝牙 HFP 单通道输入自动回退为「停旧、秒启新」。
/// 5. 所有操作串行运行在专用 `.utility` DispatchQueue，线程安全且不阻塞主线程。
final class AudioCaptureEngine: @unchecked Sendable {
    // MARK: - 回调（统一派发给上层协调器）

    var onStateChanged: (@Sendable (CaptureState) -> Void)?
    var onSegmentCompleted: (@Sendable (SegmentSnapshot) -> Void)?
    /// 仅用于在 UI 提示横幅中展示信息，不触发恢复流程
    var onStatusNotice: (@Sendable (String) -> Void)?
    /// 仅在引擎内部无法自行恢复时触发退避恢复状态机
    var onRecoveryNeeded: (@Sendable (String) -> Void)?

    // MARK: - 内部状态（仅在 `engineQueue` 上读写）

    private let engineQueue = DispatchQueue(label: "com.echokeep.audio.engine", qos: .utility)
    private let store: RecordingStoreActor
    private let isCloudAvailableProvider: @Sendable () -> Bool
    private let silenceTrimmer = SilenceTrimmerService()
    /// 串行化所有 SwiftData 切片写入，确保 insertSegment 严格先于 finalize/delete 完成
    private var pendingStoreTask: Task<Void, Never>?

    private var activeRecorder: AVAudioRecorder?
    private var activeSegmentID: UUID?
    private var activeFileName: String?
    private var activeSliceStartDate: Date?
    private var activeConfig: RecordingConfig?
    private var sliceTimer: DispatchSourceTimer?
    private var delegateProxy: RecorderDelegateProxy?

    private var currentState: CaptureState = .idle
    private var userWantsRecording: Bool = false
    private var meteringAllowedByUI: Bool = false
    private var isRotating: Bool = false

    /// 供跨线程读取当前状态的小锁保护副本
    private let stateLock = NSLock()
    private var cachedState: CaptureState = .idle
    private var cachedUserWantsRecording: Bool = false
    private var cachedActiveSegmentID: UUID?
    private var cachedMeteringAllowed: Bool = false

    private var meteringAllowedSnapshot: Bool {
        stateLock.withLock { cachedMeteringAllowed }
    }

    init(
        store: RecordingStoreActor,
        isCloudAvailableProvider: @escaping @Sendable () -> Bool
    ) {
        self.store = store
        self.isCloudAvailableProvider = isCloudAvailableProvider
        self.delegateProxy = RecorderDelegateProxy { [weak self] recorder, error in
            self?.handleRecorderEncodeError(recorder: recorder, error: error)
        } onFinished: { [weak self] recorder, successfully in
            self?.handleRecorderDidFinish(recorder: recorder, successfully: successfully)
        }
    }

    deinit {
        sliceTimer?.cancel()
        sliceTimer = nil
        activeRecorder?.delegate = nil
    }

    // MARK: - 线程安全只读快照

    var state: CaptureState {
        stateLock.withLock { cachedState }
    }

    var isUserRecordingActive: Bool {
        stateLock.withLock { cachedUserWantsRecording }
    }

    var currentSegmentID: UUID? {
        stateLock.withLock { cachedActiveSegmentID }
    }

    // MARK: - 公开控制接口

    /// 开始全天候后台录音。
    func startRecording(config: RecordingConfig) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            engineQueue.async {
                do {
                    self.userWantsRecording = true
                    self.activeConfig = config
                    self.updateCachedUserFlag(true)

                    try self.checkDiskSpaceBeforeSliceLocked()
                    try AudioSessionConfigurator.configureAndActivate()
                    try self.startNewSliceLocked(config: config)
                    EKLog.info(.audio, "开始全天候后台录音", meta: "slice=\(config.sliceDurationMinutes)m, sr=\(config.sampleRate), br=\(config.bitRate), keepSpeechOnly=\(config.keepSpeechOnly)")
                    continuation.resume(returning: ())
                } catch {
                    self.userWantsRecording = false
                    self.updateCachedUserFlag(false)
                    EKLog.error(.audio, "启动录音失败", error: error)
                    self.transitionStateLocked(.error("启动录音失败：\(error.localizedDescription)"))
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 主动停止录音并安全封存当前切片。
    func stopRecording() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            engineQueue.async {
                EKLog.info(.audio, "用户停止录音，正在封存当前切片")
                self.userWantsRecording = false
                self.updateCachedUserFlag(false)
                self.cancelSliceTimerLocked()
                self.finalizeAndStopActiveRecorderLocked(markPendingIfCloud: true)
                AudioSessionConfigurator.deactivateGracefully()
                self.transitionStateLocked(.idle)
                continuation.resume()
            }
        }
    }

    /// 更新录音配置（如切片时长、比特率），若正在录音则从下一切片或重新计时生效。
    func updateConfig(_ config: RecordingConfig) {
        engineQueue.async {
            let oldSliceSeconds = self.activeConfig?.sliceDurationSeconds
            self.activeConfig = config
            if case .recording = self.currentState, oldSliceSeconds != config.sliceDurationSeconds {
                // 重新计算剩余时间，避免浪费当前已录制片段
                let elapsed = self.activeSliceStartDate.map { Date().timeIntervalSince($0) } ?? 0
                let remaining = max(5, config.sliceDurationSeconds - elapsed)
                self.scheduleSliceTimerLocked(after: remaining)
            }
        }
    }

    /// 控制音量分贝表采样（**后台必须为 `false`**，仅在前台且停留在录制页时允许开启）。
    func setMeteringActive(_ active: Bool) {
        stateLock.withLock { cachedMeteringAllowed = active }
        engineQueue.async {
            self.meteringAllowedByUI = active
            self.activeRecorder?.isMeteringEnabled = active
        }
    }

    /// 仅在允许采样且处于录音中时读取当前平均分贝（dBFS），否则返回 `nil`（零硬件开销）。
    /// 使用异步回调而非 `engineQueue.sync`，避免极端情况下主线程与音频队列竞争卡顿。
    func sampleCurrentLevelIfActive() async -> Float? {
        guard meteringAllowedSnapshot else { return nil }
        return await withCheckedContinuation { continuation in
            engineQueue.async {
                guard self.meteringAllowedByUI,
                      let recorder = self.activeRecorder,
                      recorder.isRecording,
                      recorder.isMeteringEnabled else {
                    continuation.resume(returning: nil)
                    return
                }
                recorder.updateMeters()
                let power = recorder.averagePower(forChannel: 0)
                guard power.isFinite else {
                    continuation.resume(returning: -60)
                    return
                }
                continuation.resume(returning: max(-60, min(0, power)))
            }
        }
    }

    /// 收到系统打断 `.began` 时安全封存当前切片，进入 `interruptedWaitingResume`。
    func handleInterruptionBegan(at date: Date, reason: String) {
        engineQueue.async {
            guard self.userWantsRecording else { return }
            EKLog.warning(.audio, "引擎收到打断通知，封存当前切片", meta: "reason=\(reason)")
            self.cancelSliceTimerLocked()
            self.finalizeAndStopActiveRecorderLocked(markPendingIfCloud: true)
            self.transitionStateLocked(.interruptedWaitingResume(since: date, reason: reason))
        }
    }

    /// 更新 UI 展示的重连进度（禁止覆盖已经在正常录音的状态）。
    func markRecovering(attempt: Int, maxAttempts: Int) {
        engineQueue.async {
            guard self.userWantsRecording else { return }
            if let recorder = self.activeRecorder, recorder.isRecording {
                return
            }
            self.transitionStateLocked(.recovering(attempt: attempt, maxAttempts: maxAttempts))
        }
    }

    /// 尝试重新激活会话并开启新的录音切片（供退避重连器调用）。
    func attemptResumeFromInterruption() async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            engineQueue.async {
                guard self.userWantsRecording, let config = self.activeConfig else {
                    continuation.resume(returning: false)
                    return
                }
                if let recorder = self.activeRecorder, recorder.isRecording {
                    // 确保状态机与底层录音器一致，防止卡在 .recovering 导致 30 分钟切片定时器失效
                    if let segID = self.activeSegmentID, let startedAt = self.activeSliceStartDate {
                        if case .recording = self.currentState {
                            // 已经是正常录音状态
                        } else {
                            self.transitionStateLocked(.recording(segmentID: segID, sliceStartedAt: startedAt))
                        }
                    }
                    continuation.resume(returning: true)
                    return
                }
                do {
                    try self.checkDiskSpaceBeforeSliceLocked()
                    try AudioSessionConfigurator.reactivateSession()
                    try self.startNewSliceLocked(config: config)
                    EKLog.info(.recovery, "退避重连成功，已开启新切片续录")
                    continuation.resume(returning: true)
                } catch {
                    EKLog.warning(.recovery, "退避重连尝试失败", meta: error.localizedDescription)
                    self.finalizeAndStopActiveRecorderLocked(markPendingIfCloud: true)
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// 在音频路由变化（蓝牙/CarPlay/外放切换）或返回前台时自检录音健康状态。
    func verifyRecordingHealth(reason: String) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            engineQueue.async {
                guard self.userWantsRecording else {
                    continuation.resume(returning: true)
                    return
                }
                // 如果已经处于等待打断恢复状态，交给 InterruptionRecoveryManager 处理
                if self.currentState.isWaitingOrRecovering {
                    continuation.resume(returning: false)
                    return
                }
                if let recorder = self.activeRecorder, recorder.isRecording {
                    continuation.resume(returning: true)
                    return
                }
                // 路由切换导致录音器意外静默停止，先尝试内联无缝重建切片
                EKLog.warning(.audio, "自检发现录音静默停止，尝试内联续录", meta: "trigger=\(reason)")
                self.finalizeAndStopActiveRecorderLocked(markPendingIfCloud: true)
                guard let config = self.activeConfig else {
                    let message = "检测到 \(reason) 后录音停止且缺少配置，等待自动恢复"
                    self.onRecoveryNeeded?(message)
                    continuation.resume(returning: false)
                    return
                }
                do {
                    try self.checkDiskSpaceBeforeSliceLocked()
                    try AudioSessionConfigurator.reactivateSession()
                    try self.startNewSliceLocked(config: config)
                    // 内联自愈已成功，仅发送轻量状态横幅，绝不触发退避恢复覆盖 .recording 状态
                    EKLog.info(.audio, "自检内联续录成功", meta: "trigger=\(reason)")
                    self.onStatusNotice?("检测到 \(reason) 后录音中断，已自动无缝续录")
                    continuation.resume(returning: true)
                } catch {
                    let message = "路由切换异常：\(reason)"
                    EKLog.error(.audio, "自检内联续录失败，交由退避恢复接管", error: error, meta: "trigger=\(reason)")
                    self.transitionStateLocked(.interruptedWaitingResume(since: Date(), reason: message))
                    self.onRecoveryNeeded?(message)
                    continuation.resume(returning: false)
                }
            }
        }
    }

    /// 底层音频服务崩溃重启（`mediaServicesWereReset`）后彻底丢弃旧实例，准备重建。
    func handleMediaServicesReset() {
        engineQueue.async {
            guard self.userWantsRecording else { return }
            EKLog.error(.audio, "收到 mediaServicesWereReset，丢弃旧录音实例并准备重建")
            self.cancelSliceTimerLocked()
            // 服务已重置，旧 AVAudioRecorder 引用不可再调用 stop()，安全封存磁盘上已落盘部分
            self.finalizeMetadataOnlyAndDiscardRecorderLocked()
            self.transitionStateLocked(.interruptedWaitingResume(since: Date(), reason: "系统音频服务重启"))
        }
    }

    // MARK: - 磁盘空间保护（仅在 `engineQueue` 执行）

    private func checkDiskSpaceBeforeSliceLocked() throws {
        guard var freeBytes = StoragePaths.availableDiskBytes() else { return }
        let criticalThreshold: Int64 = 50 * 1024 * 1024
        let cleanupThreshold: Int64 = 80 * 1024 * 1024
        let warningThreshold: Int64 = 500 * 1024 * 1024

        if freeBytes < cleanupThreshold {
            EKLog.warning(.storage, "可用存储空间偏低，自动清理波形与临时缓存", meta: "free=\(Formatters.bytes(freeBytes))")
            StoragePaths.clearWaveformCache()
            StoragePaths.clearTempDirectory()
            freeBytes = StoragePaths.availableDiskBytes() ?? freeBytes
        }

        if freeBytes < criticalThreshold {
            let msg = "设备可用存储空间不足（仅剩 \(Formatters.bytes(freeBytes))），请先清理旧录音后再继续录制。"
            EKLog.error(.storage, "磁盘空间低于安全阈值，中止开启新切片", meta: "free=\(Formatters.bytes(freeBytes))")
            throw NSError(
                domain: "EchoKeep.Storage",
                code: -201,
                userInfo: [NSLocalizedDescriptionKey: msg]
            )
        }

        if freeBytes < warningThreshold {
            let msg = "提醒：设备剩余空间仅 \(Formatters.bytes(freeBytes))，建议及时导出或清理。"
            EKLog.warning(.storage, msg)
            onStatusNotice?(msg)
        }
    }

    // MARK: - 串行 SwiftData 写入队列辅助

    private func enqueueStoreOperationLocked(_ operation: @escaping @Sendable () async -> Void) {
        let previous = pendingStoreTask
        pendingStoreTask = Task(priority: .utility) {
            if let previous {
                await previous.value
            }
            await operation()
        }
    }

    // MARK: - 内部切片实现（仅在 `engineQueue` 执行）

    private func makeEncoderSettings(config: RecordingConfig) -> [String: Any] {
        [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: Double(config.sampleRate),
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: config.bitRate,
            AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
        ]
    }

    private func createPreparedRecorder(fileName: String, config: RecordingConfig) throws -> AVAudioRecorder {
        let url = StoragePaths.recordingURL(for: fileName)
        let recorder = try AVAudioRecorder(url: url, settings: makeEncoderSettings(config: config))
        recorder.delegate = delegateProxy
        recorder.isMeteringEnabled = meteringAllowedByUI
        guard recorder.prepareToRecord() else {
            throw NSError(
                domain: "EchoKeep.AudioCaptureEngine",
                code: -101,
                userInfo: [NSLocalizedDescriptionKey: "AVAudioRecorder.prepareToRecord() 返回 false"]
            )
        }
        // 确保新建的 .m4a 文件在锁屏后依然允许后台持续写入
        StoragePaths.applyBackgroundWritableProtection(to: url)
        return recorder
    }

    private func startNewSliceLocked(config: RecordingConfig) throws {
        let segmentID = UUID()
        let startDate = Date()
        let fileName = StoragePaths.makeRecordingFileName(startDate: startDate, id: segmentID)

        let recorder = try createPreparedRecorder(fileName: fileName, config: config)
        guard recorder.record() else {
            throw NSError(
                domain: "EchoKeep.AudioCaptureEngine",
                code: -102,
                userInfo: [NSLocalizedDescriptionKey: "AVAudioRecorder.record() 启动失败（麦克风可能被占用）"]
            )
        }

        // 双重保险：record() 实际创建文件后再次应用文件保护属性
        StoragePaths.applyBackgroundWritableProtection(to: StoragePaths.recordingURL(for: fileName))

        self.activeRecorder = recorder
        self.activeSegmentID = segmentID
        self.activeFileName = fileName
        self.activeSliceStartDate = startDate

        let initialSyncStatus: SyncStatus = isCloudAvailableProvider() ? .pendingUpload : .localOnly
        let store = self.store
        enqueueStoreOperationLocked {
            _ = try? await store.insertSegment(
                id: segmentID,
                startDate: startDate,
                fileName: fileName,
                sampleRate: config.sampleRate,
                bitRate: config.bitRate,
                syncStatus: initialSyncStatus
            )
        }

        EKLog.debug(.audio, "创建新录音切片", meta: "file=\(fileName), sync=\(initialSyncStatus.rawValue)")
        scheduleSliceTimerLocked(after: config.sliceDurationSeconds)
        transitionStateLocked(.recording(segmentID: segmentID, sliceStartedAt: startDate))
    }

    /// 自动无缝切片轮转（单次定时触发，绝无轮询开销）。
    private func performSliceRotationLocked() {
        guard userWantsRecording, !isRotating, let config = activeConfig else { return }
        guard case .recording = currentState else { return }

        isRotating = true
        let bgTaskHolder = beginBackgroundTaskSafe(name: "EchoKeep.SliceRotation")
        defer {
            isRotating = false
        }

        let oldRecorder = activeRecorder
        let oldSegmentID = activeSegmentID
        let oldFileName = activeFileName
        let oldStartDate = activeSliceStartDate

        do {
            try checkDiskSpaceBeforeSliceLocked()
        } catch {
            finalizeAndStopActiveRecorderLocked(markPendingIfCloud: true)
            cancelSliceTimerLocked()
            userWantsRecording = false
            updateCachedUserFlag(false)
            endBackgroundTaskSafe(bgTaskHolder)
            transitionStateLocked(.error(error.localizedDescription))
            onStatusNotice?(error.localizedDescription)
            return
        }

        let newSegmentID = UUID()
        let newStartDate = Date()
        let newFileName = StoragePaths.makeRecordingFileName(startDate: newStartDate, id: newSegmentID)

        var newRecorder: AVAudioRecorder?
        var startedWithOverlap = false

        // 策略 1：非蓝牙单通道设备时尝试「先启新、后停旧」，保持零断档
        if !AudioSessionConfigurator.isBluetoothSingleClientInput {
            if let candidate = try? createPreparedRecorder(fileName: newFileName, config: config),
               candidate.record() {
                newRecorder = candidate
                startedWithOverlap = true
                oldRecorder?.delegate = nil
                oldRecorder?.stop()
            }
        }

        // 策略 2：蓝牙 HFP / 单输入硬件回退为「停旧、秒启新」(<20ms 切换)
        if !startedWithOverlap {
            oldRecorder?.delegate = nil
            oldRecorder?.stop()

            do {
                let candidate = try createPreparedRecorder(fileName: newFileName, config: config)
                if candidate.record() {
                    newRecorder = candidate
                }
            } catch {
                EKLog.error(.audio, "切片轮转启动新录制器失败", error: error)
                newRecorder = nil
            }
        }

        // 异步封存旧切片元数据并通知云同步；待落盘与 SwiftData 保存完成后再结束后台任务
        if let oldSegmentID, let oldFileName, let oldStartDate {
            finalizeSegmentAsync(
                segmentID: oldSegmentID,
                fileName: oldFileName,
                startDate: oldStartDate,
                endDate: newStartDate,
                markPendingIfCloud: true,
                backgroundTaskHolder: bgTaskHolder
            )
        } else {
            endBackgroundTaskSafe(bgTaskHolder)
        }

        if let newRecorder {
            StoragePaths.applyBackgroundWritableProtection(to: StoragePaths.recordingURL(for: newFileName))
            self.activeRecorder = newRecorder
            self.activeSegmentID = newSegmentID
            self.activeFileName = newFileName
            self.activeSliceStartDate = newStartDate

            let initialSyncStatus: SyncStatus = isCloudAvailableProvider() ? .pendingUpload : .localOnly
            let store = self.store
            enqueueStoreOperationLocked {
                _ = try? await store.insertSegment(
                    id: newSegmentID,
                    startDate: newStartDate,
                    fileName: newFileName,
                    sampleRate: config.sampleRate,
                    bitRate: config.bitRate,
                    syncStatus: initialSyncStatus
                )
            }

            EKLog.info(.audio, "切片轮转成功", meta: "mode=\(startedWithOverlap ? "overlap" : "sequential"), next=\(newFileName)")
            scheduleSliceTimerLocked(after: config.sliceDurationSeconds)
            transitionStateLocked(.recording(segmentID: newSegmentID, sliceStartedAt: newStartDate))
        } else {
            self.activeRecorder = nil
            self.activeSegmentID = nil
            self.activeFileName = nil
            self.activeSliceStartDate = nil
            self.cancelSliceTimerLocked()
            EKLog.error(.audio, "切片轮转后无可用录音器，交由退避恢复接管")
            self.transitionStateLocked(.interruptedWaitingResume(since: Date(), reason: "切片轮转重启失败"))
            self.onRecoveryNeeded?("切片轮转时新录制器启动失败，交由自动恢复机制接管")
        }
    }

    private func finalizeAndStopActiveRecorderLocked(markPendingIfCloud: Bool) {
        let oldRecorder = activeRecorder
        let oldSegmentID = activeSegmentID
        let oldFileName = activeFileName
        let oldStartDate = activeSliceStartDate
        let endDate = Date()

        oldRecorder?.delegate = nil
        oldRecorder?.stop()

        activeRecorder = nil
        activeSegmentID = nil
        activeFileName = nil
        activeSliceStartDate = nil

        if let oldSegmentID, let oldFileName, let oldStartDate {
            let bgTaskHolder = beginBackgroundTaskSafe(name: "EchoKeep.FinalizeSlice")
            finalizeSegmentAsync(
                segmentID: oldSegmentID,
                fileName: oldFileName,
                startDate: oldStartDate,
                endDate: endDate,
                markPendingIfCloud: markPendingIfCloud,
                backgroundTaskHolder: bgTaskHolder
            )
        }
    }

    private func finalizeMetadataOnlyAndDiscardRecorderLocked() {
        let oldSegmentID = activeSegmentID
        let oldFileName = activeFileName
        let oldStartDate = activeSliceStartDate
        let endDate = Date()

        activeRecorder?.delegate = nil
        activeRecorder = nil
        activeSegmentID = nil
        activeFileName = nil
        activeSliceStartDate = nil

        if let oldSegmentID, let oldFileName, let oldStartDate {
            let bgTaskHolder = beginBackgroundTaskSafe(name: "EchoKeep.FinalizeAfterReset")
            finalizeSegmentAsync(
                segmentID: oldSegmentID,
                fileName: oldFileName,
                startDate: oldStartDate,
                endDate: endDate,
                markPendingIfCloud: true,
                backgroundTaskHolder: bgTaskHolder
            )
        }
    }

    private func finalizeSegmentAsync(
        segmentID: UUID,
        fileName: String,
        startDate: Date,
        endDate: Date,
        markPendingIfCloud: Bool,
        backgroundTaskHolder: BackgroundTaskHolder
    ) {
        let url = StoragePaths.recordingURL(for: fileName)
        let store = self.store
        let syncStatus: SyncStatus = (markPendingIfCloud && isCloudAvailableProvider()) ? .pendingUpload : .localOnly
        let callback = self.onSegmentCompleted
        let shouldTrimSilence = self.activeConfig?.keepSpeechOnly ?? false
        let trimOptions = self.activeConfig?.silenceTrimOptions ?? .balanced
        let trimmer = self.silenceTrimmer

        enqueueStoreOperationLocked {
            defer {
                self.endBackgroundTaskSafe(backgroundTaskHolder)
            }
            var fileSize = StoragePaths.fileSizeBytes(at: url)
            let approxDuration = max(0, endDate.timeIntervalSince(startDate))
            if fileSize == 0 {
                EKLog.warning(.audio, "封存时发现空切片，删除残留记录", meta: "file=\(fileName)")
                try? await store.deleteSegment(id: segmentID)
                return
            }

            var segmentNote: String?

            // 仅在录制前开启「仅保留说话片段」时，于切片封存阶段离线消除空白（录制期零额外发热）
            if shouldTrimSilence {
                let trimmedTempURL = StoragePaths.uniqueTempURL(prefix: "slice_trim", fileExtension: "m4a")
                defer { try? FileManager.default.removeItem(at: trimmedTempURL) }
                do {
                    let trimResult = try await trimmer.trimSilence(
                        inputURL: url,
                        outputURL: trimmedTempURL,
                        options: trimOptions
                    )
                    if !trimResult.hasSpeech {
                        // 整段空白无说话：直接删除音频与数据库记录，零空间占用且不上传云端
                        try? FileManager.default.removeItem(at: url)
                        try? await store.deleteSegment(id: segmentID)
                        EKLog.info(.processing, "纯空白切片已自动删除", meta: "file=\(fileName), dur=\(String(format: "%.1f", approxDuration))s")
                        return
                    }
                    if trimResult.wasTrimmed,
                       let producedURL = trimResult.outputURL,
                       FileManager.default.fileExists(atPath: producedURL.path) {
                        let fm = FileManager.default
                        // 原子替换原文件：若替换失败则完整保留原始录音，杜绝先删后移导致丢录音
                        do {
                            _ = try fm.replaceItemAt(
                                url,
                                withItemAt: producedURL,
                                backupItemName: nil,
                                options: []
                            )
                            StoragePaths.applyBackgroundWritableProtection(to: url)
                            try? fm.removeItem(at: StoragePaths.waveformCacheURL(for: segmentID))
                            fileSize = StoragePaths.fileSizeBytes(at: url)
                            let removedSecs = max(0, Int(trimResult.analysis.removedDuration.rounded()))
                            let rmM = removedSecs / 60
                            let rmS = removedSecs % 60
                            segmentNote = rmM > 0
                                ? "已切除空白 \(rmM)m \(String(format: "%02d", rmS))s"
                                : "已切除空白 \(rmS)s"
                            EKLog.info(.processing, "切片封存去静音完成", meta: "file=\(fileName), removed=\(removedSecs)s, size=\(fileSize)")
                        } catch {
                            EKLog.error(.storage, "原子替换去静音切片失败，已保留原始录音", error: error, meta: "file=\(fileName)")
                        }
                    }
                } catch {
                    EKLog.error(.processing, "切片封存去静音失败，已保留原始录音", error: error, meta: "file=\(fileName)")
                }
            }

            // 读取实际媒体时长作为最终权威值，失败时回退到墙钟差
            let asset = AVURLAsset(url: url)
            let measuredSeconds = (try? await asset.load(.duration).seconds) ?? approxDuration
            let finalDuration = (measuredSeconds.isFinite && measuredSeconds > 0) ? measuredSeconds : approxDuration

            if let finalized = try? await store.finalizeSegment(
                id: segmentID,
                endDate: endDate,
                duration: finalDuration,
                fileSize: fileSize,
                syncStatus: syncStatus,
                note: segmentNote
            ) {
                EKLog.info(.audio, "切片封存完成", meta: "file=\(fileName), dur=\(String(format: "%.1f", finalDuration))s, size=\(fileSize)")
                callback?(finalized)
            } else {
                EKLog.error(.storage, "切片封存写入数据库失败", meta: "file=\(fileName)")
            }
        }
    }

    // MARK: - 定时器与状态辅助

    private func scheduleSliceTimerLocked(after seconds: TimeInterval) {
        cancelSliceTimerLocked()
        let timer = DispatchSource.makeTimerSource(queue: engineQueue)
        let clamped = max(5.0, seconds)
        // 单次定时 + 2 秒 leeway 允许系统内核合并唤醒以最大化省电
        timer.schedule(deadline: .now() + clamped, repeating: .never, leeway: .seconds(2))
        timer.setEventHandler { [weak self] in
            self?.performSliceRotationLocked()
        }
        self.sliceTimer = timer
        timer.resume()
    }

    private func cancelSliceTimerLocked() {
        sliceTimer?.cancel()
        sliceTimer = nil
    }

    private func transitionStateLocked(_ newState: CaptureState) {
        self.currentState = newState
        stateLock.withLock {
            self.cachedState = newState
            self.cachedActiveSegmentID = newState.activeSegmentID
        }
        onStateChanged?(newState)
    }

    private func updateCachedUserFlag(_ value: Bool) {
        stateLock.withLock {
            self.cachedUserWantsRecording = value
        }
    }

    private func handleRecorderEncodeError(recorder: AVAudioRecorder, error: Error?) {
        engineQueue.async {
            guard recorder === self.activeRecorder, self.userWantsRecording else { return }
            self.cancelSliceTimerLocked()
            let reason = "硬件编码异常：\(error?.localizedDescription ?? "未知错误")"
            EKLog.error(.audio, reason, error: error)
            self.finalizeAndStopActiveRecorderLocked(markPendingIfCloud: true)
            self.transitionStateLocked(.interruptedWaitingResume(since: Date(), reason: reason))
            self.onRecoveryNeeded?(reason)
        }
    }

    private func handleRecorderDidFinish(recorder: AVAudioRecorder, successfully: Bool) {
        engineQueue.async {
            guard recorder === self.activeRecorder, self.userWantsRecording, !self.isRotating else { return }
            if !successfully {
                self.cancelSliceTimerLocked()
                EKLog.warning(.audio, "AVAudioRecorder 异常结束，准备自动恢复")
                self.finalizeAndStopActiveRecorderLocked(markPendingIfCloud: true)
                self.transitionStateLocked(.interruptedWaitingResume(since: Date(), reason: "录音意外中止"))
                self.onRecoveryNeeded?("AVAudioRecorder 异常结束，准备自动恢复")
            }
        }
    }

    // MARK: - 后台任务保护（确保切片封存与数据库写入完整）

    /// `UIApplication.beginBackgroundTask` 与 `endBackgroundTask` 在 iOS 上均为线程安全接口，
    /// 直接调用以杜绝 `DispatchQueue.main.sync` 阻塞硬件切片交接或引发死锁，并通过 `BackgroundTaskHolder`
    /// 确保每个任务 ID 至多结束一次。
    private func beginBackgroundTaskSafe(name: String) -> BackgroundTaskHolder {
        let holder = BackgroundTaskHolder()
        let taskID = UIApplication.shared.beginBackgroundTask(withName: name) {
            let expired = holder.take()
            if expired != .invalid {
                EKLog.warning(.audio, "后台任务即将超时，提前结束", meta: "name=\(name)")
                UIApplication.shared.endBackgroundTask(expired)
            }
        }
        holder.id = taskID
        return holder
    }

    private func endBackgroundTaskSafe(_ holder: BackgroundTaskHolder) {
        let identifier = holder.take()
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
    }
}

// MARK: - AVAudioRecorderDelegate 桥接代理（避免 retain cycle）

private final class BackgroundTaskHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var _id: UIBackgroundTaskIdentifier = .invalid

    var id: UIBackgroundTaskIdentifier {
        get { lock.withLock { _id } }
        set { lock.withLock { _id = newValue } }
    }

    func current() -> UIBackgroundTaskIdentifier {
        lock.withLock { _id }
    }

    func take() -> UIBackgroundTaskIdentifier {
        lock.withLock {
            let value = _id
            _id = .invalid
            return value
        }
    }
}

private final class RecorderDelegateProxy: NSObject, AVAudioRecorderDelegate, @unchecked Sendable {
    let onEncodeError: (AVAudioRecorder, Error?) -> Void
    let onFinished: (AVAudioRecorder, Bool) -> Void

    init(
        onEncodeError: @escaping (AVAudioRecorder, Error?) -> Void,
        onFinished: @escaping (AVAudioRecorder, Bool) -> Void
    ) {
        self.onEncodeError = onEncodeError
        self.onFinished = onFinished
    }

    func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        onEncodeError(recorder, error)
    }

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        onFinished(recorder, flag)
    }
}
