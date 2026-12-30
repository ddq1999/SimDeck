import SwiftUI
import UIKit

struct RootTabView: View {
    @EnvironmentObject private var container: AppContainer

    var body: some View {
        RootTabContent(
            smsStore: container.voWiFiManager.smsStore,
            voWiFiManager: container.voWiFiManager
        )
    }
}

private struct RootTabContent: View {
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var smsStore: SMSStore
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var contactStore = ContactLookupStore.shared

    private var incomingCaller: String? {
        if case .incoming(let caller) = voWiFiManager.callState {
            return caller
        }
        return nil
    }

    var body: some View {
        TabView(selection: $container.selectedTab) {
            CardsListView()
                .tabItem {
                    Label("卡片", systemImage: "simcard.2")
                }
                .tag(SimDeckTab.cards)

            ReaderView(bleReader: container.bleReader, usbReader: container.usbReader, voWiFiManager: container.voWiFiManager)
                .tabItem {
                    Label("读卡器", systemImage: "wave.3.right")
                }
                .tag(SimDeckTab.reader)

            MessagesView(voWiFiManager: container.voWiFiManager, smsStore: smsStore)
                .tabItem {
                    Label("信息", systemImage: "message")
                }
                .badge(smsStore.unreadCount)
                .tag(SimDeckTab.messages)

            PhoneView(voWiFiManager: container.voWiFiManager)
                .tabItem {
                    Label("电话", systemImage: "phone")
                }
                .badge(incomingCaller != nil ? Text("!") : nil)
                .tag(SimDeckTab.phone)

            GatewayView(bonjourBrowser: container.bonjourBrowser)
                .tabItem {
                    Label("网关", systemImage: "network")
                }
                .tag(SimDeckTab.gateway)
        }
        .overlay(alignment: .top) {
            if let caller = incomingCaller, container.selectedTab != .phone {
                incomingCallBanner(caller: caller)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { ProfilePatrolScheduler.shared.checkDailySchedule() }
        }
        .alert("需要麦克风权限", isPresented: $voWiFiManager.showMicrophoneSettings) {
            Button("打开设置") {
                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("请在系统设置中允许 SimDeck 使用麦克风，再拨打或接听电话。")
        }
        .animation(reduceMotion ? nil : SimDeckMotion.springSoft, value: voWiFiManager.callState)
        .animation(reduceMotion ? nil : SimDeckMotion.springSoft, value: container.selectedTab)
    }

    private func incomingCallBanner(caller: String) -> some View {
        let trimmed = caller.trimmingCharacters(in: .whitespacesAndNewlines)
        let contactName = trimmed.isEmpty ? nil : contactStore.displayName(forPhoneNumber: trimmed)
        let formattedNumber: String = {
            guard !trimmed.isEmpty else { return "未知来电" }
            return privacyManager.isPrivacyMaskEnabled
                ? CountryCardTheme.maskPhoneNumber(trimmed)
                : trimmed
        }()

        return HStack(spacing: 12) {
            HStack(spacing: 10) {
                ZStack {
                    SimDeckSonarRing(color: .green, size: 34)
                    Circle()
                        .fill(Color.green.opacity(0.18))
                        .frame(width: 36, height: 36)
                    Image(systemName: "phone.arrow.down.left.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.green)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text("VoWiFi 来电")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.green)
                    if let contactName, !contactName.isEmpty {
                        Text(contactName)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(formattedNumber)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(formattedNumber)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture {
                container.selectedTab = .phone
            }

            HStack(spacing: 8) {
                Button {
                    SimDeckHaptics.medium()
                    Task { await voWiFiManager.hangupCall() }
                } label: {
                    Label("挂断", systemImage: "phone.down.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.red, in: Circle())
                }
                .buttonStyle(SimDeckPressButtonStyle())
                .accessibilityLabel("挂断来电")

                Button {
                    SimDeckHaptics.success()
                    container.selectedTab = .phone
                    Task { await voWiFiManager.answerCall() }
                } label: {
                    Label("接听", systemImage: "phone.fill")
                        .labelStyle(.iconOnly)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                        .background(Color.green, in: Circle())
                }
                .buttonStyle(SimDeckPressButtonStyle())
                .accessibilityLabel("接听来电")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .simDeckGlass(cornerRadius: 20)
    }
}
