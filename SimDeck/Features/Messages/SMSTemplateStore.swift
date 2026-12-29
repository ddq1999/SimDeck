import Foundation
import SwiftUI

struct SMSTemplateItem: Identifiable, Codable, Equatable {
    let id: UUID
    var title: String
    var body: String
    var suggestedRecipient: String

    init(
        id: UUID = UUID(),
        title: String,
        body: String,
        suggestedRecipient: String = ""
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.suggestedRecipient = suggestedRecipient
    }
}

@MainActor
final class SMSTemplateStore: ObservableObject {
    static let shared = SMSTemplateStore()

    @Published private(set) var templates: [SMSTemplateItem] = []

    private let key = "simdeck.sms_templates.v1"

    private static let defaults: [SMSTemplateItem] = [
        .init(id: UUID(uuidString: "00000000-0000-4000-8000-000000000001")!, title: "保号发信", body: "Hi, keep alive."),
        .init(id: UUID(uuidString: "00000000-0000-4000-8000-000000000002")!, title: "查余额 (EN)", body: "BAL", suggestedRecipient: ""),
        .init(id: UUID(uuidString: "00000000-0000-4000-8000-000000000003")!, title: "查套餐 (EN)", body: "STATUS", suggestedRecipient: ""),
        .init(id: UUID(uuidString: "00000000-0000-4000-8000-000000000004")!, title: "查流量 (EN)", body: "DATA", suggestedRecipient: "")
    ]

    private init() {
        if let data = UserDefaults.standard.data(forKey: key),
           let decoded = try? JSONDecoder().decode([SMSTemplateItem].self, from: data) {
            templates = decoded
        } else {
            templates = Self.defaults
            save()
        }
    }

    func add(_ item: SMSTemplateItem) {
        templates.insert(item, at: 0)
        save()
    }

    func delete(id: UUID) {
        templates.removeAll { $0.id == id }
        save()
    }

    func exportAll() -> [SMSTemplateItem] {
        templates
    }

    func mergeAll(_ incoming: [SMSTemplateItem]) {
        func contentKey(_ item: SMSTemplateItem) -> String {
            let t = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let b = item.body.trimmingCharacters(in: .whitespacesAndNewlines)
            let r = item.suggestedRecipient.trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(t)\u{1F}\(b)\u{1F}\(r)"
        }
        var existingIDs = Set(templates.map(\.id))
        var existingKeys = Set(templates.map(contentKey))
        var changed = false
        for item in incoming {
            let key = contentKey(item)
            if existingIDs.contains(item.id) || existingKeys.contains(key) {
                continue
            }
            existingIDs.insert(item.id)
            existingKeys.insert(key)
            templates.append(item)
            changed = true
        }
        if changed { save() }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(templates) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

struct SMSTemplateManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = SMSTemplateStore.shared

    @State private var title = ""
    @State private var bodyText = ""
    @State private var recipient = ""

    var body: some View {
        NavigationStack {
            List {
                Section("新增模板") {
                    TextField("模板标题（如：Vodafone 保号）", text: $title)
                    TextField("建议收件号（可选）", text: $recipient)
                        .keyboardType(.phonePad)
                    TextField("短信正文", text: $bodyText, axis: .vertical)
                        .lineLimit(2...4)
                    Button("添加模板") {
                        store.add(SMSTemplateItem(
                            title: title.trimmingCharacters(in: .whitespacesAndNewlines),
                            body: bodyText.trimmingCharacters(in: .whitespacesAndNewlines),
                            suggestedRecipient: recipient.trimmingCharacters(in: .whitespacesAndNewlines)
                        ))
                        title = ""
                        bodyText = ""
                        recipient = ""
                    }
                    .disabled(
                        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                        bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }

                Section("已有模板 (\(store.templates.count))") {
                    ForEach(store.templates) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(item.title)
                                    .font(.subheadline.weight(.semibold))
                                if !item.suggestedRecipient.isEmpty {
                                    Text("→ \(item.suggestedRecipient)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(item.body)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                store.delete(id: item.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("短信模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
