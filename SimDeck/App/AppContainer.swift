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
            backfillMetadataFromStoredCards()
            usbReader.startMonitoring()
            setupReaderVoWiFiSync()
        }
    }

    /// Non-destructively backfills missing phone numbers/nicknames/carriers from SwiftData `SimCardRecord`
    /// into `ProfileMetadataStore` so eUICC notifications and Web Console always display saved phone numbers.
    private func backfillMetadataFromStoredCards() {
        guard let modelContainer else { return }
        let ctx = ModelContext(modelContainer)
        guard let cards = try? ctx.fetch(FetchDescriptor<SimCardRecord>()) else { return }
        let store = ProfileMetadataStore.shared
        for card in cards {
            let digits = card.iccid.filter(\.isNumber)
            guard digits.count >= 10 else { continue }
            var meta = store.metadata(for: digits) ?? ProfileMetadata()
            var changed = false
            let nick = card.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
            let carrier = card.carrier.trimmingCharacters(in: .whitespacesAndNewlines)
            let phone = card.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
            if meta.nickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !nick.isEmpty {
                meta.nickname = nick
                changed = true
            }
            if meta.carrier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !carrier.isEmpty {
                meta.carrier = carrier
                changed = true
            }
            if meta.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !phone.isEmpty {
                meta.phoneNumber = phone
                changed = true
            }
            if changed {
                store.setMetadata(meta, for: digits)
            }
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
