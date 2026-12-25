import Foundation

/// 拼接后音频时间偏移与真实墙钟时间之间的单段映射。
struct TimelinePiece: Sendable, Equatable {
    let audioStart: TimeInterval
    let audioEnd: TimeInterval
    let wallClockStart: Date
    let wallClockEnd: Date

    var audioDuration: TimeInterval { max(0, audioEnd - audioStart) }
    var wallDuration: TimeInterval { max(0, wallClockEnd.timeIntervalSince(wallClockStart)) }
}

/// 跨切片、跨中断空窗以及去静音后的真实墙钟时间映射表。
///
/// 解决导出字幕/逐字稿时因中断空窗或消除空白静音而导致的 `[HH:MM:SS]` 时间戳严重偏移问题。
struct AudioTimelineMap: Sendable, Equatable {
    let pieces: [TimelinePiece]

    static let empty = AudioTimelineMap(pieces: [])

    var isEmpty: Bool { pieces.isEmpty }

    /// 根据拼接/裁剪后的音频偏移秒数，反查对应的真实墙钟时间。
    func wallClockDate(forAudioOffset offset: TimeInterval) -> Date {
        guard let first = pieces.first, let last = pieces.last else {
            return Date()
        }
        let clampedOffset = max(0, offset)

        if let match = pieces.first(where: { clampedOffset >= $0.audioStart && clampedOffset <= $0.audioEnd }) {
            let ratio = match.audioDuration > 0.0001
                ? min(1.0, max(0.0, (clampedOffset - match.audioStart) / match.audioDuration))
                : 0.0
            return match.wallClockStart.addingTimeInterval(match.wallDuration * ratio)
        }

        if clampedOffset < first.audioStart {
            return first.wallClockStart
        }

        // 落在两段之间或末尾时取最近的前一段终点
        if let previous = pieces.last(where: { $0.audioEnd <= clampedOffset }) {
            return previous.wallClockEnd
        }

        return last.wallClockEnd
    }

    /// 将当前映射表投影经过 `SilenceTrimmerService` 保留下来的说话区间，生成去静音后的新映射表。
    func projected(through keptIntervals: [SpeechInterval]) -> AudioTimelineMap {
        guard !pieces.isEmpty, !keptIntervals.isEmpty else { return self }

        var result: [TimelinePiece] = []
        var outCursor: TimeInterval = 0

        for interval in keptIntervals where interval.duration >= 0.1 {
            for piece in pieces {
                let ovStart = max(interval.start, piece.audioStart)
                let ovEnd = min(interval.end, piece.audioEnd)
                let ovDuration = ovEnd - ovStart
                guard ovDuration > 0.001 else { continue }

                let pieceAudioDur = max(0.001, piece.audioDuration)
                let startRatio = (ovStart - piece.audioStart) / pieceAudioDur
                let endRatio = (ovEnd - piece.audioStart) / pieceAudioDur
                let wallStart = piece.wallClockStart.addingTimeInterval(piece.wallDuration * startRatio)
                let wallEnd = piece.wallClockStart.addingTimeInterval(piece.wallDuration * endRatio)

                result.append(TimelinePiece(
                    audioStart: outCursor,
                    audioEnd: outCursor + ovDuration,
                    wallClockStart: wallStart,
                    wallClockEnd: wallEnd
                ))
                outCursor += ovDuration
            }
        }

        return result.isEmpty ? self : AudioTimelineMap(pieces: result)
    }
}
