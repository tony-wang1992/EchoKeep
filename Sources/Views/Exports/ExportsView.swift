import AVFoundation
import SwiftData
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum ExportFilterMode: String, CaseIterable, Identifiable {
    case all = "全部"
    case audio = "音频"
    case text = "文字稿"
    var id: String { rawValue }
}

struct ExportsView: View {
    @Bindable var coordinator: AppCoordinator
    @Query(sort: \ExportedItem.createdAt, order: .reverse) private var allItems: [ExportedItem]

    @State private var filterMode: ExportFilterMode = .all
    @State private var playingItemID: UUID?
    @State private var audioPlayer: AVPlayer?

    @State private var itemToRename: ExportedItem?
    @State private var renameText: String = ""
    @State private var showRenameAlert = false

    @State private var readerItem: ExportedItemSnapshot?
    @State private var shareURLs: [URL] = []
    @State private var showShareSheet = false

    @State private var exporterDoc: ExportFileDocument?
    @State private var exporterType: UTType = .data
    @State private var exporterName: String = ""
    @State private var showFileExporter = false
    @State private var toastMessage: String?

    private var filteredItems: [ExportedItem] {
        switch filterMode {
        case .all: return allItems
        case .audio: return allItems.filter { $0.format.isAudio }
        case .text: return allItems.filter { $0.format.isText }
        }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("筛选", selection: $filterMode) {
                    ForEach(ExportFilterMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                if let toastMessage {
                    Text(toastMessage)
                        .font(.caption)
                        .foregroundStyle(Color("AccentColor"))
                        .padding(.bottom, 6)
                }

                if filteredItems.isEmpty {
                    ContentUnavailableView(
                        "暂无已导出文件",
                        systemImage: "folder.badge.questionmark",
                        description: Text("请在「时间轴」选择时段并导出为 M4A / MP3 / AI 文字稿。")
                    )
                    .frame(maxHeight: .infinity)
                } else {
                    List {
                        ForEach(filteredItems) { item in
                            exportRow(item)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) {
                                        deleteItem(item)
                                    } label: {
                                        Label("删除", systemImage: "trash")
                                    }
                                    Button {
                                        itemToRename = item
                                        renameText = item.title
                                        showRenameAlert = true
                                    } label: {
                                        Label("重命名", systemImage: "pencil")
                                    }
                                    .tint(.blue)
                                }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("已导出")
            .onDisappear { stopPlayback() }
            .alert("重命名导出文件", isPresented: $showRenameAlert) {
                TextField("新名称", text: $renameText)
                Button("取消", role: .cancel) {}
                Button("保存") {
                    if let target = itemToRename {
                        let id = target.id
                        let newName = renameText
                        Task { try? await coordinator.store.renameExportedItem(id: id, newTitle: newName) }
                    }
                }
            }
            .sheet(item: $readerItem) { snap in
                TranscriptReaderView(item: snap)
            }
            .sheet(isPresented: $showShareSheet) {
                ShareSheet(activityItems: shareURLs)
            }
            .fileExporter(
                isPresented: $showFileExporter,
                document: exporterDoc,
                contentType: exporterType,
                defaultFilename: exporterName
            ) { result in
                if case .success = result {
                    showToast("已保存到本机 / iCloud 云盘")
                }
            }
        }
    }

    private func exportRow(_ item: ExportedItem) -> some View {
        let isPlaying = playingItemID == item.id

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(item.format.isAudio ? Color("AccentColor").opacity(0.16) : Color.blue.opacity(0.16))
                        .frame(width: 42, height: 42)
                    Text(item.format.shortName)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(item.format.isAudio ? Color("AccentColor") : .blue)
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        Text(Formatters.dateTimeFull.string(from: item.createdAt))
                        Text("·")
                        Text(Formatters.bytes(item.fileSize))
                        if item.enhancedSpeech {
                            Text("· 人声增强")
                                .foregroundStyle(Color("AccentColor"))
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }

                Spacer()

                if item.format.isAudio {
                    Button {
                        togglePlayback(for: item)
                    } label: {
                        Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                            .font(.title2)
                            .foregroundStyle(Color("AccentColor"))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button {
                        readerItem = item.snapshot()
                    } label: {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.title3)
                            .foregroundStyle(.blue)
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 14) {
                if item.format.isText {
                    Button {
                        if let content = try? String(contentsOf: item.fileURL, encoding: .utf8) {
                            UIPasteboard.general.string = content
                            showToast("已复制全文到剪贴板")
                        }
                    } label: {
                        Label("复制全文", systemImage: "doc.on.doc")
                    }
                    .font(.caption)
                }

                Button {
                    exporterDoc = ExportFileDocument(fileURL: item.fileURL)
                    exporterType = ExportFileDocument.contentType(for: item.format)
                    exporterName = item.fileName
                    showFileExporter = true
                } label: {
                    Label("存到文件/iCloud", systemImage: "icloud.and.arrow.up")
                }
                .font(.caption)

                Button {
                    shareURLs = [item.fileURL]
                    showShareSheet = true
                } label: {
                    Label("分享", systemImage: "square.and.arrow.up")
                }
                .font(.caption)
            }
            .buttonStyle(.borderless)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    private func togglePlayback(for item: ExportedItem) {
        if playingItemID == item.id {
            stopPlayback()
            return
        }
        stopPlayback()
        guard FileManager.default.fileExists(atPath: item.fileURL.path) else {
            showToast("文件不存在")
            return
        }
        let player = AVPlayer(url: item.fileURL)
        audioPlayer = player
        playingItemID = item.id
        player.play()
    }

    private func stopPlayback() {
        audioPlayer?.pause()
        audioPlayer = nil
        playingItemID = nil
    }

    private func deleteItem(_ item: ExportedItem) {
        if playingItemID == item.id { stopPlayback() }
        let id = item.id
        Task {
            try? await coordinator.store.deleteExportedItem(id: id)
        }
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            if toastMessage == msg {
                toastMessage = nil
            }
        }
    }
}
