import Foundation
import Observation
import SwiftData
import SwiftUI
import UIKit

enum AppTab: Hashable, CaseIterable {
    case record
    case timeline
    case exports
    case settings
}

/// 应用全局协调器（`@MainActor @Observable`）。
///
/// 关键低功耗策略：
/// - 监听 `scenePhase` 与 `selectedTab`。
/// - **仅当 `scenePhase == .active && selectedTab == .record && captureState.isRecording` 时**
///   才启用 `isMeteringEnabled = true` 与 10 Hz 分贝采样/计时刷新。
/// - 一旦切入后台或切到其他 Tab，立刻取消采样 `Task` 并关闭 `isMeteringEnabled = false`，
///   做到真正的「后台零 UI 开销、零定时器唤醒」。
@Observable
@MainActor
final class AppCoordinator {
    let settings: AppSettings
    let store: RecordingStoreActor
    let cloudSync: CloudSyncManager
    let waveformCache: WaveformCacheManager
    let engine: AudioCaptureEngine
    let recoveryManager: InterruptionRecoveryManager
    let exportEngine: ExportEngine
    let isUsingFallbackStore: Bool
    let databaseInitError: String?

    // MARK: - 视图状态

    var selectedTab: AppTab = .record {
        didSet {
            if selectedTab != oldValue {
                evaluateForegroundMeteringLoop()
            }
        }
    }

    var scenePhase: ScenePhase = .active
    var captureState: CaptureState = .idle
    var currentSliceStartedAt: Date?
    var completedTodaySeconds: TimeInterval = 0
    var activeAudioRoute: String = "内置麦克风"
    var liveLevelDB: Float = -60
    var liveDisplayTick: Date = Date()
    var lastStatusBanner: String?
    var lastStatusBannerIsCritical: Bool = false
    var diagnosticWarningCount: Int = 0

    var cloudAvailability: CloudAvailability = .unavailableSideloadMode
    var pendingSyncCount: Int = 0
    var isManualSyncing: Bool = false
    var coreMLModelName: String?

    var timelineRefreshToken: UUID = UUID()
    var lastBookmarkToast: String?
    var permissionAlertMessage: String?

    // MARK: - 前台专用任务（进入后台必须立即 cancel）

    private nonisolated(unsafe) var meteringTask: Task<Void, Never>?
    private nonisolated(unsafe) var memoryWarningToken: NSObjectProtocol?
    private var didBootstrap = false

    deinit {
        meteringTask?.cancel()
        if let memoryWarningToken {
            NotificationCenter.default.removeObserver(memoryWarningToken)
        }
    }

    init(
        modelContainer: ModelContainer,
        isUsingFallbackStore: Bool = false,
        databaseInitError: String? = nil
    ) {
        self.isUsingFallbackStore = isUsingFallbackStore
        self.databaseInitError = databaseInitError

        let settings = AppSettings()
        let store = RecordingStoreActor(modelContainer: modelContainer)
        let cloudSync = CloudSyncManager(store: store)
        let waveformCache = WaveformCacheManager()
        let engine = AudioCaptureEngine(
            store: store,
            isCloudAvailableProvider: { [cloudSync] in
                cloudSync.isCloudAvailableFast
            }
        )
        let recoveryManager = InterruptionRecoveryManager(
            engine: engine,
            store: store,
            autoRecoverEnabledProvider: { [settings] in
                settings.autoRecoverAfterInterruption
            }
        )
        let exportEngine = ExportEngine(store: store, cloudSync: cloudSync)

        self.settings = settings
        self.store = store
        self.cloudSync = cloudSync
        self.waveformCache = waveformCache
        self.engine = engine
        self.recoveryManager = recoveryManager
        self.exportEngine = exportEngine

        wireCallbacks()
    }

    private func wireCallbacks() {
        engine.onStateChanged = { [weak self] newState in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.captureState = newState
                if case .recording(_, let startedAt) = newState {
                    self.currentSliceStartedAt = startedAt
                } else {
                    self.currentSliceStartedAt = nil
                }
                self.evaluateForegroundMeteringLoop()
            }
        }

        engine.onSegmentCompleted = { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.refreshTodayMetrics()
                self.timelineRefreshToken = UUID()
                // 切片完成后触发一次按策略控制的增量云同步（无 iCloud 权限时立即空返回）
                await self.runCloudSyncPassIfAllowed()
            }
        }

        engine.onStatusNotice = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastStatusBannerIsCritical = message.contains("空间不足")
                self.lastStatusBanner = message
                self.refreshDiagnosticWarningCount()
            }
        }

        engine.onRecoveryNeeded = { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastStatusBannerIsCritical = false
                self.lastStatusBanner = message
                self.refreshDiagnosticWarningCount()
                self.recoveryManager.requestRecovery(
                    reason: message,
                    source: "引擎健康自检",
                    initialDelay: 0.5
                )
            }
        }

        recoveryManager.onRouteChanged = { [weak self] routeName in
            self?.activeAudioRoute = routeName
        }

        recoveryManager.onRecoveryLogUpdated = { [weak self] in
            self?.timelineRefreshToken = UUID()
        }

        // 系统低内存告警时主动释放波形内存缓存、裁剪内存日志并清理过期临时文件，降低 Jetsam 回收风险
        memoryWarningToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            EKLog.warning(.app, "收到系统低内存告警 (didReceiveMemoryWarning)，立即释放缓存")
            DiagnosticLogger.shared.trimMemoryCache()
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.waveformCache.invalidateMemoryCache()
                StoragePaths.purgeStaleTempFiles(olderThanHours: 0.5)
                self.refreshDiagnosticWarningCount()
            }
        }
    }

    // MARK: - 启动初始化

    func bootstrap() async {
        guard !didBootstrap else { return }
        didBootstrap = true

        StoragePaths.bootstrapAllDirectories()
        StoragePaths.purgeStaleTempFiles(olderThanHours: 6)

        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "3"
        let osVersion = UIDevice.current.systemVersion
        EKLog.info(.app, "EchoKeep 启动初始化", meta: "ver=\(version)(\(build)), iOS=\(osVersion), debugLog=\(settings.verboseDiagnosticLogging)")

        if isUsingFallbackStore {
            lastStatusBannerIsCritical = true
            lastStatusBanner = "警告：本地数据库初始化失败，当前处于临时内存模式（重启将丢失记录）"
            EKLog.error(.storage, "启动时数据库处于内存降级模式", meta: databaseInitError)
        }

        recoveryManager.startMonitoring()
        activeAudioRoute = AudioSessionConfigurator.currentInputRouteSummary()
        coreMLModelName = CoreMLSpeechSeparator().installedModelDisplayName

        // 先检测 iCloud 权限，再执行孤儿切片修复以赋予准确的初始 syncStatus
        cloudAvailability = await cloudSync.detectAvailability()

        // 修复异常退出残留的未闭环中断记录与孤儿切片
        _ = try? await store.repairStaleInterruptions()
        _ = try? await store.repairOrphanedSegments(
            excluding: engine.currentSegmentID,
            isCloudAvailable: cloudAvailability.isAvailable
        )

        if let freeBytes = StoragePaths.availableDiskBytes() {
            let levelText = Formatters.bytes(freeBytes)
            if freeBytes < 80 * 1024 * 1024 {
                EKLog.error(.storage, "启动检测可用空间极低", meta: "free=\(levelText)")
                lastStatusBannerIsCritical = true
                lastStatusBanner = "设备剩余空间仅 \(levelText)，请立即清理以免影响录音"
            } else {
                EKLog.info(.storage, "启动存储检查完成", meta: "free=\(levelText)")
            }
        }

        await refreshTodayMetrics()
        await refreshPendingSyncCount()

        // 若后台已有历史待同步切片且条件允许，静默尝试同步
        await runCloudSyncPassIfAllowed()

        // 若上次被系统异常回收前用户正在录音且已获麦克风权限，可提醒用户恢复
        if settings.wasRecordingBeforeTermination {
            if lastStatusBanner == nil {
                lastStatusBannerIsCritical = false
                lastStatusBanner = "检测到上次录音因系统回收而中断，请点击开始继续录制"
            }
            EKLog.warning(.app, "检测到上次会话未正常停止录音（可能被系统回收或强杀）")
            settings.wasRecordingBeforeTermination = false
        }
        refreshDiagnosticWarningCount()
    }

    // MARK: - scenePhase 驱动的零后台 UI 开关

    func handleScenePhaseChange(_ phase: ScenePhase) {
        self.scenePhase = phase
        evaluateForegroundMeteringLoop()

        switch phase {
        case .active:
            activeAudioRoute = AudioSessionConfigurator.currentInputRouteSummary()
            Task {
                await self.refreshTodayMetrics()
                await self.refreshPendingSyncCount()
                if self.engine.isUserRecordingActive {
                    _ = await self.engine.verifyRecordingHealth(reason: "返回前台")
                }
            }
        case .inactive, .background:
            // 双保险：离开前台立即彻底停止分贝采样与 UI 刷新
            stopForegroundMeteringLoop()
            engine.setMeteringActive(false)
            if phase == .background {
                // 切入后台后刷盘运行日志并释放波形内存缓存（磁盘 .wf 缓存仍保留，回前台毫秒级恢复）
                DiagnosticLogger.shared.flushNow()
                Task { await self.waveformCache.invalidateMemoryCache() }
            }
        @unknown default:
            stopForegroundMeteringLoop()
            engine.setMeteringActive(false)
        }
    }

    private func evaluateForegroundMeteringLoop() {
        let shouldMeter = (scenePhase == .active) && (selectedTab == .record) && captureState.isRecording
        if shouldMeter {
            engine.setMeteringActive(true)
            startForegroundMeteringLoop()
        } else {
            stopForegroundMeteringLoop()
            engine.setMeteringActive(false)
            if !captureState.isRecording {
                liveLevelDB = -60
            }
        }
    }

    private func startForegroundMeteringLoop() {
        guard meteringTask == nil else { return }
        meteringTask = Task { @MainActor [weak self] in
            var tickCounter = 0
            while !Task.isCancelled {
                guard let self,
                      self.scenePhase == .active,
                      self.selectedTab == .record,
                      self.captureState.isRecording else {
                    break
                }
                if let db = await self.engine.sampleCurrentLevelIfActive() {
                    self.liveLevelDB = db
                }
                // 时钟标签每秒仅刷新 1 次（每 10 个 100ms 周期），进一步降低 SwiftUI diff 频率
                tickCounter += 1
                if tickCounter >= 10 {
                    tickCounter = 0
                    self.liveDisplayTick = Date()
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
            self?.meteringTask = nil
        }
    }

    private func stopForegroundMeteringLoop() {
        meteringTask?.cancel()
        meteringTask = nil
    }

    // MARK: - 录音控制

    func toggleRecording() async {
        if captureState.isActiveSession {
            await stopRecording()
        } else {
            await startRecording()
        }
    }

    func startRecording() async {
        let granted = await AudioSessionConfigurator.requestMicrophonePermission()
        guard granted else {
            permissionAlertMessage = "需要麦克风权限才能开始全天候后台录音，请在「系统设置 → EchoKeep → 麦克风」中开启。"
            return
        }

        lastStatusBanner = nil
        lastStatusBannerIsCritical = false
        do {
            try await engine.startRecording(config: settings.recordingConfig)
            settings.wasRecordingBeforeTermination = true
            activeAudioRoute = AudioSessionConfigurator.currentInputRouteSummary()
            liveDisplayTick = Date()
            await refreshTodayMetrics()
            refreshDiagnosticWarningCount()
        } catch {
            lastStatusBannerIsCritical = true
            lastStatusBanner = "启动失败：\(error.localizedDescription)"
            refreshDiagnosticWarningCount()
        }
    }

    func stopRecording() async {
        settings.wasRecordingBeforeTermination = false
        recoveryManager.resetOnUserStop()
        await engine.stopRecording()
        liveLevelDB = -60
        await refreshTodayMetrics()
        timelineRefreshToken = UUID()
    }

    func applyUpdatedRecordingConfig() {
        engine.updateConfig(settings.recordingConfig)
    }

    // MARK: - 手动书签打标

    func addBookmark(label: String = "重点标记") async {
        let now = Date()
        let activeID = captureState.activeSegmentID
        if (try? await store.insertBookmark(timestamp: now, label: label, segmentID: activeID)) != nil {
            let formatted = Formatters.timeHMS.string(from: now)
            lastBookmarkToast = "已打标 \(formatted) · \(label)"
            timelineRefreshToken = UUID()
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(2.5))
                if self?.lastBookmarkToast?.contains(formatted) == true {
                    self?.lastBookmarkToast = nil
                }
            }
        }
    }

    // MARK: - 统计与同步

    func refreshTodayMetrics() async {
        let activeID = engine.currentSegmentID
        completedTodaySeconds = (try? await store.fetchTodayRecordedDuration(activeSegmentID: activeID)) ?? 0
    }

    func refreshPendingSyncCount() async {
        guard cloudAvailability.isAvailable else {
            pendingSyncCount = 0
            return
        }
        pendingSyncCount = (try? await store.fetchPendingSyncCount(activeSegmentID: engine.currentSegmentID)) ?? 0
    }

    func runCloudSyncPassIfAllowed() async {
        guard cloudAvailability.isAvailable, settings.iCloudAutoSyncEnabled else { return }
        _ = await cloudSync.syncPendingSegments(
            policy: settings.cloudSyncPolicy,
            activeSegmentID: engine.currentSegmentID
        )
        await refreshPendingSyncCount()
    }

    func triggerManualCloudSync() async {
        guard cloudAvailability.isAvailable else { return }
        isManualSyncing = true
        defer { isManualSyncing = false }
        let manualPolicy = CloudSyncPolicy(
            isEnabled: true,
            wifiOnly: false,
            chargingOnly: false,
            autoPurgeLocalDays: settings.autoPurgeLocalDays
        )
        let uploaded = await cloudSync.syncPendingSegments(
            policy: manualPolicy,
            activeSegmentID: engine.currentSegmentID
        )
        await refreshPendingSyncCount()
        lastStatusBanner = uploaded > 0 ? "已同步 \(uploaded) 个切片至 iCloud" : "当前无待同步切片"
    }

    /// 计算当前今日累计录音秒数（仅在前台 `liveDisplayTick` 更新时计算）。
    var displayedTodayTotalSeconds: TimeInterval {
        guard case .recording(_, let startedAt) = captureState else {
            return completedTodaySeconds
        }
        let elapsed = max(0, liveDisplayTick.timeIntervalSince(startedAt))
        return completedTodaySeconds + elapsed
    }

    var displayedCurrentSliceElapsed: TimeInterval {
        guard case .recording(_, let startedAt) = captureState else { return 0 }
        return max(0, liveDisplayTick.timeIntervalSince(startedAt))
    }

    /// 供设置页刷新本地已安装 CoreML 模型信息
    func refreshCoreMLModelStatus() {
        coreMLModelName = CoreMLSpeechSeparator().installedModelDisplayName
    }

    func refreshDiagnosticWarningCount() {
        diagnosticWarningCount = DiagnosticLogger.shared.warningAndErrorCount()
    }

    func dismissStatusBanner() {
        lastStatusBanner = nil
        lastStatusBannerIsCritical = false
    }
}
