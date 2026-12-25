# EchoKeep 架构与低功耗设计说明

## 1. 并发边界（MVVM + Actor）

| 层级 | 类型 | 线程/隔离域 | 职责 |
|---|---|---|---|
| 视图层 | SwiftUI Views | `@MainActor` | 展示状态、响应手势、无重计算 |
| 协调层 | `AppCoordinator` | `@MainActor @Observable` | 管理 `scenePhase` 门控、前台 10Hz 分贝采样开关、组装各引擎 |
| 数据层 | `RecordingStoreActor` | `@ModelActor` | 唯一接触 SwiftData `ModelContext` 的入口，对外仅返回 `Sendable` Snapshot 值类型 |
| 音频引擎 | `AudioCaptureEngine` | 专用 `.utility` 串行队列 | `AVAudioRecorder` 硬件编码直写、单次定时器轮转切片 |
| 打断恢复 | `InterruptionRecoveryManager` | `@MainActor` + CallKit `.utility` 队列 | 四重监听与退避重连状态机 |
| 云同步 | `CloudSyncManager` | `actor` | iCloud Ubiquity 权限检测、按需网络/充电判断、过期本地副本清理 |
| 离线处理 | `ExportEngine` / `MP3EncoderService` / `AppleOnDeviceTranscriber` / `WaveformCacheManager` | `actor` | 仅在用户主动触发或查看时间轴时按需执行 |
| 诊断日志 | `DiagnosticLogger` | `@unchecked Sendable` + `.utility` 串行队列 | 内存环形缓冲 + 3s 合并落盘 + 512 KB 轮转，兼顾低功耗与现场回溯 |
| 前台回放 | `AudioPlaybackController` | `@MainActor @Observable` | 静音键兼容 `.playback` 切换、播完自动复位、拖动与 1x–2x 倍速 |
| 时间映射 | `AudioTimelineMap` | `Sendable` 值类型 | 跨切片/中断空窗/去静音后的真实墙钟 `[HH:MM:SS]` 映射 |

## 2. 极低功耗关键点

1. **禁止后台常驻 `AVAudioEngine` inputNode tap**：全程由 iOS 硬件音频编码器将麦克风数据直接压制为 `.m4a`（16kHz / mono / 24–32kbps / `.medium`），CPU 长期保持低频休眠。
2. **IO Buffer 调优为 50ms**：`setPreferredIOBufferDuration(0.05)`，大幅降低音频中断唤醒次数。
3. **Mode 固定为 `.default`**：故意不使用 `.voiceChat`，避免拉起软件回声消除/AGC 导致高功耗发热与背景音乐失真。
4. **单次定时器 + 2s leeway**：切片轮转使用 `DispatchSourceTimer`（`repeating: .never`, `leeway: .seconds(2)`），绝无每秒轮询。
5. **后台零 UI 开销**：切后台或切离 `录制` Tab 立刻取消 10Hz `meteringTask` 并设置 `isMeteringEnabled = false`。
6. **无 iCloud 权限零监听开销**：免费 7 天自签模式下不启动 `NWPathMonitor`。
7. **瞬时电池状态读取**：仅在真正需要评估「仅充电时同步」时打开 `isBatteryMonitoringEnabled`，读完立刻恢复关闭。
8. **合并落盘运行日志**：`DiagnosticLogger` 对 `.debug`/`.info` 日志在后台串行队列延迟 3 秒批量写入磁盘，避免频繁 wake/flush；仅 `.warning`/`.error` 与切后台时立即刷盘。
9. **无 `DispatchQueue.main.sync` 切片交接**：`AudioCaptureEngine` 直接调用线程安全的 `beginBackgroundTask` 并通过原子 `BackgroundTaskHolder.take()` 释放，消除主线程繁忙时的阻塞与死锁风险。
10. **磁盘空间安全保护**：开新切片前自动检查可用空间（`< 80 MB` 清理缓存、`< 50 MB` 安全停录告警），杜绝写满导致数据库损坏。

## 3. 极低内存与防 Jetsam 架构（v1.0.1 强化）

24 小时静默常驻后台的应用极易在打开相机、游戏或大型 App 时被 iOS Jetsam 机制回收。EchoKeep 在全链路执行了严格的内存控制：

1. **流式零拷贝解码**：`SilenceTrimmerService`、`WaveformCacheManager` 与 `MP3EncoderService` 在读取 `CMSampleBuffer` 时均使用 `CMBlockBufferGetDataPointer` 零拷贝快路径（仅在非连续缓冲时复用单一 `scratchBuffer`），彻底避免循环内堆分配 `Data`。
2. **逐帧 `autoreleasepool`**：所有 `AVAssetReader` 读取循环和 `AVAudioEngine.renderOffline` 循环均逐帧包裹 `autoreleasepool`，保证处理数小时长音频时内存保持一条直线。
3. **`O(1)` 空间底噪估计**：`SilenceTrimmerService` 使用 97 桶 1 dB 直方图计算第 15 百分位环境底噪，替代全量数组排序拷贝。
4. **波形缓存 LRU + 后台自动释放**：`WaveformCacheManager` 内存缓存上限为 **16 条**（< 80 KB）；`scenePhase` 切后台或触发 `didReceiveMemoryWarningNotification` 时立即清空内存缓存并清理过期临时文件；离开时间轴页或切换日期即释放非当天的波形数组。
5. **延迟文件导出包装器**：`ExportFileDocument` 使用 `FileWrapper(url:options: [])`，防止系统文件选择器将数十 MB 音频一次性载入 RAM。
6. **MP3 零拷贝写入**：使用 `mp3Buffer.prefix(Int(encodedBytes))` 直接写盘，杜绝每帧临时拷贝。

## 4. 锁屏可靠性保证

- 所有沙盒目录（含 `Recordings/`、`Database/`、`Exports/`）以及每段新建的 `.m4a` 文件均强制应用 `FileProtectionType.completeUntilFirstUserAuthentication`。
- SwiftData 容器显式配置 `cloudKitDatabase: .none`，防止无 iCloud 权限自签包启动崩溃。
- 启动时执行 `repairOrphanedSegments`，自动修复因极端情况被系统强杀而未封存的切片（`duration == 0` 但文件非空）。
