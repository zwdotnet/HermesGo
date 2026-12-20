import SwiftUI

struct RootContainerView: View {
    @EnvironmentObject var store: AppStore
    @EnvironmentObject var navigation: AppNavigationStore
    @EnvironmentObject var preferences: AppPreferencesStore
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var drawerDrag = DrawerDragController()

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark, typography: preferences.typography)
    }

    var body: some View {
        GeometryReader { geo in
            let drawerWidth = min(geo.size.width * 0.82, 336)

            DrawerOffsetContainer(
                drawerWidth: drawerWidth,
                isDrawerOpen: navigation.isDrawerOpen,
                theme: theme,
                drawerDrag: drawerDrag,
                onTapBackdrop: {
                    Haptic.light()
                    withAnimation(MotionCurves.drawer) {
                        navigation.isDrawerOpen = false
                    }
                },
                sidebar: {
                    SidebarDrawerView(drawerWidth: drawerWidth)
                },
                main: {
                    ChatScreenView()
                }
            )
            .background(
                WindowDrawerPanInstaller(
                    isOpen: navigation.isDrawerOpen,
                    isEnabled: navigation.activeOverlay == .none,
                    drawerWidth: drawerWidth,
                    onPanBegan: {
                        drawerDrag.isDragging = true
                        if !navigation.isDrawerOpen && navigation.activeOverlay != .none {
                            navigation.activeOverlay = .none
                        }
                    },
                    onPanChanged: { dx in
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) {
                            drawerDrag.dragTranslation = dx
                        }
                    },
                    onPanEnded: { targetOpen in
                        if targetOpen != navigation.isDrawerOpen {
                            Haptic.light()
                        }
                        withAnimation(MotionCurves.drawer) {
                            if targetOpen && !navigation.isDrawerOpen {
                                navigation.activeOverlay = .none
                            }
                            navigation.isDrawerOpen = targetOpen
                            drawerDrag.dragTranslation = 0
                            drawerDrag.isDragging = false
                        }
                    }
                )
                .frame(width: 0, height: 0)
            )
            .overlay(toastOverlay)
        }
        .background(theme.sidebarBackground.ignoresSafeArea())
        .environment(\.openURL, OpenURLAction { url in
            store.openLink(url)
            return .handled
        })
        .sheet(isPresented: $navigation.isSettingsPresented) {
            injectEnvironment(SettingsView())
        }
        .sheet(isPresented: $navigation.isServerSetupPresented) {
            injectEnvironment(ServerSetupView(editingProfile: nil))
        }
        .sheet(isPresented: $navigation.isCronSheetPresented) {
            injectEnvironment(CronJobsView())
        }
        .sheet(isPresented: $navigation.isNetworkReportPresented) {
            injectEnvironment(NetworkReportView())
        }
        .sheet(isPresented: $navigation.isBookmarksPresented) {
            injectEnvironment(BookmarksSheetView())
        }
        .sheet(item: $navigation.activeBrowserRequest) { req in
            InAppBrowserSheet(
                request: req,
                theme: theme,
                authServerBaseURL: store.connection.activeServer?.normalizedBaseURL,
                authCookies: store.browserAuthCookies,
                authBearerToken: store.browserAuthBearerToken
            )
            .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
        }
    }

    private func injectEnvironment<V: View>(_ view: V) -> some View {
        view
            .environmentObject(store)
            .environmentObject(store.preferences)
            .environmentObject(store.navigation)
            .environmentObject(store.connection)
            .environmentObject(store.sessionList)
            .environmentObject(store.timeline)
            .environmentObject(store.composer)
            .environmentObject(store.modelConfig)
            .environmentObject(store.telemetry)
            .preferredColorScheme(preferences.colorSchemePreference.colorScheme)
    }

    @ViewBuilder
    private var toastOverlay: some View {
        Group {
            if let toast = navigation.toastMessage {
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
        .animation(MotionCurves.swift, value: navigation.toastMessage)
    }
}

/// Scoped offset container so live 120Hz drag updates only touch `.offset(x:)` & dim opacity
/// without re-running `SidebarDrawerView` or `ChatScreenView` bodies, and with zero sidebar transform drift.
private struct DrawerOffsetContainer<Sidebar: View, Main: View>: View {
    let drawerWidth: CGFloat
    let isDrawerOpen: Bool
    let theme: AppTheme
    @ObservedObject var drawerDrag: DrawerDragController
    let onTapBackdrop: () -> Void
    @ViewBuilder let sidebar: () -> Sidebar
    @ViewBuilder let main: () -> Main

    var body: some View {
        let baseOffset: CGFloat = isDrawerOpen ? drawerWidth : 0
        let clampedOffset = min(drawerWidth, max(0, baseOffset + drawerDrag.dragTranslation))
        let progress = drawerWidth > 0 ? clampedOffset / drawerWidth : 0

        ZStack(alignment: .leading) {
            theme.sidebarBackground
                .ignoresSafeArea()

            // Fixed-position sidebar (zero transform/offset shift -> 100% pixel-accurate hit-testing on iOS 15)
            sidebar()
                .frame(width: drawerWidth)
                .opacity(0.35 + 0.65 * progress)
                .allowsHitTesting(isDrawerOpen && !drawerDrag.isDragging)
                .accessibilityHidden(!isDrawerOpen)

            // Main chat canvas sliding cleanly over sidebar
            main()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .allowsHitTesting(!isDrawerOpen)
                .accessibilityHidden(isDrawerOpen)
                .background(theme.background.ignoresSafeArea())
                .overlay(
                    Color.black
                        .opacity(0.45 * progress)
                        .ignoresSafeArea()
                        .allowsHitTesting(isDrawerOpen)
                        .onTapGesture(perform: onTapBackdrop)
                )
                .offset(x: clampedOffset)
                .shadow(color: progress > 0.01 ? Color.black.opacity(0.35 * progress) : .clear, radius: 18, x: -4, y: 0)
        }
        .animation(drawerDrag.isDragging ? nil : MotionCurves.drawer, value: isDrawerOpen)
    }
}
