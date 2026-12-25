import AudioToolbox
import AVFoundation
import Foundation
import SoundAnalysis

/// 可扩展的离线音频后处理协议（严禁在后台实时录制阶段运行）。
/// 仅在用户导出片段或空闲充电分析时按需执行。
protocol AudioPostProcessor: Sendable {
    var processorName: String { get }

    /// 识别片段中的背景音乐/歌声区间，用于时间轴高亮标记。
    func analyzeMusicRegions(in url: URL) async throws -> [MusicRegion]

    /// 对输入音频执行离线语音增强/人声隔离并输出 `.m4a` 或 `.caf` 文件。
    func enhanceSpeech(
        inputURL: URL,
        outputURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL
}

/// 离线语音隔离管线入口。
/// 自动优先使用已拖入的 CoreML 深度人声分离模型；无模型时无缝回退至原生轻量模式。
struct SpeechIsolationPipeline: Sendable {
    let processor: any AudioPostProcessor

    static func makeDefault() -> SpeechIsolationPipeline {
        let coreMLSlot = CoreMLSpeechSeparator()
        if coreMLSlot.hasInstalledModel {
            return SpeechIsolationPipeline(processor: coreMLSlot)
        }
        return SpeechIsolationPipeline(processor: NativeSpeechIsolationProcessor())
    }
}

/// 内置轻量模式（零外部模型依赖）：
/// 1. 使用苹果原生 `SoundAnalysis`（`SNClassifySoundRequest`）识别音乐/歌声区间并打标。
/// 2. 使用 `AVAudioEngine` 离线手动渲染模式执行：
///    - 100 Hz 高通滤波（消除低频风噪与底鼓能量）
///    - 4000 Hz 低通滤波（抑制高频音乐泛音与镲片）
///    - 2000 Hz 人声清晰度微增益 (+3 dB)
///    - `DynamicsProcessor` 动态压缩与轻度背景压低
final class NativeSpeechIsolationProcessor: AudioPostProcessor {
    let processorName = "Apple 原生轻量语音增强 (SoundAnalysis + EQ/Dynamics)"

    private static let musicIdentifiers: Set<String> = [
        "music",
        "singing",
        "musical_instrument",
        "background_music",
        "pop_music",
        "rock_music",
        "hip_hop_music",
        "electronic_music",
        "vocal_music",
        "song",
        "guitar",
        "piano",
        "drum",
        "orchestra",
        "chime",
        "jingle"
    ]

    func analyzeMusicRegions(in url: URL) async throws -> [MusicRegion] {
        let analyzer = try SNAudioFileAnalyzer(url: url)
        let request = try SNClassifySoundRequest(classifierIdentifier: .version1)
        request.windowDuration = CMTime(seconds: 2.0, preferredTimescale: 600)
        request.overlapFactor = 0.25

        let regions = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[MusicRegion], Error>) in
            let observer = MusicAnalysisObserver(
                musicIdentifiers: Self.musicIdentifiers,
                confidenceThreshold: 0.45
            ) { result in
                continuation.resume(with: result)
            }
            do {
                try analyzer.add(request, withObserver: observer)
                analyzer.analyze()
            } catch {
                observer.finish(with: .failure(error))
            }
        }
        EKLog.info(.processing, "SoundAnalysis 音乐区间检测完成", meta: "file=\(url.lastPathComponent), regions=\(regions.count)")
        return regions
    }

    func enhanceSpeech(
        inputURL: URL,
        outputURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        let sourceFile = try AVAudioFile(forReading: inputURL)
        let sourceFormat = sourceFile.processingFormat
        let totalFrames = AVAudioFrameCount(max(0, sourceFile.length))
        guard totalFrames > 0 else {
            throw NSError(
                domain: "EchoKeep.SpeechIsolation",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "输入音频为空，无法进行语音增强"]
            )
        }

        // 先输出中间 CAF 离线渲染文件，再统一压制为紧凑 M4A
        let tempCAF = StoragePaths.uniqueTempURL(prefix: "enhanced", fileExtension: "caf")
        defer { try? FileManager.default.removeItem(at: tempCAF) }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let eq = AVAudioUnitEQ(numberOfBands: 3)

        // Band 0: 100 Hz 高通滤波器（切掉低频轰鸣与背景鼓点）
        eq.bands[0].filterType = .highPass
        eq.bands[0].frequency = 100
        eq.bands[0].bandwidth = 0.8
        eq.bands[0].bypass = false

        // Band 1: 4000 Hz 低通滤波器（收敛至核心语音识别频段 100Hz–4000Hz）
        eq.bands[1].filterType = .lowPass
        eq.bands[1].frequency = 4000
        eq.bands[1].bandwidth = 0.8
        eq.bands[1].bypass = false

        // Band 2: 2000 Hz 人声临场感微提升 (+3 dB)
        eq.bands[2].filterType = .parametric
        eq.bands[2].frequency = 2000
        eq.bands[2].bandwidth = 1.2
        eq.bands[2].gain = 3.0
        eq.bands[2].bypass = false

        let dynamicsDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        let dynamics = AVAudioUnitEffect(audioComponentDescription: dynamicsDesc)

        engine.attach(player)
        engine.attach(eq)
        engine.attach(dynamics)

        engine.connect(player, to: eq, format: sourceFormat)
        engine.connect(eq, to: dynamics, format: sourceFormat)
        engine.connect(dynamics, to: engine.mainMixerNode, format: sourceFormat)

        let maxFrameCount: AVAudioFrameCount = 4096
        try engine.enableManualRenderingMode(.offline, format: sourceFormat, maximumFrameCount: maxFrameCount)

        // 设置动态处理器为轻度压限与低电平噪声抑制
        if let paramTree = dynamics.auAudioUnit.parameterTree {
            paramTree.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_Threshold))?.value = -24.0
            paramTree.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_HeadRoom))?.value = 6.0
            paramTree.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_ExpansionRatio))?.value = 2.0
            paramTree.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_ExpansionThreshold))?.value = -42.0
            paramTree.parameter(withAddress: AUParameterAddress(kDynamicsProcessorParam_OverallGain))?.value = 3.0
        }

        EKLog.info(.processing, "开始离线人声增强", meta: "file=\(inputURL.lastPathComponent), sr=\(Int(sourceFormat.sampleRate))")
        let outputFile = try AVAudioFile(
            forWriting: tempCAF,
            settings: engine.manualRenderingFormat.settings
        )

        try engine.start()
        await player.scheduleFile(sourceFile, at: nil)
        player.play()

        guard let renderBuffer = AVAudioPCMBuffer(
            pcmFormat: engine.manualRenderingFormat,
            frameCapacity: maxFrameCount
        ) else {
            engine.stop()
            throw NSError(
                domain: "EchoKeep.SpeechIsolation",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "无法分配离线渲染缓冲区"]
            )
        }

        var lastReportedProgress = 0.0
        while engine.manualRenderingSampleTime < sourceFile.length {
            try Task.checkCancellation()
            let needSleep = try autoreleasepool { () -> Bool in
                let remaining = sourceFile.length - engine.manualRenderingSampleTime
                let framesToRender = min(maxFrameCount, AVAudioFrameCount(remaining))
                let status = try engine.renderOffline(framesToRender, to: renderBuffer)

                switch status {
                case .success:
                    try outputFile.write(from: renderBuffer)
                    return false
                case .insufficientDataFromInputNode:
                    return false
                case .cannotDoInCurrentContext:
                    return true
                case .error:
                    engine.stop()
                    throw NSError(
                        domain: "EchoKeep.SpeechIsolation",
                        code: -3,
                        userInfo: [NSLocalizedDescriptionKey: "AVAudioEngine 离线渲染失败"]
                    )
                @unknown default:
                    return false
                }
            }
            if needSleep {
                try await Task.sleep(for: .milliseconds(5))
            }

            let ratio = Double(engine.manualRenderingSampleTime) / Double(sourceFile.length)
            if ratio - lastReportedProgress >= 0.05 {
                lastReportedProgress = ratio
                progress?(min(0.85, ratio * 0.85))
            }
        }

        player.stop()
        engine.stop()

        // 压缩回高效率 M4A (AAC)
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }
        let cafAsset = AVURLAsset(url: tempCAF)
        guard let exportSession = AVAssetExportSession(asset: cafAsset, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(
                domain: "EchoKeep.SpeechIsolation",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: "无法创建增强音频导出会话"]
            )
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a
        await exportSession.export()

        if let error = exportSession.error {
            throw error
        }
        guard exportSession.status == .completed else {
            throw NSError(
                domain: "EchoKeep.SpeechIsolation",
                code: -5,
                userInfo: [NSLocalizedDescriptionKey: "增强音频 M4A 封装未完成"]
            )
        }

        StoragePaths.applyBackgroundWritableProtection(to: outputURL)
        EKLog.info(.processing, "离线人声增强完成", meta: "file=\(outputURL.lastPathComponent), size=\(StoragePaths.fileSizeBytes(at: outputURL))")
        progress?(1.0)
        return outputURL
    }
}

// MARK: - SoundAnalysis 单次安全回调桥接

private final class MusicAnalysisObserver: NSObject, SNResultsObserving, @unchecked Sendable {
    private let musicIdentifiers: Set<String>
    private let confidenceThreshold: Double
    private let lock = NSLock()
    private var didFinish = false
    private var rawRegions: [MusicRegion] = []
    private let completion: (Result<[MusicRegion], Error>) -> Void

    init(
        musicIdentifiers: Set<String>,
        confidenceThreshold: Double,
        completion: @escaping (Result<[MusicRegion], Error>) -> Void
    ) {
        self.musicIdentifiers = musicIdentifiers
        self.confidenceThreshold = confidenceThreshold
        self.completion = completion
    }

    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let classification = result as? SNClassificationResult else { return }
        guard let bestMusic = classification.classifications.first(where: { item in
            let id = item.identifier.lowercased()
            return item.confidence >= confidenceThreshold &&
                (musicIdentifiers.contains(id) || id.contains("music") || id.contains("singing"))
        }) else {
            return
        }

        let start = max(0, classification.timeRange.start.seconds)
        let duration = max(0, classification.timeRange.duration.seconds)
        let end = start + duration
        guard end > start else { return }

        let region = MusicRegion(
            startOffset: start,
            endOffset: end,
            label: bestMusic.identifier,
            confidence: Float(bestMusic.confidence)
        )
        lock.withLock {
            rawRegions.append(region)
        }
    }

    func request(_ request: SNRequest, didFailWithError error: Error) {
        finish(with: .failure(error))
    }

    func requestDidComplete(_ request: SNRequest) {
        let merged = lock.withLock { Self.mergeAdjacentRegions(rawRegions) }
        finish(with: .success(merged))
    }

    func finish(with result: Result<[MusicRegion], Error>) {
        let shouldCall = lock.withLock { () -> Bool in
            if didFinish { return false }
            didFinish = true
            return true
        }
        if shouldCall {
            completion(result)
        }
    }

    /// 合并相邻或间隔不超过 2.5 秒的音乐区间，避免时间轴碎片化。
    private static func mergeAdjacentRegions(_ regions: [MusicRegion]) -> [MusicRegion] {
        guard !regions.isEmpty else { return [] }
        let sorted = regions.sorted { $0.startOffset < $1.startOffset }
        var merged: [MusicRegion] = [sorted[0]]
        for next in sorted.dropFirst() {
            if let last = merged.last, next.startOffset <= last.endOffset + 2.5 {
                merged[merged.count - 1] = MusicRegion(
                    id: last.id,
                    startOffset: last.startOffset,
                    endOffset: max(last.endOffset, next.endOffset),
                    label: last.confidence >= next.confidence ? last.label : next.label,
                    confidence: max(last.confidence, next.confidence)
                )
            } else {
                merged.append(next)
            }
        }
        return merged
    }
}
