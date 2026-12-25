import AVFoundation
import Foundation
import OSLog
import Speech
import UIKit

// MARK: - 日志模型

enum LogLevel: Int, Comparable, Codable, Sendable, CaseIterable, Identifiable {
    case debug = 0
    case info = 1
    case warning = 2
    case error = 3

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .debug: return "DEBUG"
        case .info: return "INFO"
        case .warning: return "WARN"
        case .error: return "ERROR"
        }
    }

    var chineseName: String {
        switch self {
        case .debug: return "调试"
        case .info: return "信息"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }

    static func < (lhs: LogLevel, rhs: LogLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    init?(parsedLabel: String) {
        switch parsedLabel.uppercased() {
        case "DEBUG": self = .debug
        case "INFO": self = .info
        case "WARN", "WARNING": self = .warning
        case "ERROR", "ERR": self = .error
        default: return nil
        }
    }
}

enum LogCategory: String, Codable, Sendable, CaseIterable, Identifiable {
    case app
    case audio
    case recovery
    case storage
    case sync
    case processing

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .app: return "应用"
        case .audio: return "录音引擎"
        case .recovery: return "打断恢复"
        case .storage: return "存储"
        case .sync: return "云同步"
        case .processing: return "处理导出"
        }
    }

    init?(parsedRaw: String) {
        let lower = parsedRaw.lowercased()
        if let match = LogCategory(rawValue: lower) {
            self = match
            return
        }
        if let chinese = LogCategory.allCases.first(where: { $0.displayName == parsedRaw }) {
            self = chinese
            return
        }
        return nil
    }
}

struct LogEntry: Sendable, Identifiable, Hashable {
    let id: UUID
    let timestamp: Date
    let level: LogLevel
    let category: LogCategory
    let message: String
    let metadata: String?
    let isPersistedHistory: Bool

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        level: LogLevel,
        category: LogCategory,
        message: String,
        metadata: String? = nil,
        isPersistedHistory: Bool = false
    ) {
        self.id = id
        self.timestamp = timestamp
        self.level = level
        self.category = category
        self.message = message
        self.metadata = metadata
        self.isPersistedHistory = isPersistedHistory
    }

    func formattedLine(timestampString: String) -> String {
        let sanitizedMessage = message.replacingOccurrences(of: "\n", with: " ")
        if let metadata, !metadata.isEmpty {
            let sanitizedMeta = metadata.replacingOccurrences(of: "\n", with: " ")
            return "\(timestampString) [\(level.label)] [\(category.rawValue)] \(sanitizedMessage) | \(sanitizedMeta)"
        }
        return "\(timestampString) [\(level.label)] [\(category.rawValue)] \(sanitizedMessage)"
    }
}

// MARK: - 健康自检模型

enum DiagnosticHealthStatus: String, Sendable {
    case healthy
    case warning
    case critical
}

struct DiagnosticHealthItem: Sendable, Identifiable, Hashable {
    let id: String
    let title: String
    let detail: String
    let status: DiagnosticHealthStatus
}

// MARK: - 极低功耗合并落盘诊断日志器

/// 面向全天候后台录音设计的轻量运行日志器。
///
/// 低功耗与防 Jetsam 保障：
/// 1. 内存环形缓冲上限 250 条；低内存告警时主动裁剪至 60 条。
/// 2. `.debug`/`.info` 日志在后台 `.utility` 串行队列合并延迟 3.0s 批量写入磁盘，避免频繁 wake/flush；
///    `.warning`/`.error` 与后台切换时立即落盘，确保闪退/Jetsam 后仍保留关键现场。
/// 3. 单文件上限 512 KB，自动轮转至 `.prev.log`（总占用永久 ≤ 1 MB）。
/// 4. 同步桥接系统 `os.Logger`，方便 Xcode Console / `log stream` 联调。
final class DiagnosticLogger: @unchecked Sendable {
    static let shared = DiagnosticLogger()

    static let maxMemoryEntries = 250
    static let lowMemoryTrimCount = 60
    static let maxLogFileBytes: Int64 = 512 * 1024
    static let coalesceDelaySeconds: TimeInterval = 3.0

    private let subsystem = "com.personal.echokeep"
    private let writerQueue = DispatchQueue(label: "com.echokeep.diagnostics.writer", qos: .utility)
    private let lock = NSLock()

    private var _minimumLevel: LogLevel = .info
    private var entries: [LogEntry] = []
    private var pendingDiskLines: [String] = []
    private var pendingFlushWorkItem: DispatchWorkItem?
    private let osLoggers: [LogCategory: Logger]

    private let lineTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    private init() {
        var loggers: [LogCategory: Logger] = [:]
        for cat in LogCategory.allCases {
            loggers[cat] = Logger(subsystem: "com.personal.echokeep", category: cat.rawValue)
        }
        self.osLoggers = loggers
    }

    var minimumLevel: LogLevel {
        get { lock.withLock { _minimumLevel } }
        set { lock.withLock { _minimumLevel = newValue } }
    }

    // MARK: - 写入入口

    func log(
        level: LogLevel,
        category: LogCategory,
        message: String,
        metadata: String? = nil
    ) {
        let currentMin = lock.withLock { _minimumLevel }
        guard level >= currentMin else { return }

        let now = Date()
        let entry = LogEntry(
            timestamp: now,
            level: level,
            category: category,
            message: message,
            metadata: metadata,
            isPersistedHistory: false
        )

        // 桥接系统 os.Logger（零文件开销）
        if let osLogger = osLoggers[category] {
            let formattedBody = (metadata?.isEmpty == false) ? "\(message) | \(metadata!)" : message
            switch level {
            case .debug:
                osLogger.debug("\(formattedBody, privacy: .public)")
            case .info:
                osLogger.info("\(formattedBody, privacy: .public)")
            case .warning:
                osLogger.warning("\(formattedBody, privacy: .public)")
            case .error:
                osLogger.error("\(formattedBody, privacy: .public)")
            }
        }

        var shouldFlushImmediately = false
        var workItemToSchedule: DispatchWorkItem?

        lock.withLock {
            entries.append(entry)
            if entries.count > Self.maxMemoryEntries {
                entries.removeFirst(entries.count - Self.maxMemoryEntries)
            }

            let ts = lineTimestampFormatter.string(from: now)
            pendingDiskLines.append(entry.formattedLine(timestampString: ts))

            if level >= .warning {
                shouldFlushImmediately = true
                pendingFlushWorkItem?.cancel()
                pendingFlushWorkItem = nil
            } else if pendingFlushWorkItem == nil {
                let item = DispatchWorkItem { [weak self] in
                    self?.drainPendingLinesToDisk()
                }
                pendingFlushWorkItem = item
                workItemToSchedule = item
            }
        }

        if shouldFlushImmediately {
            writerQueue.async { [weak self] in
                self?.drainPendingLinesToDisk()
            }
        } else if let workItemToSchedule {
            writerQueue.asyncAfter(deadline: .now() + Self.coalesceDelaySeconds, execute: workItemToSchedule)
        }
    }

    /// 立即将内存中待落盘日志刷入磁盘（切入后台、内存警告或导出报告前调用）。
    func flushNow() {
        lock.withLock {
            pendingFlushWorkItem?.cancel()
            pendingFlushWorkItem = nil
        }
        writerQueue.sync {
            self.drainPendingLinesToDisk()
        }
    }

    /// 收到系统低内存警告时裁剪内存日志缓冲（先刷盘，绝不丢失现场）。
    func trimMemoryCache() {
        flushNow()
        lock.withLock {
            if entries.count > Self.lowMemoryTrimCount {
                entries.removeFirst(entries.count - Self.lowMemoryTrimCount)
            }
        }
    }

    /// 当前会话内存缓冲中的警告与错误数量。
    func warningAndErrorCount() -> Int {
        lock.withLock {
            entries.reduce(0) { count, entry in
                count + (entry.level >= .warning ? 1 : 0)
            }
        }
    }

    /// 读取磁盘历史日志（prev + current）并与当前会话最新记录合并，按时间倒序返回。
    func loadPersistedAndMemoryEntries() async -> [LogEntry] {
        await withCheckedContinuation { continuation in
            writerQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: [])
                    return
                }
                self.drainPendingLinesToDisk()

                let memorySnapshot = self.lock.withLock { self.entries }
                var persisted: [LogEntry] = []
                let fm = FileManager.default
                let files = [StoragePaths.previousLogFileURL, StoragePaths.currentLogFileURL]
                for fileURL in files where fm.fileExists(atPath: fileURL.path) {
                    guard let content = try? String(contentsOf: fileURL, encoding: .utf8) else { continue }
                    let lines = content.split(separator: "\n", omittingEmptySubsequences: true)
                    for line in lines {
                        if let parsed = self.parsePersistedLine(String(line)) {
                            persisted.append(parsed)
                        }
                    }
                }

                // 合并去重（按 timestamp + level + category + message 简单键去重，避免重复展示当前会话已刷盘记录）
                var seenKeys = Set<String>()
                var merged: [LogEntry] = []

                for entry in memorySnapshot {
                    let tsKey = self.lock.withLock { self.lineTimestampFormatter.string(from: entry.timestamp) }
                    let key = "\(tsKey)|\(entry.level.rawValue)|\(entry.category.rawValue)|\(entry.message)"
                    if seenKeys.insert(key).inserted {
                        merged.append(entry)
                    }
                }

                for entry in persisted {
                    let tsKey = self.lock.withLock { self.lineTimestampFormatter.string(from: entry.timestamp) }
                    let key = "\(tsKey)|\(entry.level.rawValue)|\(entry.category.rawValue)|\(entry.message)"
                    if seenKeys.insert(key).inserted {
                        merged.append(entry)
                    }
                }

                merged.sort { $0.timestamp > $1.timestamp }
                // 限制最多展示 600 条，防止超长日志在 SwiftUI List 中占用过多内存
                if merged.count > 600 {
                    merged = Array(merged.prefix(600))
                }
                continuation.resume(returning: merged)
            }
        }
    }

    /// 清空内存与磁盘运行日志。
    func clearAllLogs() {
        lock.withLock {
            pendingFlushWorkItem?.cancel()
            pendingFlushWorkItem = nil
            pendingDiskLines.removeAll()
            entries.removeAll()
        }
        writerQueue.sync {
            StoragePaths.clearLogsDirectory()
        }
    }

    // MARK: - 磁盘写入与轮转（仅在 `writerQueue` 执行）

    private func drainPendingLinesToDisk() {
        let linesToWrite: [String] = lock.withLock {
            pendingFlushWorkItem = nil
            guard !pendingDiskLines.isEmpty else { return [] }
            let snapshot = pendingDiskLines
            pendingDiskLines.removeAll(keepingCapacity: true)
            return snapshot
        }

        guard !linesToWrite.isEmpty else { return }

        let payloadString = linesToWrite.joined(separator: "\n") + "\n"
        guard let payload = payloadString.data(using: .utf8) else { return }

        let fm = FileManager.default
        _ = StoragePaths.logsDirectory
        let logURL = StoragePaths.currentLogFileURL
        let prevURL = StoragePaths.previousLogFileURL

        let existingSize = StoragePaths.fileSizeBytes(at: logURL)
        if existingSize > 0 && existingSize + Int64(payload.count) > Self.maxLogFileBytes {
            try? fm.removeItem(at: prevURL)
            try? fm.moveItem(at: logURL, to: prevURL)
        }

        if !fm.fileExists(atPath: logURL.path) {
            fm.createFile(atPath: logURL.path, contents: nil)
            StoragePaths.applyBackgroundWritableProtection(to: logURL)
        }

        guard let handle = try? FileHandle(forWritingTo: logURL) else { return }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: payload)
        } catch {
            // 日志写入失败绝不可影响录音主流程
        }
    }

    private func parsePersistedLine(_ line: String) -> LogEntry? {
        // 标准格式: yyyy-MM-dd HH:mm:ss.SSS [LEVEL] [category] message | metadata
        guard line.count >= 25 else { return nil }
        let tsEnd = line.index(line.startIndex, offsetBy: 23)
        let tsString = String(line[..<tsEnd])
        let date = lock.withLock { lineTimestampFormatter.date(from: tsString) }
        guard let parsedDate = date else { return nil }

        let remainder = line[tsEnd...].trimmingCharacters(in: .whitespaces)
        guard remainder.hasPrefix("["),
              let firstClose = remainder.firstIndex(of: "]") else {
            return nil
        }
        let levelStr = String(remainder[remainder.index(after: remainder.startIndex)..<firstClose])
        guard let level = LogLevel(parsedLabel: levelStr) else { return nil }

        let afterLevel = remainder[remainder.index(after: firstClose)...].trimmingCharacters(in: .whitespaces)
        guard afterLevel.hasPrefix("["),
              let secondClose = afterLevel.firstIndex(of: "]") else {
            return nil
        }
        let categoryStr = String(afterLevel[afterLevel.index(after: afterLevel.startIndex)..<secondClose])
        let category = LogCategory(parsedRaw: categoryStr) ?? .app

        let body = afterLevel[afterLevel.index(after: secondClose)...].trimmingCharacters(in: .whitespaces)
        let parts = body.components(separatedBy: " | ")
        let msg = parts.first ?? body
        let meta = parts.count > 1 ? parts.dropFirst().joined(separator: " | ") : nil

        return LogEntry(
            timestamp: parsedDate,
            level: level,
            category: category,
            message: msg,
            metadata: meta,
            isPersistedHistory: true
        )
    }

    // MARK: - 一键诊断自检 & 报告导出

    @MainActor
    static func runHealthChecks(coordinator: AppCoordinator) -> [DiagnosticHealthItem] {
        var items: [DiagnosticHealthItem] = []

        // 1. 麦克风权限
        let micPermission = AVAudioApplication.shared.recordPermission
        switch micPermission {
        case .granted:
            items.append(DiagnosticHealthItem(
                id: "mic",
                title: "麦克风权限",
                detail: "已授权，支持全天候后台录音",
                status: .healthy
            ))
        case .undetermined:
            items.append(DiagnosticHealthItem(
                id: "mic",
                title: "麦克风权限",
                detail: "尚未请求，首次点击「开始录音」时弹窗授权",
                status: .warning
            ))
        case .denied:
            items.append(DiagnosticHealthItem(
                id: "mic",
                title: "麦克风权限",
                detail: "已拒绝，请前往「系统设置 → EchoKeep → 麦克风」开启",
                status: .critical
            ))
        @unknown default:
            items.append(DiagnosticHealthItem(
                id: "mic",
                title: "麦克风权限",
                detail: "状态未知",
                status: .warning
            ))
        }

        // 2. 离线语音识别权限与语言包
        let localeID = coordinator.settings.transcriptionLocaleID
        let speechAuth = SFSpeechRecognizer.authorizationStatus()
        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeID))
        let supportsOnDevice = recognizer?.supportsOnDeviceRecognition ?? false
        if speechAuth == .denied || speechAuth == .restricted {
            items.append(DiagnosticHealthItem(
                id: "speech",
                title: "离线语音识别（\(localeID)）",
                detail: "权限受限或已拒绝，导出文字稿前需在系统设置中开启",
                status: .warning
            ))
        } else if !supportsOnDevice {
            items.append(DiagnosticHealthItem(
                id: "speech",
                title: "离线语音识别（\(localeID)）",
                detail: "当前设备未就绪 \(localeID) 离线语言包（可在系统设置→通用→键盘→听写下载）",
                status: .warning
            ))
        } else {
            let authText = speechAuth == .authorized ? "已授权" : "导出时按需请求"
            items.append(DiagnosticHealthItem(
                id: "speech",
                title: "离线语音识别（\(localeID)）",
                detail: "\(authText) · 设备端离线模型已就绪",
                status: .healthy
            ))
        }

        // 3. 数据库状态
        if coordinator.isUsingFallbackStore {
            items.append(DiagnosticHealthItem(
                id: "database",
                title: "SwiftData 本地数据库",
                detail: "当前处于内存降级模式，记录在重启后将丢失！\(coordinator.databaseInitError ?? "")",
                status: .critical
            ))
        } else {
            items.append(DiagnosticHealthItem(
                id: "database",
                title: "SwiftData 本地数据库",
                detail: "持久化正常 · 锁屏可写保护已启用",
                status: .healthy
            ))
        }

        // 4. 可用磁盘空间
        if let freeBytes = StoragePaths.availableDiskBytes() {
            let mbPerHour = max(1.0, coordinator.settings.estimatedMBPerHour)
            let freeMB = Double(freeBytes) / (1024.0 * 1024.0)
            let estHours = freeMB / mbPerHour
            let hoursText = estHours >= 24 ? String(format: "约 %.0f 小时", estHours) : String(format: "约 %.1f 小时", estHours)
            if freeBytes < 80 * 1024 * 1024 {
                items.append(DiagnosticHealthItem(
                    id: "disk",
                    title: "可用存储空间",
                    detail: "仅剩 \(Formatters.bytes(freeBytes))（预计仅够录 \(hoursText)），请立即清理",
                    status: .critical
                ))
            } else if freeBytes < 500 * 1024 * 1024 {
                items.append(DiagnosticHealthItem(
                    id: "disk",
                    title: "可用存储空间",
                    detail: "剩余 \(Formatters.bytes(freeBytes))（预计还可录 \(hoursText)），建议及时导出或清理",
                    status: .warning
                ))
            } else {
                items.append(DiagnosticHealthItem(
                    id: "disk",
                    title: "可用存储空间",
                    detail: "剩余 \(Formatters.bytes(freeBytes))（按当前码率预计可录 \(hoursText)）",
                    status: .healthy
                ))
            }
        } else {
            items.append(DiagnosticHealthItem(
                id: "disk",
                title: "可用存储空间",
                detail: "暂时无法读取卷容量信息",
                status: .warning
            ))
        }

        // 5. 音频会话与低电量模式
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let sessionSummary = AudioSessionConfigurator.currentSessionDiagnosticsSummary()
        items.append(DiagnosticHealthItem(
            id: "session",
            title: "音频会话与功耗状态",
            detail: lowPower ? "\(sessionSummary) · 系统低电量模式已开启" : sessionSummary,
            status: lowPower ? .warning : .healthy
        ))

        // 6. 扩展模块
        let iCloudText = coordinator.cloudAvailability.isAvailable ? "iCloud 就绪" : "纯本地降级"
        let lameText = MP3EncoderService.isAvailable ? "MP3/LAME 就绪" : "LAME 未链接"
        let coreMLText = coordinator.coreMLModelName ?? "原生增强"
        items.append(DiagnosticHealthItem(
            id: "modules",
            title: "扩展模块",
            detail: "\(iCloudText) · \(lameText) · \(coreMLText)",
            status: MP3EncoderService.isAvailable ? .healthy : .warning
        ))

        return items
    }

    func exportDiagnosticReport(
        headerSummary: String,
        healthItems: [DiagnosticHealthItem],
        interruptions: [InterruptionSnapshot]
    ) async throws -> (text: String, fileURL: URL) {
        let entries = await loadPersistedAndMemoryEntries()
        let breakdown = StoragePaths.totalStorageSummary()

        var lines: [String] = []
        lines.append("=== EchoKeep 运行诊断报告 ===")
        lines.append("生成时间: \(Formatters.logTimestamp.string(from: Date()))")
        lines.append(headerSummary)
        lines.append("")
        lines.append("--- 存储占用 ---")
        lines.append("录音切片: \(Formatters.bytes(breakdown.recordingsBytes))")
        lines.append("已导出文件: \(Formatters.bytes(breakdown.exportsBytes))")
        lines.append("波形缓存: \(Formatters.bytes(breakdown.waveformCacheBytes))")
        lines.append("运行日志: \(Formatters.bytes(breakdown.logsBytes))")
        lines.append("临时文件: \(Formatters.bytes(breakdown.tempBytes))")
        if let free = StoragePaths.availableDiskBytes() {
            lines.append("设备可用空间: \(Formatters.bytes(free))")
        }
        lines.append("")
        lines.append("--- 系统健康自检 ---")
        for item in healthItems {
            let tag: String
            switch item.status {
            case .healthy: tag = "OK"
            case .warning: tag = "WARN"
            case .critical: tag = "CRITICAL"
            }
            lines.append("[\(tag)] \(item.title): \(item.detail)")
        }
        lines.append("")
        lines.append("--- 最近打断与恢复记录 (\(interruptions.count)) ---")
        if interruptions.isEmpty {
            lines.append("（无记录）")
        } else {
            for ev in interruptions {
                let endStr = ev.recoveredAt.map { Formatters.timeHMS.string(from: $0) } ?? "未恢复"
                let flag = ev.wasSuccessful ? "成功" : "失败/未完成"
                lines.append("\(Formatters.dateTimeFull.string(from: ev.beganAt)) -> \(endStr) | \(flag) | 漏录 \(Formatters.durationCompact(ev.missedDuration)) | 重试 \(ev.retryAttempts)次 | \(ev.reason) | \(ev.recoverySource)")
            }
        }
        lines.append("")
        lines.append("--- 运行日志 (\(entries.count) 条，最新在前) ---")
        for entry in entries {
            let ts = Formatters.logTimestamp.string(from: entry.timestamp)
            lines.append(entry.formattedLine(timestampString: ts))
        }
        lines.append("")

        let reportText = lines.joined(separator: "\n")
        let stampFormatter = DateFormatter()
        stampFormatter.calendar = Calendar(identifier: .gregorian)
        stampFormatter.locale = Locale(identifier: "en_US_POSIX")
        stampFormatter.timeZone = .current
        stampFormatter.dateFormat = "yyyyMMdd_HHmmss"
        let fileName = "EchoKeep_Diagnostic_\(stampFormatter.string(from: Date())).log"
        let fileURL = StoragePaths.tempDirectory.appendingPathComponent(fileName)
        try reportText.write(to: fileURL, atomically: true, encoding: .utf8)
        StoragePaths.applyBackgroundWritableProtection(to: fileURL)
        return (reportText, fileURL)
    }
}

// MARK: - 便捷全局静态入口

enum EKLog {
    static func debug(_ category: LogCategory, _ message: String, meta: String? = nil) {
        DiagnosticLogger.shared.log(level: .debug, category: category, message: message, metadata: meta)
    }

    static func info(_ category: LogCategory, _ message: String, meta: String? = nil) {
        DiagnosticLogger.shared.log(level: .info, category: category, message: message, metadata: meta)
    }

    static func warning(_ category: LogCategory, _ message: String, meta: String? = nil) {
        DiagnosticLogger.shared.log(level: .warning, category: category, message: message, metadata: meta)
    }

    static func error(_ category: LogCategory, _ message: String, error: Error? = nil, meta: String? = nil) {
        var combinedMeta = meta
        if let error {
            let nsErr = error as NSError
            let errInfo = "err=\(nsErr.domain)(\(nsErr.code)): \(error.localizedDescription)"
            combinedMeta = (combinedMeta?.isEmpty == false) ? "\(combinedMeta!); \(errInfo)" : errInfo
        }
        DiagnosticLogger.shared.log(level: .error, category: category, message: message, metadata: combinedMeta)
    }
}
