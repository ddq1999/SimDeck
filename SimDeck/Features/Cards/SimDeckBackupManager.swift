import Foundation
import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import CryptoKit
import CommonCrypto
import Security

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
    var voWiFiCardPolicies: [String: VoWiFiCardPolicy]? = nil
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
            KeepAliveHistoryStore.shared.migrateLegacyIfNeeded(for: card.id)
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
            lpaVaultItems: includeLPAVault ? LPAVaultStore.shared.exportAll() : nil,
            voWiFiCardPolicies: VoWiFiCardPolicyStore.shared.exportAll()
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
        let warnings: [String]
    }

    enum BackupError: LocalizedError {
        case unsupportedSchema(Int)
        case emptyPassword
        case passwordRequired
        case invalidPassword
        case encryptionFailed

        var errorDescription: String? {
            switch self {
            case .unsupportedSchema(let version):
                return "不支持的备份格式版本（schemaVersion=\(version)），请更新 SimDeck 后重试。"
            case .emptyPassword:
                return "请输入加密密码。"
            case .passwordRequired:
                return "此备份已加密，请输入备份密码以解密恢复。"
            case .invalidPassword:
                return "密码错误或备份文件已损坏，请核对密码后重试。"
            case .encryptionFailed:
                return "备份加密失败，请重试。"
            }
        }
    }

    struct EncryptedBackupEnvelope: Codable {
        let encrypted: Bool
        let format: String
        let kdf: String
        let iterations: Int
        let saltB64: String
        let combinedB64: String
    }

    nonisolated static func isEncryptedBackup(_ data: Data) -> Bool {
        guard let envelope = try? JSONDecoder().decode(EncryptedBackupEnvelope.self, from: data) else {
            return false
        }
        return envelope.encrypted && envelope.format == "simdeck.enc.v1"
    }

    nonisolated static func encryptBackupData(_ plaintext: Data, password: String) throws -> Data {
        let cleanPwd = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPwd.isEmpty else { throw BackupError.emptyPassword }

        var saltBytes = [UInt8](repeating: 0, count: 16)
        guard SecRandomCopyBytes(kSecRandomDefault, saltBytes.count, &saltBytes) == errSecSuccess else {
            throw BackupError.encryptionFailed
        }
        let salt = Data(saltBytes)
        let iterations = 120_000
        let key = try deriveKey(password: cleanPwd, salt: salt, iterations: iterations)
        let sealed = try AES.GCM.seal(plaintext, using: key)
        guard let combined = sealed.combined else {
            throw BackupError.encryptionFailed
        }

        let envelope = EncryptedBackupEnvelope(
            encrypted: true,
            format: "simdeck.enc.v1",
            kdf: "pbkdf2-hmac-sha256",
            iterations: iterations,
            saltB64: salt.base64EncodedString(),
            combinedB64: combined.base64EncodedString()
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(envelope)
    }

    nonisolated static func decryptBackupData(_ data: Data, password: String) throws -> Data {
        let cleanPwd = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPwd.isEmpty else { throw BackupError.emptyPassword }

        guard let envelope = try? JSONDecoder().decode(EncryptedBackupEnvelope.self, from: data),
              envelope.encrypted,
              envelope.format == "simdeck.enc.v1",
              envelope.iterations >= 10_000,
              envelope.iterations <= 2_000_000,
              let salt = Data(base64Encoded: envelope.saltB64),
              salt.count >= 8,
              let combined = Data(base64Encoded: envelope.combinedB64) else {
            throw BackupError.invalidPassword
        }

        let key = try deriveKey(password: cleanPwd, salt: salt, iterations: envelope.iterations)
        do {
            let box = try AES.GCM.SealedBox(combined: combined)
            return try AES.GCM.open(box, using: key)
        } catch {
            throw BackupError.invalidPassword
        }
    }

    nonisolated private static func deriveKey(password: String, salt: Data, iterations: Int) throws -> SymmetricKey {
        let passwordData = Data(password.utf8)
        var derived = [UInt8](repeating: 0, count: 32)
        let status: Int32 = passwordData.withUnsafeBytes { pwdPtr in
            salt.withUnsafeBytes { saltPtr in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    pwdPtr.bindMemory(to: Int8.self).baseAddress,
                    passwordData.count,
                    saltPtr.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                    UInt32(iterations),
                    &derived,
                    derived.count
                )
            }
        }
        guard status == kCCSuccess else {
            throw BackupError.encryptionFailed
        }
        return SymmetricKey(data: Data(derived))
    }

    static func copyID(for id: UUID, iccid: String) -> UUID {
        // Stable ID prevents a repeated "keep both" from creating a third copy.
        let key = "SimDeck backup copy/\(id.uuidString)/\(iccid.filter(\.isNumber))"
        let bytes = Array(SHA256.hash(data: Data(key.utf8)))
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5],
                           bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11],
                           bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    static func cardPlan(for snapshot: SimDeckBackupSnapshot, local: [SimCardRecord]) throws -> BackupCardPlan {
        guard snapshot.schemaVersion == 1 else { throw BackupError.unsupportedSchema(snapshot.schemaVersion) }
        return try BackupCardPlan(local: local.map { .init($0.id, $0.iccid) }, incoming: snapshot.cards.map { .init($0.id, $0.iccid) })
    }

    static func importBackup(
        data: Data,
        modelContext: ModelContext,
        policy: BackupCardPlan.Policy,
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

        // Flush any pending unsaved main-context edits/deletes first, then import directly
        // in modelContext (with rollback on error) so @Query updates immediately without split-context races.
        if modelContext.hasChanges {
            try modelContext.save()
        }
        let fetchedExisting = try modelContext.fetch(FetchDescriptor<SimCardRecord>())

        var addedCards = 0
        var updatedCards = 0
        var addedBills = 0
        var idMap: [UUID: UUID] = [:]
        var cardsByID: [UUID: SimCardRecord] = Dictionary(
            fetchedExisting.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let plan = try cardPlan(for: snapshot, local: fetchedExisting)
        var protectedICCIDs = Set<String>()
        var skipped = 0
        var cardsToRemind: [SimCardRecord] = []

        do {
            for dto in snapshot.cards {
                let cleanICCID = dto.iccid.filter(\.isNumber)
                let conflict = plan.conflicts.contains(dto.id)
                let keepBoth = conflict && policy == .keepBoth
                if conflict && (policy != .merge || plan.ambiguous.contains(dto.id)) {
                    if !cleanICCID.isEmpty { protectedICCIDs.insert(cleanICCID) }
                    if let original = cardsByID[dto.id] { protectedICCIDs.insert(original.iccid.filter(\.isNumber)) }
                    if !keepBoth { skipped += 1; continue }
                }
                let matched = keepBoth ? nil : plan.matches[dto.id].flatMap { cardsByID[$0] }
                var newID = dto.id
                if keepBoth {
                    newID = copyID(for: dto.id, iccid: dto.iccid)
                    if cardsByID[newID] != nil || snapshot.cards.contains(where: { $0.id == newID }) {
                        skipped += 1
                        continue
                    }
                }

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
                        id: newID,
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
                    modelContext.insert(newCard)
                    cardsByID[newCard.id] = newCard
                    target = newCard
                    addedCards += 1
                }

                idMap[dto.id] = target.id

                var existingBillIDs = Set(target.bills.map(\.id))
                for b in dto.bills where !existingBillIDs.contains(b.id) {
                    existingBillIDs.insert(b.id)
                    let bill = CardBillRecord(
                        id: b.id,
                        title: b.title,
                        amount: b.amount,
                        currency: b.currency,
                        date: b.date,
                        notes: b.notes,
                        card: target
                    )
                    modelContext.insert(bill)
                    addedBills += 1
                }
                cardsToRemind.append(target)
            }

            // Persist SwiftData atomically BEFORE touching UserDefaults/Keychain or scheduling notifications
            try modelContext.save()
        } catch {
            modelContext.rollback()
            throw error
        }

        let stringIDMap: [String: String] = Dictionary(uniqueKeysWithValues: idMap.map { ($0.key.uuidString, $0.value.uuidString) })
        func remapKey(_ raw: String) -> String? { stringIDMap[raw.uppercased()] }
        func remapDict<V>(_ dict: [String: V]) -> [String: V] {
            var out: [String: V] = [:]
            for (k, v) in dict {
                if let key = remapKey(k) { out[key] = v }
            }
            return out
        }

        // Remap keep-alive history arrays carefully when merging two IDs into the same target card
        var remappedKeepAlive: [String: [Double]] = [:]
        for (k, vals) in snapshot.keepAliveHistory {
            guard let rk = remapKey(k) else { continue }
            remappedKeepAlive[rk, default: []].append(contentsOf: vals)
        }
        KeepAliveHistoryStore.shared.mergeAll(remappedKeepAlive)
        ProfileMetadataStore.shared.mergeAll(snapshot.profileMetadata.filter { !protectedICCIDs.contains($0.key.filter(\.isNumber)) })
        CarrierIconStore.shared.mergeURLs(remapDict(snapshot.carrierIconURLs))
        CardVisualStore.shared.mergeVisualPrefs(
            themes: remapDict(snapshot.cardThemeOverrides),
            masked: snapshot.maskedCardIDs.compactMap(remapKey)
        )
        if let imei = snapshot.customIMEI, !imei.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            UserDefaults.standard.set(imei, forKey: customIMEIKey)
        }
        if let policies = snapshot.voWiFiCardPolicies {
            VoWiFiCardPolicyStore.shared.mergeAll(policies.filter { !$0.key.hasPrefix("iccid:") || !protectedICCIDs.contains($0.key.filter(\.isNumber)) })
        }
        voWiFiManager?.reloadActivePolicy()
        CardOrganizationStore.shared.mergeAll(
            groups: snapshot.cardGroupsList,
            cardGroupMap: snapshot.cardGroupMap.map(remapDict),
            orderedIDs: snapshot.cardOrderIDs?.compactMap(remapKey)
        )
        if let accounts = snapshot.linkedAccounts {
            var remappedAccounts: [String: [LinkedAccountItem]] = [:]
            for (k, list) in accounts {
                guard let rk = remapKey(k) else { continue }
                remappedAccounts[rk, default: []].append(contentsOf: list)
            }
            LinkedAccountsStore.shared.mergeAll(remappedAccounts)
        }
        if let templates = snapshot.smsTemplates {
            SMSTemplateStore.shared.mergeAll(templates)
        }
        var warnings: [String] = []
        if skipped > 0 { warnings.append("已跳过 \(skipped) 张冲突或重复卡片及其关联数据。") }
        if let vaultItems = snapshot.lpaVaultItems, !LPAVaultStore.shared.mergeAll(vaultItems) {
            warnings.append("激活码库未恢复：" + (LPAVaultStore.shared.lastError ?? "请重试"))
        }

        var addedSMS = 0
        if let incomingSMS = snapshot.smsMessages, let smsStore {
            addedSMS = smsStore.mergeAll(incomingSMS).addedKept
        }
        var addedCalls = 0
        if let incomingCalls = snapshot.callHistory, let voWiFiManager {
            addedCalls = voWiFiManager.mergeCallHistory(incomingCalls).addedKept
        }

        var reminderFailures: [String: Int] = [:]
        for card in cardsToRemind {
            if let error = await reminderScheduler.scheduleReminder(for: card) {
                reminderFailures[error, default: 0] += 1
            }
        }
        for (error, count) in reminderFailures {
            warnings.append("\(count) 张卡的提醒未设置：\(error)")
        }

        return ImportResult(
            addedCards: addedCards,
            updatedCards: updatedCards,
            addedBills: addedBills,
            addedSMS: addedSMS,
            addedCalls: addedCalls,
            warnings: warnings
        )
    }
}

struct SimDeckBackupSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Query(sort: \SimCardRecord.expiryDate) private var cards: [SimCardRecord]

    @State private var exportDoc: SimDeckBackupDocument?
    @State private var showExporter = false
    @State private var showImporter = false
    @State private var includeSMS = false
    @State private var includeCalls = false
    @State private var includeLPAVault = false
    @State private var encryptExport = false
    @State private var exportPassword = ""
    @State private var exportPasswordConfirm = ""
    @State private var pendingImport: Data?
    @State private var conflictSummary = ""
    @State private var showConflicts = false
    @State private var pendingEncryptedData: Data?
    @State private var importPassword = ""
    @State private var importPasswordError: String?
    @State private var isExporting = false
    @State private var isImporting = false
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
                    LabeledContent("eSIM 激活码库", value: "共 \(LPAVaultStore.shared.items.count) 条（未启用 \(LPAVaultStore.shared.unusedCount) 条）")
                    LabeledContent("VoWiFi 分卡策略", value: "\(VoWiFiCardPolicyStore.shared.policies.count) 组")
                    LabeledContent("短信记录", value: "\(container.voWiFiManager.smsStore.messages.count)")
                    LabeledContent("通话记录", value: "\(container.voWiFiManager.callHistory.count)")
                    LabeledContent("本地备注 / 元数据", value: "\(ProfileMetadataStore.shared.items.count)")
                    LabeledContent("App Store 图标映射", value: "\(CarrierIconStore.shared.iconURLs.count)")
                }

                Section("备份选项") {
                    Toggle("包含短信记录", isOn: $includeSMS)
                    Toggle("包含通话记录", isOn: $includeCalls)
                    Toggle("包含未启用 eSIM 激活码库（敏感）", isOn: $includeLPAVault)
                        .onChange(of: includeLPAVault) { _, on in
                            if on {
                                encryptExport = true
                            }
                        }
                    Toggle("使用密码加密备份 (AES-256-GCM)", isOn: $encryptExport)
                    if includeLPAVault && !encryptExport {
                        Label("已勾选 eSIM 激活码库但未开启加密，导出的 JSON 将包含明文激活码，强烈建议开启密码加密。", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    if encryptExport {
                        SecureField("设置备份密码（至少 4 位）", text: $exportPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        SecureField("再次确认备份密码", text: $exportPasswordConfirm)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Button {
                        guard !isExporting, !isImporting else { return }
                        let p1 = exportPassword.trimmingCharacters(in: .whitespacesAndNewlines)
                        let p2 = exportPasswordConfirm.trimmingCharacters(in: .whitespacesAndNewlines)
                        if encryptExport {
                            guard p1.count >= 4 else {
                                isError = true
                                statusMessage = "加密密码至少需要 4 个字符"
                                return
                            }
                            guard p1 == p2 else {
                                isError = true
                                statusMessage = "两次输入的密码不一致，请重新核对"
                                return
                            }
                        }
                        do {
                            let plainData = try SimDeckBackupManager.makeBackupData(
                                cards: cards,
                                smsStore: container.voWiFiManager.smsStore,
                                includeSMS: includeSMS,
                                voWiFiManager: container.voWiFiManager,
                                includeCalls: includeCalls,
                                includeLPAVault: includeLPAVault
                            )
                            if encryptExport {
                                isExporting = true
                                statusMessage = "正在使用 AES-256-GCM 加密备份…"
                                isError = false
                                Task {
                                    defer { isExporting = false }
                                    do {
                                        let encData = try await Task.detached(priority: .userInitiated) {
                                            try SimDeckBackupManager.encryptBackupData(plainData, password: p1)
                                        }.value
                                        exportDoc = SimDeckBackupDocument(data: encData)
                                        statusMessage = nil
                                        showExporter = true
                                    } catch {
                                        isError = true
                                        statusMessage = "导出加密失败：\(error.localizedDescription)"
                                    }
                                }
                            } else {
                                exportDoc = SimDeckBackupDocument(data: plainData)
                                showExporter = true
                            }
                        } catch {
                            isError = true
                            statusMessage = "导出失败：\(error.localizedDescription)"
                        }
                    } label: {
                        HStack {
                            Label(
                                encryptExport ? "导出加密备份 (AES-256-GCM)" : "导出备份 (JSON)",
                                systemImage: encryptExport ? "lock.doc" : "square.and.arrow.up"
                            )
                            Spacer()
                            if isExporting { ProgressView() }
                        }
                    }
                    .disabled(isExporting || isImporting)

                    Button {
                        guard !isImporting, !isExporting else { return }
                        showImporter = true
                    } label: {
                        HStack {
                            Label("从备份文件恢复（自动识别明文/加密）", systemImage: "square.and.arrow.down")
                            Spacer()
                            if isImporting { ProgressView() }
                        }
                    }
                    .disabled(isImporting || isExporting)
                } footer: {
                    Text(encryptExport
                         ? "已开启 AES-256-GCM 端到端加密（PBKDF2-SHA256 12万次派生），文件本身不包含明文信息。请务必牢记密码，遗忘将无法恢复。"
                         : "当前为明文 JSON 导出（含卡片信息、账单、保号历史、分组、排序、绑定账号、短信模板、备注、图标 URL、卡面主题、IMEI）。如需包含短信、通话或激活码库，强烈建议开启上方密码加密。恢复时智能合并，兼容旧版明文备份。")
                }

                if pendingEncryptedData != nil {
                    Section {
                        SecureField("输入备份密码", text: $importPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if let importPasswordError {
                            Text(importPasswordError)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        HStack {
                            Button("取消", role: .cancel) {
                                pendingEncryptedData = nil
                                importPassword = ""
                                importPasswordError = nil
                            }
                            Spacer()
                            Button {
                                decryptAndImportPending()
                            } label: {
                                if isImporting {
                                    ProgressView()
                                } else {
                                    Text("解密并恢复")
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled(isImporting || importPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        }
                    } header: {
                        Text("检测到加密备份 — 请输入密码")
                    } footer: {
                        Text("该文件为 AES-256-GCM 加密备份，请输入导出时设置的密码后点击「解密并恢复」。")
                    }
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
            .confirmationDialog("如何处理冲突卡片？", isPresented: $showConflicts, titleVisibility: .visible) {
                Button("合并明确匹配项，跳过歧义项") { resolveConflicts(.merge) }
                Button("跳过所有冲突卡片") { resolveConflicts(.skip) }
                Button("保留两张，另建副本") { resolveConflicts(.keepBoth) }
                Button("取消", role: .cancel) { pendingImport = nil }
            } message: { Text(conflictSummary) }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .background {
                Color.clear
                    .fileExporter(
                        isPresented: $showExporter,
                        document: exportDoc,
                        contentType: .json,
                        defaultFilename: encryptExport
                            ? "SimDeck-Backup-Encrypted-\(Self.dateStamp()).json"
                            : "SimDeck-Backup-\(Self.dateStamp()).json"
                    ) { result in
                        switch result {
                        case .success:
                            isError = false
                            statusMessage = encryptExport ? "✅ 加密备份已导出成功" : "✅ 备份已导出成功"
                            exportPassword = ""
                            exportPasswordConfirm = ""
                        case .failure(let err):
                            isError = true
                            statusMessage = "导出取消或失败：\(err.localizedDescription)"
                        }
                    }
            }
            .background {
                Color.clear
                    .fileImporter(
                        isPresented: $showImporter,
                        allowedContentTypes: [.json],
                        allowsMultipleSelection: false
                    ) { result in
                        switch result {
                        case .success(let urls):
                            guard let url = urls.first, !isImporting else { return }
                            pendingEncryptedData = nil
                            importPassword = ""
                            importPasswordError = nil
                            isImporting = true
                            Task {
                                do {
                                    let data: Data = try await Task.detached(priority: .userInitiated) {
                                        let scoped = url.startAccessingSecurityScopedResource()
                                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                                        return try Data(contentsOf: url)
                                    }.value
                                    if SimDeckBackupManager.isEncryptedBackup(data) {
                                        pendingEncryptedData = data
                                        importPassword = ""
                                        importPasswordError = nil
                                        isError = false
                                        statusMessage = "🔒 已读取加密备份文件，请在上方输入密码后点击「解密并恢复」"
                                        isImporting = false
                                        return
                                    }
                                    try await performImport(plainData: data)
                                    pendingEncryptedData = nil
                                    importPassword = ""
                                    importPasswordError = nil
                                    isImporting = false
                                } catch {
                                    isError = true
                                    statusMessage = "恢复失败：\(error.localizedDescription)"
                                    isImporting = false
                                }
                            }
                        case .failure(let err):
                            isError = true
                            statusMessage = "读取文件失败：\(err.localizedDescription)"
                        }
                    }
            }
        }
    }

    private func decryptAndImportPending() {
        guard !isImporting, let encData = pendingEncryptedData else { return }
        let pwd = importPassword
        isImporting = true
        importPasswordError = nil
        Task {
            defer { isImporting = false }
            do {
                let plain = try await Task.detached(priority: .userInitiated) {
                    try SimDeckBackupManager.decryptBackupData(encData, password: pwd)
                }.value
                try await performImport(plainData: plain)
                pendingEncryptedData = nil
                importPassword = ""
                importPasswordError = nil
            } catch {
                importPasswordError = error.localizedDescription
            }
        }
    }

    private func resolveConflicts(_ policy: BackupCardPlan.Policy) {
        guard let data = pendingImport, !isImporting else { return }
        pendingImport = nil
        isImporting = true
        Task {
            defer { isImporting = false }
            do { try await performImport(plainData: data, policy: policy) }
            catch { isError = true; statusMessage = "恢复失败：\(error.localizedDescription)" }
        }
    }

    private func performImport(plainData: Data, policy: BackupCardPlan.Policy? = nil) async throws {
        if policy == nil {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let snapshot = try decoder.decode(SimDeckBackupSnapshot.self, from: plainData)
            let local = try modelContext.fetch(FetchDescriptor<SimCardRecord>())
            let plan = try SimDeckBackupManager.cardPlan(for: snapshot, local: local)
            if !plan.conflicts.isEmpty {
                pendingImport = plainData
                conflictSummary = "发现 \(plan.conflicts.count) 张 UUID 或 ICCID 重复的卡片，其中 \(plan.ambiguous.count) 张无法唯一匹配。合并会使用备份中的卡片信息并补充账单。保留两张时将保护原卡的共享配置。"
                showConflicts = true
                return
            }
        }
        let res = try await SimDeckBackupManager.importBackup(
            data: plainData,
            modelContext: modelContext,
            policy: policy ?? .skip,
            reminderScheduler: container.reminderScheduler,
            smsStore: container.voWiFiManager.smsStore,
            voWiFiManager: container.voWiFiManager
        )
        isError = !res.warnings.isEmpty
        let summary = "新增 \(res.addedCards) 张卡、更新 \(res.updatedCards) 张卡、新增 \(res.addedBills) 条账单、\(res.addedSMS) 条短信、\(res.addedCalls) 条通话"
        statusMessage = isError
            ? "⚠️ 部分恢复：" + summary + "\n" + res.warnings.joined(separator: "\n")
            : "✅ 恢复完成：" + summary
    }

    private static func dateStamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        return f.string(from: Date())
    }
}
