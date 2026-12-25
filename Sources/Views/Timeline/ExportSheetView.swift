import SwiftUI

struct ExportSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var coordinator: AppCoordinator

    let segments: [SegmentSnapshot]
    let initialStart: Date
    let initialEnd: Date
    var initialRemoveSilence: Bool = false
    var initialSilenceSensitivity: SilenceTrimSensitivity = .balanced

    @State private var title: String = ""
    @State private var selectedFormat: ExportFormat = .m4a
    @State private var selectedDestination: ExportDestination = .appLibrary
    @State private var removeSilence: Bool = false
    @State private var silenceSensitivity: SilenceTrimSensitivity = .balanced
    @State private var enhanceSpeech: Bool = false
    @State private var includeAIPrompt: Bool = true
    @State private var selectedTemplate: AIPromptTemplate = .meetingMinutes

    @State private var isExporting = false
    @State private var progressValue: Double = 0
    @State private var progressMessage: String = ""
    @State private var exportTask: Task<Void, Never>?
    @State private var errorMessage: String?

    @State private var exportPickerURLs: [URL] = []
    @State private var showDocumentExporter = false

    @State private var shareURLs: [URL] = []
    @State private var showShareSheet = false
    @State private var completionMessage: String?

    private var estimatedBytes: Int64 {
        ExportEngine.estimateSizeBytes(
            segments: segments,
            startDate: initialStart,
            endDate: initialEnd,
            format: selectedFormat,
            targetBitRate: coordinator.settings.bitRate
        )
    }

    private var exceedsAILimit: Bool {
        selectedFormat.isAudio && estimatedBytes > ExportEngine.aiPlatformMaxFileSizeBytes
    }

    private var splitRanges: [(start: Date, end: Date)] {
        ExportEngine.splitTimeRangesIfNeeded(
            startDate: initialStart,
            endDate: initialEnd,
            estimatedBytes: estimatedBytes
        )
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("导出片段信息") {
                    TextField("标题（可选）", text: $title)
                    LabeledContent("时间段") {
                        Text("\(Formatters.timeHMS.string(from: initialStart)) – \(Formatters.timeHMS.string(from: initialEnd))")
                            .monospacedDigit()
                            .font(.caption)
                    }
                    LabeledContent("预估体积") {
                        Text(Formatters.bytes(estimatedBytes))
                            .monospacedDigit()
                            .foregroundStyle(exceedsAILimit ? .orange : .primary)
                    }
                    if exceedsAILimit {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("预估体积超过 50 MB（可能触发豆包/元宝/Gemini 单文件上传限制）。系统将自动按每段约 45 MB 拆分为 \(splitRanges.count) 个文件导出。")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }

                Section("输出格式") {
                    Picker("格式", selection: $selectedFormat) {
                        ForEach(ExportFormat.allCases) { format in
                            Text(format.displayName).tag(format)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()

                    if selectedFormat == .mp3 && !MP3EncoderService.isAvailable {
                        Text("提示：当前构建未链接 LAME-xcframework，如需 MP3 请通过 Xcode 添加 SPM 依赖，或优先选择 M4A。")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Section("离线处理选项") {
                    Toggle("消除空白无说话部分（仅保留说话段）", isOn: $removeSilence)
                    if removeSilence {
                        Picker("去空灵敏度", selection: $silenceSensitivity) {
                            ForEach(SilenceTrimSensitivity.allCases) { level in
                                Text(level.rawValue).tag(level)
                            }
                        }
                        Text(silenceSensitivity.descriptionText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("离线人声增强（压低背景音乐）", isOn: $enhanceSpeech)
                    if enhanceSpeech {
                        let modelLabel = coordinator.coreMLModelName.map { "CoreML 模型：\($0)" } ?? "原生 100Hz–4000Hz 带通滤波 + 动态降噪"
                        Text(modelLabel)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    if selectedFormat == .markdown {
                        Toggle("顶部附带 AI 总结指令模板", isOn: $includeAIPrompt)
                        if includeAIPrompt {
                            Picker("Prompt 模板", selection: $selectedTemplate) {
                                ForEach(AIPromptTemplate.allCases) { tpl in
                                    Text(tpl.rawValue).tag(tpl)
                                }
                            }
                        }
                    }
                }

                Section("保存路径") {
                    Picker("保存位置", selection: $selectedDestination) {
                        ForEach(ExportDestination.allCases) { dest in
                            Label(dest.displayName, systemImage: dest.systemImage).tag(dest)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()

                    if selectedDestination != .appLibrary {
                        @Bindable var settings = coordinator.settings
                        Toggle("同时在「已导出」保留副本", isOn: $settings.keepCopyInAppLibraryOnExternalExport)
                        Text("开启后即便取消系统保存/分享面板，导出成果仍保留在 App 内。")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if isExporting {
                    Section("处理进度") {
                        VStack(alignment: .leading, spacing: 8) {
                            ProgressView(value: progressValue)
                            HStack {
                                Text(progressMessage)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Button("取消", role: .destructive) {
                                    exportTask?.cancel()
                                    isExporting = false
                                }
                                .font(.caption)
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                }

                if let completionMessage {
                    Section {
                        Label(completionMessage, systemImage: "checkmark.circle.fill")
                            .foregroundStyle(Color("AccentColor"))
                            .font(.subheadline)
                    }
                }
            }
            .navigationTitle("导出选段")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        exportTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始导出") {
                        startExport()
                    }
                    .disabled(isExporting || segments.isEmpty)
                }
            }
            .onAppear {
                removeSilence = initialRemoveSilence
                silenceSensitivity = initialSilenceSensitivity
                includeAIPrompt = coordinator.settings.includeAIPromptHeader
                selectedTemplate = coordinator.settings.aiPromptTemplate
                let datePart = Formatters.dateShortMD.string(from: initialStart)
                let startPart = Formatters.timeHM.string(from: initialStart).replacingOccurrences(of: ":", with: "")
                let endPart = Formatters.timeHM.string(from: initialEnd).replacingOccurrences(of: ":", with: "")
                title = "录音_\(datePart)_\(startPart)-\(endPart)"
            }
            .sheet(isPresented: $showDocumentExporter) {
                DocumentExportSheet(
                    urls: exportPickerURLs,
                    onCompletion: { saved in
                        completionMessage = "已保存 \(saved.count) 个文件到所选位置（本机 / iCloud 云盘）"
                    },
                    onCancel: {
                        if coordinator.settings.keepCopyInAppLibraryOnExternalExport {
                            completionMessage = "已取消外部保存，副本仍保留在「已导出」"
                        }
                    }
                )
            }
            .sheet(isPresented: $showShareSheet) {
                ShareSheet(activityItems: shareURLs)
            }
        }
    }

    private func startExport() {
        errorMessage = nil
        completionMessage = nil
        isExporting = true
        progressValue = 0.02
        progressMessage = "正在初始化导出任务…"

        let ranges = exceedsAILimit ? splitRanges : [(initialStart, initialEnd)]
        let baseTitle = title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "EchoKeep_Export" : title
        let promptText = selectedTemplate == .custom
            ? coordinator.settings.resolvedAIPrompt
            : selectedTemplate.promptText

        exportTask = Task {
            var producedResults: [ExportResult] = []
            do {
                for (index, range) in ranges.enumerated() {
                    try Task.checkCancellation()
                    let partTitle = ranges.count > 1 ? "\(baseTitle)_Part\(index + 1)" : baseTitle
                    let request = ExportRequest(
                        title: partTitle,
                        startDate: range.start,
                        endDate: range.end,
                        format: selectedFormat,
                        destination: selectedDestination,
                        alsoSaveToAppLibrary: coordinator.settings.keepCopyInAppLibraryOnExternalExport,
                        enhanceSpeech: enhanceSpeech,
                        removeSilence: removeSilence,
                        silenceTrimOptions: silenceSensitivity.options,
                        localeID: coordinator.settings.transcriptionLocaleID,
                        includeAIPromptHeader: includeAIPrompt,
                        aiPromptText: promptText,
                        targetBitRate: coordinator.settings.bitRate,
                        targetSampleRate: coordinator.settings.sampleRate
                    )

                    let result = try await coordinator.exportEngine.export(
                        request: request,
                        segments: segments
                    ) { subProgress, msg in
                        let overall = (Double(index) + subProgress) / Double(ranges.count)
                        Task { @MainActor in
                            self.progressValue = overall
                            self.progressMessage = ranges.count > 1 ? "[\(index + 1)/\(ranges.count)] \(msg)" : msg
                        }
                    }
                    producedResults.append(result)
                }

                await MainActor.run {
                    isExporting = false
                    let totalRemoved = producedResults.reduce(0.0) { $0 + $1.silenceRemovedSeconds }
                    let removedHint = totalRemoved >= 1.0
                        ? "（已切除空白 \(Formatters.durationCompact(totalRemoved))）"
                        : ""
                    switch selectedDestination {
                    case .appLibrary:
                        completionMessage = "已保存 \(producedResults.count) 个文件到「已导出」\(removedHint)"
                    case .filesOrICloud:
                        exportPickerURLs = producedResults.map { $0.fileURL }
                        if !exportPickerURLs.isEmpty {
                            showDocumentExporter = true
                        }
                    case .shareSheet:
                        shareURLs = producedResults.map { $0.fileURL }
                        showShareSheet = true
                    }
                }
            } catch is CancellationError {
                await MainActor.run {
                    isExporting = false
                    progressMessage = "已取消"
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    errorMessage = error.localizedDescription
                }
            }
        }
    }
}
