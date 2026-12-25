import Foundation

/// 存储路径与文件保护策略管理。
///
/// 关键可靠性设计：
/// 所有录音切片目录、数据库目录、导出目录均显式设置为
/// `.completeUntilFirstUserAuthentication`，保证 iPhone 锁屏状态下
/// 后台 30 分钟自动切片落盘与 SwiftData 写入绝不会因文件加密锁定而失败。
enum StoragePaths {
    static let fileManager = FileManager.default

    static var documentsDirectory: URL {
        let url = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        ensureDirectoryExists(url)
        return url
    }

    static var applicationSupportDirectory: URL {
        let url = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        ensureDirectoryExists(url)
        return url
    }

    static var cachesDirectory: URL {
        let url = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        ensureDirectoryExists(url)
        return url
    }

    /// 原始 `.m4a` 录音切片目录（Documents/Recordings）
    static var recordingsDirectory: URL {
        let url = documentsDirectory.appendingPathComponent("Recordings", isDirectory: true)
        ensureDirectoryExists(url)
        return url
    }

    /// 用户保存到 App 内的导出音频与 Markdown 文稿目录（Documents/Exports）
    static var exportsDirectory: URL {
        let url = documentsDirectory.appendingPathComponent("Exports", isDirectory: true)
        ensureDirectoryExists(url)
        return url
    }

    /// 预留用户放置自定义 CoreML 人声分离模型的目录（Documents/Models）
    static var modelsDirectory: URL {
        let url = documentsDirectory.appendingPathComponent("Models", isDirectory: true)
        ensureDirectoryExists(url)
        return url
    }

    /// 波形峰值磁盘缓存目录（Caches/Waveforms，可随时安全清理重建）
    static var waveformsDirectory: URL {
        let url = cachesDirectory.appendingPathComponent("Waveforms", isDirectory: true)
        ensureDirectoryExists(url)
        return url
    }

    /// 导出与分段识别使用的临时目录（Caches/Temp）
    static var tempDirectory: URL {
        let url = cachesDirectory.appendingPathComponent("Temp", isDirectory: true)
        ensureDirectoryExists(url)
        return url
    }

    /// 运行诊断日志目录（Documents/Logs，锁屏可写且方便通过「文件」App 排查）
    static var logsDirectory: URL {
        let url = documentsDirectory.appendingPathComponent("Logs", isDirectory: true)
        ensureDirectoryExists(url)
        return url
    }

    /// 当前运行日志文件（上限 512 KB，超出后自动轮转）
    static var currentLogFileURL: URL {
        logsDirectory.appendingPathComponent("echokeep-runtime.log")
    }

    /// 上一份轮转归档日志文件
    static var previousLogFileURL: URL {
        logsDirectory.appendingPathComponent("echokeep-runtime.prev.log")
    }

    /// SwiftData 数据库目录（Application Support/Database）
    static var databaseDirectory: URL {
        let url = applicationSupportDirectory.appendingPathComponent("Database", isDirectory: true)
        ensureDirectoryExists(url)
        return url
    }

    /// SwiftData SQLite 主文件 URL
    static var databaseURL: URL {
        databaseDirectory.appendingPathComponent("EchoKeep.store")
    }

    static func recordingURL(for fileName: String) -> URL {
        recordingsDirectory.appendingPathComponent(fileName)
    }

    static func exportURL(for fileName: String) -> URL {
        exportsDirectory.appendingPathComponent(fileName)
    }

    static func waveformCacheURL(for segmentID: UUID) -> URL {
        waveformsDirectory.appendingPathComponent("\(segmentID.uuidString).wf")
    }

    static func uniqueTempURL(prefix: String = "tmp", fileExtension: String) -> URL {
        let name = "\(prefix)_\(UUID().uuidString.prefix(8)).\(fileExtension)"
        return tempDirectory.appendingPathComponent(name)
    }

    /// 按日期生成 iCloud Drive 子目录名称（YYYY-MM-DD）
    static func dayFolderName(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    /// 生成唯一的录音切片文件名（例如 `rec_20261221_153000_A1B2.m4a`）
    static func makeRecordingFileName(startDate: Date, id: UUID) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let shortID = String(id.uuidString.prefix(4))
        return "rec_\(formatter.string(from: startDate))_\(shortID).m4a"
    }

    /// 应用后台锁屏可写入的文件保护级别。
    static func applyBackgroundWritableProtection(to url: URL) {
        try? fileManager.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: url.path
        )
    }

    /// 初始化所有必需目录并应用保护属性。
    static func bootstrapAllDirectories() {
        _ = recordingsDirectory
        _ = exportsDirectory
        _ = modelsDirectory
        _ = waveformsDirectory
        _ = tempDirectory
        _ = logsDirectory
        _ = databaseDirectory
    }

    @discardableResult
    static func ensureDirectoryExists(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
            applyBackgroundWritableProtection(to: url)
            return true
        }
        do {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            return true
        } catch {
            return false
        }
    }

    /// 读取单个文件字节大小（不存在返回 0）
    static func fileSizeBytes(at url: URL) -> Int64 {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else {
            return 0
        }
        return Int64(size)
    }

    /// 统计各目录空间占用，供设置页展示。
    static func totalStorageSummary() -> StorageBreakdown {
        StorageBreakdown(
            recordingsBytes: directorySize(recordingsDirectory),
            exportsBytes: directorySize(exportsDirectory),
            waveformCacheBytes: directorySize(waveformsDirectory),
            modelsBytes: directorySize(modelsDirectory),
            tempBytes: directorySize(tempDirectory),
            logsBytes: directorySize(logsDirectory)
        )
    }

    /// 清理运行日志目录
    static func clearLogsDirectory() {
        try? fileManager.removeItem(at: logsDirectory)
        ensureDirectoryExists(logsDirectory)
    }

    /// 获取当前设备剩余可用磁盘空间（字节）。
    static func availableDiskBytes() -> Int64? {
        if let values = try? documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage,
           capacity > 0 {
            return capacity
        }
        if let values = try? documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
           let capacity = values.volumeAvailableCapacity,
           capacity >= 0 {
            return Int64(capacity)
        }
        return nil
    }

    /// 清理波形缓存目录
    static func clearWaveformCache() {
        try? fileManager.removeItem(at: waveformsDirectory)
        ensureDirectoryExists(waveformsDirectory)
    }

    /// 清理临时文件目录
    static func clearTempDirectory() {
        try? fileManager.removeItem(at: tempDirectory)
        ensureDirectoryExists(tempDirectory)
    }

    /// 清理超出指定小时数的遗留临时文件（启动时调用，避免异常退出留下垃圾文件）
    static func purgeStaleTempFiles(olderThanHours hours: TimeInterval = 6) {
        let cutoff = Date().addingTimeInterval(-hours * 3600)
        guard let urls = try? fileManager.contentsOfDirectory(
            at: tempDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for url in urls {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff {
                try? fileManager.removeItem(at: url)
            }
        }
    }

    private static func directorySize(_ directory: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }
}

struct StorageBreakdown: Sendable, Equatable {
    let recordingsBytes: Int64
    let exportsBytes: Int64
    let waveformCacheBytes: Int64
    let modelsBytes: Int64
    let tempBytes: Int64
    let logsBytes: Int64

    var totalBytes: Int64 {
        recordingsBytes + exportsBytes + waveformCacheBytes + modelsBytes + tempBytes + logsBytes
    }
}
