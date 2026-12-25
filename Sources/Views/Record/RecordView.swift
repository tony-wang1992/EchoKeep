import SwiftUI

struct RecordView: View {
    @Bindable var coordinator: AppCoordinator
    @State private var showBookmarkSheet = false
    @State private var bookmarkNoteText = ""

    private var accentColor: Color {
        switch coordinator.captureState {
        case .recording:
            return Color("AccentColor")
        case .interruptedWaitingResume, .recovering:
            return .orange
        case .error:
            return .red
        case .idle:
            return .secondary
        }
    }

    private var normalizedLevel: CGFloat {
        // -60 dB ... 0 dB -> 0.0 ... 1.0
        let clamped = max(-60, min(0, coordinator.liveLevelDB))
        return CGFloat((clamped + 60) / 60)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    // 状态提示横幅（如有，支持关闭；严重告警使用红色）
                    if let banner = coordinator.lastStatusBanner {
                        statusBanner(
                            text: banner,
                            color: coordinator.lastStatusBannerIsCritical ? .red : .orange,
                            dismissible: true
                        )
                    }

                    if let toast = coordinator.lastBookmarkToast {
                        statusBanner(text: toast, color: Color("AccentColor"), dismissible: false)
                    }

                    // 超大核心状态指示环
                    statusIndicatorCard

                    // 今日已录与当前切片信息
                    HStack(spacing: 12) {
                        metricCard(
                            title: "今日已录",
                            value: Formatters.durationHMS(coordinator.displayedTodayTotalSeconds),
                            subtitle: "估算 \(String(format: "%.1f", coordinator.settings.estimatedMBPerHour)) MB/时"
                        )
                        metricCard(
                            title: "当前切片",
                            value: Formatters.durationHMS(coordinator.displayedCurrentSliceElapsed),
                            subtitle: "每 \(coordinator.settings.sliceDurationMinutes) 分钟自动落盘"
                        )
                    }

                    // 实时分贝表（仅前台且停留在录制页时驱动，后台零开销）
                    meterBarCard

                    // 省电与音频参数标签行
                    telemetryBadges

                    // 录制前可选：仅保留说话片段（自动切除空白无说话部分）
                    speechOnlyModeCard

                    // 操作按钮区：开始/停止 + 手动打标
                    actionButtons
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .navigationTitle("EchoKeep")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    NavigationLink {
                        DiagnosticLogView(coordinator: coordinator)
                    } label: {
                        Image(systemName: coordinator.diagnosticWarningCount > 0 ? "exclamationmark.bubble.fill" : "stethoscope")
                            .foregroundStyle(coordinator.diagnosticWarningCount > 0 ? Color.orange : Color.primary)
                    }
                    .accessibilityLabel("运行诊断与日志")

                    NavigationLink {
                        InterruptionLogView(coordinator: coordinator)
                    } label: {
                        Image(systemName: "clock.arrow.circlepath")
                    }
                    .accessibilityLabel("中断与恢复日志")
                }
            }
            .sheet(isPresented: $showBookmarkSheet) {
                bookmarkSheet
            }
        }
    }

    private var statusIndicatorCard: some View {
        VStack(spacing: 16) {
            ZStack {
                Circle()
                    .stroke(accentColor.opacity(0.18), lineWidth: 16)
                    .frame(width: 176, height: 176)

                if coordinator.captureState.isRecording {
                    Circle()
                        .trim(from: 0, to: sliceProgress)
                        .stroke(accentColor, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .frame(width: 176, height: 176)
                }

                VStack(spacing: 6) {
                    Image(systemName: statusIconName)
                        .font(.system(size: 42, weight: .semibold))
                        .foregroundStyle(accentColor)

                    Text(coordinator.captureState.statusTitle)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                }
            }

            Text(statusSubtitle)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
        .background(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var sliceProgress: CGFloat {
        let target = max(60, coordinator.settings.recordingConfig.sliceDurationSeconds)
        return CGFloat(min(1.0, max(0.02, coordinator.displayedCurrentSliceElapsed / target)))
    }

    private var statusIconName: String {
        switch coordinator.captureState {
        case .recording: return "waveform"
        case .interruptedWaitingResume: return "phone.fill"
        case .recovering: return "arrow.triangle.2.circlepath"
        case .error: return "exclamationmark.triangle.fill"
        case .idle: return "mic.slash.fill"
        }
    }

    private var statusSubtitle: String {
        switch coordinator.captureState {
        case .recording:
            return "硬件 AAC 直写中 · 锁屏与切后台后自动关闭 UI 刷新与波形采样"
        case .interruptedWaitingResume(_, let reason):
            return "\(reason) · 已安全封存上一段切片，结束打断后自动续录"
        case .recovering(let attempt, let max):
            return "正在尝试重连音频会话（第 \(attempt)/\(max) 次退避重试）"
        case .error(let message):
            return message
        case .idle:
            return "点击下方按钮开启全天候极低功耗静默录音"
        }
    }

    private func metricCard(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            Text(value)
                .font(.title3.monospacedDigit().weight(.bold))
                .minimumScaleFactor(0.75)
                .lineLimit(1)
            Text(subtitle)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var meterBarCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("输入电平（仅前台显示）")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if coordinator.captureState.isRecording {
                    Text(String(format: "%.0f dB", coordinator.liveLevelDB))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(accentColor)
                } else {
                    Text("低功耗待机")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color(.tertiarySystemFill))
                    Capsule()
                        .fill(accentColor)
                        .frame(width: proxy.size.width * (coordinator.captureState.isRecording ? normalizedLevel : 0))
                        .animation(.linear(duration: 0.08), value: coordinator.liveLevelDB)
                }
            }
            .frame(height: 10)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var telemetryBadges: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                badgePill(icon: "cpu", text: "硬件 AAC \(coordinator.settings.sampleRate / 1000)kHz / \(coordinator.settings.bitRate / 1000)kbps")
                badgePill(icon: "bolt.fill", text: "后台零 UI 开销")
            }
            HStack(spacing: 8) {
                badgePill(icon: "mic.fill", text: coordinator.activeAudioRoute)
                badgePill(
                    icon: coordinator.cloudAvailability.isAvailable ? "icloud.fill" : "internaldrive.fill",
                    text: coordinator.cloudAvailability.isAvailable ? "iCloud 待传 \(coordinator.pendingSyncCount)" : "纯本地模式"
                )
            }
        }
    }

    private func badgePill(icon: String, text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.caption2)
                .foregroundStyle(Color("AccentColor"))
            Text(text)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var speechOnlyModeCard: some View {
        @Bindable var settings = coordinator.settings

        return VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $settings.keepSpeechOnlyWhileRecording) {
                HStack(spacing: 8) {
                    Image(systemName: "waveform.and.magnifyingglass")
                        .foregroundStyle(settings.keepSpeechOnlyWhileRecording ? Color("AccentColor") : .secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("仅保留说话片段（自动删除空白）")
                            .font(.subheadline.weight(.semibold))
                        Text(settings.keepSpeechOnlyWhileRecording
                             ? "灵敏度：\(settings.silenceTrimSensitivity.shortName) · 切片封存时离线去空，纯空白切片直接删除"
                             : "关闭时完整保留全时段原始录音（导出前仍可消除空白）")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .onChange(of: settings.keepSpeechOnlyWhileRecording) { _, _ in
                coordinator.applyUpdatedRecordingConfig()
            }

            if settings.keepSpeechOnlyWhileRecording {
                Picker("去空灵敏度", selection: $settings.silenceTrimSensitivityRaw) {
                    ForEach(SilenceTrimSensitivity.allCases) { level in
                        Text(level.shortName).tag(level.rawValue)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: settings.silenceTrimSensitivityRaw) { _, _ in
                    coordinator.applyUpdatedRecordingConfig()
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color(.secondarySystemGroupedBackground))
        )
    }

    private var actionButtons: some View {
        VStack(spacing: 12) {
            Button {
                Task { await coordinator.toggleRecording() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: coordinator.captureState.isActiveSession ? "stop.fill" : "record.circle.fill")
                        .font(.title3)
                    Text(coordinator.captureState.isActiveSession ? "停止录音并封存切片" : "开始全天候后台录音")
                        .font(.headline)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(coordinator.captureState.isActiveSession ? Color.red.opacity(0.9) : Color("AccentColor"))
                )
            }
            .buttonStyle(.plain)

            HStack(spacing: 10) {
                Button {
                    Task { await coordinator.addBookmark(label: "重点标记") }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bookmark.fill")
                        Text("一键打标")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(.secondarySystemGroupedBackground))
                    )
                }
                .buttonStyle(.plain)

                Button {
                    bookmarkNoteText = ""
                    showBookmarkSheet = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.pencil")
                        Text("备注打标")
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(Color(.secondarySystemGroupedBackground))
                    )
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func statusBanner(text: String, color: Color, dismissible: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: color == .red ? "exclamationmark.octagon.fill" : "info.circle.fill")
                .foregroundStyle(color)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            if dismissible {
                Button {
                    coordinator.dismissStatusBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(color.opacity(0.14))
        )
    }

    private var bookmarkSheet: some View {
        NavigationStack {
            Form {
                Section("书签备注") {
                    TextField("例如：项目报价讨论、重要待办…", text: $bookmarkNoteText)
                }
            }
            .navigationTitle("添加时间点书签")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { showBookmarkSheet = false }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let note = bookmarkNoteText
                        showBookmarkSheet = false
                        Task { await coordinator.addBookmark(label: note) }
                    }
                }
            }
        }
        .presentationDetents([.height(220)])
    }
}
