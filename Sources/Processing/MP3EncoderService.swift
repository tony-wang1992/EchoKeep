import AVFoundation
import Foundation
#if canImport(LAME)
import LAME
#endif

enum MP3EncoderError: LocalizedError {
    case lamePackageNotLinked
    case initializationFailed
    case noAudioTrack
    case readerFailed(String)
    case writerFailed(String)

    var errorDescription: String? {
        switch self {
        case .lamePackageNotLinked:
            return "当前构建未链接 LAME-xcframework，请使用 M4A 导出或在 Xcode 中添加 Swift Package：https://github.com/BB9z/LAME-xcframework.git"
        case .initializationFailed:
            return "LAME MP3 编码器初始化失败"
        case .noAudioTrack:
            return "源文件中未找到音轨"
        case .readerFailed(let msg):
            return "读取音频 PCM 失败：\(msg)"
        case .writerFailed(let msg):
            return "写入 MP3 文件失败：\(msg)"
        }
    }
}

/// 纯本地流式 PCM -> MP3 编码器封装（基于 `LAME-xcframework`）。
///
/// 内存占用极低（< 1 MB），无论导出 10 分钟还是 10 小时音频都不会 OOM。
actor MP3EncoderService {
    static var isAvailable: Bool {
        #if canImport(LAME)
        return true
        #else
        return false
        #endif
    }

    func encodeToMP3(
        sourceURL: URL,
        destinationURL: URL,
        sampleRate: Int = 16000,
        bitrateKbps: Int = 32,
        progress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> URL {
        #if canImport(LAME)
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            throw MP3EncoderError.noAudioTrack
        }
        let durationSeconds = max(0.1, (try? await asset.load(.duration).seconds) ?? 0.1)

        let reader = try AVAssetReader(asset: asset)
        let pcmSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: Double(sampleRate),
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw MP3EncoderError.readerFailed("无法添加 TrackOutput")
        }
        reader.add(output)
        guard reader.startReading() else {
            throw MP3EncoderError.readerFailed(reader.error?.localizedDescription ?? "startReading 失败")
        }

        guard let lame = lame_init() else {
            throw MP3EncoderError.initializationFailed
        }
        defer { lame_close(lame) }

        lame_set_in_samplerate(lame, Int32(sampleRate))
        lame_set_out_samplerate(lame, Int32(sampleRate))
        lame_set_num_channels(lame, 1)
        lame_set_mode(lame, MONO)
        lame_set_brate(lame, Int32(bitrateKbps))
        lame_set_VBR(lame, vbr_off)
        lame_set_quality(lame, 5) // 质量与速度的最佳平衡点

        guard lame_init_params(lame) >= 0 else {
            EKLog.error(.processing, "LAME 参数初始化失败", meta: "sr=\(sampleRate), br=\(bitrateKbps)")
            throw MP3EncoderError.initializationFailed
        }

        EKLog.info(.processing, "开始 MP3 离线编码", meta: "file=\(destinationURL.lastPathComponent), dur=\(String(format: "%.1f", durationSeconds))s, br=\(bitrateKbps)kbps")

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        fm.createFile(atPath: destinationURL.path, contents: nil)
        guard let fileHandle = try? FileHandle(forWritingTo: destinationURL) else {
            throw MP3EncoderError.writerFailed("无法打开目标文件句柄")
        }
        defer { try? fileHandle.close() }

        let mp3BufferCapacity = 32 * 1024
        var mp3Buffer = [UInt8](repeating: 0, count: mp3BufferCapacity)
        var scratchBuffer: [UInt8] = []
        var processedSamples: Int64 = 0
        let totalSamples = max(1, Int64(durationSeconds * Double(sampleRate)))
        var lastProgress = 0.0

        while reader.status == .reading {
            let shouldContinue = try autoreleasepool { () -> Bool in
                try Task.checkCancellation()
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    return false
                }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return true }
                let byteLength = CMBlockBufferGetDataLength(blockBuffer)
                let sampleCount = byteLength / MemoryLayout<Int16>.size
                guard sampleCount > 0 else { return true }

                let neededCapacity = max(mp3BufferCapacity, Int(1.25 * Double(sampleCount)) + 7200)
                if mp3Buffer.count < neededCapacity {
                    mp3Buffer = [UInt8](repeating: 0, count: neededCapacity)
                }

                func encodeFromPointer(_ base: UnsafePointer<Int8>, sampleCount: Int) -> Int32 {
                    base.withMemoryRebound(to: Int16.self, capacity: sampleCount) { int16Ptr in
                        let mutableBase = UnsafeMutablePointer(mutating: int16Ptr)
                        return mp3Buffer.withUnsafeMutableBytes { outPtr in
                            guard let outBase = outPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                            return lame_encode_buffer(
                                lame,
                                mutableBase,
                                nil,
                                Int32(sampleCount),
                                outBase,
                                Int32(outPtr.count)
                            )
                        }
                    }
                }

                var encodedBytes: Int32 = 0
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
                if ptrStatus == kCMBlockBufferNoErr, let dataPointer, lengthAtOffset == byteLength {
                    encodedBytes = encodeFromPointer(dataPointer, sampleCount: sampleCount)
                } else {
                    if scratchBuffer.count < byteLength {
                        scratchBuffer = [UInt8](repeating: 0, count: byteLength)
                    }
                    let copyStatus = scratchBuffer.withUnsafeMutableBytes { dst -> OSStatus in
                        guard let base = dst.baseAddress else { return -1 }
                        return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: byteLength, destination: base)
                    }
                    if copyStatus == kCMBlockBufferNoErr {
                        encodedBytes = scratchBuffer.withUnsafeBytes { ptr in
                            guard let base = ptr.bindMemory(to: Int8.self).baseAddress else { return 0 }
                            return encodeFromPointer(base, sampleCount: sampleCount)
                        }
                    }
                }

                if encodedBytes < 0 {
                    EKLog.error(.processing, "LAME 编码返回错误码", meta: "code=\(encodedBytes)")
                    throw MP3EncoderError.writerFailed("LAME 编码失败（错误码 \(encodedBytes)）")
                }

                if encodedBytes > 0 {
                    // 零拷贝 ArraySlice 写入，避免每帧分配临时 Data
                    try fileHandle.write(contentsOf: mp3Buffer.prefix(Int(encodedBytes)))
                }

                processedSamples += Int64(sampleCount)
                let ratio = min(0.98, Double(processedSamples) / Double(totalSamples))
                if ratio - lastProgress >= 0.05 {
                    lastProgress = ratio
                    progress?(ratio)
                }
                return true
            }
            if !shouldContinue { break }
        }

        if reader.status == .failed {
            throw MP3EncoderError.readerFailed(reader.error?.localizedDescription ?? "读取中断")
        }

        let flushedBytes: Int32 = mp3Buffer.withUnsafeMutableBytes { outPtr in
            guard let outBase = outPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return lame_encode_flush(lame, outBase, Int32(outPtr.count))
        }
        if flushedBytes < 0 {
            EKLog.error(.processing, "LAME flush 返回错误码", meta: "code=\(flushedBytes)")
            throw MP3EncoderError.writerFailed("LAME 冲刷缓冲失败（错误码 \(flushedBytes)）")
        }
        if flushedBytes > 0 {
            try fileHandle.write(contentsOf: mp3Buffer.prefix(Int(flushedBytes)))
        }

        StoragePaths.applyBackgroundWritableProtection(to: destinationURL)
        EKLog.info(.processing, "MP3 离线编码完成", meta: "file=\(destinationURL.lastPathComponent), size=\(StoragePaths.fileSizeBytes(at: destinationURL))")
        progress?(1.0)
        return destinationURL
        #else
        throw MP3EncoderError.lamePackageNotLinked
        #endif
    }
}
