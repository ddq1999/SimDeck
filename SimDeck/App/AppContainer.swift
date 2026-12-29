import Foundation
import Combine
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
    private var readerSyncCancellables: Set<AnyCancellable> = []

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

        // Start USB smartcard monitoring centrally and keep VoWiFi per-card policy/identity synced
        // regardless of which tab is mounted (supports headless Gateway, Patrol, Telegram & StandbyDock).
        if !inMemory {
            usbReader.startMonitoring()
            setupReaderVoWiFiSync()
        }
    }

    private func setupReaderVoWiFiSync() {
        usbReader.$usimIdentity
            .sink { [weak self] newIdentity in
                guard let self else { return }
                self.voWiFiManager.handleIdentityChanged(newIdentity)
                self.syncActiveCardPolicy(identity: newIdentity)
            }
            .store(in: &readerSyncCancellables)

        usbReader.$profiles
            .combineLatest(usbReader.$fallbackICCID)
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.syncActiveCardPolicy(identity: self.usbReader.usimIdentity)
            }
            .store(in: &readerSyncCancellables)
    }

    func syncActiveCardPolicy(identity: USIMIdentity?) {
        let iccid = usbReader.profiles.first(where: \.isEnabled)?.iccid ?? usbReader.fallbackICCID
        voWiFiManager.loadPolicy(iccid: iccid, identity: identity)
        if let identity {
            voWiFiManager.loadCachedRealEPDGIP(for: identity)
        }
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
