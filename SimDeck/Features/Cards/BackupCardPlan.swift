import Foundation

struct BackupCardPlan {
    struct Identity: Hashable {
        let id: UUID
        let iccid: String
        init(_ id: UUID, _ iccid: String) {
            self.id = id
            self.iccid = iccid.filter(\.isNumber)
        }
    }
    enum Policy { case merge, skip, keepBoth }
    struct InvalidIDs: LocalizedError {
        var errorDescription: String? { "卡片 UUID 重复，无法安全匹配账单和关联记录，未导入数据。" }
    }
    let conflicts: Set<UUID>
    let ambiguous: Set<UUID>
    let matches: [UUID: UUID]

    init(local: [Identity], incoming: [Identity]) throws {
        let byID = Dictionary(grouping: local, by: \.id)
        guard byID.count == local.count, Set(incoming.map(\.id)).count == incoming.count else { throw InvalidIDs() }
        let localNumbers = Dictionary(grouping: local, by: \.iccid)
        let incomingNumbers = Dictionary(grouping: incoming, by: \.iccid)
        var conflicts = Set<UUID>(), ambiguous = Set<UUID>()
        var matches: [UUID: UUID] = [:]
        for card in incoming {
            let sameID = byID[card.id]?.first
            let sameNumber = card.iccid.isEmpty ? [] : (localNumbers[card.iccid] ?? [])
            let repeated = !card.iccid.isEmpty && (incomingNumbers[card.iccid]?.count ?? 0) > 1
            guard sameID != nil || !sameNumber.isEmpty || repeated else { continue }
            conflicts.insert(card.id)
            if repeated || sameNumber.count > 1 || (sameID != nil && sameID?.iccid != card.iccid) ||
                (sameID != nil && !sameNumber.isEmpty && sameNumber.first?.id != card.id) {
                ambiguous.insert(card.id)
            } else if let match = sameID ?? sameNumber.first {
                matches[card.id] = match.id
            }
        }
        // Never merge two sources onto one local record, even through different keys.
        for sources in Dictionary(grouping: matches.keys, by: { matches[$0] }).values where sources.count > 1 {
            ambiguous.formUnion(sources)
        }
        self.conflicts = conflicts
        self.ambiguous = ambiguous
        self.matches = matches
    }
}
