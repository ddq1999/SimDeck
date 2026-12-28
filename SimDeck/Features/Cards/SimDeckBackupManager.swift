import Foundation
import SwiftUI
import SwiftData
import UniformTypeIdentifiers

struct SimDeckBackupSnapshot: Codable {
    struct BillDTO: Codable {
        let id: UUID
        let title: String
        let amount: Double
        let currency: String
        let date: Date
        let notes: String
    }

    struct CardDTO: Codable {
        let id: UUID
        let nickname: String
        let iccid: String
        let carrier: String
        let countryCode: String
        let phoneNumber: String
        let kindRaw: String
        let expiryDate: Date?
        let renewalCycleDays: Int
        let autoRenewReminderEnabled: Bool
        let reminderLeadDays: Int
        let notes: String
        let createdAt: Date
        let bills: [BillDTO]
    }

    var schemaVersion: Int = 1
    var exportedAt: Date = Date()
    var cards: [CardDTO]
    var keepAliveHistory: [String: [Double]]
    var profileMetadata: [String: ProfileMetadata]
    var carrierIconURLs: [String: String]
    var cardThemeOverrides: [String: String]
    var maskedCardIDs: [String]
    var customIMEI: String?
    var smsMessages: [SMSMessage]?
    var callHistory: [VoWiFiCallRecord]?
    var cardGroupsList: [String]?
    var cardGroupMap: [String: String]?
    var cardOrderIDs: [String]?
    var linkedAccounts: [String: [LinkedAccountItem]]?
    var smsTemplates: [SMSTemplateItem]?
    var lpaVaultItems: [LPAVaultItem]?
}

struct SimDeckBackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
enum SimDeckBackupManager {
    private static let customIMEIKey = "simdeck.custom_imei.v1"

    static func makeBackupData(
        cards: [SimCardRecord],
        smsStore: SMSStore? = nil,
        includeSMS: Bool = false,
        voWiFiManager: VoWiFiManager? = nil,
        includeCalls: Bool = false,
        includeLPAVault: Bool = false
    ) throws -> Data {
        let cardDTOs: [SimDeckBackupSnapshot.CardDTO] = cards.map { card in
            let bills = card.bills.map {
                SimDeckBackupSnapshot.BillDTO(
                    id: $0.id,
                    title: $0.title,
                    amount: $0.amount,
                    currency: $0.currency,
                    date: $0.date,
                    notes: $0.notes
                )
            }
            return SimDeckBackupSnapshot.CardDTO(
                id: card.id,
                nickname: card.nickname,
                iccid: card.iccid,
                carrier: card.carrier,
                countryCode: card.countryCode,
                phoneNumber: card.phoneNumber,
                kindRaw: card.kindRaw,
                expiryDate: card.expiryDate,
                renewalCycleDays: card.renewalCycleDays,
                autoRenewReminderEnabled: card.autoRenewReminderEnabled,
                reminderLeadDays: card.reminderLeadDays,
                notes: card.notes,
                createdAt: card.createdAt,
                bills: bills
            )
        }

        // Ensure legacy single keep-alive keys are included in snapshot
        for card in cards {
            _ = KeepAliveHistoryStore.shared.timestamps(for: card.id)
        }

        let snapshot = SimDeckBackupSnapshot(
            schemaVersion: 1,
            exportedAt: Date(),
            cards: cardDTOs,
            keepAliveHistory: KeepAliveHistoryStore.shared.exportAll(),
            profileMetadata: ProfileMetadataStore.shared.exportAll(),
            carrierIconURLs: CarrierIconStore.shared.exportURLs(),
            cardThemeOverrides: CardVisualStore.shared.exportThemeOverrides(),
            maskedCardIDs: CardVisualStore.shared.exportMaskedCardIDs(),
            customIMEI: UserDefaults.standard.string(forKey: customIMEIKey),
            smsMessages: includeSMS ? smsStore?.exportAll() : nil,
            callHistory: includeCalls ? voWiFiManager?.callHistory : nil,
            cardGroupsList: CardOrganizationStore.shared.exportGroupsList(),
            cardGroupMap: CardOrganizationStore.shared.exportCardGroupMap(),
            cardOrderIDs: CardOrganizationStore.shared.exportOrderedIDs(),
            linkedAccounts: LinkedAccountsStore.shared.exportAll(),
            smsTemplates: SMSTemplateStore.shared.exportAll(),
            lpaVaultItems: includeLPAVault ? LPAVaultStore.shared.exportAll() : nil
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(snapshot)
    }

    struct ImportResult {
        let addedCards: Int
        let updatedCards: Int
        let addedBills: Int
        let addedSMS: Int
        let addedCalls: Int
    }

    enum BackupError: LocalizedError {
        case unsupportedSchema(Int)

        var errorDescription: String? {
            switch self {
            case .unsupportedSchema(let version):
                return "不支持的备份格式版本（schemaVersion=\(version)），请更新 SimDeck 后重试。"
            }
        }
    }

    static func importBackup(
        data: Data,
        modelContext: ModelContext,
        existingCards: [SimCardRecord],
        reminderScheduler: ReminderScheduler,
        smsStore: SMSStore? = nil,
        voWiFiManager: VoWiFiManager? = nil
    ) async throws -> ImportResult {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(SimDeckBackupSnapshot.self, from: data)

        guard snapshot.schemaVersion >= 1 && snapshot.schemaVersion <= 1 else {
            throw BackupError.unsupportedSchema(snapshot.schemaVersion)
        }

        // Perform SwiftData mutations in an isolated context and explicitly save before mutating auxiliary stores
        let importContext = ModelContext(modelContext.container)
        importContext.autosaveEnabled = false
        let fetchedExisting = try importContext.fetch(FetchDescriptor<SimCardRecord>())

        var addedCards = 0
        var updatedCards = 0
        var addedBills = 0
        var idMap: [UUID: UUID] = [:]
        var cardsByID: [UUID: SimCardRecord] = Dictionary(uniqueKeysWithValues: fetchedExisting.map { ($0.id, $0) })
        var cardsByICCID: [String: SimCardRecord] = [:]
        for card in fetchedExisting {
            let clean = card.iccid.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty, cardsByICCID[clean] == nil {
                cardsByICCID[clean] = card
            }
        }

        var cardsToRemind: [SimCardRecord] = []

        for dto in snapshot.cards {
            let cleanICCID = dto.iccid.trimmingCharacters(in: .whitespacesAndNewlines)
            let matched = cardsByID[dto.id] ?? (cleanICCID.isEmpty ? nil : cardsByICCID[cleanICCID])

            let target: SimCardRecord
            if let existing = matched {
                existing.nickname = dto.nickname
                existing.iccid = dto.iccid
                existing.carrier = dto.carrier
                existing.countryCode = dto.countryCode
                existing.phoneNumber = dto.phoneNumber
                existing.kindRaw = dto.kindRaw
                existing.expiryDate = dto.expiryDate
                existing.renewalCycleDays = dto.renewalCycleDays
                existing.autoRenewReminderEnabled = dto.autoRenewReminderEnabled
                existing.reminderLeadDays = dto.reminderLeadDays
                existing.notes = dto.notes
                target = existing
                updatedCards += 1
            } else {
                let newCard = SimCardRecord(
                    id: dto.id,
                    nickname: dto.nickname,
                    iccid: dto.iccid,
                    carrier: dto.carrier,
                    countryCode: dto.countryCode,
                    phoneNumber: dto.phoneNumber,
                    kind: SimCardKind(rawValue: dto.kindRaw) ?? .eSIM,
                    expiryDate: dto.expiryDate,
                    renewalCycleDays: dto.renewalCycleDays,
                    autoRenewReminderEnabled: dto.autoRenewReminderEnabled,
                    reminderLeadDays: dto.reminderLeadDays,
                    notes: dto.notes,
                    createdAt: dto.createdAt
                )
                importContext.insert(newCard)
                cardsByID[newCard.id] = newCard
                if !cleanICCID.isEmpty, cardsByICCID[cleanICCID] == nil {
                    cardsByICCID[cleanICCID] = newCard
                }
                target = newCard
                addedCards += 1
            }

            idMap[dto.id] = target.id
            if !cleanICCID.isEmpty, cardsByICCID[cleanICCID] == nil {
                cardsByICCID[cleanICCID] = target
            }

            let existingBillIDs = Set(target.bills.map(\.id))
            for b in dto.bills where !existingBillIDs.contains(b.id) {
                let bill = CardBillRecord(
                    id: b.id,
                    title: b.title,
                    amount: b.amount,
                    currency: b.currency,
                    date: b.date,
                    notes: b.notes,
                    card: target
                )
                importContext.insert(bill)
                addedBills += 1
            }
            cardsToRemind.append(target)
        }

        // Persist SwiftData atomically BEFORE touching UserDefaults/Keychain or scheduling notifications
        try importContext.save()

        let stringIDMap: [String: String] = Dictionary(uniqueKeysWithValues: idMap.map { ($0.key.uuidString, $0.value.uuidString) })
        func remapKey(_ raw: String) -> String { stringIDMap[raw] ?? raw }
        func remapDict<V>(_ dict: [String: V]) -> [String: V] {
            var out: [String: V] = [:]
            for (k, v) in dict {
                out[remapKey(k)] = v
            }
            return out
        }

        // Remap keep-alive history arrays carefully when merging two IDs into the same target card
        var remappedKeepAlive: [String: [Double]] = [:]
        for (k, vals) in snapshot.keepAliveHistory {
            let rk = remapKey(k)
            remappedKeepAlive[rk, default: []].append(contentsOf: vals)
        }
        KeepAliveHistoryStore.shared.mergeAll(remappedKeepAlive)
        ProfileMetadataStore.shared.mergeAll(snapshot.profileMetadata)
        CarrierIconStore.shared.mergeURLs(remapDict(snapshot.carrierIconURLs))
        CardVisualStore.shared.mergeVisualPrefs(
            themes: remapDict(snapshot.cardThemeOverrides),
            masked: snapshot.maskedCardIDs.map(remapKey)
        )
        if let imei = snapshot.customIMEI, !imei.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            UserDefaults.standard.set(imei, forKey: customIMEIKey)
        }
        CardOrganizationStore.shared.mergeAll(
            groups: snapshot.cardGroupsList,
            cardGroupMap: snapshot.cardGroupMap.map(remapDict),
            orderedIDs: snapshot.cardOrderIDs?.map(remapKey)
        )
        if let accounts = snapshot.linkedAccounts {
            var remappedAccounts: [String: [LinkedAccountItem]] = [:]
            for (k, list) in accounts {
                let rk = remapKey(k)
                remappedAccounts[rk, default: []].append(contentsOf: list)
            }
            LinkedAccountsStore.shared.mergeAll(remappedAccounts)
        }
        if let templates = snapshot.smsTemplates {
            SMSTemplateStore.shared.mergeAll(templates)
        }
        if let vaultItems = snapshot.lpaVaultItems {
            LPAVaultStore.shared.mergeAll(vaultItems)
        }

        var addedSMS = 0
        if let incomingSMS = snapshot.smsMessages, let smsStore {
            addedSMS = smsStore.mergeAll(incomingSMS).addedKept
        }
        var addedCalls = 0
        if let incomingCalls = snapshot.callHistory, let voWiFiManager {
            addedCalls = voWiFiManager.mergeCallHistory(incomingCalls).addedKept
        }

        for card in cardsToRemind {
            await reminderScheduler.scheduleReminder(for: card)
        }

        return ImportResult(
            addedCards: addedCards,
            updatedCards: updatedCards,
            addedBills: addedBills,
            addedSMS: addedSMS,
            addedCalls: addedCalls
        )
    }
}

struct SimDeckBackupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    let cards: [SimCardRecord]

    @State private var exportDoc: SimDeckBackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var includeSMS = false
    @State private var includeCalls = false
    @State private var includeLPAVault = false
    @State private var statusMessage: String?
    @State private var isError = false

    private var totalBills: Int {
        cards.reduce(0) { $0 + $1.bills.count }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("当前数据概览") {
                    LabeledContent("卡片数量", value: "\(cards.count)")
                    LabeledContent("账单记录", value: "\(totalBills)")
                    LabeledContent("保号历史", value: "\(KeepAliveHistoryStore.shared.totalRecordCount())")
                    LabeledContent("分组 / 绑定账号", value: "\(CardOrganizationStore.shared.allAvailableGroups.count) 组 / \(LinkedAccountsStore.shared.exportAll().values.reduce(0) { $0 + $1.count }) 条")
                    LabeledContent("短信模板", value: "\(SMSTemplateStore.shared.templates.count)")
                    LabeledContent("未启用 LPA 激活码", value: "\(LPAVaultStore.shared.items.count)")
                    LabeledContent("短信记录", value: "\(container.voWiFiManager.smsStore.messages.count)")
                    LabeledContent("通话记录", value: "\(container.voWiFiManager.callHistory.count)")
                    LabeledContent("本地备注 / 元数据", value: "\(ProfileMetadataStore.shared.items.count)")
                    LabeledContent("App Store 图标映射", value: "\(CarrierIconStore.shared.iconURLs.count)")
                }

                Section("备份选项") {
                    Toggle("包含短信记录", isOn: $includeSMS)
                    Toggle("包含通话记录", isOn: $includeCalls)
                    Toggle("包含未启用 eSIM 激活码库（敏感明文）", isOn: $includeLPAVault)
                }

                Section {
                    Button {
                        do {
                            let data = try SimDeckBackupManager.makeBackupData(
                                cards: cards,
                                smsStore: container.voWiFiManager.smsStore,
                                includeSMS: includeSMS,
                                voWiFiManager: container.voWiFiManager,
                                includeCalls: includeCalls,
                                includeLPAVault: includeLPAVault
                            )
                            exportDoc = SimDeckBackupDocument(data: data)
                            showExporter = true
                        } catch {
                            isError = true
                            statusMessage = "导出失败：\(error.localizedDescription)"
                        }
                    } label: {
                        Label("导出备份 (JSON)", systemImage: "square.and.arrow.up")
                    }

                    Button {
                        showImporter = true
                    } label: {
                        Label("从备份文件恢复", systemImage: "square.and.arrow.down")
                    }
                } footer: {
                    Text("导出文件为明文 JSON（含卡片信息、账单、保号历史、分组、排序、绑定账号、短信模板、备注、图标 URL、卡面主题、IMEI）。为保护隐私，短信、通话记录与未启用激活码库默认关闭，可按需开启。恢复时智能合并，兼容旧版备份。")
                }

                if let statusMessage {
                    Section {
                        Text(statusMessage)
                            .font(.footnote)
                            .foregroundStyle(isError ? .red : .green)
                    }
                }
            }
            .navigationTitle("备份与恢复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .fileExporter(
                isPresented: $showExporter,
                document: exportDoc,
                contentType: .json,
                defaultFilename: "SimDeck-Backup-\(Self.dateStamp()).json"
            ) { result in
                switch result {
                case .success:
                    isError = false
                    statusMessage = "✅ 备份已导出成功"
                case .failure(let err):
                    isError = true
                    statusMessage = "导出取消或失败：\(err.localizedDescription)"
                }
            }
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    Task {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        do {
                            let data = try Data(contentsOf: url)
                            let res = try await SimDeckBackupManager.importBackup(
                                data: data,
                                modelContext: modelContext,
                                existingCards: cards,
                                reminderScheduler: container.reminderScheduler,
                                smsStore: container.voWiFiManager.smsStore,
                                voWiFiManager: container.voWiFiManager
                            )
                            isError = false
                            statusMessage = "✅ 恢复完成：新增 \(res.addedCards) 张卡、更新 \(res.updatedCards) 张卡、新增 \(res.addedBills) 条账单、\(res.addedSMS) 条短信、\(res.addedCalls) 条通话"
                        } catch {
                            isError = true
                            statusMessage = "恢复失败：\(error.localizedDescription)"
                        }
                    }
                case .failure(let err):
                    isError = true
                    statusMessage = "读取文件失败：\(err.localizedDescription)"
                }
            }
        }
    }

    private static func dateStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        return f.string(from: Date())
    }
}
