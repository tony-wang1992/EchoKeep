<div align="center">

<img src="docs/assets/AppIcon.png" width="112" height="112" alt="EchoKeep AppIcon" />

# EchoKeep

**极低功耗 · 极低内存 · 全天候后台 iOS 录音工具（SwiftUI + SwiftData + Actor）**

面向**个人自签安装长期日常使用**（不上架 App Store），支持智能「仅保留说话片段 · 消除空白静音」、通话打断四重自动恢复、音乐共存、iCloud 容错降级与主流 AI 工具一键导出。

[![Version](https://img.shields.io/badge/version-v1.1.0--dev-3ddaa0?style=flat-square)](CHANGELOG.md)
[![Platform](https://img.shields.io/badge/iOS-17.0%2B-007aff?style=flat-square)](https://github.com/tony-wang1992/EchoKeep)
[![Swift](https://img.shields.io/badge/Swift-5.9%2B-f05138?style=flat-square)](https://swift.org)
[![Build](https://github.com/tony-wang1992/EchoKeep/actions/workflows/build-ipa.yml/badge.svg)](https://github.com/tony-wang1992/EchoKeep/actions/workflows/build-ipa.yml)
[![License](https://img.shields.io/badge/license-MIT-blue?style=flat-square)](LICENSE)

[**🌐 在线网页交互预览**](https://tony-wang1992.github.io/EchoKeep/) · [**⬇ 下载 v1.0.1 IPA**](https://github.com/tony-wang1992/EchoKeep/releases/latest/download/EchoKeep-v1.0.1.ipa) · [**📋 更新日志**](CHANGELOG.md) · [**🛠 自签与测试指南**](docs/SIDELOAD_AND_TEST_GUIDE.md)

</div>

---

## 核心优先级

> **稳定性与不丢录音 > 极致省电与低发热 > 极低内存防 Jetsam > 通话打断后自动无缝恢复 > 灵活导出与主流 AI 工具兼容**

## ✨ 下载最新预构建版本（v1.0.1）

> 源码已升级至 **v1.1.0**（新增极低功耗运行诊断与日志系统、多处关键稳定性修复、`AudioTimelineMap` 精准时间映射、回放倍速与进度拖动等，详见 [更新日志](CHANGELOG.md)）。以下为当前已发布的最新预构建 Release 包：

| 文件 | 说明 | 大小 | SHA-256 |
|---|---|---|---|
| [**EchoKeep-v1.0.1.ipa**](https://github.com/tony-wang1992/EchoKeep/releases/latest/download/EchoKeep-v1.0.1.ipa) | 未签名 `arm64` IPA（iOS 17.0+，内置 LAME 与 AppIcon） | `1.86 MB` | `ce0d6316c93aaa534bdfa3bfbee1c896b9bb630b8321c2feef4ee4fdf14a808c` |
| [**SHA256SUMS.txt**](https://github.com/tony-wang1992/EchoKeep/releases/latest/download/SHA256SUMS.txt) | 官方校验文件 | — | — |
| [**源码 ZIP**](https://github.com/tony-wang1992/EchoKeep/archive/refs/tags/v1.0.1.zip) | 完整 SwiftUI + XcodeGen 工程源码 | — | — |

## 🌟 核心特性一览

### 1. 智能「仅保留说话片段 · 消除空白静音」（v1.0.1 新增）
- **录制前可选开关**：录制页可提前开启「仅保留说话片段（自动删除空白）」，录制期仍维持纯硬件 AAC 零发热；每段切片封存时离线剔除空白无说话部分，**纯空白切片直接删除且不上传云端**。
- **导出前编辑与预览**：时间轴页提供「导出前消除空白无说话部分」开关、「检测空白」按钮与实时统计（原时长 → 保留说话时长、切除空白时长及节省百分比）；开启后点击「试听」可直接听剪辑后的效果。
- **3 档灵敏度预设**：`高灵敏 (-44 dB)` / `标准推荐 (-38 dB)` / `严格去空 (-32 dB)`，采用 **O(1) 内存 97 桶直方图** 自适应环境底噪门限。
- **导出前置加速**：导出时在人声增强、MP3 编码与离线转文字前优先切除空白，大幅缩小文件体积并提速转写。

### 2. 极低内存与防 Jetsam 常驻优化（v1.0.1 强化）
- `SilenceTrimmerService` / `WaveformCacheManager` / `MP3EncoderService` 全部采用 **零拷贝 `CMBlockBufferGetDataPointer`**（非连续缓冲仅复用单一暂存缓冲）+ 逐帧 **`autoreleasepool`**。
- `WaveformCacheManager` 采用确定性 **LRU 缓存（上限 16 条）**，`scenePhase` 进入后台或收到 `didReceiveMemoryWarningNotification` 时**立即释放波形内存缓存与过期临时文件**。
- 离开时间轴页或切换日期即释放非当天波形数据（磁盘 `.wf` 缓存仍在，返回毫秒级恢复）。
- `ExportFileDocument` 改为延迟读盘（`options: []`），避免 `.fileExporter` 将 45 MB 音频一次性载入 RAM。

### 3. 极低功耗全天候后台录音引擎
- **硬件 AAC 直写**：全程使用 `AVAudioRecorder` 硬件编码写入 `.m4a`（默认 `16000 Hz` / 单声道 / `24–32 kbps` / `.medium`，约 `11–14 MB/小时`），严禁后台常驻 PCM 回调或实时 DSP。
- **后台零 UI 开销**：监听 `scenePhase` 与当前 Tab，进入后台或离开录制页立即停止分贝采样（`isMeteringEnabled = false`）与计时刷新。
- **无缝切片防丢**：单次 `DispatchSourceTimer`（`leeway: 2s`）按 15/30/60 分钟切分独立 `.m4a`；内置麦克风「先启新、后停旧」零缝交接；全目录与文件显式应用 `.completeUntilFirstUserAuthentication` 锁屏可写保护。

### 4. 通话与第三方 App 打断四重自动恢复
1. `AVAudioSession.interruptionNotification`：`.ended` **不依赖 `shouldResume`**，强制 `[0.5, 1.5, 3, 5, 10, 20, 30]s` 退避重连。
2. `CXCallObserver`（CallKit 只读监听）：所有通话 `hasEnded == true` 后主动延迟 1s 触发重连。
3. `AVAudioSession.routeChangeNotification`：蓝牙耳机 / CarPlay / 外放平滑切换与静默断录自愈。
4. `AVAudioSession.mediaServicesWereResetNotification`：系统底层媒体服务重启时自动重建会话与录音器。

### 5. 音乐共存、iCloud 容错与 AI 友好导出
- **音乐播放共存**：`.playAndRecord` + `[.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP, .defaultToSpeaker]` 不打断 Apple Music / 网易云 / QQ 音乐。
- **离线语音增强与 CoreML 插槽**：`SoundAnalysis` 音乐打标 + `AVAudioEngine` 离线带通滤波（100Hz–4000Hz）与动态降噪；预留 `CoreMLSpeechSeparator` 深度学习人声分离模型插槽。
- **双模式 iCloud 容错**：付费开发者账号自动同步至 `iCloud Drive/Documents/Recordings/YYYY-MM-DD/`；免费 7 天自签无 iCloud 权限时自动优雅降级纯本地（不启动 `NWPathMonitor`，不崩溃不阻塞）。
- **跨切片无缝拼接与 AI 导出**：`AVMutableComposition` 输出 **M4A / MP3（LAME） / AI 总结稿 `.md` / 纯文本 `.txt`**；超过 50 MB 自动按 45 MB 分段提示；离线转文字强制 `requiresOnDeviceRecognition = true`，自动 50 秒切片绕过苹果 1 分钟限制。

### 6. 运行诊断与日志系统（v1.1.0 新增）
- **极低功耗合并落盘**：`DiagnosticLogger` 采用 250 条内存环形缓冲 + 3 秒延迟批量写入 + 512 KB 双文件轮转（总占用 ≤ 1 MB），同步桥接系统 `os.Logger`。
- **一键健康自检与报告导出**：检查麦克风、离线语言包、数据库状态、剩余空间、音频会话与扩展模块，支持按级别/分类/关键词筛选并一键导出完整 `.log` 诊断报告。
- **体验增强**：时间轴试听与已导出回放支持进度拖动与 `1.0x–2.0x` 倍速；离线转文字自动按自然停顿分句并附带选段书签；支持超过 50 MB 多文件一次保存到「文件/iCloud 云盘」。

## 📦 安装方式

- **SideStore / AltStore（推荐免费自签）**：下载 `EchoKeep-v1.0.1.ipa` 后导入签名安装，默认纯本地模式无报错。
- **TrollStore**：直接安装永久有效。
- **Xcode 源码自签**：
  ```bash
  brew install xcodegen
  git clone https://github.com/tony-wang1992/EchoKeep.git
  cd EchoKeep
  xcodegen generate
  open EchoKeep.xcodeproj
  ```
  - 免费 7 天自签：使用默认 `EchoKeep` Scheme（无需勾选 iCloud）。
  - 付费开发者账号开启 iCloud 自动同步：切换至 `EchoKeep-iCloud` Scheme 并勾选 **iCloud Documents**。

## 🗂 工程结构

```text
EchoKeep/
├── project.yml                           # XcodeGen 工程描述（v1.0.1, Release / Release-iCloud）
├── .github/
│   ├── workflows/build-ipa.yml           # macOS-15 自动编译未签名 IPA 工作流
│   └── ISSUE_TEMPLATE/                   # Bug / Feature 标准模板
├── Resources/
│   ├── Info.plist                        # UIBackgroundModes=audio 与权限描述
│   ├── EchoKeep.entitlements             # 免费 7 天自签默认配置
│   ├── EchoKeep-iCloud.entitlements      # 付费账号 iCloud 同步配置
│   └── Assets.xcassets/                  # AppIcon & AccentColor
├── Sources/
│   ├── App/                              # App 入口、Tab 框架、低功耗/低内存门控协调器
│   ├── Models/                           # AppSettings、SwiftData 模型与 @ModelActor 存储层
│   ├── Audio/                            # AudioSession、硬件 AAC 录音引擎、四重打断恢复
│   ├── Storage/                          # 文件保护路径、iCloud 双模式同步、LRU 波形缓存
│   ├── Processing/                       # SilenceTrimmerService、人声增强、CoreML 插槽、LAME MP3、离线转文字、ExportEngine
│   └── Views/                            # 录制 / 时间轴 / 已导出 / 设置 4-Tab 页面
└── docs/
    ├── index.html                        # GitHub Pages 交互式网页预览与下载站
    ├── assets/AppIcon.png                # 高清图标资源
    ├── ARCHITECTURE.md                   # 并发、低功耗与防 Jetsam 内存架构说明
    ├── COREML_SEPARATION_GUIDE.md        # CoreML 深度人声分离接入指南
    └── SIDELOAD_AND_TEST_GUIDE.md        # 自签与真机 9 项验证矩阵
```

## 📄 开源协议

基于 [MIT License](LICENSE) 开源。
