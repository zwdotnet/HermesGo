import SwiftUI

struct RootContainerView: View {
    @EnvironmentObject var store: AppStore
    @Environment(\.colorScheme) private var colorScheme
    @GestureState private var dragTranslation: CGFloat = 0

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
                DragGesture(minimumDistance: 22, coordinateSpace: .local)
                    .updating($dragTranslation) { value, state, _ in
                        let isHorizontal = abs(value.translation.width) > abs(value.translation.height) * 1.4
                        guard isHorizontal else { return }
                        if !store.isDrawerOpen && value.startLocation.x < 36 && value.translation.width > 0 {
                            state = value.translation.width
                        } else if store.isDrawerOpen && value.translation.width < 0 {
                            state = value.translation.width
                        }
                    }
                    .onEnded { value in
                        let isHorizontal = abs(value.translation.width) > abs(value.translation.height) * 1.2
                        guard isHorizontal else { return }
                        let predicted = value.predictedEndTranslation.width
                        withAnimation(.interactiveSpring(response: 0.30, dampingFraction: 0.86)) {
                            if !store.isDrawerOpen && value.startLocation.x < 36 && (value.translation.width > drawerWidth * 0.32 || predicted > 160) {
                                store.activeOverlay = .none
                                store.isDrawerOpen = true
                            } else if store.isDrawerOpen && (-value.translation.width > drawerWidth * 0.28 || predicted < -160) {
                                store.isDrawerOpen = false
                            }
                        }
                    }
            )
        }
        .sheet(isPresented: $store.isSettingsPresented) {
            SettingsView()
                .environmentObject(store)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
        .sheet(isPresented: $store.isServerSetupPresented) {
            ServerSetupView(editingProfile: nil)
                .environmentObject(store)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
        .sheet(isPresented: $store.isCronSheetPresented) {
            CronJobsView()
                .environmentObject(store)
                .preferredColorScheme(store.colorSchemePreference.colorScheme)
        }
    }
}
