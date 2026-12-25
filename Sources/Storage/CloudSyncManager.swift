import Foundation
import Network
import UIKit

/// iCloud 云端同步可用性状态。
enum CloudAvailability: Equatable, Sendable {
    case available(containerURL: URL)
    case unavailableSideloadMode

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    var displayLabel: String {
        switch self {
        case .available:
            return "iCloud 自动同步已就绪"
        case .unavailableSideloadMode:
            return "纯本地模式（自签无 iCloud 权限已自动降级）"
        }
    }
}

/// 本地存储 + iCloud Ubiquity Container 双模式容错同步管理器。
///
/// 关键低功耗与兼容设计：
/// 1. 启动时检测 `ubiquityIdentityToken` 与 `url(forUbiquityContainerIdentifier:)`。
///    若处于免费 7 天自签证书环境，优雅降级为纯本地存储，不开启 `NWPathMonitor`、
///    不报错、不阻塞录音，零后台能耗。
/// 2. 仅在有真实同步任务评估时短暂开启 `UIDevice.isBatteryMonitoringEnabled` 读取充电状态，
///    读取完立刻关闭，杜绝电量每变化 1% 唤醒主线程。
/// 3. 上传到 `<Ubiquity>/Documents/Recordings/YYYY-MM-DD/<fileName>`。
/// 4. 支持“已同步切片超过 N 天自动清理本地缓存释放空间”，清理前二次校验云端文件存在。
actor CloudSyncManager {
    private let store: RecordingStoreActor
    private let fileManager = FileManager.default

    private(set) var availability: CloudAvailability = .unavailableSideloadMode
    private var pathMonitor: NWPathMonitor?
    private let monitorQueue = DispatchQueue(label: "com.echokeep.icloud.nwmonitor", qos: .utility)
    private var isConnected: Bool = true
    private var isOnWiFi: Bool = false
    private var isSyncing: Bool = false

    private let availabilityLock = NSLock()
    private nonisolated(unsafe) var cachedAvailable: Bool = false

    init(store: RecordingStoreActor) {
        self.store = store
    }

    /// 线程安全、无 await 的快速可用性只读标志（供 `AudioCaptureEngine` 决定初始 `syncStatus`）。
    nonisolated var isCloudAvailableFast: Bool {
        availabilityLock.withLock { cachedAvailable }
    }

    /// 检测 iCloud 容器权限并初始化网络监听（仅当具备权限时才启动监听，节省电量）。
    func detectAvailability() async -> CloudAvailability {
        let tokenPresent = fileManager.ubiquityIdentityToken != nil
        if tokenPresent, let containerURL = fileManager.url(forUbiquityContainerIdentifier: nil) {
            let docsURL = containerURL.appendingPathComponent("Documents/Recordings", isDirectory: true)
            try? fileManager.createDirectory(at: docsURL, withIntermediateDirectories: true)
            availability = .available(containerURL: containerURL)
            availabilityLock.withLock { cachedAvailable = true }
            await startPathMonitorAndAwaitInitialPath()
            EKLog.info(.sync, "iCloud 容器可用，已启用同步", meta: "connected=\(isConnected), wifi=\(isOnWiFi)")
        } else {
            availability = .unavailableSideloadMode
            availabilityLock.withLock { cachedAvailable = false }
            stopPathMonitor()
            // 自动降级：将历史遗留的 pendingUpload 重置为 localOnly
            try? await store.downgradePendingToLocalOnly()
            EKLog.info(.sync, "未检测到 iCloud 权限，已优雅降级为纯本地模式")
        }
        return availability
    }

    /// 停止网络监控（在退出或无需求时释放资源）。
    func stopPathMonitor() {
        pathMonitor?.cancel()
        pathMonitor = nil
    }

    /// 执行一次增量同步 + 可选本地过期缓存清理。
    @discardableResult
    func syncPendingSegments(
        policy: CloudSyncPolicy,
        activeSegmentID: UUID?
    ) async -> Int {
        guard case .available(let containerURL) = availability, policy.isEnabled else {
            return 0
        }
        guard !isSyncing else { return 0 }
        guard isConnected else { return 0 }
        if policy.wifiOnly && !isOnWiFi { return 0 }

        if policy.chargingOnly {
            let charging = await Self.checkIsChargingMomentarily()
            if !charging { return 0 }
        }

        isSyncing = true
        defer { isSyncing = false }

        let pending = (try? await store.fetchPendingSyncSegments(activeSegmentID: activeSegmentID)) ?? []
        var uploadedCount = 0

        for segment in pending {
            guard !Task.isCancelled else { break }
            guard let localURL = segment.localURL, fileManager.fileExists(atPath: localURL.path) else {
                continue
            }

            let dayDir = containerURL
                .appendingPathComponent("Documents/Recordings", isDirectory: true)
                .appendingPathComponent(segment.relativeDayFolder, isDirectory: true)
            let remoteURL = dayDir.appendingPathComponent(segment.fileName)

            do {
                try? await store.updateSyncStatus(id: segment.id, status: .uploading)
                try copyToUbiquity(from: localURL, to: remoteURL, dayDirectory: dayDir)
                try? await store.updateSyncStatus(id: segment.id, status: .synced)
                uploadedCount += 1
                EKLog.info(.sync, "切片已同步至 iCloud", meta: "file=\(segment.fileName), size=\(segment.fileSize)")
            } catch {
                try? await store.updateSyncStatus(id: segment.id, status: .failed)
                EKLog.error(.sync, "切片上传 iCloud 失败", error: error, meta: "file=\(segment.fileName)")
            }
        }

        if policy.autoPurgeLocalDays > 0 {
            await purgeExpiredLocalCopies(containerURL: containerURL, olderThanDays: policy.autoPurgeLocalDays)
        }

        if uploadedCount > 0 {
            EKLog.info(.sync, "本轮 iCloud 同步完成", meta: "uploaded=\(uploadedCount)")
        }
        return uploadedCount
    }

    /// 确保切片在本地可读；若本地副本已被自动清理但存在于 iCloud，则按需触发下载。
    func ensureLocalFileAvailable(for segment: SegmentSnapshot) async throws -> URL {
        guard let localURL = segment.localURL else {
            throw NSError(
                domain: "EchoKeep.CloudSync",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "中断空窗记录不包含音频文件"]
            )
        }
        if fileManager.fileExists(atPath: localURL.path) {
            return localURL
        }

        guard case .available(let containerURL) = availability else {
            throw NSError(
                domain: "EchoKeep.CloudSync",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "本地文件已不存在且当前未启用 iCloud 权限"]
            )
        }

        let remoteURL = containerURL
            .appendingPathComponent("Documents/Recordings", isDirectory: true)
            .appendingPathComponent(segment.relativeDayFolder, isDirectory: true)
            .appendingPathComponent(segment.fileName)

        guard fileManager.fileExists(atPath: remoteURL.path) || fileManager.isUbiquitousItem(at: remoteURL) else {
            throw NSError(
                domain: "EchoKeep.CloudSync",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "iCloud 云盘中未找到该切片文件"]
            )
        }

        EKLog.info(.sync, "本地副本已释放，正在从 iCloud 按需下载", meta: "file=\(segment.fileName)")
        try fileManager.startDownloadingUbiquitousItem(at: remoteURL)

        // 最多轮询等待 30 秒让 iCloud 完成下载
        for _ in 0..<60 {
            try Task.checkCancellation()
            let values = try? remoteURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
            if values?.ubiquitousItemDownloadingStatus == .current {
                EKLog.info(.sync, "iCloud 文件下载完成", meta: "file=\(segment.fileName)")
                return remoteURL
            }
            try await Task.sleep(for: .milliseconds(500))
        }

        let finalValues = try? remoteURL.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        if finalValues?.ubiquitousItemDownloadingStatus == .current ||
            (fileManager.fileExists(atPath: remoteURL.path) && StoragePaths.fileSizeBytes(at: remoteURL) > 0) {
            return remoteURL
        }

        EKLog.error(.sync, "iCloud 文件下载超时", meta: "file=\(segment.fileName)")
        throw NSError(
            domain: "EchoKeep.CloudSync",
            code: -4,
            userInfo: [NSLocalizedDescriptionKey: "从 iCloud 下载切片超时（\(segment.fileName)），请检查网络后重试"]
        )
    }

    // MARK: - 内部实现

    /// 启动 `NWPathMonitor` 并短暂等待首次路径状态回调（上限 150ms），避免冷启动时误判为非 Wi-Fi。
    private func startPathMonitorAndAwaitInitialPath() async {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        let firstUpdateGate = FirstPathUpdateGate()

        let initialPath = await withCheckedContinuation { (continuation: CheckedContinuation<(Bool, Bool)?, Never>) in
            monitor.pathUpdateHandler = { [weak self] path in
                let connected = path.status == .satisfied
                let wifi = path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet)
                if firstUpdateGate.tryResume() {
                    continuation.resume(returning: (connected, wifi))
                } else {
                    Task { [weak self] in
                        await self?.updateNetworkState(connected: connected, isOnWiFi: wifi)
                    }
                }
            }
            monitor.start(queue: monitorQueue)
            monitorQueue.asyncAfter(deadline: .now() + 0.15) {
                if firstUpdateGate.tryResume() {
                    continuation.resume(returning: nil)
                }
            }
        }

        if let initialPath {
            self.isConnected = initialPath.0
            self.isOnWiFi = initialPath.1
        }
        self.pathMonitor = monitor
    }

    private func updateNetworkState(connected: Bool, isOnWiFi: Bool) {
        self.isConnected = connected
        self.isOnWiFi = isOnWiFi
    }

    private func copyToUbiquity(from localURL: URL, to remoteURL: URL, dayDirectory: URL) throws {
        if !fileManager.fileExists(atPath: dayDirectory.path) {
            try fileManager.createDirectory(at: dayDirectory, withIntermediateDirectories: true)
        }

        var coordinatorError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator()
        coordinator.coordinate(writingItemAt: remoteURL, options: .forReplacing, error: &coordinatorError) { targetURL in
            do {
                if self.fileManager.fileExists(atPath: targetURL.path) {
                    try self.fileManager.removeItem(at: targetURL)
                }
                try self.fileManager.copyItem(at: localURL, to: targetURL)
            } catch {
                copyError = error
            }
        }

        if let coordinatorError { throw coordinatorError }
        if let copyError { throw copyError }
    }

    private func purgeExpiredLocalCopies(containerURL: URL, olderThanDays days: Int) async {
        let candidates = (try? await store.fetchPurgeableSyncedSegments(olderThanDays: days)) ?? []
        for segment in candidates {
            guard let localURL = segment.localURL, fileManager.fileExists(atPath: localURL.path) else {
                continue
            }
            let remoteURL = containerURL
                .appendingPathComponent("Documents/Recordings", isDirectory: true)
                .appendingPathComponent(segment.relativeDayFolder, isDirectory: true)
                .appendingPathComponent(segment.fileName)
            // 严格安全校验：只有云端确实存在副本且大小 > 0 时才释放本地文件
            guard fileManager.fileExists(atPath: remoteURL.path) else { continue }
            let remoteSize = StoragePaths.fileSizeBytes(at: remoteURL)
            guard remoteSize > 0 else { continue }
            do {
                try fileManager.removeItem(at: localURL)
                try? await store.updateSyncStatus(id: segment.id, status: .syncedLocalPurged)
                EKLog.info(.sync, "已释放过期本地副本", meta: "file=\(segment.fileName)")
            } catch {
                EKLog.warning(.sync, "释放过期本地副本失败", meta: "file=\(segment.fileName), err=\(error.localizedDescription)")
                continue
            }
        }
    }

    /// 瞬时检测设备是否处于充电状态，读完立即关闭监听，避免常驻电量通知耗电。
    private static func checkIsChargingMomentarily() async -> Bool {
        await MainActor.run {
            let device = UIDevice.current
            let previousState = device.isBatteryMonitoringEnabled
            device.isBatteryMonitoringEnabled = true
            let batteryState = device.batteryState
            device.isBatteryMonitoringEnabled = previousState
            return batteryState == .charging || batteryState == .full
        }
    }
}

private final class FirstPathUpdateGate: @unchecked Sendable {
    private let lock = NSLock()
    private var didResume = false

    func tryResume() -> Bool {
        lock.withLock {
            if didResume { return false }
            didResume = true
            return true
        }
    }
}
