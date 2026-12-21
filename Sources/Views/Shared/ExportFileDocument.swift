import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let echoKeepMarkdown = UTType(filenameExtension: "md") ?? .plainText
}

/// 供 SwiftUI `.fileExporter` 使用的通用导出文件包装器（支持 M4A / MP3 / Markdown / TXT）。
struct ExportFileDocument: FileDocument {
    static var readableContentTypes: [UTType] {
        [.mpeg4Audio, .mp3, .echoKeepMarkdown, .plainText, .data]
    }

    var fileURL: URL?

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    init(configuration: ReadConfiguration) throws {
        self.fileURL = nil
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        guard let fileURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        // 使用延迟读取避免 .fileExporter 将数十 MB 音频一次性载入内存
        return try FileWrapper(url: fileURL, options: [])
    }

    static func contentType(for format: ExportFormat) -> UTType {
        switch format {
        case .m4a: return .mpeg4Audio
        case .mp3: return .mp3
        case .markdown: return .echoKeepMarkdown
        case .txt: return .plainText
        }
    }
}
