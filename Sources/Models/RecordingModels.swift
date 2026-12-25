import Foundation
import SwiftData

// MARK: - 领域枚举（全 Sendable / Codable）

enum SyncStatus: String, Codable, Sendable, CaseIterable {
    case localOnly
    case pendingUpload
    case uploading
    case synced
    case syncedLocalPurged
    case failed

    var displayName: String {
        switch self {
        case .localOnly: return "仅本地"
        case .pendingUpload: return "待同步"
        case .uploading: return "同步中"
        case .synced: return "已同步"
        case .syncedLocalPurged: return "云端已存（本地已释放）"
        case .failed: return "同步失败"
        }
    }
}

enum SegmentType: String, Codable, Sendable, CaseIterable {
    case recording
    case interruptionGap

    var displayName: String {
        switch self {
        case .recording: return "正常录音"
        case .interruptionGap: return "中断空窗"
        }
    }
}

enum ExportFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case m4a
    case mp3
    case markdown
    case txt

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .m4a: return "M4A (AAC 极速无损直通)"
        case .mp3: return "MP3 (全平台 100% 兼容)"
        case .markdown: return "AI 总结稿 (.md)"
        case .txt: return "纯文本逐字稿 (.txt)"
        }
    }

    var shortName: String {
        switch self {
        case .m4a: return "M4A"
        case .mp3: return "MP3"
        case .markdown: return "MD"
        case .txt: return "TXT"
        }
    }

    var fileExtension: String {
        switch self {
        case .m4a: return "m4a"
        case .mp3: return "mp3"
        case .markdown: return "md"
        case .txt: return "txt"
        }
    }

    var isAudio: Bool {
        self == .m4a || self == .mp3
    }

    var isText: Bool {
        self == .markdown || self == .txt
    }
}

enum ExportDestination: String, Codable, Sendable, CaseIterable, Identifiable {
    case appLibrary
    case filesOrICloud
    case shareSheet

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .appLibrary: return "保存到 App 内"
        case .filesOrICloud: return "本机 / iCloud 云盘"
        case .shareSheet: return "一键分享"
        }
    }

    var systemImage: String {
        switch self {
        case .appLibrary: return "tray.and.arrow.down.fill"
        case .filesOrICloud: return "icloud.and.arrow.up.fill"
        case .shareSheet: return "square.and.arrow.up.fill"
        }
    }
}

// MARK: - 值类型快照（用于跨 Actor 安全传递，禁止跨线程传递 SwiftData @Model）

struct MusicRegion: Codable, Sendable, Identifiable, Hashable {
    let id: UUID
    let startOffset: TimeInterval
    let endOffset: TimeInterval
    let label: String
    let confidence: Float

    init(
        id: UUID = UUID(),
        startOffset: TimeInterval,
        endOffset: TimeInterval,
        label: String,
        confidence: Float
    ) {
        self.id = id
        self.startOffset = startOffset
        self.endOffset = endOffset
        self.label = label
        self.confidence = confidence
    }
}

/// 日历日期轻量键（仅包含年/月/日，用于跨 Actor 传递与日历小圆点标识）。
struct RecordedDayKey: Sendable, Hashable, Comparable {
    let year: Int
    let month: Int
    let day: Int

    init(year: Int, month: Int, day: Int) {
        self.year = year
        self.month = month
        self.day = day
    }

    init(date: Date, calendar: Calendar = .current) {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        self.year = comps.year ?? 1970
        self.month = comps.month ?? 1
        self.day = comps.day ?? 1
    }

    static func < (lhs: RecordedDayKey, rhs: RecordedDayKey) -> Bool {
        (lhs.year, lhs.month, lhs.day) < (rhs.year, rhs.month, rhs.day)
    }

    func toDateComponents(calendar: Calendar = .current) -> DateComponents {
        DateComponents(calendar: calendar, year: year, month: month, day: day)
    }

    func toDate(calendar: Calendar = .current) -> Date? {
        calendar.date(from: toDateComponents(calendar: calendar)).map {
            calendar.startOfDay(for: $0)
        }
    }
}

struct SegmentSnapshot: Sendable, Identifiable, Hashable {
    let id: UUID
    let startDate: Date
    let endDate: Date
    let fileName: String
    let duration: TimeInterval
    let fileSize: Int64
    let syncStatus: SyncStatus
    let segmentType: SegmentType
    let sampleRate: Int
    let bitRate: Int
    let musicRegions: [MusicRegion]
    let note: String

    var localURL: URL? {
        guard segmentType == .recording, !fileName.isEmpty else { return nil }
        return StoragePaths.recordingURL(for: fileName)
    }

    var isLocalFilePresent: Bool {
        guard let url = localURL else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    var relativeDayFolder: String {
        StoragePaths.dayFolderName(for: startDate)
    }
}

struct BookmarkSnapshot: Sendable, Identifiable, Hashable {
    let id: UUID
    let timestamp: Date
    let label: String
    let segmentID: UUID?
}

struct InterruptionSnapshot: Sendable, Identifiable, Hashable {
    let id: UUID
    let beganAt: Date
    let recoveredAt: Date?
    let missedDuration: TimeInterval
    let reason: String
    let recoverySource: String
    let retryAttempts: Int
    let wasSuccessful: Bool
}

struct ExportedItemSnapshot: Sendable, Identifiable, Hashable {
    let id: UUID
    let createdAt: Date
    let title: String
    let fileName: String
    let format: ExportFormat
    let fileSize: Int64
    let sourceStartDate: Date
    let sourceEndDate: Date
    let duration: TimeInterval
    let enhancedSpeech: Bool
    let destination: ExportDestination

    var fileURL: URL {
        StoragePaths.exportURL(for: fileName)
    }
}

// MARK: - SwiftData @Model 定义

@Model
final class RecordingSegment {
    @Attribute(.unique) var id: UUID
    var startDate: Date
    var endDate: Date
    var fileName: String
    var duration: TimeInterval
    var fileSize: Int64
    var syncStatusRaw: String
    var segmentTypeRaw: String
    var sampleRate: Int
    var bitRate: Int
    var musicRegionsJSON: Data?
    var note: String

    init(
        id: UUID = UUID(),
        startDate: Date,
        endDate: Date,
        fileName: String,
        duration: TimeInterval = 0,
        fileSize: Int64 = 0,
        syncStatus: SyncStatus = .localOnly,
        segmentType: SegmentType = .recording,
        sampleRate: Int = 16000,
        bitRate: Int = 24000,
        musicRegions: [MusicRegion] = [],
        note: String = ""
    ) {
        self.id = id
        self.startDate = startDate
        self.endDate = endDate
        self.fileName = fileName
        self.duration = duration
        self.fileSize = fileSize
        self.syncStatusRaw = syncStatus.rawValue
        self.segmentTypeRaw = segmentType.rawValue
        self.sampleRate = sampleRate
        self.bitRate = bitRate
        self.musicRegionsJSON = try? JSONEncoder().encode(musicRegions)
        self.note = note
    }

    var syncStatus: SyncStatus {
        get { SyncStatus(rawValue: syncStatusRaw) ?? .localOnly }
        set { syncStatusRaw = newValue.rawValue }
    }

    var segmentType: SegmentType {
        get { SegmentType(rawValue: segmentTypeRaw) ?? .recording }
        set { segmentTypeRaw = newValue.rawValue }
    }

    var musicRegions: [MusicRegion] {
        get {
            guard let data = musicRegionsJSON else { return [] }
            return (try? JSONDecoder().decode([MusicRegion].self, from: data)) ?? []
        }
        set {
            musicRegionsJSON = newValue.isEmpty ? nil : (try? JSONEncoder().encode(newValue))
        }
    }

    func snapshot() -> SegmentSnapshot {
        SegmentSnapshot(
            id: id,
            startDate: startDate,
            endDate: endDate,
            fileName: fileName,
            duration: duration,
            fileSize: fileSize,
            syncStatus: syncStatus,
            segmentType: segmentType,
            sampleRate: sampleRate,
            bitRate: bitRate,
            musicRegions: musicRegions,
            note: note
        )
    }
}

@Model
final class RecordingBookmark {
    @Attribute(.unique) var id: UUID
    var timestamp: Date
    var label: String
    var segmentID: UUID?

    init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        label: String = "重点标记",
        segmentID: UUID? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.label = label
        self.segmentID = segmentID
    }

    func snapshot() -> BookmarkSnapshot {
        BookmarkSnapshot(id: id, timestamp: timestamp, label: label, segmentID: segmentID)
    }
}

@Model
final class InterruptionEvent {
    @Attribute(.unique) var id: UUID
    var beganAt: Date
    var recoveredAt: Date?
    var missedDuration: TimeInterval
    var reason: String
    var recoverySource: String
    var retryAttempts: Int
    var wasSuccessful: Bool

    init(
        id: UUID = UUID(),
        beganAt: Date,
        recoveredAt: Date? = nil,
        missedDuration: TimeInterval = 0,
        reason: String,
        recoverySource: String = "待恢复",
        retryAttempts: Int = 0,
        wasSuccessful: Bool = false
    ) {
        self.id = id
        self.beganAt = beganAt
        self.recoveredAt = recoveredAt
        self.missedDuration = missedDuration
        self.reason = reason
        self.recoverySource = recoverySource
        self.retryAttempts = retryAttempts
        self.wasSuccessful = wasSuccessful
    }

    func snapshot() -> InterruptionSnapshot {
        InterruptionSnapshot(
            id: id,
            beganAt: beganAt,
            recoveredAt: recoveredAt,
            missedDuration: missedDuration,
            reason: reason,
            recoverySource: recoverySource,
            retryAttempts: retryAttempts,
            wasSuccessful: wasSuccessful
        )
    }
}

@Model
final class ExportedItem {
    @Attribute(.unique) var id: UUID
    var createdAt: Date
    var title: String
    var fileName: String
    var formatRaw: String
    var fileSize: Int64
    var sourceStartDate: Date
    var sourceEndDate: Date
    var duration: TimeInterval
    var enhancedSpeech: Bool
    var destinationRaw: String

    init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        title: String,
        fileName: String,
        format: ExportFormat,
        fileSize: Int64,
        sourceStartDate: Date,
        sourceEndDate: Date,
        duration: TimeInterval,
        enhancedSpeech: Bool,
        destination: ExportDestination
    ) {
        self.id = id
        self.createdAt = createdAt
        self.title = title
        self.fileName = fileName
        self.formatRaw = format.rawValue
        self.fileSize = fileSize
        self.sourceStartDate = sourceStartDate
        self.sourceEndDate = sourceEndDate
        self.duration = duration
        self.enhancedSpeech = enhancedSpeech
        self.destinationRaw = destination.rawValue
    }

    var format: ExportFormat {
        get { ExportFormat(rawValue: formatRaw) ?? .m4a }
        set { formatRaw = newValue.rawValue }
    }

    var destination: ExportDestination {
        get { ExportDestination(rawValue: destinationRaw) ?? .appLibrary }
        set { destinationRaw = newValue.rawValue }
    }

    var fileURL: URL {
        StoragePaths.exportURL(for: fileName)
    }

    func snapshot() -> ExportedItemSnapshot {
        ExportedItemSnapshot(
            id: id,
            createdAt: createdAt,
            title: title,
            fileName: fileName,
            format: format,
            fileSize: fileSize,
            sourceStartDate: sourceStartDate,
            sourceEndDate: sourceEndDate,
            duration: duration,
            enhancedSpeech: enhancedSpeech,
            destination: destination
        )
    }
}
