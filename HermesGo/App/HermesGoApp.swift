import SwiftUI

@main
struct HermesGoApp: App {
    @StateObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let isDemo = ProcessInfo.processInfo.arguments.contains("--uitest-demo")
        CrashDiagnostics.shared.install(isDemoMode: isDemo)
        _store = StateObject(wrappedValue: AppStore(demoMode: isDemo))
    }

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(store)
                .environmentObject(store.telemetry)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
                .onChange(of: scenePhase) { newPhase in
                    store.handleScenePhase(newPhase)
                }
        }
    }
}
