# EchoKeep — 极低功耗全天候 iOS 后台录音 App

面向**个人自签安装长期日常使用**（不上架 App Store）的 iOS 17.0+ 极低功耗全天候后台录音工具。

核心优先级：
> **稳定性与不丢录音 > 极致省电与低发热 > 通话打断后自动无缝恢复 > 灵活导出与主流 AI 工具兼容**

## 核心特性

- **硬件 AAC 编码直写**：全程使用 `AVAudioRecorder` 硬件编码写入 `.m4a`（默认 `16000 Hz` / 单声道 / `24–32 kbps` / `.medium`，约 `11–14 MB/小时`），严禁后台常驻 PCM 回调或实时 DSP。
- **后台零 UI 开销**：监听 `scenePhase` 与当前 Tab，进入后台或离开录制页立即停止分贝采样（`isMeteringEnabled = false`）与 UI 刷新。
- **无缝自动切片防丢**：单次 `DispatchSourceTimer`（`leeway: 2s`）按 15/30/60 分钟切分保存独立 `.m4a`，内置麦克风采用「先启新、后停旧」零缝交接，所有目录与文件显式应用 `.completeUntilFirstUserAuthentication` 保护属性。
- **四重通话打断自动恢复**：
  1. `AVAudioSession.interruptionNotification`（`.ended` 不依赖 `shouldResume`，强制 `[0.5, 1.5, 3, 5, 10, 20, 30]s` 退避重连）
  2. `CXCallObserver`（CallKit 只读监听，检测到全部通话 `hasEnded == true` 后主动延迟 1s 重连）
  3. `AVAudioSession.routeChangeNotification`（蓝牙耳机 / CarPlay / 外放平滑切换与静默断录自愈）
  4. `AVAudioSession.mediaServicesWereResetNotification`（底层媒体服务重启后自动重建会话与录音器）
- **音乐播放共存 + 离线语音增强**：`.playAndRecord` + `[.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]` 不打断 Apple Music / 网易云 / QQ 音乐；导出时可选原生 `SoundAnalysis` 音乐打标 + `AVAudioEngine` 离线带通滤波（100Hz–4000Hz）与动态降噪，并预留 `CoreMLSpeechSeparator` 模型插槽。
- **iCloud 双模式容错**：付费账号自动同步至 `iCloud Drive/Documents/Recordings/YYYY-MM-DD/`；免费 7 天自签无 iCloud 权限时自动优雅降级为纯本地存储，不崩溃不阻塞。
- **跨切片拼接与 AI 友好导出**：`AVMutableComposition` 精准拼接并裁切为 **M4A / MP3（LAME） / AI 总结稿（.md） / 纯文本（.txt）**；内置超过 50 MB 自动按 45 MB 拆分提示；离线转文字强制 `requiresOnDeviceRecognition = true`，自动按 50 秒切片绕过苹果 1 分钟限制。

## 目录结构

```text
EchoKeep/
├── project.yml                           # XcodeGen 工程描述（含 Release 与 Release-iCloud 配置）
├── .github/workflows/build-ipa.yml       # macOS-15 自动构建未签名 IPA 工作流
├── Resources/
│   ├── Info.plist                        # UIBackgroundModes=audio 与权限描述
│   ├── EchoKeep.entitlements             # 免费 7 天自签默认配置
│   ├── EchoKeep-iCloud.entitlements      # 付费开发者 iCloud 同步配置
│   └── Assets.xcassets/                  # AccentColor / AppIcon
├── Sources/
│   ├── App/
│   │   ├── EchoKeepApp.swift             # SwiftData 容器初始化（cloudKitDatabase: .none）
│   │   ├── AppCoordinator.swift          # 全局状态与后台零 UI 门控
│   │   └── RootTabView.swift             # 4-Tab 主框架
│   ├── Models/
│   │   ├── AppSettings.swift             # 偏好设置与 AI Prompt 模板
│   │   ├── RecordingModels.swift         # SwiftData 模型与 Sendable 快照
│   │   └── RecordingStoreActor.swift     # @ModelActor 并发安全存储层
│   ├── Audio/
│   │   ├── AudioSessionConfigurator.swift
│   │   ├── AudioCaptureEngine.swift
│   │   └── InterruptionRecoveryManager.swift
│   ├── Storage/
│   │   ├── StoragePaths.swift            # 目录与锁屏可写入保护策略
│   │   ├── CloudSyncManager.swift        # iCloud 双模式同步与本地缓存清理
│   │   └── WaveformCacheManager.swift    # 轻量波形包络缓存
│   ├── Processing/
│   │   ├── AudioPostProcessor.swift      # SoundAnalysis + AVAudioEngine 离线增强
│   │   ├── CoreMLSpeechSeparator.swift   # 预留 CoreML 人声分离插槽
│   │   ├── MP3EncoderService.swift       # LAME 流式 PCM->MP3 编码器
│   │   ├── OfflineTranscriber.swift      # 50 秒自动分段离线转文字
│   │   └── ExportEngine.swift            # AVMutableComposition 拼接与导出
│   └── Views/
│       ├── Record/RecordView.swift
│       ├── Timeline/WaveformTimelineView.swift
│       ├── Timeline/TimelineView.swift
│       ├── Timeline/ExportSheetView.swift
│       ├── Exports/ExportsView.swift
│       ├── Exports/TranscriptReaderView.swift
│       ├── Settings/SettingsView.swift
│       ├── Settings/InterruptionLogView.swift
│       └── Shared/{Formatters,ShareSheet,ExportFileDocument}.swift
└── docs/
    ├── ARCHITECTURE.md
    ├── COREML_SEPARATION_GUIDE.md
    └── SIDELOAD_AND_TEST_GUIDE.md
```

## 快速开始

详见 [docs/SIDELOAD_AND_TEST_GUIDE.md](docs/SIDELOAD_AND_TEST_GUIDE.md)。
