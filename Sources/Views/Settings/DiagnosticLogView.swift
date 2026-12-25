import SwiftUI
import UIKit

private enum LogLevelFilter: String, CaseIterable, Identifiable {
    case all = "全部"
    case warningsAndErrors = "警告与错误"
    case errorsOnly = "仅错误"
    var id: String { rawValue }
}

struct DiagnosticLogView: View {
    @Bindable var coordinator: AppCoordinator

    @State private var entries: [LogEntry] = []
    @State private var healthItems: [DiagnosticHealthItem] = []
    @State private var levelFilter: LogLevelFilter = .all
    @State private var selectedCategory: LogCategory? = nil
    @State private var searchText: String = ""
    @State private var isLoading: Bool = false
    @State private var showClearConfirm: Bool = false
    @State private var toastMessage: String?
    @State private var shareURLs: [URL] = []
    @State private var showShareSheet: Bool = false

    private var filteredEntries: [LogEntry] {
        let keyword = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { entry in
            switch levelFilter {
            case .all:
                break
            case .warningsAndErrors:
                if entry.level < .warning { return false }
            case .errorsOnly:
                if entry.level < .error { return false }
            }
            if let selectedCategory, entry.category != selectedCategory {
                return false
            }
            if !keyword.isEmpty {
                let hay = "\(entry.message) \(entry.metadata ?? "") \(entry.category.displayName) \(entry.level.label)".lowercased()
                if !hay.contains(keyword) { return false }
            }
            return true
        }
    }

    var body: some View {
        List {
            if let toastMessage {
                Section {
                    Label(toastMessage, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(Color("AccentColor"))
                }
            }

            // 系统运行自检卡片
            Section {
                ForEach(healthItems) { item in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: healthIcon(for: item.status))
                            .foregroundStyle(healthColor(for: item.status))
                            .font(.subheadline)
                            .padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            Text(item.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Button {
                    runDiagnosticsAndReload()
                } label: {
                    Label("重新执行系统自检与刷新日志", systemImage: "arrow.clockwise")
                        .font(.subheadline)
                }
            } header: {
                Text("系统健康自检")
            }

            // 筛选栏
            Section("运行日志筛选（共 \(filteredEntries.count) / \(entries.count) 条）") {
                Picker("级别", selection: $levelFilter) {
                    ForEach(LogLevelFilter.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        categoryChip(title: "全部分类", category: nil)
                        ForEach(LogCategory.allCases) { category in
                            categoryChip(title: category.displayName, category: category)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            // 日志明细
            Section {
                if isLoading && entries.isEmpty {
                    HStack {
                        ProgressView()
                        Text("正在读取内存与磁盘历史日志…")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else if filteredEntries.isEmpty {
                    Text("当前筛选条件下暂无运行日志。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(filteredEntries) { entry in
                        logRow(entry)
                    }
                }
            } header: {
                HStack {
                    Text("日志明细（最新在前）")
                    Spacer()
                    Text(Formatters.bytes(StoragePaths.totalStorageSummary().logsBytes))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("运行诊断与日志")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索关键词、文件名或错误码")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        Task { await exportReport() }
                    } label: {
                        Label("导出完整诊断报告 (.log)", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        copyVisibleLogs()
                    } label: {
                        Label("复制当前筛选日志", systemImage: "doc.on.doc")
                    }

                    Divider()

                    Button(role: .destructive) {
                        showClearConfirm = true
                    } label: {
                        Label("清空全部运行日志", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .task {
            healthItems = DiagnosticLogger.runHealthChecks(coordinator: coordinator)
            await reloadLogs()
        }
        .refreshable {
            healthItems = DiagnosticLogger.runHealthChecks(coordinator: coordinator)
            await reloadLogs()
        }
        .alert("确认清空全部运行日志？", isPresented: $showClearConfirm) {
            Button("取消", role: .cancel) {}
            Button("清空", role: .destructive) {
                DiagnosticLogger.shared.clearAllLogs()
                entries.removeAll()
                coordinator.refreshDiagnosticWarningCount()
                showToast("已清空内存与磁盘运行日志")
            }
        } message: {
            Text("清空后无法恢复历史排查记录，不会影响任何录音文件。")
        }
        .sheet(isPresented: $showShareSheet) {
            ShareSheet(activityItems: shareURLs)
        }
    }

    private func categoryChip(title: String, category: LogCategory?) -> some View {
        let isSelected = selectedCategory == category
        return Button {
            selectedCategory = category
        } label: {
            Text(title)
                .font(.caption.weight(.medium))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(isSelected ? Color("AccentColor") : Color(.tertiarySystemFill))
                )
                .foregroundStyle(isSelected ? .black : .primary)
        }
        .buttonStyle(.plain)
    }

    private func logRow(_ entry: LogEntry) -> some View {
        let formatted = entry.formattedLine(timestampString: Formatters.logTimestamp.string(from: entry.timestamp))
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(entry.level.label)
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .fill(levelColor(for: entry.level).opacity(0.18))
                    )
                    .foregroundStyle(levelColor(for: entry.level))

                Text(entry.category.displayName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)

                if entry.isPersistedHistory {
                    Text("历史")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()

                Text(Formatters.logTimestamp.string(from: entry.timestamp))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            Text(entry.message)
                .font(.caption)
                .foregroundStyle(.primary)

            if let metadata = entry.metadata, !metadata.isEmpty {
                Text(metadata)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                UIPasteboard.general.string = formatted
                showToast("已复制该条日志")
            } label: {
                Label("复制此条", systemImage: "doc.on.doc")
            }
        }
    }

    private func healthIcon(for status: DiagnosticHealthStatus) -> String {
        switch status {
        case .healthy: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .critical: return "xmark.octagon.fill"
        }
    }

    private func healthColor(for status: DiagnosticHealthStatus) -> Color {
        switch status {
        case .healthy: return Color("AccentColor")
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private func levelColor(for level: LogLevel) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .blue
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func runDiagnosticsAndReload() {
        healthItems = DiagnosticLogger.runHealthChecks(coordinator: coordinator)
        Task { await reloadLogs() }
    }

    private func reloadLogs() async {
        isLoading = true
        entries = await DiagnosticLogger.shared.loadPersistedAndMemoryEntries()
        coordinator.refreshDiagnosticWarningCount()
        isLoading = false
    }

    private func copyVisibleLogs() {
        let text = filteredEntries
            .map { $0.formattedLine(timestampString: Formatters.logTimestamp.string(from: $0.timestamp)) }
            .joined(separator: "\n")
        UIPasteboard.general.string = text
        showToast("已复制 \(filteredEntries.count) 条日志到剪贴板")
    }

    private func exportReport() async {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "3"
        let header = [
            "版本: v\(version) (\(build))",
            "系统: iOS \(UIDevice.current.systemVersion)",
            "机型: \(UIDevice.current.model)",
            "录音状态: \(coordinator.captureState.statusTitle)",
            "音频配置: \(coordinator.settings.sampleRate)Hz / \(coordinator.settings.bitRate / 1000)kbps / \(coordinator.settings.sliceDurationMinutes)m 切片",
            "详细日志: \(coordinator.settings.verboseDiagnosticLogging ? "已开启" : "关闭")"
        ].joined(separator: "\n")

        let currentHealth = DiagnosticLogger.runHealthChecks(coordinator: coordinator)
        let interruptions = (try? await coordinator.store.fetchRecentInterruptions(limit: 30)) ?? []
        do {
            let result = try await DiagnosticLogger.shared.exportDiagnosticReport(
                headerSummary: header,
                healthItems: currentHealth,
                interruptions: interruptions
            )
            shareURLs = [result.fileURL]
            showShareSheet = true
        } catch {
            showToast("导出报告失败：\(error.localizedDescription)")
        }
    }

    private func showToast(_ msg: String) {
        toastMessage = msg
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(2.2))
            if toastMessage == msg {
                toastMessage = nil
            }
        }
    }
}
