import Foundation
import SwiftUI

struct TelegramBotConfig: Identifiable, Codable, Equatable {
    let id: UUID
    var name: String
    var botToken: String
    /// Single Chat ID or multiple Chat IDs separated by commas/spaces.
    var chatIDsRaw: String
    var forwardEnabled: Bool
    var remoteControlEnabled: Bool
    var remoteSMSEnabled: Bool

    init(
        id: UUID = UUID(),
        name: String = "",
        botToken: String = "",
        chatIDsRaw: String = "",
        forwardEnabled: Bool = true,
        remoteControlEnabled: Bool = false,
        remoteSMSEnabled: Bool = false
    ) {
        self.id = id
        self.name = name
        self.botToken = botToken
        self.chatIDsRaw = chatIDsRaw
        self.forwardEnabled = forwardEnabled
        self.remoteControlEnabled = remoteControlEnabled
        self.remoteSMSEnabled = remoteSMSEnabled
    }

    var trimmedToken: String {
        botToken.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var parsedChatIDs: [String] {
        let separators = CharacterSet(charactersIn: ",，;\n\t ")
        var result: [String] = []
        for part in chatIDsRaw.components(separatedBy: separators) {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !result.contains(trimmed) {
                result.append(trimmed)
            }
        }
        return result
    }

    var displayName: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        let t = trimmedToken
        return t.count >= 6 ? "Bot ••••\(t.suffix(6))" : "未命名 Bot"
    }

    var maskedToken: String {
        let t = trimmedToken
        guard t.count > 10 else { return t.isEmpty ? "未填写" : "••••" }
        return "\(t.prefix(4))••••\(t.suffix(4))"
    }

    var isValid: Bool {
        !trimmedToken.isEmpty && !parsedChatIDs.isEmpty
    }
}

struct SMSForwardLogEntry: Identifiable, Codable {
    let id: UUID
    let timestamp: Date
    let channel: String
    let succeeded: Bool
    let summary: String

    init(id: UUID = UUID(), timestamp: Date = Date(), channel: String, succeeded: Bool, summary: String) {
        self.id = id
        self.timestamp = timestamp
        self.channel = channel
        self.succeeded = succeeded
        self.summary = summary
    }
}

@MainActor
final class SMSForwarder: ObservableObject {
    static let shared = SMSForwarder()

    @Published var isEnabled: Bool {
        didSet { UserDefaults.standard.set(isEnabled, forKey: Keys.isEnabled) }
    }
    @Published var barkEnabled: Bool {
        didSet { UserDefaults.standard.set(barkEnabled, forKey: Keys.barkEnabled) }
    }
    @Published var barkURL: String {
        didSet { saveSecret(barkURL, account: Keys.barkURL) }
    }
    @Published var telegramBots: [TelegramBotConfig] {
        didSet {
            saveTelegramBots()
            TelegramBotController.shared.syncWithConfigs()
        }
    }
    @Published var webhookEnabled: Bool {
        didSet { UserDefaults.standard.set(webhookEnabled, forKey: Keys.webhookEnabled) }
    }
    @Published var webhookURL: String {
        didSet { saveSecret(webhookURL, account: Keys.webhookURL) }
    }
    @Published var webhookBearerToken: String {
        didSet { saveSecret(webhookBearerToken, account: Keys.webhookBearerToken) }
    }
    @Published private(set) var logs: [SMSForwardLogEntry] = []

    private let keychain = KeychainStore(service: "com.example.simdeck.smsforwarder")
    private let maxLogs = 15

    private enum Keys {
        static let isEnabled = "simdeck.smsfwd.enabled"
        static let barkEnabled = "simdeck.smsfwd.bark.enabled"
        static let barkURL = "bark.url"
        static let legacyTelegramEnabled = "simdeck.smsfwd.tg.enabled"
        static let legacyTelegramBotToken = "tg.token"
        static let legacyTelegramChatID = "tg.chat_id"
        static let legacyRemoteEnabled = "simdeck.tgbot.remote_enabled"
        static let legacyRemoteSMSEnabled = "simdeck.tgbot.remote_sms_enabled"
        static let telegramConfigs = "tg.configs.v2"
        static let webhookEnabled = "simdeck.smsfwd.webhook.enabled"
        static let webhookURL = "webhook.url"
        static let webhookBearerToken = "webhook.token"
        static let logs = "simdeck.smsfwd.logs.v1"
    }

    var activeChannelCount: Int {
        guard isEnabled else { return 0 }
        var n = 0
        if barkEnabled && !trimmed(barkURL).isEmpty { n += 1 }
        n += telegramBots.filter { $0.forwardEnabled && $0.isValid }.count
        if webhookEnabled && !trimmed(webhookURL).isEmpty { n += 1 }
        return n
    }

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Keys.isEnabled)
        barkEnabled = UserDefaults.standard.bool(forKey: Keys.barkEnabled)
        webhookEnabled = UserDefaults.standard.bool(forKey: Keys.webhookEnabled)
        barkURL = keychain.get(for: Keys.barkURL) ?? ""
        webhookURL = keychain.get(for: Keys.webhookURL) ?? ""
        webhookBearerToken = keychain.get(for: Keys.webhookBearerToken) ?? ""

        if let raw = keychain.get(for: Keys.telegramConfigs),
           let data = raw.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([TelegramBotConfig].self, from: data) {
            telegramBots = decoded
        } else {
            // One-time seamless migration from legacy single Telegram Bot config
            let legacyToken = keychain.get(for: Keys.legacyTelegramBotToken) ?? ""
            let legacyChatID = keychain.get(for: Keys.legacyTelegramChatID) ?? ""
            if !legacyToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
               !legacyChatID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let migrated = TelegramBotConfig(
                    name: "默认 Telegram Bot",
                    botToken: legacyToken,
                    chatIDsRaw: legacyChatID,
                    forwardEnabled: UserDefaults.standard.bool(forKey: Keys.legacyTelegramEnabled),
                    remoteControlEnabled: UserDefaults.standard.bool(forKey: Keys.legacyRemoteEnabled),
                    remoteSMSEnabled: UserDefaults.standard.bool(forKey: Keys.legacyRemoteSMSEnabled)
                )
                telegramBots = [migrated]
                saveTelegramBots()
            } else {
                telegramBots = []
            }
        }

        if let data = UserDefaults.standard.data(forKey: Keys.logs),
           let decoded = try? JSONDecoder().decode([SMSForwardLogEntry].self, from: data) {
            logs = decoded
        }
    }

    func addTelegramBot(_ config: TelegramBotConfig) {
        telegramBots.append(config)
    }

    func updateTelegramBot(_ config: TelegramBotConfig) {
        guard let idx = telegramBots.firstIndex(where: { $0.id == config.id }) else { return }
        telegramBots[idx] = config
    }

    func deleteTelegramBot(id: UUID) {
        telegramBots.removeAll { $0.id == id }
    }

    func forwardIfEnabled(message: SMSMessage) {
        guard isEnabled, message.direction == .incoming else { return }
        guard activeChannelCount > 0 else { return }
        Task {
            await dispatch(message: message)
        }
    }

    func sendTest() async -> String {
        let sample = SMSMessage(
            peer: "SimDeck",
            body: "这是一条来自 SimDeck 的短信转发测试消息（原文转发，不做自动提码）。",
            direction: .incoming,
            status: "测试"
        )
        let results = await dispatch(message: sample, forceSend: true)
        if results.isEmpty {
            return "请至少启用并填写一个转发渠道"
        }
        return results.joined(separator: "\n")
    }

    func clearLogs() {
        logs = []
        UserDefaults.standard.removeObject(forKey: Keys.logs)
    }

    @discardableResult
    private func dispatch(message: SMSMessage, forceSend: Bool = false) async -> [String] {
        var summaries: [String] = []
        let lineTag = message.recipientDisplay.isEmpty ? "" : " [\(message.recipientDisplay)]"
        let title = "SimDeck 短信 · \(message.peer)\(lineTag)"

        if (isEnabled || forceSend), barkEnabled, !trimmed(barkURL).isEmpty {
            let res = await sendBark(title: title, body: message.body)
            appendLog(channel: "Bark", succeeded: res.ok, summary: res.detail)
            summaries.append("Bark: \(res.ok ? "✅ 成功" : "❌ \(res.detail)")")
        }

        if isEnabled || forceSend {
            let text = "\(title)\n\n\(message.body)"
            for bot in telegramBots where bot.forwardEnabled && bot.isValid {
                for chatID in bot.parsedChatIDs {
                    let res = await sendTelegram(token: bot.trimmedToken, chatID: chatID, text: text)
                    let label = "TG(\(bot.displayName)→\(chatID.suffix(4)))"
                    appendLog(channel: label, succeeded: res.ok, summary: res.detail)
                    summaries.append("\(label): \(res.ok ? "✅ 成功" : "❌ \(res.detail)")")
                }
            }
        }

        if (isEnabled || forceSend), webhookEnabled, !trimmed(webhookURL).isEmpty {
            let res = await sendWebhook(message: message)
            appendLog(channel: "Webhook", succeeded: res.ok, summary: res.detail)
            summaries.append("Webhook: \(res.ok ? "✅ 成功" : "❌ \(res.detail)")")
        }

        return summaries
    }

    private func sendBark(title: String, body: String) async -> (ok: Bool, detail: String) {
        let base = trimmed(barkURL).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: base),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return (false, "Bark 地址无效")
        }
        if !components.path.hasSuffix("/push") {
            let key = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !key.isEmpty else {
                return (false, "请填写含 Key 的完整 Bark 地址")
            }
            components.path = "/push"
            guard let url = components.url else { return (false, "URL 构建失败") }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 12
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "device_key": key,
                "title": title,
                "body": body,
                "group": "SimDeck"
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            return await execute(req)
        } else {
            guard let url = components.url else { return (false, "URL 构建失败") }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 12
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "title": title,
                "body": body,
                "group": "SimDeck"
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            return await execute(req)
        }
    }

    private func sendTelegram(token: String, chatID: String, text: String) async -> (ok: Bool, detail: String) {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage") else {
            return (false, "Bot Token 格式无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "chat_id": chatID,
            "text": text,
            "disable_web_page_preview": true
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        return await execute(req)
    }

    private func sendWebhook(message: SMSMessage) async -> (ok: Bool, detail: String) {
        guard let url = URL(string: trimmed(webhookURL)),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return (false, "Webhook URL 无效")
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let token = trimmed(webhookBearerToken)
        if !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        let isoFmt = ISO8601DateFormatter()
        let payload: [String: Any] = [
            "event": "sms.incoming",
            "peer": message.peer,
            "body": message.body,
            "recipient": message.recipient,
            "plmn": message.plmn,
            "timestamp": isoFmt.string(from: message.timestamp)
        ]
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        return await execute(req)
    }

    private func execute(_ request: URLRequest) async -> (ok: Bool, detail: String) {
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (false, "无 HTTP 响应")
            }
            if (200...299).contains(http.statusCode) {
                return (true, "HTTP \(http.statusCode)")
            }
            return (false, "HTTP \(http.statusCode)")
        } catch {
            return (false, error.localizedDescription)
        }
    }

    private func appendLog(channel: String, succeeded: Bool, summary: String) {
        logs.insert(SMSForwardLogEntry(channel: channel, succeeded: succeeded, summary: summary), at: 0)
        if logs.count > maxLogs {
            logs = Array(logs.prefix(maxLogs))
        }
        if let encoded = try? JSONEncoder().encode(logs) {
            UserDefaults.standard.set(encoded, forKey: Keys.logs)
        }
    }

    private func saveTelegramBots() {
        if let encoded = try? JSONEncoder().encode(telegramBots),
           let str = String(data: encoded, encoding: .utf8) {
            keychain.set(str, for: Keys.telegramConfigs)
        }
    }

    private func saveSecret(_ value: String, account: String) {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v.isEmpty {
            keychain.delete(for: account)
        } else {
            keychain.set(v, for: account)
        }
    }

    private func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

struct SMSForwardSettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var forwarder = SMSForwarder.shared
    @ObservedObject private var botController = TelegramBotController.shared
    @State private var isTesting = false
    @State private var testResult: String?
    @State private var showingAddBot = false
    @State private var editingBot: TelegramBotConfig?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("启用短信自动转发", isOn: $forwarder.isEnabled)
                } footer: {
                    Text("收到新短信后按原文转发至下方已启用的渠道（不做自动提码）。所有密钥仅保存在本机 Keychain，不会写入普通备份。")
                }

                Section {
                    ForEach(forwarder.telegramBots) { bot in
                        Button {
                            editingBot = bot
                        } label: {
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 6) {
                                        Text(bot.displayName)
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.primary)
                                        if bot.forwardEnabled {
                                            SimDeckStatusPill(title: "转发", color: .blue)
                                        }
                                        if bot.remoteControlEnabled {
                                            SimDeckStatusPill(title: "远控", color: .green)
                                        }
                                        if bot.remoteControlEnabled && bot.remoteSMSEnabled {
                                            SimDeckStatusPill(title: "发信", color: .orange)
                                        }
                                    }
                                    Text("Token: \(bot.maskedToken) · \(bot.parsedChatIDs.count) 个 Chat ID")
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                    if bot.remoteControlEnabled {
                                        let st = botController.status(forToken: bot.trimmedToken)
                                        Text(st)
                                            .font(.caption2)
                                            .foregroundStyle(st.contains("在线") ? .green : .orange)
                                    }
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                forwarder.deleteTelegramBot(id: bot.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }

                    Button {
                        showingAddBot = true
                    } label: {
                        Label("添加 Telegram Bot", systemImage: "plus.circle.fill")
                    }

                    if !botController.logs.isEmpty {
                        DisclosureGroup("最近远控指令记录 (\(botController.logs.count))") {
                            ForEach(botController.logs.prefix(8)) { entry in
                                HStack(spacing: 6) {
                                    Text(entry.command)
                                        .font(.caption2.monospaced().weight(.semibold))
                                    Spacer()
                                    Text(entry.result)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Button("清空指令记录", role: .destructive) {
                                botController.clearLogs()
                            }
                            .font(.caption)
                        }
                        .font(.caption.weight(.medium))
                    }
                } header: {
                    Text("Telegram Bot（支持多组与多 Chat ID）")
                } footer: {
                    Text("同一 Bot 可同时用于短信转发和远程控制；多个 Bot Token 会独立轮询，同一 Token 若添加多组会自动合并白名单防冲突（HTTP 409）。发送 /menu 打开快捷按钮。")
                }

                Section("Bark") {
                    Toggle("启用 Bark", isOn: $forwarder.barkEnabled)
                    if forwarder.barkEnabled {
                        TextField("https://api.day.app/你的Key", text: $forwarder.barkURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    }
                }

                Section("自定义 Webhook") {
                    Toggle("启用 Webhook（POST JSON）", isOn: $forwarder.webhookEnabled)
                    if forwarder.webhookEnabled {
                        TextField("https://example.com/sms", text: $forwarder.webhookURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                        SecureField("Bearer Token（可选）", text: $forwarder.webhookBearerToken)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                }

                Section {
                    Button {
                        isTesting = true
                        testResult = nil
                        Task {
                            let res = await forwarder.sendTest()
                            testResult = res
                            isTesting = false
                        }
                    } label: {
                        HStack {
                            Image(systemName: "paperplane.fill")
                            Text(isTesting ? "正在发送测试…" : "发送测试通知")
                            Spacer()
                            if isTesting {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(isTesting)

                    if let testResult {
                        Text(testResult)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                if !forwarder.logs.isEmpty {
                    Section {
                        ForEach(forwarder.logs) { entry in
                            HStack(spacing: 8) {
                                Image(systemName: entry.succeeded ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    .foregroundStyle(entry.succeeded ? .green : .red)
                                    .font(.caption)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(entry.channel) · \(entry.summary)")
                                        .font(.caption.weight(.medium))
                                    Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button("清空转发记录", role: .destructive) {
                            forwarder.clearLogs()
                        }
                    } header: {
                        Text("最近转发记录")
                    }
                }
            }
            .navigationTitle("转发与 TG 控制")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showingAddBot) {
                TelegramBotConfigEditorSheet(initial: TelegramBotConfig()) { saved in
                    forwarder.addTelegramBot(saved)
                }
            }
            .sheet(item: $editingBot) { bot in
                TelegramBotConfigEditorSheet(initial: bot) { saved in
                    forwarder.updateTelegramBot(saved)
                } onDelete: {
                    forwarder.deleteTelegramBot(id: bot.id)
                }
            }
        }
    }
}

private struct TelegramBotConfigEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft: TelegramBotConfig
    let isEditing: Bool
    let onSave: (TelegramBotConfig) -> Void
    var onDelete: (() -> Void)? = nil

    init(
        initial: TelegramBotConfig,
        onSave: @escaping (TelegramBotConfig) -> Void,
        onDelete: (() -> Void)? = nil
    ) {
        self._draft = State(initialValue: initial)
        self.isEditing = onDelete != nil
        self.onSave = onSave
        self.onDelete = onDelete
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本配置") {
                    TextField("备注名称（如：主力号 / 备用群）", text: $draft.name)
                    SecureField("Bot Token", text: $draft.botToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Chat ID（多个用逗号分隔）", text: $draft.chatIDsRaw, axis: .vertical)
                        .lineLimit(1...3)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                    if !draft.parsedChatIDs.isEmpty {
                        Text("已识别 \(draft.parsedChatIDs.count) 个白名单 Chat ID")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Toggle("接收短信自动转发", isOn: $draft.forwardEnabled)
                    Toggle("允许远程切卡与拉起 VoWiFi", isOn: $draft.remoteControlEnabled)
                    if draft.remoteControlEnabled {
                        Toggle("允许远程发短信（/sms）", isOn: $draft.remoteSMSEnabled)
                    }
                } header: {
                    Text("权限开关")
                } footer: {
                    Text("此 Bot 的远程指令仅接受上方填写的 Chat ID 白名单；其他人发送任何内容都会被静默忽略。")
                }

                if let onDelete {
                    Section {
                        Button("删除此 Bot 配置", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isEditing ? "编辑 Telegram Bot" : "添加 Telegram Bot")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(draft)
                        dismiss()
                    }
                    .disabled(!draft.isValid)
                }
            }
        }
    }
}
