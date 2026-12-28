import SwiftUI
import SwiftData

@main
struct SimDeckApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var container = AppContainer()
    @ObservedObject private var privacyManager = PrivacyManager.shared

    var body: some Scene {
        WindowGroup {
            ZStack {
                RootTabView()
                    .environmentObject(container)
                    .modelContainer(container.modelContainer)

                if privacyManager.isAppLockEnabled && (!privacyManager.isUnlocked || scenePhase != .active) {
                    PrivacyLockOverlay(
                        privacyManager: privacyManager,
                        isBackgroundObscured: scenePhase != .active && privacyManager.isUnlocked
                    )
                    .transition(.opacity)
                    .zIndex(999)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: privacyManager.isUnlocked)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    privacyManager.lockIfNeeded()
                } else if newPhase == .active, privacyManager.isAppLockEnabled, !privacyManager.isUnlocked {
                    Task {
                        await privacyManager.authenticate()
                    }
                }
            }
            .task {
                if privacyManager.isAppLockEnabled && !privacyManager.isUnlocked {
                    await privacyManager.authenticate()
                }
            }
        }
    }
}
