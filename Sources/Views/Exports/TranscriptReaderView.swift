import SwiftUI
import UIKit

struct TranscriptReaderView: View {
    @Environment(\.dismiss) private var dismiss
    let item: ExportedItemSnapshot

    @State private var fullText: String = ""
    @State private var searchText: String = ""
    @State private var onlyMatchingLines: Bool = false
    @State private var showShareSheet = false
    @State private var copiedHint: String?

    private var displayedText: String {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard onlyMatchingLines, !trimmedQuery.isEmpty else { return fullText }
        let lowered = trimmedQuery.lowercased()
        let matches = fullText
            .components(separatedBy: "\n")
            .filter { $0.lowercased().contains(lowered) }
        return matches.isEmpty ? "（未找到包含「\(trimmedQuery)」的内容）" : matches.joined(separator: "\n")
    }

    private var matchingLineCount: Int {
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else { return 0 }
        let lowered = trimmedQuery.lowercased()
        return fullText.components(separatedBy: "\n").filter { $0.lowercased().contains(lowered) }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 10) {
                        Text("共 \(fullText.count) 字")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("命中 \(matchingLineCount) 行")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(Color("AccentColor"))
                            Spacer()
                            Toggle("仅看命中行", isOn: $onlyMatchingLines)
                                .toggleStyle(.button)
                                .controlSize(.mini)
                        } else {
                            Spacer()
                        }
                    }

                    if let copiedHint {
                        Label(copiedHint, systemImage: "checkmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(Color("AccentColor"))
                    }

                    Text(displayedText.isEmpty ? "（文件内容为空或无法读取）" : displayedText)
                        .font(.system(.body, design: .default))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(16)
            }
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, prompt: "检索逐字稿关键词")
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
