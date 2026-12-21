import SwiftUI
import UIKit

struct TranscriptReaderView: View {
    @Environment(\.dismiss) private var dismiss
    let item: ExportedItemSnapshot

    @State private var fullText: String = ""
    @State private var showShareSheet = false
    @State private var copiedHint: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let copiedHint {
                        Label(copiedHint, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color("AccentColor"))
                    }

                    Text(fullText.isEmpty ? "（文件内容为空或无法读取）" : fullText)
                        .font(.system(.body, design: .default))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItemGroup(placement: .bottomBar) {
                    Button {
                        UIPasteboard.general.string = fullText
                        showHint("已复制全文（可直接粘贴至 DeepSeek / 豆包）")
                    } label: {
                        Label("复制全文", systemImage: "doc.on.doc.fill")
                    }

                    Spacer()

                    Button {
                        let transcriptOnly = extractTranscriptBody(from: fullText)
                        UIPasteboard.general.string = transcriptOnly
                        showHint("已仅复制逐字稿")
                    } label: {
                        Label("仅复制逐字稿", systemImage: "text.alignleft")
                    }

                    Spacer()

                    Button {
                        showShareSheet = true
                    } label: {
                        Label("分享", systemImage: "square.and.arrow.up")
                    }
                }
            }
            .onAppear {
                fullText = (try? String(contentsOf: item.fileURL, encoding: .utf8)) ?? ""
            }
            .sheet(isPresented: $showShareSheet) {
                ShareSheet(activityItems: [item.fileURL])
            }
        }
    }

    private func extractTranscriptBody(from text: String) -> String {
        let marker = "## 带时间戳逐字稿"
        if let range = text.range(of: marker) {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text
    }

    private func showHint(_ message: String) {
        copiedHint = message
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            if copiedHint == message {
                copiedHint = nil
            }
        }
    }
}
