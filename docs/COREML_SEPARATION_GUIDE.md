# CoreML 深度人声分离插槽接入指南

EchoKeep 默认使用苹果原生 `SoundAnalysis` + `AVAudioEngine` 离线带通滤波（100Hz–4000Hz）与动态降噪压缩作为零依赖轻量模式。

如果您希望获得接近 Demucs / MDX-Net 级别的外放音乐去歌词、纯人声提取效果，可在不修改业务层代码的前提下接入自定义 CoreML 模型。

## 步骤 1：准备模型文件

将转换后的 CoreML 模型命名为以下任一名称：

- `SpeechSeparator.mlpackage`（或已编译的 `SpeechSeparator.mlmodelc`）
- `VocalSeparator.mlpackage`
- `EchoKeepSeparator.mlpackage`

输入/输出建议：
- 输入：单声道 `16000 Hz` Float32 音频帧切片（例如 2s–4s 窗口，重叠 25%）
- 输出：同长度目标人声波形张量

## 步骤 2：放置模型

方式 A（推荐，不重新打包 IPA）：
通过 iPhone「文件」App 或 Finder 文件共享将模型复制到 `EchoKeep/Models/` 目录。

方式 B（内置到 App）：
直接拖入 Xcode 工程根目录并勾选 Target Membership: `EchoKeep`。

## 步骤 3：对接推理 Tensor 签名

打开 `Sources/Processing/CoreMLSpeechSeparator.swift`，在 `runCoreMLChunkedSeparation` 中按您模型的实际输入/输出名称填入：

1. 使用 `AVAudioFile` 分块读取 `Float32` 波形（带 25% overlap-add 窗函数避免边界爆音）。
2. 构建 `MLMultiArray` 传入 `model.prediction(from:)`（已在配置中设置 `.cpuAndNeuralEngine`，优先调用 Neural Engine 降低发热）。
3. 将输出的人声波形拼接写回临时 CAF 文件，再用 `AVAssetExportPresetAppleM4A` 封装至 `outputURL`。

## 注意事项

- 请务必保持仅在**用户导出或空闲充电时离线执行**，不要在后台实时录音路径调用 CoreML 推理。
- 推荐在 `project.yml` / 设置页确认 `coreMLModelName` 已正确显示模型文件名。
