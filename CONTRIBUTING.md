# 贡献指南（Contributing）

感谢你关注 **EchoKeep**！本项目致力于打造稳定、省电、低内存且适合个人自签长期使用的 iOS 全天候后台录音工具。

## 开发环境

- macOS 14+ / Xcode 15.2+（推荐 Xcode 16+）
- iOS 17.0+ 真机（后台录音、CallKit 与离线语音识别建议在真机验证）
- [XcodeGen](https://github.com/yonaskolb/XcodeGen)（`brew install xcodegen`）

```bash
git clone https://github.com/tony-wang1992/EchoKeep.git
cd EchoKeep
xcodegen generate
open EchoKeep.xcodeproj
```

## 架构红线（提交 PR 前请务必确认）

1. **禁止后台常驻 `AVAudioEngine` inputNode tap 或实时 DSP**：录制路径必须仅使用 `AVAudioRecorder` 硬件编码直写 `.m4a`。
2. **禁止后台 UI 刷新与轮询 `Timer`**：所有 UI 采样必须受 `scenePhase == .active` 与 `selectedTab == .record` 双重门控。
3. **严禁跨 Actor 传递 SwiftData `@Model`**：所有后台读写必须经由 `RecordingStoreActor` 并返回 `Sendable` Snapshot。
4. **保持低内存曲线**：任何 `AVAssetReader` / `CMSampleBuffer` 循环必须包裹 `autoreleasepool`，优先使用零拷贝 `CMBlockBufferGetDataPointer` 或单一复用缓冲区。
5. **保持免费自签兼容性**：不要把付费 Entitlements（如 iCloud / Push）硬编码进默认 `EchoKeep.entitlements`，`ModelContainer` 默认保持 `cloudKitDatabase: .none`。
6. **保持离线隐私优先**：语音转文字必须强制 `requiresOnDeviceRecognition = true`。

## 提交规范

推荐使用 Conventional Commits：`feat:`、`fix:`、`perf:`、`docs:`、`refactor:`。

提交前请确认 GitHub Actions `Build Unsigned EchoKeep IPA` 工作流绿灯通过。
