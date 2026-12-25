import SwiftUI
import UIKit

/// 带录音小圆点标识的原生 `UICalendarView` 日历选择器封装。
struct DecoratedCalendarView: UIViewRepresentable {
    @Binding var selectedDate: Date
    let recordedDays: Set<RecordedDayKey>

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UICalendarView {
        let calendarView = UICalendarView()
        let calendar = Calendar.current
        calendarView.calendar = calendar
        calendarView.locale = Locale(identifier: "zh_CN")
        calendarView.fontDesign = .rounded
        calendarView.tintColor = UIColor(named: "AccentColor") ?? .systemGreen
        calendarView.wantsDateDecorations = true
        calendarView.delegate = context.coordinator

        // 防止在 sheet 中 6 周月份 + 小圆点标记被压缩裁剪
        calendarView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        calendarView.setContentCompressionResistancePriority(.defaultLow, for: .vertical)

        let selection = UICalendarSelectionSingleDate(delegate: context.coordinator)
        let selectedComponents = RecordedDayKey(date: selectedDate, calendar: calendar).toDateComponents(calendar: calendar)
        selection.setSelected(selectedComponents, animated: false)
        calendarView.selectionBehavior = selection
        calendarView.setVisibleDateComponents(selectedComponents, animated: false)

        context.coordinator.knownRecordedDays = recordedDays
        return calendarView
    }

    func updateUIView(_ uiView: UICalendarView, context: Context) {
        context.coordinator.parent = self
        let calendar = Calendar.current

        // 仅针对变更的日期刷新小圆点装饰，保证切换顺滑且零冗余重绘
        if recordedDays != context.coordinator.knownRecordedDays {
            let changedKeys = recordedDays.symmetricDifference(context.coordinator.knownRecordedDays)
            context.coordinator.knownRecordedDays = recordedDays
            let changedComponents = changedKeys.map { $0.toDateComponents(calendar: calendar) }
            if !changedComponents.isEmpty {
                uiView.reloadDecorations(forDateComponents: changedComponents, animated: false)
            }
        }

        // 当外部快捷按钮（如“回到今天”/“最近录音”）改变 selectedDate 时同步日历选中项与可见月份
        let targetKey = RecordedDayKey(date: selectedDate, calendar: calendar)
        let targetComponents = targetKey.toDateComponents(calendar: calendar)

        if let selection = uiView.selectionBehavior as? UICalendarSelectionSingleDate {
            let current = selection.selectedDate
            let isSameDay = current?.year == targetKey.year &&
                current?.month == targetKey.month &&
                current?.day == targetKey.day
            if !isSameDay {
                selection.setSelected(targetComponents, animated: true)
            }
        }

        let visible = uiView.visibleDateComponents
        if visible.year != targetKey.year || visible.month != targetKey.month {
            uiView.setVisibleDateComponents(targetComponents, animated: true)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UICalendarViewDelegate, UICalendarSelectionSingleDateDelegate {
        var parent: DecoratedCalendarView
        var knownRecordedDays: Set<RecordedDayKey> = []

        init(parent: DecoratedCalendarView) {
            self.parent = parent
        }

        func calendarView(
            _ calendarView: UICalendarView,
            decorationFor dateComponents: DateComponents
        ) -> UICalendarView.Decoration? {
            guard let year = dateComponents.year,
                  let month = dateComponents.month,
                  let day = dateComponents.day else {
                return nil
            }
            let key = RecordedDayKey(year: year, month: month, day: day)
            guard knownRecordedDays.contains(key) else {
                return nil
            }
            return .default(
                color: UIColor(named: "AccentColor") ?? .systemGreen,
                size: .medium
            )
        }

        func dateSelection(
            _ selection: UICalendarSelectionSingleDate,
            canSelectDate dateComponents: DateComponents?
        ) -> Bool {
            // 禁止点击已选日期时取消选中，并屏蔽未来日期
            guard let dateComponents else { return false }
            let calendar = Calendar.current
            guard let date = dateComponents.date ?? calendar.date(from: dateComponents) else {
                return false
            }
            let todayStart = calendar.startOfDay(for: Date())
            return calendar.startOfDay(for: date) <= todayStart
        }

        func dateSelection(
            _ selection: UICalendarSelectionSingleDate,
            didSelectDate dateComponents: DateComponents?
        ) {
            guard let dateComponents else { return }
            let calendar = Calendar.current
            guard let date = dateComponents.date ?? calendar.date(from: dateComponents) else {
                return
            }
            parent.selectedDate = calendar.startOfDay(for: date)
        }
    }
}

/// 时间轴「跳转日期」弹窗，在有录音的日期数字下方显示绿色小圆点。
struct RecordingCalendarSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var coordinator: AppCoordinator
    @Binding var selectedDate: Date

    @State private var recordedDays: Set<RecordedDayKey> = []

    private var selectedDayKey: RecordedDayKey {
        RecordedDayKey(date: selectedDate)
    }

    private var selectedDayHasRecording: Bool {
        recordedDays.contains(selectedDayKey)
    }

    private var latestRecordedDate: Date? {
        recordedDays.max()?.toDate()
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 12) {
                DecoratedCalendarView(
                    selectedDate: $selectedDate,
                    recordedDays: recordedDays
                )
                .padding(.horizontal, 12)

                Divider()
                    .padding(.horizontal, 16)

                // 图例与状态
                HStack(spacing: 8) {
                    Circle()
                        .fill(Color("AccentColor"))
                        .frame(width: 7, height: 7)
                    Text("有录音日期（共 \(recordedDays.count) 天）")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(selectedDayHasRecording ? "当日有录音" : "当日无录音")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(selectedDayHasRecording ? Color("AccentColor") : .secondary)
                }
                .padding(.horizontal, 20)

                // 快捷跳转按钮
                HStack(spacing: 10) {
                    Button {
                        selectedDate = Calendar.current.startOfDay(for: Date())
                    } label: {
                        Label("回到今天", systemImage: "calendar.badge.clock")
                            .font(.caption.weight(.medium))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    if let latest = latestRecordedDate,
                       RecordedDayKey(date: latest) != selectedDayKey {
                        Button {
                            selectedDate = latest
                        } label: {
                            Label("最近录音", systemImage: "waveform")
                                .font(.caption.weight(.medium))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(Color("AccentColor"))
                        .controlSize(.small)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
            }
            .navigationTitle("跳转日期")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: coordinator.timelineRefreshToken) {
                recordedDays = (try? await coordinator.store.fetchRecordedDays(
                    activeSegmentID: coordinator.engine.currentSegmentID
                )) ?? []
            }
        }
    }
}
