import SwiftUI

@main
struct WarmblyApp: App {
    @UIApplicationDelegateAdaptor(PushAppDelegate.self) private var pushDelegate
    @State private var env = AppEnvironment()
    /// Links, pushes and in-app jumps; outside the shell, so a rebuild never loses a request.
    @State private var router = AppRouter()
    @AppStorage(AppearancePreference.storageKey) private var appearance = AppearancePreference.standard
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Export copies an earlier process left; this process's own folders are never in reach of it.
        Task.detached(priority: .utility) { ExportScratch.sweepLeftovers() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .appRoutingRoot()
                .environment(router)
                .environment(env)
                .tint(WTheme.ink)
                .preferredColorScheme(appearance.colorScheme)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                env.realtime.nudge()
                Task.detached(priority: .utility) { ExportScratch.sweepLeftovers() }
            }
        }
    }
}
