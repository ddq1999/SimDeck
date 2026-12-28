import SwiftUI
import SwiftData
import UIKit

@main
struct SimDeckApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var container = AppContainer()
    @ObservedObject private var privacyManager = PrivacyManager.shared

    var body: some Scene {
        WindowGroup {
            Group {
                if let modelContainer = container.modelContainer {
                    ZStack {
                        RootTabView()
                            .environmentObject(container)
                            .modelContainer(modelContainer)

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
                } else {
                    PersistenceErrorView(
                        message: container.persistenceError ?? "本地数据库初始化失败",
                        onRetry: { container.retryPersistence() }
                    )
                }
            }
        }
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
