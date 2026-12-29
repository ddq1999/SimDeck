import Foundation
import SwiftUI

/// Stores per-card custom groups and manual sort order without migrating the SwiftData schema.
@MainActor
final class CardOrganizationStore: ObservableObject {
    static let shared = CardOrganizationStore()

    @Published private(set) var groups: [String] = []
    @Published private(set) var cardGroups: [String: String] = [:]
    @Published private(set) var orderedCardIDs: [String] = []
    @Published private(set) var lastRenameEvent: (token: Int, from: String, to: String) = (0, "", "")

    static let defaultSuggestedGroups = ["主力保号", "欧洲", "亚太", "美洲", "备用", "纯流量", "已停用"]

    private enum Keys {
        static let groups = "simdeck.org.groups.v1"
        static let cardGroups = "simdeck.org.card_groups.v1"
        static let orderedIDs = "simdeck.org.ordered_ids.v1"
    }

    private init() {
        if let arr = UserDefaults.standard.stringArray(forKey: Keys.groups) {
            groups = arr
        }
        if let data = UserDefaults.standard.data(forKey: Keys.cardGroups),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            cardGroups = decoded
        }
        if let ids = UserDefaults.standard.stringArray(forKey: Keys.orderedIDs) {
            orderedCardIDs = ids
        }
    }

    var allAvailableGroups: [String] {
        var result: [String] = []
        for g in groups where !g.isEmpty && !result.contains(g) {
            result.append(g)
        }
        for g in cardGroups.values where !g.isEmpty && !result.contains(g) {
            result.append(g)
        }
        return result
    }

    var hasAnyAssignedGroup: Bool {
        !cardGroups.isEmpty || !groups.isEmpty
    }

    func group(for cardID: UUID) -> String {
        cardGroups[cardID.uuidString] ?? ""
    }

    func setGroup(_ rawGroup: String, for cardID: UUID) {
        let g = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = cardID.uuidString
        if g.isEmpty {
            cardGroups.removeValue(forKey: key)
        } else {
            cardGroups[key] = g
            if !groups.contains(g) {
                groups.append(g)
                saveGroups()
            }
        }
        saveCardGroups()
    }

    func addGroup(_ rawGroup: String) {
        let g = rawGroup.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !g.isEmpty, !groups.contains(g) else { return }
        groups.append(g)
        saveGroups()
    }

    func renameGroup(from oldName: String, to rawNewName: String) {
        let newName = rawNewName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != oldName else { return }
        if let idx = groups.firstIndex(of: oldName) {
            if groups.contains(newName) {
                groups.remove(at: idx)
            } else {
                groups[idx] = newName
            }
        }
        for (k, v) in cardGroups where v == oldName {
            cardGroups[k] = newName
        }
        saveGroups()
        saveCardGroups()
        lastRenameEvent = (lastRenameEvent.token &+ 1, oldName, newName)
    }

    func deleteGroup(_ name: String) {
        groups.removeAll { $0 == name }
        for (k, v) in cardGroups where v == name {
            cardGroups.removeValue(forKey: k)
        }
        saveGroups()
        saveCardGroups()
    }

    func sortCardsByCustomOrder(_ cards: [SimCardRecord]) -> [SimCardRecord] {
        guard !orderedCardIDs.isEmpty else { return cards }
        var rank: [String: Int] = [:]
        for (idx, id) in orderedCardIDs.enumerated() {
            rank[id] = idx
        }
        return cards.sorted { a, b in
            let ra = rank[a.id.uuidString] ?? Int.max
            let rb = rank[b.id.uuidString] ?? Int.max
            if ra != rb { return ra < rb }
            return a.createdAt > b.createdAt
        }
    }

    func setOrder(ids: [UUID]) {
        orderedCardIDs = ids.map(\.uuidString)
        UserDefaults.standard.set(orderedCardIDs, forKey: Keys.orderedIDs)
    }

    func removeCard(id: UUID) {
        let key = id.uuidString
        cardGroups.removeValue(forKey: key)
        orderedCardIDs.removeAll { $0 == key }
        saveCardGroups()
        UserDefaults.standard.set(orderedCardIDs, forKey: Keys.orderedIDs)
    }

    func exportGroupsList() -> [String] { groups }
    func exportCardGroupMap() -> [String: String] { cardGroups }
    func exportOrderedIDs() -> [String] { orderedCardIDs }

    func mergeAll(groups incomingGroups: [String]?, cardGroupMap: [String: String]?, orderedIDs: [String]?) {
        if let incomingGroups {
            for g in incomingGroups where !g.isEmpty && !groups.contains(g) {
                groups.append(g)
            }
            saveGroups()
        }
        if let cardGroupMap {
            for (k, v) in cardGroupMap where !v.isEmpty && cardGroups[k] == nil {
                cardGroups[k] = v
                if !groups.contains(v) { groups.append(v) }
            }
            saveGroups()
            saveCardGroups()
        }
        if let orderedIDs, !orderedIDs.isEmpty {
            orderedCardIDs = Self.dedupOrderedIDs(orderedCardIDs + orderedIDs)
            UserDefaults.standard.set(orderedCardIDs, forKey: Keys.orderedIDs)
        }
    }

    static func dedupOrderedIDs(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for id in ids where !id.isEmpty && seen.insert(id).inserted {
            result.append(id)
        }
        return result
    }

    private func saveGroups() {
        UserDefaults.standard.set(groups, forKey: Keys.groups)
    }

    private func saveCardGroups() {
        if let data = try? JSONEncoder().encode(cardGroups) {
            UserDefaults.standard.set(data, forKey: Keys.cardGroups)
        }
    }
}

struct CardGroupManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var orgStore = CardOrganizationStore.shared
    @State private var newGroupName = ""
    @State private var renamingGroup: String?
    @State private var renameText = ""
    @State private var deletingGroup: String?

    var body: some View {
        NavigationStack {
            List {
                Section("新建分组") {
                    HStack {
                        TextField("输入分组名称（如：欧洲保号）", text: $newGroupName)
                        Button("添加") {
                            orgStore.addGroup(newGroupName)
                            newGroupName = ""
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(newGroupName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(CardOrganizationStore.defaultSuggestedGroups.filter { !orgStore.allAvailableGroups.contains($0) }, id: \.self) { name in
                                Button {
                                    orgStore.addGroup(name)
                                } label: {
                                    Label(name, systemImage: "plus")
                                        .font(.caption)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.accentColor.opacity(0.10))
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section("已有分组 (\(orgStore.allAvailableGroups.count))") {
                    if orgStore.allAvailableGroups.isEmpty {
                        Text("暂无分组，可在上方添加或点选推荐标签。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(orgStore.allAvailableGroups, id: \.self) { group in
                            let count = orgStore.cardGroups.values.filter { $0 == group }.count
                            HStack {
                                Label(group, systemImage: "folder.fill")
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("\(count) 张")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    deletingGroup = group
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                                Button {
                                    renamingGroup = group
                                    renameText = group
                                } label: {
                                    Label("重命名", systemImage: "pencil")
                                }
                                .tint(.blue)
                            }
                        }
                    }
                }
            }
            .navigationTitle("管理卡片分组")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert("重命名分组", isPresented: Binding(
                get: { renamingGroup != nil },
                set: { if !$0 { renamingGroup = nil } }
            )) {
                TextField("新名称", text: $renameText)
                Button("取消", role: .cancel) { renamingGroup = nil }
                Button("保存") {
                    if let old = renamingGroup {
                        orgStore.renameGroup(from: old, to: renameText)
                    }
                    renamingGroup = nil
                }
            }
            .confirmationDialog(
                "删除分组？",
                isPresented: Binding(
                    get: { deletingGroup != nil },
                    set: { if !$0 { deletingGroup = nil } }
                ),
                titleVisibility: .visible,
                presenting: deletingGroup
            ) { group in
                Button("删除分组「\(group)」", role: .destructive) {
                    orgStore.deleteGroup(group)
                    deletingGroup = nil
                }
                Button("取消", role: .cancel) {
                    deletingGroup = nil
                }
            } message: { _ in
                Text("仅移除分组标签，不会删除分组内的卡片。")
            }
        }
    }
}

struct CardReorderSheet: View {
    let allCards: [SimCardRecord]
    var onSave: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var orgStore = CardOrganizationStore.shared
    @State private var editableCards: [SimCardRecord] = []

    var body: some View {
        NavigationStack {
            List {
                ForEach(editableCards) { card in
                    let iso = CountryCardTheme.resolveISO(countryCode: card.countryCode, phone: card.phoneNumber, iccid: card.iccid)
                    let flag = iso.map { CountryLookup.flag(forISO: $0) } ?? "🌐"
                    HStack(spacing: 12) {
                        Text(flag)
                            .font(.title3)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(card.nickname)
                                .font(.subheadline.weight(.semibold))
                            HStack(spacing: 6) {
                                if !card.carrier.isEmpty {
                                    Text(card.carrier)
                                }
                                let g = orgStore.group(for: card.id)
                                if !g.isEmpty {
                                    Text("· \(g)")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                .onMove { source, destination in
                    editableCards.move(fromOffsets: source, toOffset: destination)
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("自定义排序")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        orgStore.setOrder(ids: editableCards.map(\.id))
                        onSave?()
                        dismiss()
                    }
                }
            }
            .onAppear {
                editableCards = orgStore.sortCardsByCustomOrder(allCards)
            }
        }
    }
}
