import AVFoundation
import Foundation
import Speech

struct TranscriptSegment: Sendable, Identifiable, Hashable {
    let id: UUID
    let wallClockDate: Date
    let offsetSeconds: TimeInterval
    let text: String

    init(
        id: UUID = UUID(),
        wallClockDate: Date,
        offsetSeconds: TimeInterval,
        text: String
    ) {
        self.id = id
        self.wallClockDate = wallClockDate
        self.offsetSeconds = offsetSeconds
        self.text = text
    }
}

enum TranscriptionError: LocalizedError {
    case permissionDenied
    case recognizerUnavailable(String)
    case onDeviceUnsupported(String)
    case exportChunkFailed(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "请在「系统设置 → EchoKeep → 语音识别」中允许离线语音识别权限。"
        case .recognizerUnavailable(let locale):
            return "当前设备暂不支持 \(locale) 语音识别器。"
        case .onDeviceUnsupported(let locale):
            return "设备尚未下载 \(locale) 离线识别模型。请前往「系统设置 → 通用 → 键盘 → 听写」启用并下载对应语言包后重试。"
        case .exportChunkFailed(let msg):
            return "分段切片失败：\(msg)"
        }
    }
}

/// 可扩展的离线转文字引擎协议（支持苹果原生与后续 `WhisperKit` 本地模型切换）。
protocol SpeechTranscriberProtocol: Sendable {
    var engineName: String { get }
    func transcribe(
        audioURL: URL,
        startDate: Date,
        localeID: String,
        timelineMap: AudioTimelineMap?,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [TranscriptSegment]
}

/// 苹果原生全离线语音转文字调度器。
///
/// 关键设计：
/// 1. 强制 `requiresOnDeviceRecognition = true`（零流量、零上传隐私、完全免费）。
/// 2. 自动按 **50 秒** 切片分段识别并拼接，彻底绕过苹果单次请求 1 分钟时长限制。
/// 3. 每个临时分片识别完毕立即删除，支持随时 `Task` 取消。
actor AppleOnDeviceTranscriber: SpeechTranscriberProtocol {
    nonisolated let engineName = "Apple 离线语音识别（50 秒自动分段）"

    private let chunkDurationSeconds: TimeInterval = 50.0

    static func requestSpeechPermission() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { status in
                    continuation.resume(returning: status == .authorized)
                }
            }
        @unknown default:
            return false
        }
    }

    func transcribe(
        audioURL: URL,
        startDate: Date,
        localeID: String,
        timelineMap: AudioTimelineMap? = nil,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [TranscriptSegment] {
        guard await Self.requestSpeechPermission() else {
            EKLog.warning(.processing, "离线转文字失败：未授权语音识别")
            throw TranscriptionError.permissionDenied
        }

        let locale = Locale(identifier: localeID)
        guard let recognizer = SFSpeechRecognizer(locale: locale), recognizer.isAvailable else {
            EKLog.error(.processing, "离线转文字失败：识别器不可用", meta: "locale=\(localeID)")
            throw TranscriptionError.recognizerUnavailable(localeID)
        }
        guard recognizer.supportsOnDeviceRecognition else {
            EKLog.warning(.processing, "离线转文字失败：设备未安装离线语言包", meta: "locale=\(localeID)")
            throw TranscriptionError.onDeviceUnsupported(localeID)
        }

        let asset = AVURLAsset(url: audioURL)
        let totalDuration = max(0, (try? await asset.load(.duration).seconds) ?? 0)
        guard totalDuration > 0.2 else { return [] }

        let totalChunks = max(1, Int(ceil(totalDuration / chunkDurationSeconds)))
        EKLog.info(.processing, "开始离线语音转文字", meta: "locale=\(localeID), dur=\(String(format: "%.1f", totalDuration))s, chunks=\(totalChunks)")
        var allSegments: [TranscriptSegment] = []

        for chunkIndex in 0..<totalChunks {
            try Task.checkCancellation()
            let chunkStart = Double(chunkIndex) * chunkDurationSeconds
            let chunkLength = min(chunkDurationSeconds, totalDuration - chunkStart)
            guard chunkLength > 0.2 else { continue }

            let chunkURL = StoragePaths.uniqueTempURL(prefix: "stt_\(chunkIndex)", fileExtension: "m4a")
            defer { try? FileManager.default.removeItem(at: chunkURL) }

            try await exportChunk(
                asset: asset,
                startSeconds: chunkStart,
                durationSeconds: chunkLength,
                outputURL: chunkURL
            )

            let chunkSegments = try await recognizeChunk(
                recognizer: recognizer,
                chunkURL: chunkURL,
                baseOffset: chunkStart,
                recordingStartDate: startDate,
                timelineMap: timelineMap
            )
            allSegments.append(contentsOf: chunkSegments)

            let ratio = Double(chunkIndex + 1) / Double(totalChunks)
            progress?(ratio)
        }

        EKLog.info(.processing, "离线语音转文字完成", meta: "chunks=\(totalChunks), utterances=\(allSegments.count)")
        return allSegments
    }

    private func exportChunk(
        asset: AVURLAsset,
        startSeconds: TimeInterval,
        durationSeconds: TimeInterval,
        outputURL: URL
    ) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
            throw TranscriptionError.exportChunkFailed("无法创建 AVAssetExportSession")
        }
        session.outputURL = outputURL
        session.outputFileType = .m4a
        session.timeRange = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: 600),
            duration: CMTime(seconds: durationSeconds, preferredTimescale: 600)
        )
        await session.export()
        if let error = session.error {
            throw TranscriptionError.exportChunkFailed(error.localizedDescription)
        }
        guard session.status == .completed else {
            throw TranscriptionError.exportChunkFailed("状态：\(session.status.rawValue)")
        }
    }

    private func recognizeChunk(
        recognizer: SFSpeechRecognizer,
        chunkURL: URL,
        baseOffset: TimeInterval,
        recordingStartDate: Date,
        timelineMap: AudioTimelineMap?
    ) async throws -> [TranscriptSegment] {
        // 确保外部取消 Task 时立刻向底层的识别请求发送 cancel()，立即释放 ANE/CPU 资源
        let taskBox = RecognitionTaskBox()
        return try await withTaskCancellationHandler {
            try await recognizeChunkWithGuard(
                recognizer: recognizer,
                chunkURL: chunkURL,
                baseOffset: baseOffset,
                recordingStartDate: recordingStartDate,
                timelineMap: timelineMap,
                taskBox: taskBox
            )
        } onCancel: {
            taskBox.cancel()
        }
    }

    private func recognizeChunkWithGuard(
        recognizer: SFSpeechRecognizer,
        chunkURL: URL,
        baseOffset: TimeInterval,
        recordingStartDate: Date,
        timelineMap: AudioTimelineMap?,
        taskBox: RecognitionTaskBox
    ) async throws -> [TranscriptSegment] {
        return try await withCheckedThrowingContinuation { continuation in
            let request = SFSpeechURLRecognitionRequest(url: chunkURL)
            request.requiresOnDeviceRecognition = true // 强制 100% 离线识别
            request.shouldReportPartialResults = false
            request.addsPunctuation = true

            final class ContinuationGuard: @unchecked Sendable {
                private let lock = NSLock()
                private var didResume = false
                private let continuation: CheckedContinuation<[TranscriptSegment], Error>

                init(_ continuation: CheckedContinuation<[TranscriptSegment], Error>) {
                    self.continuation = continuation
                }

                var isPending: Bool {
                    lock.withLock { !didResume }
                }

                func resumeOnce(_ result: Result<[TranscriptSegment], Error>) {
                    let shouldResume = lock.withLock { () -> Bool in
                        if didResume { return false }
                        didResume = true
                        return true
                    }
                    if shouldResume {
                        continuation.resume(with: result)
                    }
                }
            }

            let guardBox = ContinuationGuard(continuation)
            let recognitionTask = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    // 某些纯静音切片会被 Apple 识别器返回 No speech detected (code 1110 / 203)，视为正常空结果
                    let nsError = error as NSError
                    if nsError.code == 1110 || nsError.code == 203 {
                        guardBox.resumeOnce(.success([]))
                    } else {
                        EKLog.warning(.processing, "语音识别分片返回错误", meta: "offset=\(Int(baseOffset))s, code=\(nsError.code), msg=\(error.localizedDescription)")
                        guardBox.resumeOnce(.failure(error))
                    }
                    return
                }
                guard let result, result.isFinal else { return }
                let formatted = result.bestTranscription.formattedString
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !formatted.isEmpty else {
                    guardBox.resumeOnce(.success([]))
                    return
                }

                let utterances = Self.splitIntoUtterances(
                    transcription: result.bestTranscription,
                    baseOffset: baseOffset,
                    recordingStartDate: recordingStartDate,
                    timelineMap: timelineMap
                )
                guardBox.resumeOnce(.success(utterances))
            }
            taskBox.set(recognitionTask)

            // 安全兜底：防止极少数情况下识别回调未触发导致挂起
            Task {
                try? await Task.sleep(for: .seconds(90))
                if guardBox.isPending {
                    EKLog.warning(.processing, "语音识别分片超时（90s），跳过本片继续", meta: "offset=\(Int(baseOffset))s")
                    taskBox.cancel()
                    guardBox.resumeOnce(.success([]))
                }
            }
        }
    }

    /// 将 50 秒识别分片按自然停顿与句末标点切分为更易阅读与检索的短句，并映射回真实墙钟时间。
    private static func splitIntoUtterances(
        transcription: SFTranscription,
        baseOffset: TimeInterval,
        recordingStartDate: Date,
        timelineMap: AudioTimelineMap?
    ) -> [TranscriptSegment] {
        func resolveWallClock(for globalOffset: TimeInterval) -> Date {
            if let timelineMap, !timelineMap.isEmpty {
                return timelineMap.wallClockDate(forAudioOffset: globalOffset)
            }
            return recordingStartDate.addingTimeInterval(globalOffset)
        }

        let sfSegments = transcription.segments
        guard !sfSegments.isEmpty else {
            let text = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return [] }
            return [TranscriptSegment(
                wallClockDate: resolveWallClock(for: baseOffset),
                offsetSeconds: baseOffset,
                text: text
            )]
        }

        let sentenceTerminators = CharacterSet(charactersIn: "。！？.!?;；")
        var output: [TranscriptSegment] = []
        var bufferParts: [String] = []
        var groupStartOffset: TimeInterval = sfSegments[0].timestamp
        var lastEndOffset: TimeInterval = sfSegments[0].timestamp

        func flushGroup() {
            let joined = joinSubstrings(bufferParts).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !joined.isEmpty else {
                bufferParts.removeAll(keepingCapacity: true)
                return
            }
            let globalOffset = baseOffset + groupStartOffset
            output.append(TranscriptSegment(
                wallClockDate: resolveWallClock(for: globalOffset),
                offsetSeconds: globalOffset,
                text: joined
            ))
            bufferParts.removeAll(keepingCapacity: true)
        }

        for (index, seg) in sfSegments.enumerated() {
            let token = seg.substring
            if bufferParts.isEmpty {
                groupStartOffset = seg.timestamp
            } else {
                let pauseGap = seg.timestamp - lastEndOffset
                let groupDuration = seg.timestamp - groupStartOffset
                let endsWithPunctuation = bufferParts.last?
                    .unicodeScalars.last
                    .map { sentenceTerminators.contains($0) } ?? false

                if pauseGap >= 1.2 || (groupDuration >= 14.0 && endsWithPunctuation) || groupDuration >= 26.0 {
                    flushGroup()
                    groupStartOffset = seg.timestamp
                }
            }

            bufferParts.append(token)
            lastEndOffset = seg.timestamp + max(0, seg.duration)

            if index == sfSegments.count - 1 {
                flushGroup()
            }
        }

        if output.isEmpty {
            let fallbackText = transcription.formattedString.trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallbackText.isEmpty {
                let globalOffset = baseOffset + sfSegments[0].timestamp
                output.append(TranscriptSegment(
                    wallClockDate: resolveWallClock(for: globalOffset),
                    offsetSeconds: globalOffset,
                    text: fallbackText
                ))
            }
        }
        return output
    }

    /// 合并中文/英文子词（中文之间不加多余空格，英文/数字词间保留空格）。
    private static func joinSubstrings(_ parts: [String]) -> String {
        var result = ""
        for part in parts {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if result.isEmpty {
                result = trimmed
                continue
            }
            if let prev = result.unicodeScalars.last,
               let next = trimmed.unicodeScalars.first,
               prev.isASCII && next.isASCII &&
               CharacterSet.alphanumerics.contains(prev) &&
               CharacterSet.alphanumerics.contains(next) {
                result.append(" ")
            }
            result.append(trimmed)
        }
        return result
    }
}

private final class RecognitionTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: SFSpeechRecognitionTask?

    func set(_ task: SFSpeechRecognitionTask) {
        lock.withLock { self.task = task }
    }

    func cancel() {
        let current = lock.withLock { task }
        current?.cancel()
    }
}

/// 预留的 WhisperKit 本地大模型切换插槽。
/// 后续可通过 SPM 引入 `https://github.com/argmaxinc/WhisperKit.git` 并在此实现真实推理。
struct WhisperKitTranscriberPlaceholder: SpeechTranscriberProtocol {
    let engineName = "WhisperKit 本地模型（预留接口）"
    private let fallback = AppleOnDeviceTranscriber()

    func transcribe(
        audioURL: URL,
        startDate: Date,
        localeID: String,
        timelineMap: AudioTimelineMap? = nil,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> [TranscriptSegment] {
        // 接入 WhisperKit 后替换为 WhisperKit(model:).transcribe(audioPath:)
        return try await fallback.transcribe(
            audioURL: audioURL,
            startDate: startDate,
            localeID: localeID,
            timelineMap: timelineMap,
            progress: progress
        )
    }
}
