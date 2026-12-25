import AVFoundation
import Foundation
import Observation

/// 统一的前台音频试听与回放控制器。
///
/// 关键修复与优化：
/// 1. 未处于录音状态时主动切换 `.playback` 会话，解决 iPhone 拨动物理静音键后无声音的问题。
/// 2. 监听 `AVPlayerItemDidPlayToEndTime`，播完自动复位按钮状态，不再卡在“停止”图标。
/// 3. 严格在对应的 `AVPlayer` 实例上移除 `timeObserverToken`，杜绝崩溃与泄漏。
/// 4. 仅在活跃播放期间启用 0.25s 进度刷新；支持拖动进度条与 `1.0x / 1.25x / 1.5x / 2.0x` 倍速切换。
@Observable
@MainActor
final class AudioPlaybackController {
    static let availableRates: [Float] = [1.0, 1.25, 1.5, 2.0]

    var playingItemID: UUID?
    var isPlaying: Bool = false
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
    var playbackRate: Float = 1.0
    var lastError: String?

    private nonisolated(unsafe) var player: AVPlayer?
    private nonisolated(unsafe) var timeObserverToken: Any?
    private nonisolated(unsafe) var endObserverToken: NSObjectProtocol?
    private nonisolated(unsafe) var tempFileURL: URL?
    private var shouldDeleteTempOnStop: Bool = false
    private var isScrubbing: Bool = false

    deinit {
        if let endObserverToken {
            NotificationCenter.default.removeObserver(endObserverToken)
        }
        if let timeObserverToken, let player {
            player.removeTimeObserver(timeObserverToken)
        }
        player?.pause()
        if let tempFileURL {
            try? FileManager.default.removeItem(at: tempFileURL)
        }
    }

    var currentRateLabel: String {
        if playbackRate == floor(playbackRate) {
            return String(format: "%.0fx", playbackRate)
        }
        return String(format: "%.2gx", playbackRate)
    }

    func play(
        url: URL,
        itemID: UUID,
        deleteTempOnStop: Bool = false,
        isRecordingActive: Bool
    ) {
        stop()
        lastError = nil

        guard FileManager.default.fileExists(atPath: url.path) else {
            lastError = "音频文件不存在"
            EKLog.warning(.audio, "尝试播放不存在的文件", meta: url.lastPathComponent)
            return
        }

        if !isRecordingActive {
            try? AudioSessionConfigurator.configureForStandalonePlayback()
        }

        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        self.player = newPlayer
        self.playingItemID = itemID
        self.tempFileURL = deleteTempOnStop ? url : nil
        self.shouldDeleteTempOnStop = deleteTempOnStop
        self.currentTime = 0
        self.duration = 0

        // 异步读取准确音频时长
        Task { [weak self] in
            let asset = AVURLAsset(url: url)
            let secs = (try? await asset.load(.duration).seconds) ?? 0
            if secs.isFinite && secs > 0 {
                await MainActor.run { [weak self] in
                    guard let self, self.playingItemID == itemID else { return }
                    self.duration = secs
                }
            }
        }

        // 仅播放中挂载 0.25s 周期观察器，stop() 时立即移除
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = newPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, !self.isScrubbing else { return }
                let secs = time.seconds
                if secs.isFinite && secs >= 0 {
                    self.currentTime = secs
                }
                if self.duration <= 0,
                   let itemDur = self.player?.currentItem?.duration.seconds,
                   itemDur.isFinite && itemDur > 0 {
                    self.duration = itemDur
                }
            }
        }

        endObserverToken = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playingItemID == itemID else { return }
                self.currentTime = self.duration
                self.isPlaying = false
                self.player?.seek(to: .zero)
                self.currentTime = 0
            }
        }

        newPlayer.play()
        newPlayer.rate = playbackRate
        self.isPlaying = true
        EKLog.debug(.audio, "开始回放音频", meta: "file=\(url.lastPathComponent), rate=\(playbackRate)")
    }

    func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            if duration > 0 && currentTime >= duration - 0.15 {
                player.seek(to: .zero)
                currentTime = 0
            }
            player.play()
            player.rate = playbackRate
            isPlaying = true
        }
    }

    func beginScrubbing() {
        isScrubbing = true
    }

    func seek(to seconds: TimeInterval, resumeAfter: Bool = false) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        currentTime = clamped
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player?.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isScrubbing = false
                if resumeAfter, self.isPlaying {
                    self.player?.rate = self.playbackRate
                }
            }
        }
    }

    func cyclePlaybackRate() {
        let idx = Self.availableRates.firstIndex(of: playbackRate) ?? 0
        let next = Self.availableRates[(idx + 1) % Self.availableRates.count]
        playbackRate = next
        if isPlaying {
            player?.rate = next
        }
    }

    func stop() {
        if let endObserverToken {
            NotificationCenter.default.removeObserver(endObserverToken)
            self.endObserverToken = nil
        }
        if let existingPlayer = player {
            if let token = timeObserverToken {
                existingPlayer.removeTimeObserver(token)
                self.timeObserverToken = nil
            }
            existingPlayer.pause()
            self.player = nil
        } else {
            timeObserverToken = nil
        }

        if shouldDeleteTempOnStop, let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        tempFileURL = nil
        shouldDeleteTempOnStop = false
        playingItemID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        isScrubbing = false
    }
}
