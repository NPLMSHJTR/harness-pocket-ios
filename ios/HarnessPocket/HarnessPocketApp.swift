import SwiftUI

@main
struct HarnessPocketApp: App {
    @StateObject private var app = AppState()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(app)
                .onChange(of: scenePhase) { phase in
                    // iOS 会把后台的进程挂起，WebSocket 必然断。
                    // 回到前台且当前不在 ready 时，用同一台主机重连一次。
                    guard phase == .active,
                          let host = app.current,
                          app.phase != .ready else { return }
                    Task { await app.connect(host) }
                }
        }
    }
}
