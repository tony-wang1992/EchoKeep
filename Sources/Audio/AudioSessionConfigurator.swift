import AVFoundation
import Foundation

/// `AVAudioSession` 低功耗共存配置器。
///
/// 关键调优：
/// - Category: `.playAndRecord`
/// - Mode: `.default`（**故意不使用 `.voiceChat`**，避免开启软件回声消除/AGC 导致高 CPU 与音乐音质变差）
/// - Options: `[.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]`
///   - 不加 `.duckOthers`，保证 Apple Music / 网易云 / QQ 音乐播放音量不受影响且不被打断。
/// - IO Buffer: `0.05s`（50ms），显著减少硬件中断唤醒次数，降低全天候待机功耗。
/// - 不强制修改 `preferredSampleRate`，防止与其他音乐 App 冲突导致重采样毛刺；
///   硬件编码采样率由 `AVAudioRecorder` 的 settings 独立控制（默认 16000 Hz）。
enum AudioSessionConfigurator {
    static let sessionOptions: AVAudioSession.CategoryOptions = [
        .mixWithOthers,
        .allowBluetooth,
        .allowBluetoothA2DP,
        .defaultToSpeaker
    ]

    /// 请求麦克风权限（iOS 17 API）。
    static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    static var isMicrophonePermissionGranted: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    /// 配置并激活录音音频会话。
    static func configureAndActivate() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: sessionOptions)
            // 50ms IO 缓冲区：在录音无丢帧前提下最大化降低每秒硬件唤醒频率
            try? session.setPreferredIOBufferDuration(0.05)
            try session.setActive(true, options: [])
            EKLog.debug(.audio, "激活录音音频会话", meta: currentSessionDiagnosticsSummary())
        } catch {
            EKLog.error(.audio, "激活录音音频会话失败", error: error)
            throw error
        }
    }

    /// 仅激活现有音频会话（用于打断后退避重连）。
    static func reactivateSession() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            if session.category != .playAndRecord || session.categoryOptions != sessionOptions {
                try session.setCategory(.playAndRecord, mode: .default, options: sessionOptions)
                try? session.setPreferredIOBufferDuration(0.05)
            }
            try session.setActive(true, options: [])
            EKLog.debug(.audio, "重新激活音频会话成功", meta: currentSessionDiagnosticsSummary())
        } catch {
            EKLog.error(.audio, "重新激活音频会话失败", error: error)
            throw error
        }
    }

    /// 配置仅用于前台试听/回放的会话（确保 iPhone 拨动静音键时仍可正常出声）。
    static func configureForStandalonePlayback() throws {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
            EKLog.debug(.audio, "切换至独立回放音频会话", meta: currentSessionDiagnosticsSummary())
        } catch {
            EKLog.error(.audio, "切换独立回放会话失败", error: error)
            throw error
        }
    }

    /// 停止录制时释放会话，并通知其他 App 无需中断。
    static func deactivateGracefully() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: [.notifyOthersOnDeactivation])
            EKLog.debug(.audio, "已优雅释放音频会话")
        } catch {
            EKLog.warning(.audio, "释放音频会话时出现提示", meta: error.localizedDescription)
        }
    }

    /// 返回当前音频会话核心诊断摘要（分类、采样率、缓冲、输入路由）。
    static func currentSessionDiagnosticsSummary() -> String {
        let session = AVAudioSession.sharedInstance()
        let bufferMs = session.ioBufferDuration * 1000.0
        let sampleRate = Int(session.sampleRate.rounded())
        let route = currentInputRouteSummary()
        return "\(session.category.rawValue) · \(sampleRate)Hz · IO \(String(format: "%.0f", bufferMs))ms · \(route)"
    }

    /// 获取当前输入音频路由的可读名称（供 UI 轻量显示）。
    static func currentInputRouteSummary() -> String {
        let route = AVAudioSession.sharedInstance().currentRoute
        if let input = route.inputs.first {
            switch input.portType {
            case .builtInMic:
                return "iPhone 内置麦克风"
            case .bluetoothHFP:
                return "\(input.portName) (蓝牙)"
            case .bluetoothLE:
                return "\(input.portName) (蓝牙 LE)"
            case .headsetMic:
                return "有线耳机麦克风"
            case .carAudio:
                return "CarPlay 车载"
            case .usbAudio:
                return "USB 外接麦克风"
            default:
                return input.portName
            }
        }
        return "默认麦克风"
    }

    /// 检查当前输入是否支持多客户端并发采集（内置麦克风通常支持无缝双开重叠切片）。
    static var isBluetoothSingleClientInput: Bool {
        guard let portType = AVAudioSession.sharedInstance().currentRoute.inputs.first?.portType else {
            return false
        }
        return portType == .bluetoothHFP || portType == .bluetoothLE || portType == .carAudio
    }
}
