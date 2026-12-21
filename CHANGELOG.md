# 更新日志（Changelog）

本项目遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/) 语义化版本规范。

## [v1.0.1] - 2026-12-21

### ✨ 新增
- **智能「仅保留说话片段 · 消除空白静音」引擎（`SilenceTrimmerService`）**：
  - 使用 `AVAssetReader` 以 `8 kHz` 单声道流式提取 100ms RMS 能量包络，结合自适应环境底噪门限（第 15 百分位）识别有效说话区间，保留自然停顿 padding。
  - 提供 3 档灵敏度预设：`高灵敏 (-44 dB)` / `标准推荐 (-38 dB)` / `严格去空 (-32 dB)`。
- **录制前可选开关**：录制页新增「仅保留说话片段（自动删除空白）」卡片开关（录制期仍保持纯硬件 AAC 零发热，在切片封存落盘阶段离线切除空白；整段纯静音切片直接删除且不上传 iCloud）。
- **导出前编辑与预览去空白**：
  - 时间轴页新增「导出前消除空白无说话部分」开关、「检测空白」按钮与实时统计（如：原时长 → 保留说话时长、切除空白时长与节省百分比）。
  - 开启去空白时点击「试听」将直接预览切除空白后的音频效果。
  - 导出面板同步支持去空白开关与灵敏度选择，并会在语音增强、MP3 编码、离线转文字之前优先执行去空白，显著缩小体积并提升转写速度。
- **设置页默认策略**：新增「智能去静音（仅保留说话）」分组，支持配置录制与导出的默认行为。
- **开源项目网页预览与规范文档**：新增交互式网页预览与下载页（GitHub Pages）、MIT 协议、`CHANGELOG.md`、`CONTRIBUTING.md` 及 Issue 模板。

### ⚡ 内存与低功耗优化（防 Jetsam 全天候常驻）
- `SilenceTrimmerService`：改用 **97 桶 1 dB 直方图** 实现 `O(1)` 额外内存底噪估计（彻底移除全量数组拷贝排序）；循环内加入 `autoreleasepool` 与零拷贝 `CMBlockBufferGetDataPointer`。
- `WaveformCacheManager`：内存缓存上限从 48 收敛至 **16 条** 并改为确定性 LRU 淘汰；扫描循环加入 `autoreleasepool` 与零拷贝指针读取。
- `MP3EncoderService`：引入 `autoreleasepool`、零拷贝读取及 `ArraySlice` 写入，杜绝循环内临时 `Data` 堆分配。
- `AudioPostProcessor`：`renderOffline` 逐帧包裹 `autoreleasepool`，保证超长音频离线增强内存曲线平滑。
- `ExportFileDocument`：`FileWrapper` 改为延迟加载 `options: []`，避免 `.fileExporter` 一次性将大音频读入 RAM。
- `AppCoordinator` & `RecordingTimelineView`：进入后台或收到 `didReceiveMemoryWarningNotification` 立即清空波形内存缓存与过期临时文件；离开时间轴页或切换日期时立即释放非当前日期波形数据。

---

## [v1.0.0] - 2026-12-21

### ✨ 首次发布
- 极低功耗全天候后台硬件 AAC 录音引擎（`16 kHz` / 单声道 / `24–32 kbps` / `.medium`，`11–14 MB/小时`）。
- 后台零 UI 开销（`scenePhase` 与当前 Tab 双重门控，切后台立即关闭 `isMeteringEnabled` 与采样循环）。
- 15 / 30 / 60 分钟单次 `DispatchSourceTimer` 自动切片防丢机制（内置麦克风零缝重叠交接 + `.completeUntilFirstUserAuthentication` 锁屏可写保护）。
- 通话与第三方 App 打断四重监听与指数退避自动恢复（`interruptionNotification` + `CXCallObserver` + `routeChangeNotification` + `mediaServicesWereResetNotification`）。
- 音乐播放共存（`.mixWithOthers`）、离线 `SoundAnalysis` 音乐打标、`AVAudioEngine` 离线人声增强与 `CoreMLSpeechSeparator` 预留插槽。
- iCloud Ubiquity 双模式容错（付费账号自动同步，免费 7 天自签优雅降级纯本地）。
- `AVMutableComposition` 跨切片无缝拼接导出 M4A / MP3（LAME） / AI 总结稿 `.md` / 纯文本 `.txt`（50 秒自动分段全离线 `SFSpeechRecognizer`）。
- 内置定制高对比波形剪辑风格 AppIcon。
