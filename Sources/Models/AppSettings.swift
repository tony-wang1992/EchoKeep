import Foundation
import Observation

/// 预设的 AI 总结 Prompt 模板，适配 DeepSeek / 豆包 / 元宝 / Gemini。
enum AIPromptTemplate: String, CaseIterable, Identifiable, Codable, Sendable {
    case meetingMinutes = "会议纪要与待办"
    case reflection = "深度思考复盘"
    case bulletSummary = "简洁要点提炼"
    case custom = "自定义模板"

    var id: String { rawValue }

    var promptText: String {
        switch self {
        case .meetingMinutes:
            return """
            请阅读以下带时间戳的录音逐字稿，帮我整理为结构化纪要：
            1. 一句话核心主题
            2. 关键讨论要点（保留关键时间点 [HH:MM:SS]）
            3. 达成的决定与结论
            4. 待办事项清单（明确负责人与截止时间，如未提及请标注待确认）
            5. 风险或未解决的问题
            """
        case .reflection:
            return """
            请基于以下录音逐字稿，帮我做一次深度复盘：
            1. 核心想法与灵感摘录
            2. 逻辑漏洞或值得进一步验证的假设
            3. 情绪变化或重要转折点（附时间戳）
            4. 下一步可以立即执行的 3 个小行动
            """
        case .bulletSummary:
            return """
            请将以下录音内容精炼总结为 5-8 条简洁要点，每条不超过 40 字，并附带关键数字、人名和待办提醒。
            """
        case .custom:
            return ""
        }
    }
}

/// 智能去静音（仅保留说话片段）参数。
struct SilenceTrimOptions: Sendable, Equatable {
    let thresholdDB: Float
    let minSilenceSeconds: TimeInterval
    let paddingSeconds: TimeInterval

    static let balanced = SilenceTrimOptions(
        thresholdDB: -38.0,
        minSilenceSeconds: 2.0,
        paddingSeconds: 0.35
    )
}

/// 智能去静音灵敏度预设。
enum SilenceTrimSensitivity: String, CaseIterable, Identifiable, Codable, Sendable {
    case sensitive = "高灵敏度 (-44 dB)"
    case balanced = "标准推荐 (-38 dB)"
    case strict = "严格去空 (-32 dB)"

    var id: String { rawValue }

    var shortName: String {
        switch self {
        case .sensitive: return "高灵敏"
        case .balanced: return "标准"
        case .strict: return "严格"
        }
    }

    var descriptionText: String {
        switch self {
        case .sensitive: return "轻声说话也会保留，停顿超过 2.5 秒视为无说话空白"
        case .balanced: return "适合日常办公与会议，停顿超过 2.0 秒自动切除"
        case .strict: return "仅保留较清晰近距离人声，停顿超过 1.5 秒立即切除"
        }
    }

    var options: SilenceTrimOptions {
        switch self {
        case .sensitive:
            return SilenceTrimOptions(thresholdDB: -44.0, minSilenceSeconds: 2.5, paddingSeconds: 0.40)
        case .balanced:
            return SilenceTrimOptions(thresholdDB: -38.0, minSilenceSeconds: 2.0, paddingSeconds: 0.35)
        case .strict:
            return SilenceTrimOptions(thresholdDB: -32.0, minSilenceSeconds: 1.5, paddingSeconds: 0.30)
        }
    }
}

/// 录音引擎启动配置快照（`Sendable`，可安全跨 actor 传递）。
struct RecordingConfig: Sendable, Equatable {
    let sliceDurationMinutes: Int
    let sampleRate: Int
    let bitRate: Int
    let autoRecoverAfterInterruption: Bool
    let keepSpeechOnly: Bool
    let silenceTrimOptions: SilenceTrimOptions

    var sliceDurationSeconds: TimeInterval {
        TimeInterval(max(1, sliceDurationMinutes) * 60)
    }

    var estimatedBytesPerSecond: Double {
        Double(bitRate) / 8.0 * 1.03 // 含约 3% MP4 容器开销
    }
}

/// iCloud 同步策略快照（`Sendable`，供 `CloudSyncManager` actor 读取）。
struct CloudSyncPolicy: Sendable, Equatable {
    let isEnabled: Bool
    let wifiOnly: Bool
    let chargingOnly: Bool
    let autoPurgeLocalDays: Int
}

/// 全局应用偏好设置（持久化至 `UserDefaults`）。
@Observable
@MainActor
final class AppSettings {
    private let defaults: UserDefaults

    private enum Keys {
        static let sliceDurationMinutes = "ek.sliceDurationMinutes"
        static let sampleRate = "ek.sampleRate"
        static let bitRate = "ek.bitRate"
        static let autoRecoverAfterInterruption = "ek.autoRecoverAfterInterruption"
        static let iCloudAutoSyncEnabled = "ek.iCloudAutoSyncEnabled"
        static let syncOnlyOnWiFi = "ek.syncOnlyOnWiFi"
        static let syncOnlyWhenCharging = "ek.syncOnlyWhenCharging"
        static let autoPurgeLocalDays = "ek.autoPurgeLocalDays"
        static let transcriptionLocaleID = "ek.transcriptionLocaleID"
        static let includeAIPromptHeader = "ek.includeAIPromptHeader"
        static let aiPromptTemplateRaw = "ek.aiPromptTemplateRaw"
        static let customAIPrompt = "ek.customAIPrompt"
        static let wasRecordingBeforeTermination = "ek.wasRecordingBeforeTermination"
        static let keepSpeechOnlyWhileRecording = "ek.keepSpeechOnlyWhileRecording"
        static let silenceTrimSensitivityRaw = "ek.silenceTrimSensitivityRaw"
        static let trimSilenceOnExportByDefault = "ek.trimSilenceOnExportByDefault"
        static let verboseDiagnosticLogging = "ek.verboseDiagnosticLogging"
        static let keepCopyInAppLibraryOnExternalExport = "ek.keepCopyInAppLibraryOnExternalExport"
    }

    static let sliceDurationOptions: [Int] = [15, 30, 60]
    static let sampleRateOptions: [Int] = [16000, 22050, 24000]
    static let bitRateOptions: [Int] = [24000, 32000]
    static let purgeDayOptions: [Int] = [0, 7, 14, 30]
    static let localeOptions: [(id: String, name: String)] = [
        ("zh-CN", "中文（简体）"),
        ("zh-TW", "中文（繁体）"),
        ("en-US", "English (US)"),
        ("ja-JP", "日本語")
    ]

    var sliceDurationMinutes: Int {
        didSet { defaults.set(sliceDurationMinutes, forKey: Keys.sliceDurationMinutes) }
    }

    var sampleRate: Int {
        didSet { defaults.set(sampleRate, forKey: Keys.sampleRate) }
    }

    var bitRate: Int {
        didSet { defaults.set(bitRate, forKey: Keys.bitRate) }
    }

    var autoRecoverAfterInterruption: Bool {
        didSet { defaults.set(autoRecoverAfterInterruption, forKey: Keys.autoRecoverAfterInterruption) }
    }

    var iCloudAutoSyncEnabled: Bool {
        didSet { defaults.set(iCloudAutoSyncEnabled, forKey: Keys.iCloudAutoSyncEnabled) }
    }

    var syncOnlyOnWiFi: Bool {
        didSet { defaults.set(syncOnlyOnWiFi, forKey: Keys.syncOnlyOnWiFi) }
    }

    var syncOnlyWhenCharging: Bool {
        didSet { defaults.set(syncOnlyWhenCharging, forKey: Keys.syncOnlyWhenCharging) }
    }

    /// 0 表示永不自动清理本地已同步切片。
    var autoPurgeLocalDays: Int {
        didSet { defaults.set(autoPurgeLocalDays, forKey: Keys.autoPurgeLocalDays) }
    }

    var transcriptionLocaleID: String {
        didSet { defaults.set(transcriptionLocaleID, forKey: Keys.transcriptionLocaleID) }
    }

    var includeAIPromptHeader: Bool {
        didSet { defaults.set(includeAIPromptHeader, forKey: Keys.includeAIPromptHeader) }
    }

    var aiPromptTemplateRaw: String {
        didSet { defaults.set(aiPromptTemplateRaw, forKey: Keys.aiPromptTemplateRaw) }
    }

    var customAIPrompt: String {
        didSet { defaults.set(customAIPrompt, forKey: Keys.customAIPrompt) }
    }

    var wasRecordingBeforeTermination: Bool {
        didSet { defaults.set(wasRecordingBeforeTermination, forKey: Keys.wasRecordingBeforeTermination) }
    }

    /// 录制前开关：切片封存时自动切除空白无说话部分（纯静音切片直接删除，录制期零额外发热）。
    var keepSpeechOnlyWhileRecording: Bool {
        didSet { defaults.set(keepSpeechOnlyWhileRecording, forKey: Keys.keepSpeechOnlyWhileRecording) }
    }

    var silenceTrimSensitivityRaw: String {
        didSet { defaults.set(silenceTrimSensitivityRaw, forKey: Keys.silenceTrimSensitivityRaw) }
    }

    /// 导出时默认是否自动消除空白无说话区间。
    var trimSilenceOnExportByDefault: Bool {
        didSet { defaults.set(trimSilenceOnExportByDefault, forKey: Keys.trimSilenceOnExportByDefault) }
    }

    /// 是否开启详细调试级日志（Debug，排查问题时开启，日常默认关闭以保持极低开销）。
    var verboseDiagnosticLogging: Bool {
        didSet {
            defaults.set(verboseDiagnosticLogging, forKey: Keys.verboseDiagnosticLogging)
            DiagnosticLogger.shared.minimumLevel = verboseDiagnosticLogging ? .debug : .info
        }
    }

    /// 导出到「文件/iCloud」或分享时，是否同时在 App 内「已导出」保留一份副本。
    var keepCopyInAppLibraryOnExternalExport: Bool {
        didSet { defaults.set(keepCopyInAppLibraryOnExternalExport, forKey: Keys.keepCopyInAppLibraryOnExternalExport) }
    }

    var silenceTrimSensitivity: SilenceTrimSensitivity {
        get { SilenceTrimSensitivity(rawValue: silenceTrimSensitivityRaw) ?? .balanced }
        set { silenceTrimSensitivityRaw = newValue.rawValue }
    }

    var silenceTrimOptions: SilenceTrimOptions {
        silenceTrimSensitivity.options
    }

    var aiPromptTemplate: AIPromptTemplate {
        get { AIPromptTemplate(rawValue: aiPromptTemplateRaw) ?? .meetingMinutes }
        set { aiPromptTemplateRaw = newValue.rawValue }
    }

    var resolvedAIPrompt: String {
        let tpl = aiPromptTemplate
        if tpl == .custom {
            let trimmed = customAIPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? AIPromptTemplate.meetingMinutes.promptText : trimmed
        }
        return tpl.promptText
    }

    /// 估算每小时 M4A 文件体积（MB）
    var estimatedMBPerHour: Double {
        let bytesPerHour = Double(bitRate) / 8.0 * 3600.0 * 1.03
        return bytesPerHour / (1024.0 * 1024.0)
    }

    /// 估算 24 小时体积（MB）
    var estimatedMBPerDay: Double {
        estimatedMBPerHour * 24.0
    }

    var recordingConfig: RecordingConfig {
        RecordingConfig(
            sliceDurationMinutes: sliceDurationMinutes,
            sampleRate: sampleRate,
            bitRate: bitRate,
            autoRecoverAfterInterruption: autoRecoverAfterInterruption,
            keepSpeechOnly: keepSpeechOnlyWhileRecording,
            silenceTrimOptions: silenceTrimOptions
        )
    }

    var cloudSyncPolicy: CloudSyncPolicy {
        CloudSyncPolicy(
            isEnabled: iCloudAutoSyncEnabled,
            wifiOnly: syncOnlyOnWiFi,
            chargingOnly: syncOnlyWhenCharging,
            autoPurgeLocalDays: autoPurgeLocalDays
        )
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let storedSlice = defaults.integer(forKey: Keys.sliceDurationMinutes)
        self.sliceDurationMinutes = Self.sliceDurationOptions.contains(storedSlice) ? storedSlice : 30

        let storedSampleRate = defaults.integer(forKey: Keys.sampleRate)
        self.sampleRate = Self.sampleRateOptions.contains(storedSampleRate) ? storedSampleRate : 16000

        let storedBitRate = defaults.integer(forKey: Keys.bitRate)
        self.bitRate = Self.bitRateOptions.contains(storedBitRate) ? storedBitRate : 24000

        if defaults.object(forKey: Keys.autoRecoverAfterInterruption) != nil {
            self.autoRecoverAfterInterruption = defaults.bool(forKey: Keys.autoRecoverAfterInterruption)
        } else {
            self.autoRecoverAfterInterruption = true
        }

        if defaults.object(forKey: Keys.iCloudAutoSyncEnabled) != nil {
            self.iCloudAutoSyncEnabled = defaults.bool(forKey: Keys.iCloudAutoSyncEnabled)
        } else {
            self.iCloudAutoSyncEnabled = true
        }

        if defaults.object(forKey: Keys.syncOnlyOnWiFi) != nil {
            self.syncOnlyOnWiFi = defaults.bool(forKey: Keys.syncOnlyOnWiFi)
        } else {
            self.syncOnlyOnWiFi = true
        }

        self.syncOnlyWhenCharging = defaults.bool(forKey: Keys.syncOnlyWhenCharging)

        let storedPurge = defaults.integer(forKey: Keys.autoPurgeLocalDays)
        self.autoPurgeLocalDays = Self.purgeDayOptions.contains(storedPurge) ? storedPurge : 0

        self.transcriptionLocaleID = defaults.string(forKey: Keys.transcriptionLocaleID) ?? "zh-CN"

        if defaults.object(forKey: Keys.includeAIPromptHeader) != nil {
            self.includeAIPromptHeader = defaults.bool(forKey: Keys.includeAIPromptHeader)
        } else {
            self.includeAIPromptHeader = true
        }

        self.aiPromptTemplateRaw = defaults.string(forKey: Keys.aiPromptTemplateRaw) ?? AIPromptTemplate.meetingMinutes.rawValue
        self.customAIPrompt = defaults.string(forKey: Keys.customAIPrompt) ?? ""
        self.wasRecordingBeforeTermination = defaults.bool(forKey: Keys.wasRecordingBeforeTermination)
        self.keepSpeechOnlyWhileRecording = defaults.bool(forKey: Keys.keepSpeechOnlyWhileRecording)
        self.silenceTrimSensitivityRaw = defaults.string(forKey: Keys.silenceTrimSensitivityRaw) ?? SilenceTrimSensitivity.balanced.rawValue
        self.trimSilenceOnExportByDefault = defaults.bool(forKey: Keys.trimSilenceOnExportByDefault)

        let verbose = defaults.bool(forKey: Keys.verboseDiagnosticLogging)
        self.verboseDiagnosticLogging = verbose
        DiagnosticLogger.shared.minimumLevel = verbose ? .debug : .info

        if defaults.object(forKey: Keys.keepCopyInAppLibraryOnExternalExport) != nil {
            self.keepCopyInAppLibraryOnExternalExport = defaults.bool(forKey: Keys.keepCopyInAppLibraryOnExternalExport)
        } else {
            self.keepCopyInAppLibraryOnExternalExport = true
        }
    }
}
