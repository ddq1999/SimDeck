import SwiftUI
import UIKit

/// OLED pure-black anti-burn-in standby dashboard for overnight plugged-in gateway operation.
/// Disables auto-lock while open and restores it cleanly when dismissed.
struct StandbyDockView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject private var botController = TelegramBotController.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @State private var driftOffset: CGSize = .zero
    @State private var showExitHint = true
    @State private var hintHideTask: Task<Void, Never>?

    private var shouldKeepAwake: Bool {
        scenePhase == .active && (!privacyManager.isAppLockEnabled || privacyManager.isUnlocked)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TimelineView(.everyMinute) { ctx in
                let timeStr = ctx.date.formatted(date: .omitted, time: .shortened)
                let dateStr = ctx.date.formatted(date: .abbreviated, time: .omitted)

                VStack(spacing: 18) {
                    VStack(spacing: 4) {
                        Text(timeStr)
                            .font(.system(size: 76, weight: .ultraLight, design: .rounded).monospacedDigit())
                            .foregroundStyle(Color.white.opacity(0.42))
                        Text(dateStr)
                            .font(.subheadline)
                            .foregroundStyle(Color.white.opacity(0.24))
                    }

                    HStack(spacing: 12) {
                        statusChip(
                            ok: usbReader.connectedSlotName != nil,
                            label: usbReader.connectedSlotName == nil ? "读卡器断开" : "读卡器在线"
                        )
                        statusChip(
                            ok: voWiFiManager.imsRegistration != nil,
                            label: {
                                guard voWiFiManager.imsRegistration != nil else { return "VoWiFi 离线" }
                                let num = voWiFiManager.currentPhoneNumber
                                guard !num.isEmpty else { return "VoWiFi 在线" }
                                return privacyManager.isPrivacyMaskEnabled ? CountryCardTheme.maskPhoneNumber(num) : num
                            }()
                        )
                        statusChip(
                            ok: botController.isPolling,
                            label: botController.isPolling ? "TG 远控在线" : "TG 未监听"
                        )
                    }
                    .padding(.horizontal, 12)

                    if let active = usbReader.profiles.first(where: { $0.isEnabled }) {
                        let flag = metadataStore.displayFlag(for: active)
                        let title = metadataStore.displayTitle(for: active)
                        Text("\(flag) \(title)")
                            .font(.caption)
                            .foregroundStyle(Color.white.opacity(0.22))
                    }

                    if showExitHint {
                        Text("双击屏幕退出挂机模式")
                            .font(.caption2)
                            .foregroundStyle(Color.white.opacity(0.18))
                            .padding(.top, 10)
                    }
                }
                .offset(driftOffset)
                .onChange(of: timeStr) { _, _ in
                    guard !reduceMotion else {
                        driftOffset = .zero
                        return
                    }
                    // Gentle pixel shift every minute to prevent OLED burn-in
                    withAnimation(.easeInOut(duration: 1.0)) {
                        driftOffset = CGSize(
                            width: CGFloat.random(in: -14...14),
                            height: CGFloat.random(in: -18...18)
                        )
                    }
                }
                .onChange(of: reduceMotion) { _, reduced in
                    if reduced {
                        driftOffset = .zero
                    }
                }
            }
        }
        .statusBarHidden(true)
        .contentShape(Rectangle())
        .highPriorityGesture(
            TapGesture(count: 2).onEnded {
                SimDeckHaptics.light()
                dismiss()
            }
        )
        .onTapGesture(count: 1) {
            revealExitHint(for: 3)
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = shouldKeepAwake
            revealExitHint(for: 5)
        }
        .onChange(of: shouldKeepAwake) { _, keepAwake in
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
        .onDisappear {
            hintHideTask?.cancel()
            hintHideTask = nil
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func revealExitHint(for seconds: Int) {
        hintHideTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeIn(duration: 0.2)) {
            showExitHint = true
        }
        hintHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) {
                showExitHint = false
            }
        }
    }

    private func statusChip(ok: Bool, label: String) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill((ok ? Color.green : Color.orange).opacity(0.55))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.32))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
    }
}
