import Foundation
import SwiftUI

struct LinkedAccountItem: Identifiable, Codable, Equatable {
    let id: UUID
    var service: String
    var accountHint: String
    var notes: String
    var createdAt: Date

    init(
        id: UUID = UUID(),
        service: String,
        accountHint: String = "",
        notes: String = "",
        createdAt: Date = Date()
    ) {
        self.id = id
        self.service = service
        self.accountHint = accountHint
        self.notes = notes
        self.createdAt = createdAt
    }
}

/// Stores per-card linked accounts/services memo (e.g. Bank, Telegram, PayPal)
/// without modifying the SwiftData schema.
@MainActor
final class LinkedAccountsStore: ObservableObject {
    static let shared = LinkedAccountsStore()

    @Published private(set) var revision: Int = 0
    private var storage: [String: [LinkedAccountItem]] = [:]
    private let key = "simdeck.linked_accounts.v1"

    static let suggestedServices = [
        "Apple ID", "Google", "Telegram", "WhatsApp",
        "PayPal", "Wise", "银行", "券商",
        "Amazon", "X / Twitter", "ChatGPT", "邮箱"
    ]

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([String: [LinkedAccountItem]].self, from: data) {
            storage = decoded
        }
    }

    func items(for cardID: UUID) -> [LinkedAccountItem] {
        storage[cardID.uuidString] ?? []
    }

    func add(_ item: LinkedAccountItem, to cardID: UUID) {
        let id = cardID.uuidString
        var list = storage[id] ?? []
        list.insert(item, at: 0)
        storage[id] = list
        save()
    }

    func delete(id itemID: UUID, from cardID: UUID) {
        let id = cardID.uuidString
        storage[id]?.removeAll { $0.id == itemID }
        if storage[id]?.isEmpty == true {
            storage.removeValue(forKey: id)
        }
        save()
    }

    func clear(for cardID: UUID) {
        storage.removeValue(forKey: cardID.uuidString)
        save()
    }

    func exportAll() -> [String: [LinkedAccountItem]] {
        storage
    }

    func mergeAll(_ incoming: [String: [LinkedAccountItem]]) {
        var changed = false
        for (cardKey, items) in incoming {
            var current = storage[cardKey] ?? []
            var existingIDs = Set(current.map(\.id))
            for item in items where !existingIDs.contains(item.id) {
                existingIDs.insert(item.id)
                current.append(item)
                changed = true
            }
            storage[cardKey] = current
        }
        if changed { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(storage) {
            UserDefaults.standard.set(data, forKey: key)
        }
        revision &+= 1
    }
}

struct AddLinkedAccountSheet: View {
    let cardID: UUID
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = LinkedAccountsStore.shared

    @State private var service = ""
    @State private var accountHint = ""
    @State private var notes = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("选择或输入绑定服务") {
                    TextField("如：Telegram / 汇丰银行 / PayPal", text: $service)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(LinkedAccountsStore.suggestedServices, id: \.self) { name in
                                Button {
                                    service = name
                                } label: {
                                    Text(name)
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(service == name ? Color.accentColor : Color.accentColor.opacity(0.10))
                                        .foregroundStyle(service == name ? Color.white : Color.accentColor)
                                        .clipShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section("账号信息（勿填明文密码）") {
                    TextField("账号提示（如：邮箱尾号 / 用户名）", text: $accountHint)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("备注（如：仅收 2FA / 主力接码）", text: $notes, axis: .vertical)
                        .lineLimit(2...4)
                }
            }
            .navigationTitle("添加绑定账号")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let clean = service.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !clean.isEmpty else { return }
                        store.add(
                            LinkedAccountItem(
                                service: clean,
                                accountHint: accountHint.trimmingCharacters(in: .whitespacesAndNewlines),
                                notes: notes.trimmingCharacters(in: .whitespacesAndNewlines)
                            ),
                            to: cardID
                        )
                        dismiss()
                    }
                    .disabled(service.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}
