import Foundation

enum SMSDirection: String, Codable {
    case incoming
    case outgoing
}

struct SMSMessage: Identifiable, Codable, Equatable {
    let id: UUID
    let peer: String
    var body: String
    struct Multipart: Codable, Equatable {
        let ref: UInt16
        let total: Int
        var parts: [Int: String]
        var complete: Bool { (2...255).contains(total) && parts.count == total && (1...total).allSatisfy { parts[$0] != nil } }
    }
    var multipart: Multipart?
    var isPartial: Bool { multipart.map { !$0.complete } ?? false }
    let direction: SMSDirection
    let timestamp: Date
    var status: String
    var plmn: String
    var recipient: String
    let localLineID: String?

    init(
        id: UUID = UUID(),
        peer: String,
        body: String,
        direction: SMSDirection,
        timestamp: Date = Date(),
        status: String,
        plmn: String = "",
        recipient: String = "",
        localLineID: String? = nil
    ) {
        self.id = id
        self.peer = peer
        self.body = body
        self.direction = direction
        self.timestamp = timestamp
        self.status = status
        self.plmn = plmn
        self.recipient = recipient
        self.localLineID = localLineID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        multipart = try c.decodeIfPresent(Multipart.self, forKey: .multipart)
        id = try c.decode(UUID.self, forKey: .id)
        peer = try c.decode(String.self, forKey: .peer)
        body = try c.decode(String.self, forKey: .body)
        direction = try c.decode(SMSDirection.self, forKey: .direction)
        timestamp = try c.decode(Date.self, forKey: .timestamp)
        status = try c.decode(String.self, forKey: .status)
        plmn = try c.decodeIfPresent(String.self, forKey: .plmn) ?? ""
        recipient = try c.decodeIfPresent(String.self, forKey: .recipient) ?? ""
        localLineID = try c.decodeIfPresent(String.self, forKey: .localLineID)
    }

    var conversationID: String {
        let address = SMSPDU.normalizedDestination(peer) ?? peer
        let line = localLineID.map { "line:\($0)" } ?? (recipient.isEmpty ? "legacy-plmn:\(plmn)" : "legacy-number:\(recipient)")
        return "\(address.utf8.count):\(address)\(line)"
    }

    var recipientDisplay: String {
        let flag = Self.flagFor(plmn: plmn, number: recipient)
        if !recipient.isEmpty {
            return flag.isEmpty ? recipient : "\(flag) \(recipient)"
        }
        if !plmn.isEmpty {
            return flag.isEmpty ? "PLMN \(plmn)" : "\(flag) PLMN \(plmn)"
        }
        return ""
    }

    static func flagFor(plmn: String, number: String) -> String {
        CountryLookup.flag(forPLMN: plmn, phoneNumber: number)
    }
}

struct SMSConversation: Identifiable {
    let id: String
    let peer: String
    let recipient: String
    let plmn: String
    let latest: SMSMessage
    let messages: [SMSMessage]

    var recipientDisplay: String {
        let flag = SMSMessage.flagFor(plmn: plmn, number: recipient)
        if !recipient.isEmpty { return "\(flag) \(recipient)" }
        if !plmn.isEmpty { return "\(flag) PLMN \(plmn)" }
        return ""
    }
}

@MainActor
final class SMSStore: ObservableObject {
    @Published private(set) var messages: [SMSMessage] = [] {
        didSet { conversationCache = nil }
    }
    private var conversationCache: [SMSConversation]?
    private var drafts: [String: String] = [:]
    private var lineLabels: [String: String] = [:]

    func lineLabel(_ id: String?) -> String? { id.flatMap { lineLabels[$0] } }

    func rememberLine(_ id: String, label: String) {
        guard lineLabels[id] != label else { return }
        lineLabels[id] = label
        defaults.set(lineLabels, forKey: storageKey + ".lines")
    }

    func draft(_ key: String) -> String { drafts[key] ?? "" }

    func setDraft(_ value: String, for key: String) {
        guard draft(key) != value else { return }
        drafts[key] = value.isEmpty ? nil : value
        defaults.set(drafts, forKey: storageKey + ".drafts")
    }
    @Published private(set) var unreadIDs: Set<UUID> = []

    private let defaults: UserDefaults
    private let storageKey: String
    private let unreadStorageKey: String
    private let maxMessages = 200

    init(
        defaults: UserDefaults = .standard,
        storageKey: String = "simdeck.sms.messages.v1",
        unreadStorageKey: String = "simdeck.sms.unread_ids.v1"
    ) {
        self.defaults = defaults
        self.storageKey = storageKey
        self.unreadStorageKey = unreadStorageKey
        drafts = defaults.dictionary(forKey: storageKey + ".drafts") as? [String: String] ?? [:]
        lineLabels = defaults.dictionary(forKey: storageKey + ".lines") as? [String: String] ?? [:]
        load()
    }

    var unreadCount: Int {
        unreadIDs.count
    }

    var conversations: [SMSConversation] {
        if let conversationCache { return conversationCache }
        let grouped = Dictionary(grouping: messages, by: \.conversationID)
        let result: [SMSConversation] = grouped.compactMap { key, items in
            let sorted = items.sorted { $0.timestamp < $1.timestamp }
            guard let latest = sorted.last else { return nil }
            let recv = sorted.last(where: { !$0.recipient.isEmpty })?.recipient ?? latest.recipient
            let plmn = sorted.last(where: { !$0.plmn.isEmpty })?.plmn ?? latest.plmn
            return SMSConversation(id: key, peer: latest.peer, recipient: recv, plmn: plmn, latest: latest, messages: sorted)
        }
        .sorted { $0.latest.timestamp > $1.latest.timestamp }
        conversationCache = result
        return result
    }

    // Persist each segment with the message, so reconnects and app restarts keep its identity.
    func receive(_ message: SMSMessage, concat: SMSPDU.ConcatInfo?) {
        guard let info = concat else { append(message); return }
        if info.total == 1 && info.part == 1 { append(message); return }
        guard (2...255).contains(info.total), (1...info.total).contains(info.part),
              let line = message.localLineID, !line.isEmpty else { return }
        let index = messages.lastIndex { item in
            guard let group = item.multipart, group.ref == info.ref, group.total == info.total,
                  item.direction == .incoming, item.localLineID == line, item.peer == message.peer else { return false }
            let age = message.timestamp.timeIntervalSince(item.timestamp)
            return (0...3600).contains(age) && (!group.complete || age < 300)
        }
        var updated = message
        var group = SMSMessage.Multipart(ref: info.ref, total: info.total, parts: [:])
        if let index, let existing = messages[index].multipart {
            if existing.parts[info.part] == message.body { return }
            if existing.parts[info.part] == nil {
                updated = messages[index]
                group = existing
            }
        }
        group.parts[info.part] = message.body
        updated.multipart = group
        updated.body = (1...group.total).compactMap { group.parts[$0] }.joined()
        updated.status = group.complete ? "已收到" : "长短信 · 已收 \(group.parts.count)/\(group.total) 段"
        guard let index, messages[index].id == updated.id else { append(updated); return }
        messages[index] = updated
        unreadIDs.insert(updated.id)
        save()
        saveUnread()
        if group.complete { SMSForwarder.shared.forwardIfEnabled(message: updated) }
    }

    func append(_ message: SMSMessage) {
        messages.append(message)
        if message.direction == .incoming {
            unreadIDs.insert(message.id)
            saveUnread()
            if !message.isPartial { SMSForwarder.shared.forwardIfEnabled(message: message) }
        }
        if messages.count > maxMessages {
            let dropped = messages.prefix(messages.count - maxMessages)
            for m in dropped { unreadIDs.remove(m.id) }
            messages.removeFirst(messages.count - maxMessages)
            saveUnread()
        }
        save()
    }

    func markAllRead() {
        guard !unreadIDs.isEmpty else { return }
        unreadIDs.removeAll()
        saveUnread()
    }

    func markRead(id: UUID) {
        if unreadIDs.remove(id) != nil {
            saveUnread()
        }
    }

    func updateStatus(id: UUID, status: String) {
        guard let idx = messages.firstIndex(where: { $0.id == id }) else { return }
        messages[idx].status = status
        save()
    }

    func deleteMessage(id: UUID) {
        messages.removeAll { $0.id == id }
        unreadIDs.remove(id)
        save()
        saveUnread()
    }

    func markConversationRead(id: String) {
        let before = unreadIDs.count
        unreadIDs.subtract(messages.lazy.filter { $0.conversationID == id }.map(\.id))
        if unreadIDs.count != before { saveUnread() }
    }

    func deleteConversation(id: String) {
        setDraft("", for: "quick." + id)
        setDraft("", for: "thread." + id)
        unreadIDs.subtract(messages.lazy.filter { $0.conversationID == id }.map(\.id))
        messages.removeAll { $0.conversationID == id }
        save()
        saveUnread()
    }

    func clear() {
        drafts.removeAll()
        defaults.removeObject(forKey: storageKey + ".drafts")
        messages = []
        unreadIDs.removeAll()
        save()
        saveUnread()
    }

    func exportAll() -> [SMSMessage] {
        messages
    }

    struct MergeResult {
        let addedKept: Int
        let skippedDuplicates: Int
        let evicted: Int
    }

    @discardableResult
    func mergeAll(_ incoming: [SMSMessage]) -> MergeResult {
        var existingIDs = Set(messages.map(\.id))
        var addedIDs = Set<UUID>()
        var skipped = 0
        var changed = false
        for msg in incoming {
            if existingIDs.contains(msg.id) {
                skipped += 1
                continue
            }
            existingIDs.insert(msg.id)
            addedIDs.insert(msg.id)
            messages.append(msg)
            changed = true
        }
        var evicted = 0
        if changed {
            messages.sort { $0.timestamp < $1.timestamp }
            if messages.count > maxMessages {
                evicted = messages.count - maxMessages
                messages = Array(messages.suffix(maxMessages))
            }
            let validIDs = Set(messages.map(\.id))
            let unreadBefore = unreadIDs.count
            unreadIDs = unreadIDs.intersection(validIDs)
            if unreadIDs.count != unreadBefore {
                saveUnread()
            }
            save()
            let keptNew = addedIDs.intersection(validIDs).count
            return MergeResult(addedKept: keptNew, skippedDuplicates: skipped, evicted: evicted)
        }
        return MergeResult(addedKept: 0, skippedDuplicates: skipped, evicted: 0)
    }

    private func load() {
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([SMSMessage].self, from: data) {
            messages = decoded
        }
        if let raw = defaults.stringArray(forKey: unreadStorageKey) {
            let validIDs = Set(messages.map(\.id))
            unreadIDs = Set(raw.compactMap(UUID.init(uuidString:))).intersection(validIDs)
        }
    }

    private func save() {
        guard let encoded = try? JSONEncoder().encode(messages) else { return }
        defaults.set(encoded, forKey: storageKey)
    }

    private func saveUnread() {
        defaults.set(unreadIDs.map(\.uuidString), forKey: unreadStorageKey)
    }
}
