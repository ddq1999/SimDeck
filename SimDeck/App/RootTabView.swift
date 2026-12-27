import SwiftUI

struct RootTabView: View {
    @EnvironmentObject private var container: AppContainer

    var body: some View {
        RootTabContent(smsStore: container.voWiFiManager.smsStore)
    }
}

private struct RootTabContent: View {
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var smsStore: SMSStore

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
                .tag(SimDeckTab.phone)

            GatewayView(bonjourBrowser: container.bonjourBrowser)
                .tabItem {
                    Label("网关", systemImage: "network")
                }
                .tag(SimDeckTab.gateway)
        }
    }
}
