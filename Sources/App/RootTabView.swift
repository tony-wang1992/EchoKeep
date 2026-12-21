import SwiftUI

struct RootTabView: View {
    @Bindable var coordinator: AppCoordinator

    var body: some View {
        TabView(selection: $coordinator.selectedTab) {
            RecordView(coordinator: coordinator)
                .tabItem {
                    Label("录制", systemImage: coordinator.captureState.isRecording ? "waveform.circle.fill" : "mic.circle")
                }
                .tag(AppTab.record)

            RecordingTimelineView(coordinator: coordinator)
                .tabItem {
                    Label("时间轴", systemImage: "timeline.selection")
                }
                .tag(AppTab.timeline)

            ExportsView(coordinator: coordinator)
                .tabItem {
                    Label("已导出", systemImage: "folder.fill")
                }
                .tag(AppTab.exports)

            SettingsView(coordinator: coordinator)
                .tabItem {
                    Label("设置", systemImage: "slider.horizontal.3")
                }
                .tag(AppTab.settings)
        }
        .tint(Color("AccentColor"))
    }
}
