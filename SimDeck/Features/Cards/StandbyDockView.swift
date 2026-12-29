import SwiftUI
import UIKit

/// OLED pure-black anti-burn-in standby dashboard for overnight plugged-in gateway operation.
/// Disables auto-lock while open and restores it cleanly when dismissed.
struct StandbyDockView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject private var botController = TelegramBotController.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @State private var driftOffset: CGSize = .zero
    @State private var showExitHint = true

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

                    HStack(spacing: 18) {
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
                    // Gentle pixel shift every minute to prevent OLED burn-in
                    withAnimation(.easeInOut(duration: 1.0)) {
                        driftOffset = CGSize(
                            width: CGFloat.random(in: -14...14),
                            height: CGFloat.random(in: -18...18)
                        )
                    }
                }
            }
        }
        .statusBarHidden(true)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            dismiss()
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                withAnimation(.easeOut(duration: 1.0)) {
                    showExitHint = false
                }
            }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    private func statusChip(ok: Bool, label: String) -> some View {
        HStack(spacing: 6) {
            Circle()
                .fill((ok ? Color.green : Color.orange).opacity(0.55))
                .frame(width: 7, height: 7)
            Text(label)
                .font(.caption.monospacedDigit())
                .foregroundStyle(Color.white.opacity(0.32))
                .lineLimit(1)
        }
    }
}
