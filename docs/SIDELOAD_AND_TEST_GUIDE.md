# EchoKeep Xcode 自签构建与真机验证清单

## 一、生成工程

在 macOS 上安装 XcodeGen 后执行：

```bash
brew install xcodegen
cd EchoKeep
xcodegen generate
open EchoKeep.xcodeproj
```

也可直接推送到 GitHub，通过内置的 `.github/workflows/build-ipa.yml` 在 `macos-15` runner 上自动编译并下载未签名 `EchoKeep-v1.0.0.ipa`，再用 SideStore / AltStore / TrollStore / 爱思助手签名安装。

## 二、修改 Bundle ID 与签名模式

### 方案 A：免费 7 天 Apple ID 自签（默认）
1. 在 Xcode 中选中 Target `EchoKeep` → **Signing & Capabilities**。
2. 勾选 **Automatically manage signing**，选择你的个人 Team。
3. 将 **Bundle Identifier** 改为全局唯一值（如 `com.yourname.echokeep`）。
4. 确认 **Signing & Capabilities** 中已开启 **Background Modes → Audio, AirPlay, and Picture in Picture**（已由 `Info.plist` 预配置）。
5. 保持使用默认的 `EchoKeep` Scheme / `Resources/EchoKeep.entitlements`（**无需勾选 iCloud**，App 启动会自动优雅降级为纯本地存储，导出时仍可使用系统文件选择器保存到「iCloud 云盘」）。

### 方案 B：付费 Apple Developer 账号（启用 iCloud 自动同步）
1. 切换 Scheme 至 `EchoKeep-iCloud`（或将 Build Settings 中 `CODE_SIGN_ENTITLEMENTS` 改为 `Resources/EchoKeep-iCloud.entitlements`）。
2. 在 **Signing & Capabilities** 中点击 `+ Capability` → 添加 **iCloud**，勾选 **iCloud Documents**，并选择或创建容器 `iCloud.<你的 Bundle ID>`。
3. 核对 `Resources/Info.plist` 中 `NSUbiquitousContainers` 键值已匹配 `iCloud.$(PRODUCT_BUNDLE_IDENTIFIER)`。
4. 安装到真机后，可在「设置 → 云端同步与容错」中看到状态变为「iCloud 自动同步已就绪」。

## 三、LAME MP3 编码依赖

`project.yml` 已自动声明 Swift Package：
- `https://github.com/BB9z/LAME-xcframework.git`（>= `3.100.3`，product `LAME`）

若使用国内网络首次拉取较慢，可先在 Xcode `File → Packages → Resolve Package Versions` 重试；即便暂未链接 LAME，代码也通过 `#if canImport(LAME)` 做了安全隔离，M4A / Markdown / TXT 功能仍可正常编译使用。

## 四、真机核心场景测试矩阵

| # | 测试场景 | 操作步骤 | 预期结果 |
|---|---|---|---|
| 1 | 音乐播放共存 | 先用 Apple Music / 网易云 / QQ 音乐播放音乐，再切入 EchoKeep 开始录音 | 音乐不中断、音量不变小；回放录音可清晰听到环境人声 |
| 2 | 运营商电话打断恢复 | 录音中拨入/接通电话 30 秒后挂断 | 「中断与恢复日志」新增记录，包含打断时间、恢复时间、漏录时长，挂断后 1–3 秒内自动开启新切片续录 |
| 3 | 微信语音/视频打断 | 录音中接听微信语音通话 30 秒并挂断（常无 `shouldResume`） | 退避重连器或 CallKit 回调在挂断后自动重连，时间轴出现橙色中断空窗块并无缝续录 |
| 4 | 蓝牙耳机 / CarPlay 切换 | 录音中连接/断开 AirPods，再切回扬声器 | 录音不崩溃不静默停止，顶部路由标签实时更新 |
| 5 | 锁屏 30 分钟自动切片 | 保持锁屏录音 70 分钟（设切片为 30 分钟） | 时间轴准确生成 3 个独立 `.m4a` 文件（30+30+10 分钟），锁屏期间无需解锁 |
| 6 | 跨切片拼接导出 | 在时间轴拖动选区横跨两个 30 分钟切片，分别导出 M4A、MP3、MD | 输出单一连续文件，无接缝爆音；MD 含 `[HH:MM:SS]` 时间戳与 AI 总结指令 |
| 7 | 离线语音转文字 | 开启飞行模式，将一段 3 分钟中文录音导出为 `.md` | 50 秒自动分段拼接成功，不依赖网络与流量（如提示未下载模型，先在系统设置→键盘→听写下载中文离线包） |
| 8 | 8 小时过夜功耗与发热 | 晚间满电拔线、锁屏静置录音 8 小时（默认 16kHz / 24kbps） | 机身无温热感，耗电明显低于常驻 PCM/DSP 方案，总文件体积约 85–110 MB |
| 9 | 免费自签降级容错 | 不勾选 iCloud 签名安装后打开「设置」与「录制」 | 无崩溃、无弹窗报错，显示「纯本地模式」，仍可通过「本机 / iCloud 云盘」导出 |
