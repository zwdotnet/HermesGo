import AgentAppCore
import SwiftUI

@main
struct HermesGoApp: App {
    @StateObject private var store: AppStore
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let isDemo = ProcessInfo.processInfo.arguments.contains("--uitest-demo")
        AgentAppIdentity.configure(.hermesGoDefault)
        LinkResolver.fileDownloadURLBuilder = { fsPath, context in
            LinkResolver.buildHermesDownloadURL(fsPath: fsPath, context: context)
        }

        let registry = AgentBackendRegistry()
        registry.register(.hermes, isDefault: true) {
            HermesBackend()
        }

        CrashDiagnostics.shared.install(isDemoMode: isDemo)
        _store = StateObject(wrappedValue: AppStore(demoMode: isDemo, backendRegistry: registry))
    }

    var body: some Scene {
        WindowGroup {
            AppRootThemeWrapper(store: store, preferences: store.preferences)
                .environmentObject(store)
                .environmentObject(store.preferences)
                .environmentObject(store.navigation)
                .environmentObject(store.connection)
                .environmentObject(store.sessionList)
                .environmentObject(store.timeline)
                .environmentObject(store.composer)
                .environmentObject(store.modelConfig)
                .environmentObject(store.telemetry)
                .onChange(of: scenePhase) { newPhase in
                    store.handleScenePhase(newPhase)
                }
        }
    }
}

/// Scoped root theme wrapper so `preferredColorScheme` tracks `AppPreferencesStore` cleanly.
private struct AppRootThemeWrapper: View {
    let store: AppStore
    @ObservedObject var preferences: AppPreferencesStore

    var body: some View {
        RootContainerView()
            .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
    }
}
