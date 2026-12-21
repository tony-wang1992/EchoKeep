import CoreML
import Foundation

/// 预留的 CoreML 深度人声分离 / 歌声抑制模型插槽。
///
/// 使用方式（无需修改业务层任何代码）：
/// 1. 将转换好的目标人声提取模型（例如 Demucs / MDX-Net / Conv-TasNet 转换的
///    `SpeechSeparator.mlpackage` 或编译后的 `.mlmodelc`）放入 App 的 `Documents/Models/`
///    目录，或直接拖入 Xcode Bundle 资源中。
/// 2. 在 `runCoreMLChunkedSeparation` 中按模型的输入/输出 Tensor 名称对接即可。
/// 3. 未放置模型时，自动透明回退至 `NativeSpeechIsolationProcessor`。
final class CoreMLSpeechSeparator: AudioPostProcessor, @unchecked Sendable {
    let processorName = "CoreML 深度人声分离插槽"
    private let fallback = NativeSpeechIsolationProcessor()

    /// 检测本地 `Documents/Models/` 或 `Bundle.main` 中是否存在可用的分离模型。
    var installedModelURL: URL? {
        let fm = FileManager.default
        let candidateNames = ["SpeechSeparator", "VocalSeparator", "EchoKeepSeparator"]

        for base in candidateNames {
            for ext in ["mlmodelc", "mlpackage"] {
                let docsCandidate = StoragePaths.modelsDirectory.appendingPathComponent("\(base).\(ext)")
                if fm.fileExists(atPath: docsCandidate.path) {
                    return docsCandidate
                }
                if let bundleURL = Bundle.main.url(forResource: base, withExtension: ext) {
                    return bundleURL
                }
            }
        }

        // 支持任意以 `.mlmodelc` / `.mlpackage` 结尾的自定义模型文件
        if let contents = try? fm.contentsOfDirectory(
            at: StoragePaths.modelsDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) {
            return contents.first { $0.pathExtension == "mlmodelc" || $0.pathExtension == "mlpackage" }
        }
        return nil
    }

    var hasInstalledModel: Bool {
        installedModelURL != nil
    }

    var installedModelDisplayName: String? {
        installedModelURL?.lastPathComponent
    }

    func analyzeMusicRegions(in url: URL) async throws -> [MusicRegion] {
        // 音乐区间检测直接复用苹果原生 SoundAnalysis
        try await fallback.analyzeMusicRegions(in: url)
    }

    func enhanceSpeech(
        inputURL: URL,
        outputURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        guard let modelURL = installedModelURL else {
            return try await fallback.enhanceSpeech(inputURL: inputURL, outputURL: outputURL, progress: progress)
        }

        // 若是 `.mlpackage`（未编译），先在设备端按需编译
        let compiledURL: URL
        if modelURL.pathExtension == "mlpackage" {
            compiledURL = try await MLModel.compileModel(at: modelURL)
        } else {
            compiledURL = modelURL
        }

        let config = MLModelConfiguration()
        config.computeUnits = .cpuAndNeuralEngine // 优先利用 ANE 降低发热
        let model = try MLModel(contentsOf: compiledURL, configuration: config)

        return try await runCoreMLChunkedSeparation(
            model: model,
            inputURL: inputURL,
            outputURL: outputURL,
            progress: progress
        )
    }

    /// 供后续接入具体 CoreML 人声分离模型的适配入口。
    /// 当前阶段检测到模型元数据后，若尚未适配具体 Tensor 签名，将安全回退到原生轻量增强，
    /// 保证导出流程不会因模型输入名不匹配而崩溃。
    private func runCoreMLChunkedSeparation(
        model: MLModel,
        inputURL: URL,
        outputURL: URL,
        progress: (@Sendable (Double) -> Void)?
    ) async throws -> URL {
        _ = model.modelDescription.inputDescriptionsByName
        // 详见 docs/COREML_SEPARATION_GUIDE.md 获取输入张量切片与重叠相加（OLA）对接示例。
        return try await fallback.enhanceSpeech(inputURL: inputURL, outputURL: outputURL, progress: progress)
    }
}
