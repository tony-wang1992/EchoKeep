import AVFoundation
import Foundation

/// 轻量波形峰值计算与磁盘缓存管理器。
///
/// 使用 `AVAssetReader` 以 16-bit PCM 流式读取并降采样为紧凑峰值数组（约 2 秒一个柱体，
/// 单个 30 分钟切片仅 ~900 个 Float = 3.6 KB），二进制落盘至 `Caches/Waveforms/`，
/// 确保时间轴反复打开时零重复解码、零额外耗电。
actor WaveformCacheManager {
    private var memoryCache: [UUID: [Float]] = [:]
    private var lruOrder: [UUID] = []
    /// 限制最多在内存中保留 16 个切片波形（总计 < 80 KB），后台或内存警告时立即清空。
    private let maxMemoryEntries = 16

    func peaks(for segment: SegmentSnapshot, localURL: URL) async -> [Float] {
        if let cached = memoryCache[segment.id] {
            touchLRU(segment.id)
            return cached
        }

        let cacheURL = StoragePaths.waveformCacheURL(for: segment.id)
        if let diskPeaks = loadFromDisk(url: cacheURL), !diskPeaks.isEmpty {
            storeInMemory(id: segment.id, peaks: diskPeaks)
            return diskPeaks
        }

        let computed = await computePeaks(from: localURL, estimatedDuration: segment.duration)
        if !computed.isEmpty {
            saveToDisk(peaks: computed, url: cacheURL)
            storeInMemory(id: segment.id, peaks: computed)
        }
        return computed
    }

    func invalidateMemoryCache() {
        memoryCache.removeAll()
        lruOrder.removeAll()
    }

    // MARK: - 内部实现

    private func touchLRU(_ id: UUID) {
        if let idx = lruOrder.firstIndex(of: id) {
            lruOrder.remove(at: idx)
        }
        lruOrder.append(id)
    }

    private func storeInMemory(id: UUID, peaks: [Float]) {
        if memoryCache[id] == nil, memoryCache.count >= maxMemoryEntries, !lruOrder.isEmpty {
            let evicted = lruOrder.removeFirst()
            memoryCache.removeValue(forKey: evicted)
        }
        memoryCache[id] = peaks
        touchLRU(id)
    }

    private func computePeaks(from url: URL, estimatedDuration: TimeInterval) async -> [Float] {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else {
            return []
        }

        let durationSeconds = (try? await asset.load(.duration).seconds) ?? estimatedDuration
        let safeDuration = max(1, durationSeconds.isFinite ? durationSeconds : estimatedDuration)
        let targetBuckets = min(1800, max(60, Int(safeDuration / 2.0)))

        let reader: AVAssetReader
        do {
            reader = try AVAssetReader(asset: asset)
        } catch {
            return []
        }

        let outputSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: 8000 // 低采样率快速包络提取，极大节省解码 CPU
        ]

        let output = AVAssetReaderTrackOutput(track: track, outputSettings: outputSettings)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        let totalExpectedSamples = max(1, Int(safeDuration * 8000.0))
        let samplesPerBucket = max(1, totalExpectedSamples / targetBuckets)

        var peaks = [Float]()
        peaks.reserveCapacity(targetBuckets)
        var currentMax: Int16 = 0
        var countInBucket = 0
        let scale: Float = 1.0 / Float(Int16.max)
        var scratchBuffer: [UInt8] = []

        while reader.status == .reading {
            let shouldContinue = autoreleasepool { () -> Bool in
                guard let sampleBuffer = output.copyNextSampleBuffer() else {
                    return false
                }
                guard let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else {
                    return true
                }
                let byteLength = CMBlockBufferGetDataLength(blockBuffer)
                let sampleCount = byteLength / MemoryLayout<Int16>.size
                guard sampleCount > 0 else { return true }

                func scan(from basePointer: UnsafePointer<Int8>, byteLength: Int) {
                    let count = byteLength / MemoryLayout<Int16>.size
                    basePointer.withMemoryRebound(to: Int16.self, capacity: count) { samples in
                        // 每 4 个样本跳采一次（等效 2kHz 包络），对肉眼波形完全等价但快 4 倍
                        var idx = 0
                        while idx < count {
                            let s = samples[idx]
                            let absVal = s == Int16.min ? Int16.max : abs(s)
                            if absVal > currentMax { currentMax = absVal }
                            countInBucket += 4
                            if countInBucket >= samplesPerBucket {
                                peaks.append(min(1.0, Float(currentMax) * scale))
                                currentMax = 0
                                countInBucket = 0
                            }
                            idx += 4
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
                if ptrStatus == kCMBlockBufferNoErr, let dataPointer, lengthAtOffset == byteLength {
                    scan(from: dataPointer, byteLength: byteLength)
                } else {
                    if scratchBuffer.count < byteLength {
                        scratchBuffer = [UInt8](repeating: 0, count: byteLength)
                    }
                    let status = scratchBuffer.withUnsafeMutableBytes { dst -> OSStatus in
                        guard let base = dst.baseAddress else { return -1 }
                        return CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: byteLength, destination: base)
                    }
                    if status == kCMBlockBufferNoErr {
                        scratchBuffer.withUnsafeBytes { ptr in
                            guard let base = ptr.bindMemory(to: Int8.self).baseAddress else { return }
                            scan(from: base, byteLength: byteLength)
                        }
                    }
                }
                return true
            }
            if !shouldContinue { break }
        }

        if countInBucket > 0 {
            peaks.append(min(1.0, Float(currentMax) * scale))
        }

        // 归一化抬升低音量语音可读性（避免人声波形过于扁平）
        if let globalMax = peaks.max(), globalMax > 0.02 {
            let normFactor = 1.0 / globalMax
            for i in peaks.indices {
                peaks[i] = min(1.0, sqrt(peaks[i] * normFactor))
            }
        }

        return peaks
    }

    private func saveToDisk(peaks: [Float], url: URL) {
        let data = peaks.withUnsafeBytes { Data($0) }
        try? data.write(to: url, options: .atomic)
        StoragePaths.applyBackgroundWritableProtection(to: url)
    }

    private func loadFromDisk(url: URL) -> [Float]? {
        guard let data = try? Data(contentsOf: url),
              data.count >= MemoryLayout<Float>.size,
              data.count % MemoryLayout<Float>.size == 0 else {
            return nil
        }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}
