import SwiftUI

struct RootContainerView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var colorScheme
    // Use @State instead of @GestureState so release doesn't snap dragTranslation back to 0 before spring runs
    @State private var dragTranslation: CGFloat = 0
    @State private var dragAxisIsHorizontal: Bool? = nil

    private var theme: AppTheme {
        AppTheme(isDark: colorScheme == .dark)
    }

    var body: some View {
        GeometryReader { geo in
            let drawerWidth = min(geo.size.width * 0.82, 336)
            let baseOffset: CGFloat = store.isDrawerOpen ? drawerWidth : 0
            let rawOffset = baseOffset + dragTranslation
            let clampedOffset = min(drawerWidth, max(0, rawOffset))
            let progress = drawerWidth > 0 ? clampedOffset / drawerWidth : 0

            ZStack(alignment: .leading) {
                theme.sidebarBackground
                    .ignoresSafeArea()

                // Left slide-over drawer (Screenshot 2)
                SidebarDrawerView(drawerWidth: drawerWidth)
                    .frame(width: drawerWidth)
                    .offset(x: -drawerWidth * 0.22 * (1 - progress))
                    .opacity(0.4 + 0.6 * progress)
                    .allowsHitTesting(store.isDrawerOpen)

                // Main chat canvas (pushed right with subtle dim)
                ChatScreenView()
                    .frame(width: geo.size.width, height: geo.size.height)
                    .background(theme.background.ignoresSafeArea())
                    .overlay(
                        Color.black
                            .opacity(0.45 * progress)
                            .ignoresSafeArea()
                            .allowsHitTesting(store.isDrawerOpen)
                            .onTapGesture {
                                Haptic.light()
                                withAnimation(.interactiveSpring(response: 0.30, dampingFraction: 0.86)) {
                                    store.isDrawerOpen = false
                                }
                            }
                    )
                    .offset(x: clampedOffset)
                    .shadow(color: Color.black.opacity(0.35 * progress), radius: 18, x: -4, y: 0)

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
            .animation(.easeInOut(duration: 0.2), value: store.toastMessage)
            .simultaneousGesture(
                DragGesture(minimumDistance: 16, coordinateSpace: .local)
                    .onChanged { value in
                        let dx = value.translation.width
                        let dy = value.translation.height
                        if dragAxisIsHorizontal == nil {
                            if abs(dx) > 10 || abs(dy) > 10 {
                                dragAxisIsHorizontal = abs(dx) > abs(dy) * 1.35
                            } else {
                                return
                            }
                        }
                        guard dragAxisIsHorizontal == true else { return }

                        let next: CGFloat
                        if !store.isDrawerOpen && value.startLocation.x < 40 {
                            next = min(drawerWidth, max(0, dx))
                        } else if store.isDrawerOpen {
                            next = max(-drawerWidth, min(0, dx))
                        } else {
                            return
                        }
                        var t = Transaction()
                        t.disablesAnimations = true
                        withTransaction(t) {
                            dragTranslation = next
                        }
                    }
                    .onEnded { value in
                        let wasHorizontal = dragAxisIsHorizontal == true
                        dragAxisIsHorizontal = nil
                        guard wasHorizontal || dragTranslation != 0 else { return }

                        let predicted = value.predictedEndTranslation.width
                        var targetOpen = store.isDrawerOpen
                        if !store.isDrawerOpen && value.startLocation.x < 40 {
                            targetOpen = value.translation.width > drawerWidth * 0.28 || predicted > 150
                        } else if store.isDrawerOpen {
                            targetOpen = !(-value.translation.width > drawerWidth * 0.26 || predicted < -150)
                        }

                        if targetOpen != store.isDrawerOpen {
                            Haptic.light()
                        }
                        withAnimation(.interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
                            if targetOpen && !store.isDrawerOpen {
                                store.activeOverlay = .none
                            }
                            store.isDrawerOpen = targetOpen
                            dragTranslation = 0
                        }
                    }
            )
            .onChange(of: store.isDrawerOpen) { _ in
                if dragAxisIsHorizontal == nil && dragTranslation != 0 {
                    dragTranslation = 0
                }
            }
        }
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
    }
}
