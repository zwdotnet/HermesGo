import SwiftUI

struct RootContainerView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var colorScheme

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: store.typography)
    }

    var body: some View {
        let drawerWidth = min(UIScreen.main.bounds.width * 0.82, 336)

        ZStack {
            NativeDrawerContainerView(
                isOpen: $store.isDrawerOpen,
                swipeEnabled: store.activeOverlay == .none,
                sidebarBackgroundColor: UIColor(theme.sidebarBackground),
                onWillBeginOpening: {
                    if store.activeOverlay != .none {
                        store.activeOverlay = .none
                    }
                },
                sidebar: {
                    SidebarDrawerView(drawerWidth: drawerWidth)
                        .environmentObject(store)
                        .environmentObject(store.telemetry)
                        .preferredColorScheme(store.colorSchemePreference.colorScheme)
                },
                main: {
                    ChatScreenView()
                        .environmentObject(store)
                        .environmentObject(store.telemetry)
                        .preferredColorScheme(store.colorSchemePreference.colorScheme)
                        .environment(\.openURL, OpenURLAction { url in
                            store.openLink(url)
                            return .handled
                        })
                }
            )
            .ignoresSafeArea(.container, edges: .vertical)

            // Toast notification banner
            if let toast = store.toastMessage {
                VStack {
                    Text(toast)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(
                            Capsule()
                                .fill(Color(hex: 0x26272E).opacity(0.96))
                                .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.8))
                        )
                        .shadow(color: .black.opacity(0.3), radius: 10, y: 4)
                        .padding(.top, 54)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
                .transition(.move(edge: .top).combined(with: .opacity))
                .zIndex(50)
                .allowsHitTesting(false)
            }
        }
        .animation(MotionCurves.swift, value: store.toastMessage)
        .background(theme.sidebarBackground.ignoresSafeArea())
        .environment(\.openURL, OpenURLAction { url in
            store.openLink(url)
            return .handled
        })
        .sheet(isPresented: $store.isSettingsPresented) {
            SettingsView()
                .environmentObject(store)
                .environmentObject(store.telemetry)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
        .sheet(isPresented: $store.isServerSetupPresented) {
            ServerSetupView(editingProfile: nil)
                .environmentObject(store)
                .environmentObject(store.telemetry)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
        .sheet(isPresented: $store.isCronSheetPresented) {
            CronJobsView()
                .environmentObject(store)
                .environmentObject(store.telemetry)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
        .sheet(isPresented: $store.isNetworkReportPresented) {
            NetworkReportView()
                .environmentObject(store)
                .environmentObject(store.telemetry)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
        .sheet(item: $store.activeBrowserRequest) { req in
            InAppBrowserSheet(
                request: req,
                theme: theme,
                authServerBaseURL: store.activeServer?.normalizedBaseURL,
                authCookies: store.browserAuthCookies,
                authBearerToken: store.browserAuthBearerToken
            )
            .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
    }
}
