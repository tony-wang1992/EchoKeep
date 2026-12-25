import SwiftData
import SwiftUI

struct InterruptionLogView: View {
    @Bindable var coordinator: AppCoordinator
    @Query(sort: \InterruptionEvent.beganAt, order: .reverse) private var events: [InterruptionEvent]
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        Group {
            if events.isEmpty {
                ContentUnavailableView(
                    "暂无打断记录",
                    systemImage: "checkmark.shield",
                    description: Text("当电话、微信语音/视频、Siri 或系统音频重启打断录音时，此处将完整记录漏录时长与自动恢复过程。")
                )
            } else {
                List(events) { event in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: event.wasSuccessful ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(event.wasSuccessful ? Color("AccentColor") : .orange)
                            Text(event.reason)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if event.missedDuration > 0 {
                                Text("漏录 \(Formatters.durationCompact(event.missedDuration))")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.orange)
                            }
                        }

                        HStack(spacing: 4) {
                            Text(Formatters.dateTimeFull.string(from: event.beganAt))
                            Text("→")
                            if let recovered = event.recoveredAt {
                                Text(Formatters.timeHMS.string(from: recovered))
                            } else {
                                Text("等待恢复…")
                                    .foregroundStyle(.orange)
                            }
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                        HStack {
                            Text("触发源：\(event.recoverySource)")
                            Spacer()
                            Text("重试 \(event.retryAttempts) 次")
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.insetGrouped)
            }
        }
        .navigationTitle("中断与恢复日志")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    DiagnosticLogView(coordinator: coordinator)
                } label: {
                    Image(systemName: "stethoscope")
                }
                .accessibilityLabel("运行诊断与日志")
            }
            if !events.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空", role: .destructive) {
                        let count = events.count
                        for ev in events {
                            modelContext.delete(ev)
                        }
                        try? modelContext.save()
                        EKLog.info(.recovery, "用户手动清空打断与恢复日志", meta: "count=\(count)")
                    }
                }
            }
        }
    }
}
