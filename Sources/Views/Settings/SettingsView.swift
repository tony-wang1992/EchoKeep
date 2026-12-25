import SwiftUI

struct SettingsView: View {
    @Bindable var coordinator: AppCoordinator
    @State private var storage = StoragePaths.totalStorageSummary()
    @State private var showCacheClearedToast = false

    var body: some View {
        @Bindable var settings = coordinator.settings

        NavigationStack {
            Form {
                // 录音参数（低功耗默认）
                Section {
                    Picker("自动切片时长", selection: $settings.sliceDurationMinutes) {
                        ForEach(AppSettings.sliceDurationOptions, id: \.self) { min in
                            Text("\(min) 分钟").tag(min)
                        }
                    }
                    .onChange(of: settings.sliceDurationMinutes) { _, _ in
                        coordinator.applyUpdatedRecordingConfig()
                    }

                    Picker("采样率（硬件 AAC）", selection: $settings.sampleRate) {
                        ForEach(AppSettings.sampleRateOptions, id: \.self) { sr in
                            Text("\(sr) Hz").tag(sr)
                        }
                    }
                    .onChange(of: settings.sampleRate) { _, _ in
                        coordinator.applyUpdatedRecordingConfig()
                    }

                    Picker("比特率", selection: $settings.bitRate) {
                        ForEach(AppSettings.bitRateOptions, id: \.self) { br in
                            Text("\(br / 1000) kbps").tag(br)
                        }
                    }
                    .onChange(of: settings.bitRate) { _, _ in
                        coordinator.applyUpdatedRecordingConfig()
                    }

                    LabeledContent("体积预估") {
                        Text("\(String(format: "%.1f", settings.estimatedMBPerHour)) MB/时 · \(String(format: "%.0f", settings.estimatedMBPerDay)) MB/天")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("低功耗录音引擎（默认 16kHz 单声道 AAC）")
                } footer: {
                    Text("后台直写 .m4a 不跑任何实时 DSP/降噪，修改采样率或比特率将在下一切片自动生效。")
                }

                // 智能去静音（仅保留说话片段）
                Section {
                    Toggle("录制时自动只保留说话片段", isOn: $settings.keepSpeechOnlyWhileRecording)
                        .onChange(of: settings.keepSpeechOnlyWhileRecording) { _, _ in
                            coordinator.applyUpdatedRecordingConfig()
                        }
                    Toggle("导出时默认消除空白无说话部分", isOn: $settings.trimSilenceOnExportByDefault)
                    Picker("去静音灵敏度", selection: $settings.silenceTrimSensitivityRaw) {
                        ForEach(SilenceTrimSensitivity.allCases) { level in
                            Text(level.rawValue).tag(level.rawValue)
                        }
                    }
                    .onChange(of: settings.silenceTrimSensitivityRaw) { _, _ in
                        coordinator.applyUpdatedRecordingConfig()
                    }
                } header: {
                    Text("智能去静音（仅保留说话）")
                } footer: {
                    Text(settings.silenceTrimSensitivity.descriptionText + "。开启后在切片封存或导出阶段离线执行，不影响后台低功耗录音。")
                }

                // 通话打断自动恢复
                Section("通话与第三方 App 打断恢复") {
                    Toggle("打断结束后自动退避重连", isOn: $settings.autoRecoverAfterInterruption)
                    NavigationLink {
                        InterruptionLogView(coordinator: coordinator)
                    } label: {
                        Label("查看打断与恢复日志", systemImage: "clock.arrow.circlepath")
                    }
                }

                // 运行诊断与日志
                Section {
                    NavigationLink {
                        DiagnosticLogView(coordinator: coordinator)
                    } label: {
                        HStack {
                            Label("运行诊断与日志", systemImage: "stethoscope")
                            Spacer()
                            if coordinator.diagnosticWarningCount > 0 {
                                Text("\(coordinator.diagnosticWarningCount) 条告警")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }
                    }
                    Toggle("详细调试日志 (Debug)", isOn: $settings.verboseDiagnosticLogging)
                } header: {
                    Text("故障排查与日志")
                } footer: {
                    Text("默认仅记录重要信息、警告与错误（合并 3 秒落盘，总占用不超过 1 MB）。仅在排查异常时开启详细调试日志。")
                }

                // iCloud 自动同步策略（兼容自签降级）
                Section {
                    LabeledContent("当前模式") {
                        Text(coordinator.cloudAvailability.displayLabel)
                            .font(.caption)
                            .foregroundStyle(coordinator.cloudAvailability.isAvailable ? Color("AccentColor") : .secondary)
                    }

                    if coordinator.cloudAvailability.isAvailable {
                        Toggle("自动同步已完成切片至 iCloud", isOn: $settings.iCloudAutoSyncEnabled)
                            .onChange(of: settings.iCloudAutoSyncEnabled) { _, newValue in
                                if newValue {
                                    Task { await coordinator.runCloudSyncPassIfAllowed() }
                                }
                            }
                        Toggle("仅 Wi-Fi 同步", isOn: $settings.syncOnlyOnWiFi)
                        Toggle("仅充电时同步", isOn: $settings.syncOnlyWhenCharging)
                        Picker("本地缓存自动清理", selection: $settings.autoPurgeLocalDays) {
                            Text("永不清理").tag(0)
                            ForEach([7, 14, 30], id: \.self) { d in
                                Text("已同步超过 \(d) 天后释放").tag(d)
                            }
                        }

                        Button {
                            Task { await coordinator.triggerManualCloudSync() }
                        } label: {
                            HStack {
                                Text("立即同步待传切片（\(coordinator.pendingSyncCount)）")
                                Spacer()
                                if coordinator.isManualSyncing {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(coordinator.isManualSyncing)
                    }
                } header: {
                    Text("云端同步与容错")
                } footer: {
                    if !coordinator.cloudAvailability.isAvailable {
                        Text("检测到当前为免费自签证书（无 iCloud Ubiquity 权限），已自动优雅降级为纯本地存储；导出时仍可通过系统文件选择器保存到「iCloud 云盘」。")
                    }
                }

                // 离线语音转文字 & AI Prompt
                Section("离线转文字与 AI 提炼") {
                    Picker("识别语言", selection: $settings.transcriptionLocaleID) {
                        ForEach(AppSettings.localeOptions, id: \.id) { option in
                            Text(option.name).tag(option.id)
                        }
                    }
                    Toggle("导出 Markdown 时附带 AI 总结指令", isOn: $settings.includeAIPromptHeader)
                    if settings.includeAIPromptHeader {
                        Picker("默认指令模板", selection: $settings.aiPromptTemplateRaw) {
                            ForEach(AIPromptTemplate.allCases) { tpl in
                                Text(tpl.rawValue).tag(tpl.rawValue)
                            }
                        }
                        if settings.aiPromptTemplate == .custom {
                            TextField("输入自定义 Prompt…", text: $settings.customAIPrompt, axis: .vertical)
                                .lineLimit(3...6)
                        }
                    }
                }

                // 离线人声分离模型插槽
                Section("离线人声分离模型插槽") {
                    LabeledContent("CoreML 模型") {
                        Text(coordinator.coreMLModelName ?? "未安装（使用原生轻量增强）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    LabeledContent("MP3 编码器 (LAME)") {
                        Text(MP3EncoderService.isAvailable ? "已就绪" : "未链接")
                            .font(.caption)
                            .foregroundStyle(MP3EncoderService.isAvailable ? Color("AccentColor") : .orange)
                    }
                }

                // 存储管理
                Section("存储空间") {
                    LabeledContent("原始录音切片", value: Formatters.bytes(storage.recordingsBytes))
                    LabeledContent("已导出文件", value: Formatters.bytes(storage.exportsBytes))
                    LabeledContent("波形缓存", value: Formatters.bytes(storage.waveformCacheBytes))
                    LabeledContent("运行日志", value: Formatters.bytes(storage.logsBytes))
                    if let freeBytes = StoragePaths.availableDiskBytes() {
                        LabeledContent("设备剩余可用", value: Formatters.bytes(freeBytes))
                    }
                    Button("清理波形与临时缓存") {
                        StoragePaths.clearWaveformCache()
                        StoragePaths.clearTempDirectory()
                        Task { await coordinator.waveformCache.invalidateMemoryCache() }
                        storage = StoragePaths.totalStorageSummary()
                        showCacheClearedToast = true
                    }
                    Button("清理运行日志", role: .destructive) {
                        DiagnosticLogger.shared.clearAllLogs()
                        coordinator.refreshDiagnosticWarningCount()
                        storage = StoragePaths.totalStorageSummary()
                        showCacheClearedToast = true
                    }
                    if showCacheClearedToast {
                        Text("已完成清理")
                            .font(.caption)
                            .foregroundStyle(Color("AccentColor"))
                    }
                }
            }
            .navigationTitle("设置")
            .onAppear {
                storage = StoragePaths.totalStorageSummary()
                coordinator.refreshCoreMLModelStatus()
                coordinator.refreshDiagnosticWarningCount()
            }
        }
    }
}
