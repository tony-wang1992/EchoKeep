# 更新日志（Changelog）

本项目遵循 [Semantic Versioning](https://semver.org/lang/zh-CN/) 语义化版本规范。

## [v1.1.1] - 2026-12-25

### ✨ 新增与优化
- **时间轴「跳转日期」日历录音圆点标识（`RecordingCalendarView`）**：
  - 将原 `DatePicker(.graphical)` 替换为基于原生 `UICalendarView` 的 `DecoratedCalendarView`（`wantsDateDecorations = true`），在所有有录音的日期数字下方显示主题色（`AccentColor`）小圆点。
  - 新增 `RecordedDayKey` 与 `RecordingStoreActor.fetchRecordedDays(activeSegmentID:)`，同步支持当前正在录制中的切片与跨午夜切片标记；仅在打开日历弹窗时按需加载，后台零开销。
  - 底部新增图例（「有录音日期（共 N 天）」与当日状态提示）及**「回到今天」/「最近录音」**快捷跳转按钮；禁止误触取消已选日期并屏蔽未来日期。

## [v1.1.0] - 2026-12-25

### 🛠 关键 BUG 修复
- **消除后台切片轮转死锁风险**：移除 `AudioCaptureEngine.beginBackgroundTaskSafe` 中的 `DispatchQueue.main.sync`，改用原子 `BackgroundTaskHolder.take()` 防止后台任务双重结束竞态。
- **修复自愈后卡在 `.recovering` 状态**：拆分 `onStatusNotice` 与 `onRecoveryNeeded` 回调；当路由切换自检内联续录成功时不再触发退避恢复覆盖 `.recording` 状态，保障后续 30 分钟自动切片定时器正常执行。
- **杜绝切片去静音丢录音风险**：`finalizeSegmentAsync` 改为原子 `FileManager.replaceItemAt`，失败时完整保留原始录音；`SilenceTrimmerService.readFrameEnergiesDB` 新增 `reader.status == .failed` 检查，避免读取错误截断音频。
- **修复 SwiftData 切片写入竞态**：`AudioCaptureEngine` 通过串行 `pendingStoreTask` 严格保证 `insertSegment` 先于 `finalizeSegment` / `deleteSegment` 完成。
- **修复预去静音切片子时段导出失败与时间戳偏移**：新增 `AudioTimelineMap`，支持预去静音压缩切片按比例映射偏移，并在跨中断空窗/消除空白后将逐字稿 `[HH:MM:SS]` 精准映射回真实墙钟时间；同步修正 `estimateSizeBytes` 体积估算。
- **修复超过 50 MB 分段导出丢文件**：新增 `DocumentExportSheet`（`UIDocumentPickerViewController` 多文件导出），确保 `Part1..N` 全部保存到「文件/iCloud 云盘」。
- **修复静音键下试听无声与按钮卡住**：新增 `AudioPlaybackController`，非录音态自动切换 `.playback` 会话并监听 `AVPlayerItemDidPlayToEndTime` 自动复位。
- **修复时间轴切换日期越界、冷启动 iCloud Wi-Fi 误判、下载超时静默返回、LAME 负错误码及 `DateFormatter` 12 小时制问题**。

### ✨ 新增与体验优化
- **极低功耗运行诊断与日志系统（`DiagnosticLogger` + `DiagnosticLogView`）**：
  - 内存环形缓冲（250 条，低内存自动裁剪至 60 条）+ 3 秒合并批量落盘 + 512 KB 自动轮转（总占用 ≤ 1 MB），同步桥接系统 `os.Logger`。
  - 支持一键系统健康自检（麦克风、离线语言包、数据库、可用空间、音频会话、扩展模块）、级别/分类/关键词筛选、复制以及导出完整 `.log` 诊断报告。
  - 启动时检测磁盘可用空间与未闭环历史中断记录；录音引擎在 `< 80 MB` 时自动清理缓存、`< 50 MB` 安全停止并告警。
- **离线转文字自然分句与书签附带**：50 秒识别分片按自然停顿与句末标点自动拆句，导出 Markdown / TXT 时自动附带选段内书签记录。
- **回放倍速与进度拖动**：时间轴试听与「已导出」音频回放均支持拖动进度条与 `1.0x / 1.25x / 1.5x / 2.0x` 倍速切换。
- **时间轴与已导出增强**：显示当前录制中切片的实时状态/时长/大小；新增「近 15/30/60 分钟」快捷选段、书签编辑/删除、已完成切片删除；导出面板新增「同时在『已导出』保留副本」开关；「已导出」与逐字稿阅读器支持关键词搜索、命中筛选与字数统计。
- **CI 自动版本号打包**：`.github/workflows/build-ipa.yml` 动态读取 `CFBundleShortVersionString` 生成对应版本 IPA 与校验文件。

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
