import AVFoundation
import SwiftUI

struct RecordingTimelineView: View {
    @Bindable var coordinator: AppCoordinator

    @State private var selectedDate: Date = Calendar.current.startOfDay(for: Date())
    @State private var segments: [SegmentSnapshot] = []
    @State private var bookmarks: [BookmarkSnapshot] = []
    @State private var peaksBySegment: [UUID: [Float]] = [:]

    @State private var selectionStart: Date = Calendar.current.startOfDay(for: Date())
    @State private var selectionEnd: Date = Calendar.current.startOfDay(for: Date()).addingTimeInterval(3600)
    @State private var zoomScale: CGFloat = 1.0

    @State private var isLoadingDay = false
    @State private var isAnalyzingMusic = false
    @State private var isAnalyzingSilence = false
    @State private var removeSilenceBeforeExport = false
    @State private var silenceSensitivity: SilenceTrimSensitivity = .balanced
    @State private var silenceAnalysis: SilenceAnalysisResult?
    @State private var statusMessage: String?

    @State private var previewPlayer: AVPlayer?
    @State private var previewTempURL: URL?
    @State private var isPreparingPreview = false
    @State private var isPreviewPlaying = false

    @State private var showExportSheet = false
    @State private var showDatePickerSheet = false

    private var dayStart: Date {
        Calendar.current.startOfDay(for: selectedDate)
    }

    private var dayEnd: Date {
        Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart.addingTimeInterval(86400)
    }

    private var recordingSegments: [SegmentSnapshot] {
        segments.filter { $0.segmentType == .recording }
    }

    private var totalRecordingSeconds: TimeInterval {
        recordingSegments.reduce(0) { $0 + $1.duration }
    }

    private var gapCount: Int {
        segments.filter { $0.segmentType == .interruptionGap }.count
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    // 日期切换栏
                    dateHeader

                    if let statusMessage {
                        Text(statusMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 4)
                    }

                    if segments.isEmpty && !isLoadingDay {
                        ContentUnavailableView(
                            "当日暂无录音",
                            systemImage: "waveform.path.ecg",
                            description: Text("请切换其他日期，或在「录制」页开启后台录音。")
                        )
                        .padding(.vertical, 36)
                    } else {
                        // 波形时间轴（拖拽双把手 + 缩放）
                        WaveformTimelineView(
                            dayStart: dayStart,
                            dayEnd: dayEnd,
                            segments: segments,
                            peaksBySegment: peaksBySegment,
                            bookmarks: bookmarks,
                            selectionStart: $selectionStart,
                            selectionEnd: $selectionEnd,
                            zoomScale: $zoomScale
                        )

                        // 精确时间输入 + 试听 + 音乐检测 + 导出面板
                        selectionControlCard

                        // 书签快捷跳转
                        if !bookmarks.isEmpty {
                            bookmarksCard
                        }

                        // 当日切片与中断列表
                        segmentsListCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("时间轴")
            .task(id: "\(Formatters.dateYMD.string(from: selectedDate))_\(coordinator.timelineRefreshToken.uuidString)") {
                await loadDayData()
            }
            .onAppear {
                removeSilenceBeforeExport = coordinator.settings.trimSilenceOnExportByDefault
                silenceSensitivity = coordinator.settings.silenceTrimSensitivity
            }
            .onDisappear {
                stopPreview()
                // 离开时间轴页即释放波形数组与临时分析对象（磁盘 .wf 缓存秒级恢复）
                peaksBySegment.removeAll()
                silenceAnalysis = nil
            }
            .sheet(isPresented: $showExportSheet) {
                ExportSheetView(
                    coordinator: coordinator,
                    segments: recordingSegments,
                    initialStart: selectionStart,
                    initialEnd: selectionEnd,
                    initialRemoveSilence: removeSilenceBeforeExport,
                    initialSilenceSensitivity: silenceSensitivity
                )
            }
            .sheet(isPresented: $showDatePickerSheet) {
                NavigationStack {
                    DatePicker("选择日期", selection: $selectedDate, displayedComponents: .date)
                        .datePickerStyle(.graphical)
                        .padding()
                        .navigationTitle("跳转日期")
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("完成") { showDatePickerSheet = false }
                            }
                        }
                }
                .presentationDetents([.medium])
            }
        }
    }

    private var dateHeader: some View {
        HStack {
            Button {
                selectedDate = Calendar.current.date(byAdding: .day, value: -1, to: selectedDate) ?? selectedDate
            } label: {
                Image(systemName: "chevron.left.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button {
                showDatePickerSheet = true
            } label: {
                VStack(spacing: 2) {
                    Text(Formatters.dateYMD.string(from: selectedDate))
                        .font(.headline)
                        .foregroundStyle(.primary)
                    Text("\(recordingSegments.count) 个切片 · 共 \(Formatters.durationCompact(totalRecordingSeconds)) · 中断 \(gapCount) 次")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                let next = Calendar.current.date(byAdding: .day, value: 1, to: selectedDate) ?? selectedDate
                if next <= Calendar.current.startOfDay(for: Date()) {
                    selectedDate = next
                }
            } label: {
                Image(systemName: "chevron.right.circle.fill")
                    .font(.title3)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var selectionControlCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("精准选段（精确到秒）")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text("跨度 \(Formatters.durationHMS(max(0, selectionEnd.timeIntervalSince(selectionStart))))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color("AccentColor"))
            }

            // 精确时间输入，与拖拽把手双向联动
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("开始时间")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    DatePicker(
                        "开始时间",
                        selection: Binding(
                            get: { selectionStart },
                            set: { newValue in
                                let clamped = min(max(dayStart, newValue), selectionEnd.addingTimeInterval(-1))
                                selectionStart = clamped
                            }
                        ),
                        in: dayStart...dayEnd,
                        displayedComponents: .hourAndMinute
                    )
                    .labelsHidden()
                    exactSecondStepper(date: $selectionStart, isStart: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                VStack(alignment: .leading, spacing: 4) {
                    Text("结束时间")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    DatePicker(
                        "结束时间",
                        selection: Binding(
                            get: { selectionEnd },
                            set: { newValue in
                                let clamped = max(min(dayEnd, newValue), selectionStart.addingTimeInterval(1))
                                selectionEnd = clamped
                            }
                        ),
                        in: dayStart...dayEnd,
                        displayedComponents: .hourAndMinute
                    )
                    .labelsHidden()
                    exactSecondStepper(date: $selectionEnd, isStart: false)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // 快捷选择与动作按钮
            HStack(spacing: 8) {
                Button("整天全选") {
                    selectWholeDay()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    Task { await analyzeMusicInSelectedSegments() }
                } label: {
                    if isAnalyzingMusic {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Label("标记音乐", systemImage: "music.note")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isAnalyzingMusic || recordingSegments.isEmpty)

                Spacer()

                Button {
                    Task { await togglePreviewSelection() }
                } label: {
                    if isPreparingPreview {
                        ProgressView().controlSize(.small)
                    } else {
                        Label(isPreviewPlaying ? "停止" : "试听", systemImage: isPreviewPlaying ? "stop.fill" : "play.fill")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(recordingSegments.isEmpty)
            }

            // 导出前编辑：消除空白无说话部分
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: $removeSilenceBeforeExport) {
                    Label("导出前消除空白无说话部分", systemImage: "scissors")
                        .font(.caption.weight(.semibold))
                }
                .onChange(of: removeSilenceBeforeExport) { _, _ in
                    silenceAnalysis = nil
                }

                if removeSilenceBeforeExport {
                    HStack(spacing: 8) {
                        Picker("灵敏度", selection: $silenceSensitivity) {
                            ForEach(SilenceTrimSensitivity.allCases) { s in
                                Text(s.shortName).tag(s)
                            }
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: silenceSensitivity) { _, _ in
                            silenceAnalysis = nil
                        }

                        Button {
                            Task { await analyzeSilenceInSelection() }
                        } label: {
                            if isAnalyzingSilence {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("检测空白")
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isAnalyzingSilence || recordingSegments.isEmpty)
                    }

                    if let analysis = silenceAnalysis {
                        let percent = Int((analysis.savedRatio * 100).rounded())
                        Text(analysis.hasSpeech
                             ? "原 \(Formatters.durationCompact(analysis.totalDuration)) → 保留说话 \(Formatters.durationCompact(analysis.keptDuration))（切除 \(Formatters.durationCompact(analysis.removedDuration)) 空白，节省 \(percent)%）"
                             : "该选段内未检测到说话内容，可调高灵敏度后重试")
                            .font(.caption2)
                            .foregroundStyle(analysis.hasSpeech ? Color("AccentColor") : .orange)
                    }
                }
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(.tertiarySystemGroupedBackground))
            )

            Button {
                stopPreview()
                showExportSheet = true
            } label: {
                HStack {
                    Image(systemName: "square.and.arrow.up.on.square.fill")
                    Text(removeSilenceBeforeExport ? "去除空白并导出选段" : "导出所选片段（M4A / MP3 / AI 文字稿）")
                        .font(.subheadline.weight(.semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 13)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color("AccentColor"))
                )
            }
            .buttonStyle(.plain)
            .disabled(recordingSegments.isEmpty)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private func exactSecondStepper(date: Binding<Date>, isStart: Bool) -> some View {
        HStack(spacing: 6) {
            Text(Formatters.timeHMS.string(from: date.wrappedValue))
                .font(.caption.monospacedDigit().weight(.medium))
            Spacer()
            Button("-10s") {
                let candidate = date.wrappedValue.addingTimeInterval(-10)
                if isStart {
                    date.wrappedValue = max(dayStart, min(candidate, selectionEnd.addingTimeInterval(-1)))
                } else {
                    date.wrappedValue = max(selectionStart.addingTimeInterval(1), min(candidate, dayEnd))
                }
            }
            .font(.caption2)
            .buttonStyle(.bordered)
            .controlSize(.mini)

            Button("+10s") {
                let candidate = date.wrappedValue.addingTimeInterval(10)
                if isStart {
                    date.wrappedValue = max(dayStart, min(candidate, selectionEnd.addingTimeInterval(-1)))
                } else {
                    date.wrappedValue = max(selectionStart.addingTimeInterval(1), min(candidate, dayEnd))
                }
            }
            .font(.caption2)
            .buttonStyle(.bordered)
            .controlSize(.mini)
        }
    }

    private var bookmarksCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("书签标记（点击定位前 1 分钟 ~ 后 5 分钟）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            ForEach(bookmarks) { bm in
                Button {
                    selectionStart = max(dayStart, bm.timestamp.addingTimeInterval(-60))
                    selectionEnd = min(dayEnd, bm.timestamp.addingTimeInterval(300))
                } label: {
                    HStack {
                        Image(systemName: "bookmark.fill")
                            .foregroundStyle(.yellow)
                        Text(Formatters.timeHMS.string(from: bm.timestamp))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(bm.label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Image(systemName: "scope")
                            .font(.caption)
                            .foregroundStyle(Color("AccentColor"))
                    }
                    .padding(.vertical, 6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var segmentsListCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("当日切片明细（点击快速选中整段）")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)

            ForEach(segments) { seg in
                if seg.segmentType == .interruptionGap {
                    HStack {
                        Image(systemName: "phone.down.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(Formatters.timeHMS.string(from: seg.startDate)) → \(Formatters.timeHMS.string(from: seg.endDate))")
                                .font(.caption.monospacedDigit().weight(.semibold))
                            Text("中断空窗 · \(seg.note)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Formatters.durationCompact(seg.duration))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.orange)
                    }
                    .padding(.vertical, 6)
                } else {
                    Button {
                        selectionStart = max(dayStart, seg.startDate)
                        selectionEnd = min(dayEnd, seg.endDate)
                    } label: {
                        HStack {
                            Image(systemName: "waveform")
                                .foregroundStyle(Color("AccentColor"))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("\(Formatters.timeHMS.string(from: seg.startDate)) – \(Formatters.timeHMS.string(from: seg.endDate))")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.primary)
                                HStack(spacing: 6) {
                                    Text(Formatters.bytes(seg.fileSize))
                                    Text("·")
                                    Text(seg.syncStatus.displayName)
                                    if !seg.musicRegions.isEmpty {
                                        Text("· 音乐 \(seg.musicRegions.count) 处")
                                            .foregroundStyle(.purple)
                                    }
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(Formatters.durationCompact(seg.duration))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                }
                if seg.id != segments.last?.id {
                    Divider()
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    // MARK: - 数据加载与交互逻辑

    private func loadDayData() async {
        isLoadingDay = true
        defer { isLoadingDay = false }

        let loadedSegments = (try? await coordinator.store.fetchSegments(forDay: selectedDate)) ?? []
        let loadedBookmarks = (try? await coordinator.store.fetchBookmarks(forDay: selectedDate)) ?? []

        self.segments = loadedSegments
        self.bookmarks = loadedBookmarks

        if let first = loadedSegments.first(where: { $0.segmentType == .recording }),
           let last = loadedSegments.last(where: { $0.segmentType == .recording }) {
            let clampedFirst = max(dayStart, first.startDate)
            let clampedLast = min(dayEnd, max(first.startDate.addingTimeInterval(1), last.endDate))
            if selectionStart < dayStart || selectionStart > dayEnd || selectionEnd <= selectionStart {
                selectionStart = clampedFirst
                selectionEnd = clampedLast
            }
        }

        // 仅保留当前所选日期的波形峰值，避免切换多天后内存不断累积
        var newPeaks: [UUID: [Float]] = [:]
        for seg in loadedSegments where seg.segmentType == .recording {
            guard let url = seg.localURL, seg.isLocalFilePresent else { continue }
            let peaks = await coordinator.waveformCache.peaks(for: seg, localURL: url)
            if !peaks.isEmpty {
                newPeaks[seg.id] = peaks
            }
        }
        self.peaksBySegment = newPeaks
    }

    private func selectWholeDay() {
        guard let first = recordingSegments.first, let last = recordingSegments.last else { return }
        selectionStart = max(dayStart, first.startDate)
        selectionEnd = min(dayEnd, last.endDate)
    }

    private func analyzeMusicInSelectedSegments() async {
        let targets = recordingSegments.filter {
            $0.endDate > selectionStart && $0.startDate < selectionEnd && $0.isLocalFilePresent
        }
        guard !targets.isEmpty else { return }
        isAnalyzingMusic = true
        statusMessage = "正在离线分析音乐/歌声区间（SoundAnalysis）…"
        defer { isAnalyzingMusic = false }

        let processor = NativeSpeechIsolationProcessor()
        var foundCount = 0
        for seg in targets {
            guard let url = seg.localURL else { continue }
            if let regions = try? await processor.analyzeMusicRegions(in: url) {
                try? await coordinator.store.updateMusicRegions(id: seg.id, regions: regions)
                foundCount += regions.count
            }
        }
        statusMessage = foundCount > 0 ? "已标记 \(foundCount) 处背景音乐区间" : "所选片段中未检测到明显音乐"
        await loadDayData()
    }

    private func analyzeSilenceInSelection() async {
        let overlapping = recordingSegments.filter { $0.endDate > selectionStart && $0.startDate < selectionEnd }
        guard !overlapping.isEmpty else { return }

        isAnalyzingSilence = true
        statusMessage = "正在检测选段中的空白无说话部分…"
        defer { isAnalyzingSilence = false }

        do {
            let result = try await coordinator.exportEngine.previewAnalyzeSilence(
                segments: overlapping,
                startDate: selectionStart,
                endDate: selectionEnd,
                options: silenceSensitivity.options
            )
            silenceAnalysis = result
            if result.hasSpeech {
                let pct = Int((result.savedRatio * 100).rounded())
                statusMessage = "检测完成：预计切除 \(Formatters.durationCompact(result.removedDuration)) 空白（节省 \(pct)%）"
            } else {
                statusMessage = "检测完成：该选段未检测到说话内容"
            }
        } catch {
            statusMessage = "空白检测失败：\(error.localizedDescription)"
        }
    }

    private func togglePreviewSelection() async {
        if isPreviewPlaying {
            stopPreview()
            return
        }
        let overlapping = recordingSegments.filter { $0.endDate > selectionStart && $0.startDate < selectionEnd }
        guard !overlapping.isEmpty else { return }

        isPreparingPreview = true
        defer { isPreparingPreview = false }

        let previewURL = StoragePaths.uniqueTempURL(prefix: "preview", fileExtension: "m4a")
        do {
            if removeSilenceBeforeExport {
                let trimResult = try await coordinator.exportEngine.composeRangeRemovingSilence(
                    segments: overlapping,
                    startDate: selectionStart,
                    endDate: selectionEnd,
                    options: silenceSensitivity.options,
                    outputURL: previewURL
                )
                silenceAnalysis = trimResult.analysis
                guard trimResult.hasSpeech else {
                    statusMessage = "该选段全部为空白无说话部分，无可试听内容"
                    return
                }
            } else {
                _ = try await coordinator.exportEngine.composeRange(
                    segments: overlapping,
                    startDate: selectionStart,
                    endDate: selectionEnd,
                    outputURL: previewURL
                )
            }
            previewTempURL = previewURL
            let player = AVPlayer(url: previewURL)
            previewPlayer = player
            isPreviewPlaying = true
            player.play()
        } catch {
            statusMessage = "试听准备失败：\(error.localizedDescription)"
        }
    }

    private func stopPreview() {
        previewPlayer?.pause()
        previewPlayer = nil
        isPreviewPlaying = false
        if let url = previewTempURL {
            try? FileManager.default.removeItem(at: url)
            previewTempURL = nil
        }
    }
}
