import AVFoundation
import Foundation

struct ExportRequest: Sendable {
    let title: String
    let startDate: Date
    let endDate: Date
    let format: ExportFormat
    let destination: ExportDestination
    let alsoSaveToAppLibrary: Bool
    let enhanceSpeech: Bool
    let removeSilence: Bool
    let silenceTrimOptions: SilenceTrimOptions
    let localeID: String
    let includeAIPromptHeader: Bool
    let aiPromptText: String
    let targetBitRate: Int
    let targetSampleRate: Int
}

struct ExportResult: Sendable, Identifiable {
    let id: UUID
    let fileURL: URL
    let fileName: String
    let format: ExportFormat
    let fileSize: Int64
    let duration: TimeInterval
    let silenceRemovedSeconds: TimeInterval
    let savedItem: ExportedItemSnapshot?
    let generatedText: String?
}

enum ExportError: LocalizedError {
    case noRecordingInRange
    case allSilenceRemoved
    case compositionFailed(String)
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noRecordingInRange:
            return "所选时间段内没有可导出的正常录音切片。"
        case .allSilenceRemoved:
            return "所选时间段全部为空白无说话内容，已自动取消导出。可尝试调高灵敏度（例如 -44 dB）。"
        case .compositionFailed(let msg):
            return "跨切片拼接失败：\(msg)"
        case .exportFailed(let msg):
            return "导出失败：\(msg)"
        }
    }
}

/// 跨切片无缝拼接与多格式导出引擎（M4A / MP3 / Markdown / TXT）。
actor ExportEngine {
    /// 主流 AI 工具单文件上传安全阈值（50 MB）
    static let aiPlatformMaxFileSizeBytes: Int64 = 50 * 1024 * 1024
    /// 自动分段导出目标单片大小（45 MB，留足安全余量）
    static let autoSplitTargetBytes: Int64 = 45 * 1024 * 1024

    private let store: RecordingStoreActor
    private let cloudSync: CloudSyncManager
    private let mp3Encoder = MP3EncoderService()
    private let transcriber = AppleOnDeviceTranscriber()
    private let silenceTrimmer = SilenceTrimmerService()

    init(store: RecordingStoreActor, cloudSync: CloudSyncManager) {
        self.store = store
        self.cloudSync = cloudSync
    }

    // MARK: - 大小预估与智能分段建议

    /// 根据所选时段内真实录音切片估算输出文件字节数。
    static func estimateSizeBytes(
        segments: [SegmentSnapshot],
        startDate: Date,
        endDate: Date,
        format: ExportFormat,
        targetBitRate: Int
    ) -> Int64 {
        let coveredSeconds = segments
            .filter { $0.segmentType == .recording }
            .reduce(0.0) { acc, seg in
                let overlapStart = max(startDate, seg.startDate)
                let overlapEnd = min(endDate, seg.endDate)
                let rawOverlap = max(0, overlapEnd.timeIntervalSince(overlapStart))
                guard rawOverlap > 0 else { return acc }
                // 若切片录制封存时已去静音，按实际音频时长/墙钟跨度比例缩放估算体积
                let wallSpan = max(1.0, seg.endDate.timeIntervalSince(seg.startDate))
                let ratio = (seg.duration > 0) ? min(1.0, seg.duration / wallSpan) : 1.0
                return acc + rawOverlap * ratio
            }

        guard coveredSeconds > 0 else { return 0 }

        switch format {
        case .m4a:
            return Int64(coveredSeconds * (Double(targetBitRate) / 8.0) * 1.04)
        case .mp3:
            let mp3Bps = max(32000, targetBitRate)
            return Int64(coveredSeconds * (Double(mp3Bps) / 8.0) * 1.02)
        case .markdown, .txt:
            // 约按每秒 4 个中文字符（UTF-8 约 12 字节/秒）+ 头部元数据估算
            return Int64(coveredSeconds * 12.0) + 1200
        }
    }

    /// 当预估体积超过 50 MB 时，将 `[startDate, endDate]` 自动切分为每段 ≤ 45 MB 的多个时间段。
    static func splitTimeRangesIfNeeded(
        startDate: Date,
        endDate: Date,
        estimatedBytes: Int64
    ) -> [(start: Date, end: Date)] {
        guard estimatedBytes > aiPlatformMaxFileSizeBytes else {
            return [(startDate, endDate)]
        }
        let parts = Int(ceil(Double(estimatedBytes) / Double(autoSplitTargetBytes)))
        let totalDuration = max(1, endDate.timeIntervalSince(startDate))
        let chunkDuration = totalDuration / Double(max(2, parts))

        var ranges: [(start: Date, end: Date)] = []
        var cursor = startDate
        for idx in 0..<parts {
            let next = (idx == parts - 1) ? endDate : cursor.addingTimeInterval(chunkDuration)
            ranges.append((cursor, next))
            cursor = next
        }
        return ranges
    }

    // MARK: - 执行导出

    func export(
        request: ExportRequest,
        segments: [SegmentSnapshot],
        progress: (@Sendable (Double, String) -> Void)?
    ) async throws -> ExportResult {
        let overlapping = segments
            .filter { $0.segmentType == .recording && $0.endDate > request.startDate && $0.startDate < request.endDate }
            .sorted { $0.startDate < $1.startDate }

        guard !overlapping.isEmpty else {
            throw ExportError.noRecordingInRange
        }

        EKLog.info(
            .processing,
            "开始导出任务",
            meta: "title=\(request.title), fmt=\(request.format.rawValue), dst=\(request.destination.rawValue), trim=\(request.removeSilence), enh=\(request.enhanceSpeech), segs=\(overlapping.count)"
        )

        let exportID = UUID()
        let fileName = makeExportFileName(title: request.title, format: request.format, id: exportID)
        let shouldPersistInApp = (request.destination == .appLibrary) || request.alsoSaveToAppLibrary
        let finalURL: URL = shouldPersistInApp
            ? StoragePaths.exportURL(for: fileName)
            : StoragePaths.tempDirectory.appendingPathComponent(fileName)

        progress?(0.05, "正在准备跨切片拼接…")

        // 1. 先跨切片拼接并精准裁切为临时 M4A，同时记录真实墙钟时间映射表
        let composedM4A = StoragePaths.uniqueTempURL(prefix: "composed", fileExtension: "m4a")
        defer { try? FileManager.default.removeItem(at: composedM4A) }

        let composed = try await composeRange(
            segments: overlapping,
            startDate: request.startDate,
            endDate: request.endDate,
            outputURL: composedM4A
        )

        var workingAudioURL = composedM4A
        var effectiveDuration = composed.duration
        var timelineMap = composed.timelineMap
        var silenceRemovedSeconds: TimeInterval = 0

        // 2. 如需消除空白无说话部分，优先在增强/转码/转文字前执行，大幅缩小体积并提速转写
        var trimmedTempURL: URL?
        defer {
            if let trimmedTempURL {
                try? FileManager.default.removeItem(at: trimmedTempURL)
            }
        }

        if request.removeSilence {
            let tempTrimmed = StoragePaths.uniqueTempURL(prefix: "trimmed", fileExtension: "m4a")
            trimmedTempURL = tempTrimmed
            progress?(0.26, "正在检测并消除空白无说话部分…")
            let trimResult = try await silenceTrimmer.trimSilence(
                inputURL: composedM4A,
                outputURL: tempTrimmed,
                options: request.silenceTrimOptions
            ) { subProgress in
                progress?(0.26 + subProgress * 0.14, "正在消除空白无说话部分…")
            }
            guard trimResult.hasSpeech, let outputTrimmed = trimResult.outputURL else {
                throw ExportError.allSilenceRemoved
            }
            workingAudioURL = outputTrimmed
            effectiveDuration = trimResult.analysis.keptDuration
            silenceRemovedSeconds = trimResult.analysis.removedDuration
            if trimResult.wasTrimmed {
                timelineMap = timelineMap.projected(through: trimResult.analysis.speechIntervals)
            }
        }

        progress?(0.40, "拼接完成，正在处理…")

        // 3. 如需离线语音增强，执行 SpeechIsolationPipeline
        var enhancedTempURL: URL?
        defer {
            if let enhancedTempURL {
                try? FileManager.default.removeItem(at: enhancedTempURL)
            }
        }

        if request.enhanceSpeech {
            let tempEnhanced = StoragePaths.uniqueTempURL(prefix: "enh", fileExtension: "m4a")
            enhancedTempURL = tempEnhanced
            let pipeline = SpeechIsolationPipeline.makeDefault()
            progress?(0.42, "正在执行离线人声增强…")
            workingAudioURL = try await pipeline.processor.enhanceSpeech(
                inputURL: workingAudioURL,
                outputURL: tempEnhanced
            ) { subProgress in
                progress?(0.42 + subProgress * 0.20, "正在执行离线人声增强…")
            }
        }

        // 4. 按目标格式输出
        var generatedText: String?
        let fm = FileManager.default
        if fm.fileExists(atPath: finalURL.path) {
            try? fm.removeItem(at: finalURL)
        }

        switch request.format {
        case .m4a:
            progress?(0.80, "正在封装 M4A 文件…")
            try fm.copyItem(at: workingAudioURL, to: finalURL)
            StoragePaths.applyBackgroundWritableProtection(to: finalURL)

        case .mp3:
            progress?(0.65, "正在离线编码 MP3…")
            _ = try await mp3Encoder.encodeToMP3(
                sourceURL: workingAudioURL,
                destinationURL: finalURL,
                sampleRate: request.targetSampleRate,
                bitrateKbps: max(32, request.targetBitRate / 1000)
            ) { subProgress in
                progress?(0.65 + subProgress * 0.30, "正在离线编码 MP3…")
            }

        case .markdown, .txt:
            progress?(0.62, "正在进行设备端离线语音转文字…")
            let transcriptSegments = try await transcriber.transcribe(
                audioURL: workingAudioURL,
                startDate: request.startDate,
                localeID: request.localeID,
                timelineMap: timelineMap
            ) { subProgress in
                progress?(0.62 + subProgress * 0.33, "离线转文字中 (\(Int(subProgress * 100))%)…")
            }

            let bookmarks = (try? await store.fetchBookmarks(overlapping: request.startDate, end: request.endDate)) ?? []
            let text = Self.formatTranscript(
                title: request.title,
                startDate: request.startDate,
                endDate: request.endDate,
                duration: effectiveDuration,
                segments: transcriptSegments,
                bookmarks: bookmarks,
                format: request.format,
                includeAIPromptHeader: request.includeAIPromptHeader,
                aiPromptText: request.aiPromptText
            )
            generatedText = text
            try text.write(to: finalURL, atomically: true, encoding: .utf8)
            StoragePaths.applyBackgroundWritableProtection(to: finalURL)
        }

        let fileSize = StoragePaths.fileSizeBytes(at: finalURL)
        var savedSnapshot: ExportedItemSnapshot?
        if shouldPersistInApp {
            savedSnapshot = try? await store.insertExportedItem(
                id: exportID,
                title: request.title,
                fileName: fileName,
                format: request.format,
                fileSize: fileSize,
                sourceStartDate: request.startDate,
                sourceEndDate: request.endDate,
                duration: effectiveDuration,
                enhancedSpeech: request.enhanceSpeech,
                destination: request.destination
            )
        }

        EKLog.info(.processing, "导出任务完成", meta: "file=\(fileName), size=\(fileSize), dur=\(String(format: "%.1f", effectiveDuration))s, savedInApp=\(shouldPersistInApp)")
        progress?(1.0, "导出完成")
        return ExportResult(
            id: exportID,
            fileURL: finalURL,
            fileName: fileName,
            format: request.format,
            fileSize: fileSize,
            duration: effectiveDuration,
            silenceRemovedSeconds: silenceRemovedSeconds,
            savedItem: savedSnapshot,
            generatedText: generatedText
        )
    }

    // MARK: - 导出前空白检测与试听辅助

    func previewAnalyzeSilence(
        segments: [SegmentSnapshot],
        startDate: Date,
        endDate: Date,
        options: SilenceTrimOptions
    ) async throws -> SilenceAnalysisResult {
        let tempM4A = StoragePaths.uniqueTempURL(prefix: "sil_check", fileExtension: "m4a")
        defer { try? FileManager.default.removeItem(at: tempM4A) }
        _ = try await composeRange(
            segments: segments,
            startDate: startDate,
            endDate: endDate,
            outputURL: tempM4A
        )
        return try await silenceTrimmer.analyze(url: tempM4A, options: options)
    }

    func composeRangeRemovingSilence(
        segments: [SegmentSnapshot],
        startDate: Date,
        endDate: Date,
        options: SilenceTrimOptions,
        outputURL: URL
    ) async throws -> SilenceTrimResult {
        let tempM4A = StoragePaths.uniqueTempURL(prefix: "sil_preview_src", fileExtension: "m4a")
        defer { try? FileManager.default.removeItem(at: tempM4A) }
        _ = try await composeRange(
            segments: segments,
            startDate: startDate,
            endDate: endDate,
            outputURL: tempM4A
        )
        return try await silenceTrimmer.trimSilence(
            inputURL: tempM4A,
            outputURL: outputURL,
            options: options
        )
    }

    // MARK: - AVMutableComposition 跨切片精确拼接

    /// 将跨越任意多个 30 分钟切片的 `[startDate, endDate]` 拼接为单一 `.m4a` 文件，
    /// 并返回总时长与墙钟时间映射表（自动兼容已预去静音的压缩切片）。
    func composeRange(
        segments: [SegmentSnapshot],
        startDate: Date,
        endDate: Date,
        outputURL: URL
    ) async throws -> (duration: TimeInterval, timelineMap: AudioTimelineMap) {
        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw ExportError.compositionFailed("无法创建音轨")
        }

        var cursor = CMTime.zero
        var insertedCount = 0
        var timelinePieces: [TimelinePiece] = []

        for segment in segments {
            let localURL = try await cloudSync.ensureLocalFileAvailable(for: segment)
            let asset = AVURLAsset(url: localURL)
            guard let sourceTrack = try? await asset.loadTracks(withMediaType: .audio).first,
                  let assetDuration = try? await asset.load(.duration),
                  assetDuration.seconds > 0.05 else {
                continue
            }

            // 计算本切片在用户选区内的墙钟交集
            let overlapStart = max(startDate, segment.startDate)
            let overlapEnd = min(endDate, segment.endDate)
            let wallSpan = max(0.05, segment.endDate.timeIntervalSince(segment.startDate))
            let rawStartOffset = max(0, overlapStart.timeIntervalSince(segment.startDate))
            let rawDuration = max(0, overlapEnd.timeIntervalSince(overlapStart))
            guard rawDuration > 0.05 else { continue }

            // 兼容已预去静音切片：若物理音频显著短于墙钟跨度，按比例映射偏移与时长，避免报错 noRecordingInRange
            let isPreTrimmed = (wallSpan - assetDuration.seconds) > 1.5
            let scale = isPreTrimmed ? (assetDuration.seconds / wallSpan) : 1.0
            let mappedStart = rawStartOffset * scale
            let mappedDuration = rawDuration * scale

            let clampedStart = min(mappedStart, max(0, assetDuration.seconds - 0.05))
            let clampedDuration = min(mappedDuration, assetDuration.seconds - clampedStart)
            guard clampedDuration > 0.05 else { continue }

            let timeRange = CMTimeRange(
                start: CMTime(seconds: clampedStart, preferredTimescale: 600),
                duration: CMTime(seconds: clampedDuration, preferredTimescale: 600)
            )
            try track.insertTimeRange(timeRange, of: sourceTrack, at: cursor)

            let pieceStartSec = cursor.seconds
            let pieceEndSec = pieceStartSec + timeRange.duration.seconds
            timelinePieces.append(TimelinePiece(
                audioStart: pieceStartSec,
                audioEnd: pieceEndSec,
                wallClockStart: overlapStart,
                wallClockEnd: overlapEnd
            ))

            cursor = CMTimeAdd(cursor, timeRange.duration)
            insertedCount += 1
        }

        guard insertedCount > 0, cursor.seconds > 0.05 else {
            throw ExportError.noRecordingInRange
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        guard let exportSession = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetAppleM4A
        ) else {
            throw ExportError.exportFailed("无法创建 AVAssetExportSession")
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a
        exportSession.shouldOptimizeForNetworkUse = true

        await exportSession.export()
        if let error = exportSession.error {
            throw ExportError.exportFailed(error.localizedDescription)
        }
        guard exportSession.status == .completed else {
            throw ExportError.exportFailed("导出状态异常：\(exportSession.status.rawValue)")
        }

        StoragePaths.applyBackgroundWritableProtection(to: outputURL)
        return (cursor.seconds, AudioTimelineMap(pieces: timelinePieces))
    }

    // MARK: - 文本格式化（适配 DeepSeek / 豆包 / 元宝 / Gemini）

    private static func formatTranscript(
        title: String,
        startDate: Date,
        endDate: Date,
        duration: TimeInterval,
        segments: [TranscriptSegment],
        bookmarks: [BookmarkSnapshot],
        format: ExportFormat,
        includeAIPromptHeader: Bool,
        aiPromptText: String
    ) -> String {
        let dateString = Formatters.dateYMD.string(from: startDate)
        let rangeString = "\(Formatters.timeHMS.string(from: startDate)) – \(Formatters.timeHMS.string(from: endDate))"
        let durationString = formatDuration(duration)

        var lines: [String] = []

        if format == .markdown {
            lines.append("# \(title)")
            lines.append("")
            lines.append("- **录制日期**：\(dateString)")
            lines.append("- **时间范围**：\(rangeString)")
            lines.append("- **有效时长**：\(durationString)")
            lines.append("- **转写引擎**：Apple 设备端离线语音识别")
            lines.append("")

            if includeAIPromptHeader, !aiPromptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                lines.append("## AI 总结指令（可直接复制给 DeepSeek / 豆包 / 元宝 / Gemini）")
                lines.append("")
                lines.append("> " + aiPromptText.replacingOccurrences(of: "\n", with: "\n> "))
                lines.append("")
            }

            if !bookmarks.isEmpty {
                lines.append("## 重点时间点书签")
                lines.append("")
                for bm in bookmarks {
                    lines.append("- [\(Formatters.timeHMS.string(from: bm.timestamp))] \(bm.label)")
                }
                lines.append("")
            }

            lines.append("## 带时间戳逐字稿")
            lines.append("")
        } else {
            lines.append("\(title)")
            lines.append("日期：\(dateString)  时间：\(rangeString)  时长：\(durationString)")
            lines.append(String(repeating: "-", count: 40))
            if !bookmarks.isEmpty {
                lines.append("重点书签：")
                for bm in bookmarks {
                    lines.append("  * [\(Formatters.timeHMS.string(from: bm.timestamp))] \(bm.label)")
                }
                lines.append(String(repeating: "-", count: 40))
            }
            lines.append("")
        }

        if segments.isEmpty {
            lines.append("（该时间段内未识别到清晰人声内容）")
        } else {
            for seg in segments {
                let ts = Formatters.timeHMS.string(from: seg.wallClockDate)
                lines.append("[\(ts)] \(seg.text)")
            }
        }

        lines.append("")
        return lines.joined(separator: "\n")
    }

    private func makeExportFileName(title: String, format: ExportFormat, id: UUID) -> String {
        let forbidden = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let sanitized = title
            .components(separatedBy: forbidden)
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = sanitized.isEmpty ? "EchoKeep_Export" : String(sanitized.prefix(40))
        let shortID = String(id.uuidString.prefix(4))
        return "\(base)_\(shortID).\(format.fileExtension)"
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d小时%02d分%02d秒", h, m, s)
        }
        return String(format: "%02d分%02d秒", m, s)
    }
}
