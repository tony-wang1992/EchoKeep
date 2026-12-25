import SwiftData
import SwiftUI
import UIKit

@main
struct EchoKeepApp: App {
    @Environment(\.scenePhase) private var scenePhase
    private let modelContainer: ModelContainer
    @State private var coordinator: AppCoordinator

    init() {
        // 关键：在打开 SwiftData SQLite 前先确保数据库目录应用后台锁屏可写入保护级别
        StoragePaths.bootstrapAllDirectories()

        let schema = Schema([
            RecordingSegment.self,
            RecordingBookmark.self,
            InterruptionEvent.self,
            ExportedItem.self
        ])
        // 显式设置 cloudKitDatabase: .none，确保免费 7 天自签证书无 iCloud 权限时绝不崩溃
        let config = ModelConfiguration(
            "EchoKeepStore",
            schema: schema,
            url: StoragePaths.databaseURL,
            cloudKitDatabase: .none
        )

        do {
            let container = try ModelContainer(for: schema, configurations: [config])
            self.modelContainer = container
            self._coordinator = State(initialValue: AppCoordinator(
                modelContainer: container,
                isUsingFallbackStore: false,
                databaseInitError: nil
            ))
        } catch {
            // 极罕见数据库损坏兜底：保留错误说明并尝试内存容器防止白屏闪退
            let errorDetail = error.localizedDescription
            EKLog.error(.storage, "持久化 SwiftData 容器初始化失败，已降级为内存容器", error: error)
            let fallbackConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
            let fallback = (try? ModelContainer(for: schema, configurations: [fallbackConfig]))
                ?? { fatalError("无法初始化 SwiftData 容器：\(error)") }()
            self.modelContainer = fallback
            self._coordinator = State(initialValue: AppCoordinator(
                modelContainer: fallback,
                isUsingFallbackStore: true,
                databaseInitError: errorDetail
            ))
        }
    }

    var body: some Scene {
        WindowGroup {
            RootTabView(coordinator: coordinator)
                .task {
                    await coordinator.bootstrap()
                }
                .onChange(of: scenePhase) { _, newPhase in
                    coordinator.handleScenePhaseChange(newPhase)
                }
                .alert(
                    "需要麦克风权限",
                    isPresented: Binding(
                        get: { coordinator.permissionAlertMessage != nil },
                        set: { if !$0 { coordinator.permissionAlertMessage = nil } }
                    )
                ) {
                    Button("前往设置") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text(coordinator.permissionAlertMessage ?? "")
                }
        }
        .modelContainer(modelContainer)
    }
}
