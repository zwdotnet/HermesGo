import SwiftUI

@main
struct HermesGoApp: App {
    @StateObject private var store: AppStore

    init() {
        let isDemo = ProcessInfo.processInfo.arguments.contains("--uitest-demo")
        _store = StateObject(wrappedValue: AppStore(demoMode: isDemo))
    }

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environmentObject(store)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
    }
}
