import Foundation
import SwiftUI
import LocalAuthentication

@MainActor
final class PrivacyManager: ObservableObject {
    static let shared = PrivacyManager()

    @Published var isAppLockEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isAppLockEnabled, forKey: Keys.appLockEnabled)
            if !isAppLockEnabled {
                isUnlocked = true
            }
        }
    }
    @Published var isPrivacyMaskEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isPrivacyMaskEnabled, forKey: Keys.privacyMaskEnabled)
        }
    }
    @Published var isUnlocked: Bool
    @Published private(set) var isAuthenticating = false
    @Published private(set) var isTransitioningFromAuth = false
    @Published var lastAuthError: String?
    @Published var toggleLockAlertError: String?
    private(set) var shouldAutoAuthenticate: Bool
    private var authTransitionResetTask: Task<Void, Never>?

    private enum Keys {
        static let appLockEnabled = "simdeck.privacy.app_lock_enabled"
        static let privacyMaskEnabled = "simdeck.privacy.mask_enabled"
    }

    private init() {
        let lockOn = UserDefaults.standard.bool(forKey: Keys.appLockEnabled)
        self.isAppLockEnabled = lockOn
        self.isPrivacyMaskEnabled = UserDefaults.standard.bool(forKey: Keys.privacyMaskEnabled)
        self.isUnlocked = !lockOn
        self.shouldAutoAuthenticate = lockOn
    }

    var biometryLabel: String {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            return "设备密码"
        }
        switch ctx.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        @unknown default: return "生物识别"
        }
    }

    var biometrySystemImage: String {
        let ctx = LAContext()
        var err: NSError?
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &err) else {
            return "lock.fill"
        }
        switch ctx.biometryType {
        case .faceID: return "faceid"
        case .touchID: return "touchid"
        case .opticID: return "opticid"
        @unknown default: return "lock.shield.fill"
        }
    }

    func lockIfNeeded() {
        clearAuthTransition()
        if isAppLockEnabled {
            isUnlocked = false
            shouldAutoAuthenticate = true
        }
    }

    func clearAuthTransition() {
        authTransitionResetTask?.cancel()
        authTransitionResetTask = nil
        if isTransitioningFromAuth {
            isTransitioningFromAuth = false
        }
    }

    private func beginAuthTransitionGraceWindow() {
        authTransitionResetTask?.cancel()
        isTransitioningFromAuth = true
        authTransitionResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.isTransitioningFromAuth = false
            self?.authTransitionResetTask = nil
        }
    }

    func authenticateIfNeededForCurrentLockCycle() async {
        guard isAppLockEnabled, !isUnlocked, shouldAutoAuthenticate, !isAuthenticating else { return }
        shouldAutoAuthenticate = false
        _ = await authenticate()
    }

    func authenticate(reason: String = "解锁 SimDeck 以查看卡片与短信") async -> Bool {
        guard !isAuthenticating else { return false }
        clearAuthTransition()
        isAuthenticating = true
        shouldAutoAuthenticate = false
        lastAuthError = nil
        var didPresentSystemAuth = false
        defer {
            if didPresentSystemAuth {
                beginAuthTransitionGraceWindow()
            }
            isAuthenticating = false
        }

        let context = LAContext()
        context.localizedFallbackTitle = "使用密码"
        var error: NSError?

        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            lastAuthError = error?.localizedDescription ?? "当前设备未设置锁屏密码或生物识别，无法验证身份"
            return false
        }

        do {
            didPresentSystemAuth = true
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            if ok {
                isUnlocked = true
            }
            return ok
        } catch {
            let nsErr = error as NSError
            if nsErr.code == LAError.notInteractive.rawValue {
                if !isUnlocked {
                    shouldAutoAuthenticate = true
                }
            } else if nsErr.code != LAError.userCancel.rawValue
                        && nsErr.code != LAError.appCancel.rawValue
                        && nsErr.code != LAError.systemCancel.rawValue {
                lastAuthError = error.localizedDescription
            }
            return false
        }
    }

    func toggleAppLock() {
        toggleLockAlertError = nil
        if isAppLockEnabled {
            Task {
                let ok = await authenticate(reason: "验证身份以关闭应用锁")
                if ok {
                    isAppLockEnabled = false
                } else if let err = lastAuthError {
                    toggleLockAlertError = err
                }
            }
        } else {
            Task {
                let ok = await authenticate(reason: "验证身份以开启应用锁")
                if ok {
                    isAppLockEnabled = true
                    isUnlocked = true
                    shouldAutoAuthenticate = false
                } else if let err = lastAuthError {
                    toggleLockAlertError = err
                }
            }
        }
    }

    func maskIdentifier(_ value: String, keepPrefix: Int = 3, keepSuffix: Int = 4) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.count <= keepPrefix + keepSuffix {
            return String(repeating: "•", count: max(4, trimmed.count))
        }
        return "\(trimmed.prefix(keepPrefix))••••\(trimmed.suffix(keepSuffix))"
    }

    func maskSMSPreview(_ body: String) -> String {
        guard !body.isEmpty else { return "" }
        return "••••••••••••（打码模式已开启）"
    }
}

struct PrivacyLockOverlay: View {
    @ObservedObject var privacyManager: PrivacyManager
    let isBackgroundObscured: Bool

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            if !isBackgroundObscured {
                VStack(spacing: 18) {
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.14))
                            .frame(width: 84, height: 84)
                        Image(systemName: privacyManager.biometrySystemImage)
                            .font(.system(size: 38, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                    }

                    VStack(spacing: 6) {
                        Text("SimDeck 已锁定")
                            .font(.title3.weight(.bold))
                        Text("使用 \(privacyManager.biometryLabel) 解锁以查看卡片、短信和诊断信息")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 28)
                    }

                    Button {
                        Task {
                            await privacyManager.authenticate()
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: privacyManager.biometrySystemImage)
                            Text("点击解锁")
                        }
                        .font(.headline)
                        .padding(.horizontal, 28)
                        .padding(.vertical, 12)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(privacyManager.isAuthenticating)

                    if let err = privacyManager.lastAuthError {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                    }
                }
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(.secondary)
                    Text("SimDeck")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
