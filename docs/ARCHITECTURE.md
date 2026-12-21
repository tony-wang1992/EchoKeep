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

## 2. 极低功耗关键点

1. **禁止后台常驻 `AVAudioEngine` inputNode tap**：全程由 iOS 硬件音频编码器将麦克风数据直接压制为 `.m4a`（16kHz / mono / 24–32kbps / `.medium`），CPU 长期保持低频休眠。
2. **IO Buffer 调优为 50ms**：`setPreferredIOBufferDuration(0.05)`，大幅降低音频中断唤醒次数。
3. **Mode 固定为 `.default`**：故意不使用 `.voiceChat`，避免拉起软件回声消除/AGC 导致高功耗发热与背景音乐失真。
4. **单次定时器 + 2s leeway**：切片轮转使用 `DispatchSourceTimer`（`repeating: .never`, `leeway: .seconds(2)`），绝无每秒轮询。
5. **后台零 UI 开销**：切后台或切离 `录制` Tab 立刻取消 10Hz `meteringTask` 并设置 `isMeteringEnabled = false`。
6. **无 iCloud 权限零监听开销**：免费 7 天自签模式下不启动 `NWPathMonitor`。
7. **瞬时电池状态读取**：仅在真正需要评估「仅充电时同步」时打开 `isBatteryMonitoringEnabled`，读完立刻恢复关闭。

## 3. 锁屏可靠性保证

- 所有沙盒目录（含 `Recordings/`、`Database/`、`Exports/`）以及每段新建的 `.m4a` 文件均强制应用 `FileProtectionType.completeUntilFirstUserAuthentication`。
- SwiftData 容器显式配置 `cloudKitDatabase: .none`，防止无 iCloud 权限自签包启动崩溃。
- 启动时执行 `repairOrphanedSegments`，自动修复因极端情况被系统强杀而未封存的切片（`duration == 0` 但文件非空）。
