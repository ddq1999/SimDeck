import Foundation
import SwiftData

enum SimDeckTab: Hashable {
    case cards
    case reader
    case messages
    case phone
    case gateway
}

@MainActor
final class AppContainer: ObservableObject {
    let modelContainer: ModelContainer
    let keychain: KeychainStore
    let reminderScheduler: ReminderScheduler
    let bleReader: BLEReaderManager
    let usbReader: USBSmartCardReaderManager
    let voWiFiManager: VoWiFiManager
    let gatewayClient: GatewayClient
    let bonjourBrowser: BonjourServiceBrowser
    let voWiFiEngine: any VoWiFiEngineProtocol

    @Published var selectedTab: SimDeckTab = .cards
    @Published var pendingDialNumber: String?
    @Published var pendingSMSRecipient: String?

    init(inMemory: Bool = false) {
        self.modelContainer = PersistenceController.makeContainer(inMemory: inMemory)
        self.keychain = KeychainStore(service: "com.example.simdeck")
        self.reminderScheduler = ReminderScheduler()
        self.bleReader = BLEReaderManager()
        self.usbReader = USBSmartCardReaderManager()
        self.voWiFiManager = VoWiFiManager()
        self.gatewayClient = GatewayClient(keychain: keychain)
        self.bonjourBrowser = BonjourServiceBrowser()
        self.voWiFiEngine = StubVoWiFiEngine()
        TelegramBotController.shared.attach(usbReader: usbReader, voWiFiManager: voWiFiManager)
    }

    func openDialer(number: String) {
        pendingDialNumber = number.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedTab = .phone
    }

    func openComposeSMS(to number: String) {
        pendingSMSRecipient = number.trimmingCharacters(in: .whitespacesAndNewlines)
        selectedTab = .messages
    }
}
