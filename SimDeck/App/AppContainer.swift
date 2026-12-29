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
    @Published private(set) var modelContainer: ModelContainer?
    @Published private(set) var persistenceError: String?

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
    private let inMemory: Bool

    init(inMemory: Bool = false) {
        self.inMemory = inMemory
        switch PersistenceController.makeContainerResult(inMemory: inMemory) {
        case .success(let container):
            self.modelContainer = container
            self.persistenceError = nil
        case .failure(let error):
            self.modelContainer = nil
            self.persistenceError = error.localizedDescription
        }
        self.keychain = KeychainStore(service: "com.example.simdeck")
        self.reminderScheduler = ReminderScheduler()
        self.bleReader = BLEReaderManager()
        self.usbReader = USBSmartCardReaderManager()
        self.voWiFiManager = VoWiFiManager()
        self.gatewayClient = GatewayClient(keychain: keychain)
        self.bonjourBrowser = BonjourServiceBrowser()
        self.voWiFiEngine = StubVoWiFiEngine()
        TelegramBotController.shared.attach(usbReader: usbReader, voWiFiManager: voWiFiManager)
        ProfilePatrolScheduler.shared.attach(usbReader: usbReader, voWiFiManager: voWiFiManager)
        SMSRuleEngine.shared.attach(voWiFiManager: voWiFiManager)
        LocalGatewayServer.shared.attach(usbReader: usbReader, voWiFiManager: voWiFiManager)
        CloudflareACMEClient.shared.startAutoRenewMonitorIfNeeded()
    }

    func retryPersistence() {
        switch PersistenceController.makeContainerResult(inMemory: inMemory) {
        case .success(let container):
            self.modelContainer = container
            self.persistenceError = nil
        case .failure(let error):
            self.modelContainer = nil
            self.persistenceError = error.localizedDescription
        }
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
