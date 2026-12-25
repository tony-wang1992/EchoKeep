import AVFoundation
import Foundation

/// 单段检测到的有效说话区间（秒偏移）。
struct SpeechInterval: Sendable, Equatable, Hashable {
    let start: TimeInterval
    let end: TimeInterval

    var duration: TimeInterval { max(0, end - start) }
}

/// 空白无说话分析结果。
struct SilenceAnalysisResult: Sendable, Equatable {
    let totalDuration: TimeInterval
    let keptDuration: TimeInterval
    let removedDuration: TimeInterval
    let speechIntervals: [SpeechInterval]

    var hasSpeech: Bool {
        keptDuration > 0.2 && !speechIntervals.isEmpty
    }

    /// 节省的空白时长占比（0.0 ~ 1.0）。
    var savedRatio: Double {
        guard totalDuration > 0 else { return 0 }
        return min(1.0, max(0.0, removedDuration / totalDuration))
    }
}

/// 消除空白后的输出封装。
struct SilenceTrimResult: Sendable, Equatable {
    let hasSpeech: Bool
    let outputURL: URL?
    let analysis: SilenceAnalysisResult
    let wasTrimmed: Bool
}

/// 智能「仅保留说话片段 · 消除空白静音」处理引擎。
///
/// 低功耗设计原则：
/// - **严禁在后台实时录制期间开启 PCM 监听**；
/// - 仅在「切片封存落盘瞬间」或「导出/编辑前按需触发」时，
///   使用 `AVAssetReader` 以 `8 kHz` 单声道 16-bit PCM 流式计算 100ms 窗口 RMS 能量，
///   结合自适应环境底噪门限保留说话片段（含前后自然停顿 padding），
///   并通过 `AVMutableComposition` 无缝拼接为单一 `.m4a` 文件。
actor SilenceTrimmerService {
    /// 静音检测窗口长度（100ms）。
    private let frameDurationSeconds: TimeInterval = 0.1
    /// 分析使用的低采样率（8 kHz 对语音能量包络足够且解码极快）。
    private let analysisSampleRate: Double = 8000.0

    /// 分析音频文件中的有效说话区间，返回保留/切除时长统计。
    func analyze(
        url: URL,
        options: SilenceTrimOptions = .balanced
    ) async throws -> SilenceAnalysisResult {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return SilenceAnalysisResult(totalDuration: 0, keptDuration: 0, removedDuration: 0, speechIntervals: [])
        }

        let loadedDuration = (try? await asset.load(.duration).seconds) ?? 0
        let totalDuration = max(0, loadedDuration.isFinite ? loadedDuration : 0)
        guard totalDuration > 0.2 else {
            return SilenceAnalysisResult(totalDuration: totalDuration, keptDuration: 0, removedDuration: totalDuration, speechIntervals: [])
        }

        let frameDBs = try readFrameEnergiesDB(asset: asset, track: track, estimatedDuration: totalDuration)
        guard !frameDBs.isEmpty else {
            return SilenceAnalysisResult(totalDuration: totalDuration, keptDuration: 0, removedDuration: totalDuration, speechIntervals: [])
        }

        // O(1) 空间复杂度底噪估计：使用 97 桶（-96dB ... 0dB）直方图求第 15 百分位环境底噪，
        // 避免拷贝并排序完整数组，节省峰值内存。
        var histogram = [Int](repeating: 0, count: 97)
        for db in frameDBs {
            let bucket = min(96, max(0, Int((db + 96.0).rounded())))
            histogram[bucket] += 1
        }
        let targetRank = max(1, Int(Double(frameDBs.count) * 0.15))
        var cumulative = 0
        var noiseFloorDB: Float = -60.0
        for bucket in 0...96 {
            cumulative += histogram[bucket]
            if cumulative >= targetRank {
                noiseFloorDB = Float(bucket) - 96.0
                break
            }
        }
        let effectiveThresholdDB = max(
            options.thresholdDB,
            min(noiseFloorDB + 6.0, options.thresholdDB + 8.0)
        )

        // 先筛选出高于门限的原始语音帧
        var rawActive: [SpeechInterval] = []
        var activeStartIndex: Int?
        for (idx, db) in frameDBs.enumerated() {
            if db >= effectiveThresholdDB {
                if activeStartIndex == nil {
                    activeStartIndex = idx
                }
            } else if let startIdx = activeStartIndex {
                let startSec = Double(startIdx) * frameDurationSeconds
                let endSec = min(totalDuration, Double(idx) * frameDurationSeconds)
                rawActive.append(SpeechInterval(start: startSec, end: endSec))
                activeStartIndex = nil
            }
        }
        if let startIdx = activeStartIndex {
            let startSec = Double(startIdx) * frameDurationSeconds
            rawActive.append(SpeechInterval(start: startSec, end: totalDuration))
        }

        guard !rawActive.isEmpty else {
            return SilenceAnalysisResult(
                totalDuration: totalDuration,
                keptDuration: 0,
                removedDuration: totalDuration,
                speechIntervals: []
            )
        }

        // 桥接小于 `minSilenceSeconds` 的自然说话停顿，并过滤过短的突发点击噪音 (< 0.25s)
        var bridged: [SpeechInterval] = [rawActive[0]]
        for interval in rawActive.dropFirst() {
            if let last = bridged.last, (interval.start - last.end) < options.minSilenceSeconds {
                bridged[bridged.count - 1] = SpeechInterval(start: last.start, end: interval.end)
            } else {
                bridged.append(interval)
            }
        }
        let filtered = bridged.filter { $0.duration >= 0.25 }
        guard !filtered.isEmpty else {
            return SilenceAnalysisResult(
                totalDuration: totalDuration,
                keptDuration: 0,
                removedDuration: totalDuration,
                speechIntervals: []
            )
        }

        // 前后各补充自然 padding 并合并重叠区间
        let padded = filtered.map {
            SpeechInterval(
                start: max(0, $0.start - options.paddingSeconds),
                end: min(totalDuration, $0.end + options.paddingSeconds)
            )
        }
        var merged: [SpeechInterval] = [padded[0]]
        for interval in padded.dropFirst() {
            if let last = merged.last, interval.start <= last.end + 0.05 {
                merged[merged.count - 1] = SpeechInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                merged.append(interval)
            }
        }

        let keptDuration = merged.reduce(0.0) { $0 + $1.duration }
        let removedDuration = max(0, totalDuration - keptDuration)

        EKLog.info(
            .processing,
            "静音能量分析完成",
            meta: "dur=\(String(format: "%.1f", totalDuration))s, kept=\(String(format: "%.1f", keptDuration))s, removed=\(String(format: "%.1f", removedDuration))s, floor=\(String(format: "%.1f", noiseFloorDB))dB, thr=\(String(format: "%.1f", effectiveThresholdDB))dB, segs=\(merged.count)"
        )

        return SilenceAnalysisResult(
            totalDuration: totalDuration,
            keptDuration: keptDuration,
            removedDuration: removedDuration,
            speechIntervals: merged
        )
    }

    /// 切除空白无说话区间，仅保留说话片段并输出单一连续 `.m4a` 文件。
    func trimSilence(
        inputURL: URL,
        outputURL: URL,
        options: SilenceTrimOptions = .balanced,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> SilenceTrimResult {
        progress?(0.1)
        let analysis = try await analyze(url: inputURL, options: options)
        progress?(0.45)

        guard analysis.hasSpeech else {
            progress?(1.0)
            return SilenceTrimResult(hasSpeech: false, outputURL: nil, analysis: analysis, wasTrimmed: true)
        }

        let fm = FileManager.default
        if fm.fileExists(atPath: outputURL.path) {
            try? fm.removeItem(at: outputURL)
        }

        // 空白不足 1 秒或占比低于 3%，直接保留原文件避免不必要的重编码
        if analysis.removedDuration < 1.0 || analysis.savedRatio < 0.03 {
            if inputURL.standardizedFileURL != outputURL.standardizedFileURL {
                try fm.copyItem(at: inputURL, to: outputURL)
                StoragePaths.applyBackgroundWritableProtection(to: outputURL)
            }
            progress?(1.0)
            return SilenceTrimResult(hasSpeech: true, outputURL: outputURL, analysis: analysis, wasTrimmed: false)
        }

        try Task.checkCancellation()
        progress?(0.55)

        let asset = AVURLAsset(url: inputURL)
        guard let sourceTrack = try await asset.loadTracks(withMediaType: .audio).first else {
            return SilenceTrimResult(hasSpeech: false, outputURL: nil, analysis: analysis, wasTrimmed: true)
        }
        let assetDuration = (try? await asset.load(.duration)) ?? CMTime(seconds: analysis.totalDuration, preferredTimescale: 600)

        let composition = AVMutableComposition()
        guard let destTrack = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw NSError(
                domain: "EchoKeep.SilenceTrimmer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "无法创建静音裁剪音轨"]
            )
        }

        var cursor = CMTime.zero
        for interval in analysis.speechIntervals {
            let start = max(0, min(interval.start, assetDuration.seconds - 0.05))
            let duration = max(0, min(interval.duration, assetDuration.seconds - start))
            guard duration >= 0.1 else { continue }
            let range = CMTimeRange(
                start: CMTime(seconds: start, preferredTimescale: 600),
                duration: CMTime(seconds: duration, preferredTimescale: 600)
            )
            try destTrack.insertTimeRange(range, of: sourceTrack, at: cursor)
            cursor = CMTimeAdd(cursor, range.duration)
        }

        guard cursor.seconds > 0.1 else {
            progress?(1.0)
            return SilenceTrimResult(hasSpeech: false, outputURL: nil, analysis: analysis, wasTrimmed: true)
        }

        progress?(0.75)
        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetAppleM4A) else {
            throw NSError(
                domain: "EchoKeep.SilenceTrimmer",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "无法创建裁剪导出会话"]
            )
        }
        exportSession.outputURL = outputURL
        exportSession.outputFileType = .m4a
        exportSession.shouldOptimizeForNetworkUse = true
        await exportSession.export()

        if let error = exportSession.error {
            throw error
        }
        guard exportSession.status == .completed else {
            throw NSError(
                domain: "EchoKeep.SilenceTrimmer",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "裁剪导出未完成：\(exportSession.status.rawValue)"]
            )
        }

        StoragePaths.applyBackgroundWritableProtection(to: outputURL)
        progress?(1.0)
        return SilenceTrimResult(hasSpeech: true, outputURL: outputURL, analysis: analysis, wasTrimmed: true)
    }

    // MARK: - 流式 RMS 能量提取

    private func readFrameEnergiesDB(
        asset: AVURLAsset,
        track: AVAssetTrack,
        estimatedDuration: TimeInterval
    ) throws -> [Float] {
        let reader = try AVAssetReader(asset: asset)
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: analysisSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let samplesPerFrame = max(1, Int(analysisSampleRate * frameDurationSeconds))
        var frameDBs: [Float] = []
        frameDBs.reserveCapacity(min(108_000, max(16, Int(estimatedDuration / frameDurationSeconds) + 4)))
        var sumSquares: Double = 0
        var countInFrame = 0
        let invScale = 1.0 / Double(Int16.max)
        // 仅在非连续 CMBlockBuffer 时复用的单一暂存缓冲，避免循环内反复堆分配
        var scratchBuffer: [UInt8] = []

        while reader.status == .reading {
            let shouldContinue = try autoreleasepool { () -> Bool in
                if Task.isCancelled {
                    reader.cancelReading()
                    throw CancellationError()
                }
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    return false
                }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    return true
                }
                let totalLength = CMBlockBufferGetDataLength(blockBuffer)
                guard totalLength >= MemoryLayout<Int16>.size else { return true }

                func accumulateSamples(from basePointer: UnsafePointer<Int8>, byteLength: Int) {
                    let count = byteLength / MemoryLayout<Int16>.size
                    basePointer.withMemoryRebound(to: Int16.self, capacity: count) { samples in
                        for idx in 0..<count {
                            let normalized = Double(samples[idx]) * invScale
                            sumSquares += normalized * normalized
                            countInFrame += 1
                            if countInFrame >= samplesPerFrame {
                                let rms = sqrt(sumSquares / Double(countInFrame))
                                let db = rms > 0.000001 ? Float(20.0 * log10(rms)) : -96.0
                                frameDBs.append(max(-96.0, min(0.0, db)))
                                sumSquares = 0
                                countInFrame = 0
                            }
                        }
                    }
                }

                var lengthAtOffset = 0
                var totalLengthOut = 0
                var dataPointer: UnsafeMutablePointer<Int8>?
                let ptrStatus = CMBlockBufferGetDataPointer(
                    blockBuffer,
                    atOffset: 0,
                    lengthAtOffsetOut: &lengthAtOffset,
                    totalLengthOut: &totalLengthOut,
                    dataPointerOut: &dataPointer
                )
                if ptrStatus == kCMBlockBufferNoErr, let dataPointer, lengthAtOffset == totalLength {
                    // 零拷贝快路径
                    accumulateSamples(from: dataPointer, byteLength: totalLength)
                } else {
                    // 非连续缓冲回退：复用单一 scratchBuffer
                    if scratchBuffer.count < totalLength {
                        scratchBuffer = [UInt8](repeating: 0, count: totalLength)
                    }
                    let copyStatus = scratchBuffer.withUnsafeMutableBytes { dst -> OSStatus in
                        guard let base = dst.baseAddress else { return -1 }
                        return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: totalLength, destination: base)
                    }
                    if copyStatus == kCMBlockBufferNoErr {
                        scratchBuffer.withUnsafeBytes { raw in
                            guard let base = raw.bindMemory(to: Int8.self).baseAddress else { return }
                            accumulateSamples(from: base, byteLength: totalLength)
                        }
                    }
                }
                return true
            }
            if !shouldContinue { break }
        }

        if reader.status == .failed {
            let reason = reader.error?.localizedDescription ?? "AVAssetReader 中途读取失败"
            EKLog.error(.processing, "静音分析读取音频失败，中止裁剪以防截断录音", error: reader.error)
            throw NSError(
                domain: "EchoKeep.SilenceTrimmer",
                code: -4,
                userInfo: [NSLocalizedDescriptionKey: reason]
            )
        }

        if countInFrame > 0 {
            let rms = sqrt(sumSquares / Double(countInFrame))
            let db = rms > 0.000001 ? Float(20.0 * log10(rms)) : -96.0
            frameDBs.append(max(-96.0, min(0.0, db)))
        }

        return frameDBs
    }
}
