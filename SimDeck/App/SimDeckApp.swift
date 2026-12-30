import SwiftUI
import SwiftData
import UIKit
import UserNotifications

@main
struct SimDeckApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var container = AppContainer()
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @StateObject private var lockWindowController = PrivacyOverlayWindowController()

    init() {
        UNUserNotificationCenter.current().delegate = SimDeckNotificationDelegate.shared
    }

    private var shouldSuppressBackgroundObscure: Bool {
        privacyManager.isAuthenticating || privacyManager.isTransitioningFromAuth
    }

    private var isBackgroundObscured: Bool {
        scenePhase != .active && privacyManager.isUnlocked && !shouldSuppressBackgroundObscure
    }

    private var shouldShowLockOverlay: Bool {
        privacyManager.isAppLockEnabled && (!privacyManager.isUnlocked || isBackgroundObscured)
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if let modelContainer = container.modelContainer {
                    RootTabView()
                        .environmentObject(container)
                        .modelContainer(modelContainer)
                        .alert(
                            "无法切换应用锁",
                            isPresented: Binding(
                                get: { privacyManager.toggleLockAlertError != nil },
                                set: { if !$0 { privacyManager.toggleLockAlertError = nil } }
                            )
                        ) {
                            Button("好", role: .cancel) {
                                privacyManager.toggleLockAlertError = nil
                            }
                        } message: {
                            Text(privacyManager.toggleLockAlertError ?? "")
                        }
                        .onChange(of: scenePhase) { _, newPhase in
                            if newPhase == .background {
                                privacyManager.lockIfNeeded()
                            } else if newPhase == .active {
                                privacyManager.clearAuthTransition()
                                LocalGatewayServer.shared.ensureHealthyOnForeground()
                                BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: container.voWiFiManager)
                                Task {
                                    await CloudflareACMEClient.shared.checkAndAutoRenewIfNeeded()
                                }
                                Task {
                                    await privacyManager.authenticateIfNeededForCurrentLockCycle()
                                }
                            }
                            syncLockWindow()
                        }
                        .onChange(of: privacyManager.isUnlocked) { _, _ in
                            syncLockWindow()
                        }
                        .onChange(of: privacyManager.isAppLockEnabled) { _, _ in
                            syncLockWindow()
                        }
                        .onChange(of: privacyManager.isAuthenticating) { _, _ in
                            syncLockWindow()
                        }
                        .onChange(of: privacyManager.isTransitioningFromAuth) { _, _ in
                            syncLockWindow()
                        }
                        .task {
                            SimDeckNotificationDelegate.shared.onSelectIncomingCall = { [weak appContainer = container] in
                                appContainer?.selectedTab = .phone
                            }
                            syncLockWindow()
                            if scenePhase == .active {
                                await privacyManager.authenticateIfNeededForCurrentLockCycle()
                            }
                        }
                } else {
                    PersistenceErrorView(
                        message: container.persistenceError ?? "本地数据库初始化失败",
                        onRetry: { container.retryPersistence() }
                    )
                }
            }
        }
    }

    private func syncLockWindow() {
        lockWindowController.update(
            visible: shouldShowLockOverlay,
            privacyManager: privacyManager,
            isBackgroundObscured: isBackgroundObscured
        )
    }
}

/// Ensures local SMS and keep-alive reminder notifications present banners & sound in the foreground,
/// while avoiding duplicate incoming-call sound and suppressing redundant incoming-call banners when
/// the in-app incoming call UI is already unobscured.
private final class SimDeckNotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SimDeckNotificationDelegate()
    @MainActor var onSelectIncomingCall: (@MainActor () -> Void)?

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        guard notification.request.identifier == "simdeck.incoming_call" else {
            return [.banner, .list, .sound]
        }
        return await MainActor.run { () -> UNNotificationPresentationOptions in
            let privacy = PrivacyManager.shared
            if privacy.isAppLockEnabled && !privacy.isUnlocked {
                return [.banner, .list]
            }
            let hasModalPresentation = UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
                .flatMap(\.windows)
                .contains { !$0.isHidden && $0.rootViewController?.presentedViewController != nil }
            if hasModalPresentation {
                return [.banner, .list]
            }
            return []
        }
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        if response.notification.request.identifier == "simdeck.incoming_call" {
            Task { @MainActor in
                SimDeckNotificationDelegate.shared.onSelectIncomingCall?()
            }
        }
        completionHandler()
    }
}

/// Hosts `PrivacyLockOverlay` in a dedicated top-level `UIWindow` above all SwiftUI sheets,
/// alerts, and fullScreenCovers so sensitive modals cannot bypass App Lock or leak in App Switcher.
@MainActor
private final class PrivacyOverlayWindowController: ObservableObject {
    private var window: UIWindow?
    private var hostController: UIHostingController<PrivacyLockOverlay>?

    func update(visible: Bool, privacyManager: PrivacyManager, isBackgroundObscured: Bool) {
        if !visible {
            let scene = window?.windowScene
            window?.isHidden = true
            window = nil
            hostController = nil
            scene?.windows.first(where: { !$0.isHidden })?.makeKey()
            return
        }

        let overlayView = PrivacyLockOverlay(
            privacyManager: privacyManager,
            isBackgroundObscured: isBackgroundObscured
        )

        if let host = hostController, let win = window {
            host.rootView = overlayView
            if win.isHidden {
                win.isHidden = false
            }
            if let scene = win.windowScene {
                scene.windows.forEach { if $0 !== win { $0.endEditing(true) } }
            }
            if !isBackgroundObscured && !win.isKeyWindow {
                win.makeKeyAndVisible()
            }
            return
        }

        guard let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive })
            ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            return
        }

        scene.windows.forEach { $0.endEditing(true) }

        let host = UIHostingController(rootView: overlayView)
        host.view.backgroundColor = .clear
        let win = UIWindow(windowScene: scene)
        win.windowLevel = .alert + 1
        win.backgroundColor = .clear
        win.rootViewController = host
        win.isHidden = false
        if !isBackgroundObscured {
            win.makeKeyAndVisible()
        }
        self.hostController = host
        self.window = win
    }
}

private struct PersistenceErrorView: View {
    let message: String
    let onRetry: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "externaldrive.badge.exclamationmark")
                .font(.system(size: 46))
                .foregroundStyle(.orange)
            Text("数据库暂不可用")
                .font(.title3.weight(.bold))
            Text("SimDeck 保留了原有数据库文件，不会自动清空或覆盖。请检查设备剩余空间后重试。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Text(message)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground))
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .padding(.horizontal, 24)
            HStack(spacing: 12) {
                Button("复制诊断信息") {
                    UIPasteboard.general.string = message
                    copied = true
                }
                .buttonStyle(.bordered)
                Button("重试打开数据库") {
                    onRetry()
                }
                .buttonStyle(.borderedProminent)
            }
            if copied {
                Text("已复制诊断信息")
                    .font(.caption2)
                    .foregroundStyle(.green)
            }
        }
        .padding()
    }
}
