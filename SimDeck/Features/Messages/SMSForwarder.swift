import Foundation
import SwiftUI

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
    @Published var telegramEnabled: Bool {
        didSet { UserDefaults.standard.set(telegramEnabled, forKey: Keys.telegramEnabled) }
    }
    @Published var telegramBotToken: String {
        didSet { saveSecret(telegramBotToken, account: Keys.telegramBotToken) }
    }
    @Published var telegramChatID: String {
        didSet { saveSecret(telegramChatID, account: Keys.telegramChatID) }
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
        static let telegramEnabled = "simdeck.smsfwd.tg.enabled"
        static let telegramBotToken = "tg.token"
        static let telegramChatID = "tg.chat_id"
        static let webhookEnabled = "simdeck.smsfwd.webhook.enabled"
        static let webhookURL = "webhook.url"
        static let webhookBearerToken = "webhook.token"
        static let logs = "simdeck.smsfwd.logs.v1"
    }

    var activeChannelCount: Int {
        guard isEnabled else { return 0 }
        var n = 0
        if barkEnabled && !trimmed(barkURL).isEmpty { n += 1 }
        if telegramEnabled && !trimmed(telegramBotToken).isEmpty && !trimmed(telegramChatID).isEmpty { n += 1 }
        if webhookEnabled && !trimmed(webhookURL).isEmpty { n += 1 }
        return n
    }

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Keys.isEnabled)
        barkEnabled = UserDefaults.standard.bool(forKey: Keys.barkEnabled)
        telegramEnabled = UserDefaults.standard.bool(forKey: Keys.telegramEnabled)
        webhookEnabled = UserDefaults.standard.bool(forKey: Keys.webhookEnabled)
        barkURL = keychain.get(for: Keys.barkURL) ?? ""
        telegramBotToken = keychain.get(for: Keys.telegramBotToken) ?? ""
        telegramChatID = keychain.get(for: Keys.telegramChatID) ?? ""
        webhookURL = keychain.get(for: Keys.webhookURL) ?? ""
        webhookBearerToken = keychain.get(for: Keys.webhookBearerToken) ?? ""
        if let data = UserDefaults.standard.data(forKey: Keys.logs),
           let decoded = try? JSONDecoder().decode([SMSForwardLogEntry].self, from: data) {
            logs = decoded
        }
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

        if (isEnabled || forceSend), telegramEnabled, !trimmed(telegramBotToken).isEmpty, !trimmed(telegramChatID).isEmpty {
            let text = "\(title)\n\n\(message.body)"
            let res = await sendTelegram(text: text)
            appendLog(channel: "Telegram", succeeded: res.ok, summary: res.detail)
            summaries.append("Telegram: \(res.ok ? "✅ 成功" : "❌ \(res.detail)")")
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
        // Always use POST JSON to base/push if user gave server/key, or direct push endpoint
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

    private func sendTelegram(text: String) async -> (ok: Bool, detail: String) {
        let token = trimmed(telegramBotToken)
        let chatID = trimmed(telegramChatID)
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

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("启用短信自动转发", isOn: $forwarder.isEnabled)
                } footer: {
                    Text("收到新短信后按原文转发至下方已启用的渠道（不做自动提码）。所有密钥仅保存在本机 Keychain，不会写入普通备份。")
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

                Section("Telegram Bot") {
                    Toggle("启用 Telegram Bot 转发", isOn: $forwarder.telegramEnabled)
                    SecureField("Bot Token", text: $forwarder.telegramBotToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Chat ID（白名单）", text: $forwarder.telegramChatID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    Toggle("允许 TG 远程切卡与拉起 VoWiFi", isOn: $botController.isRemoteControlEnabled)
                    if botController.isRemoteControlEnabled {
                        Toggle("允许 TG 远程发短信（/sms）", isOn: $botController.isRemoteSMSEnabled)
                        HStack {
                            Text("监听状态")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(botController.isPolling ? Color.green : Color.orange)
                                    .frame(width: 7, height: 7)
                                Text(botController.statusText)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if !botController.logs.isEmpty {
                            ForEach(botController.logs.prefix(6)) { entry in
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
                    }
                } header: {
                    Text("Telegram 远程控制")
                } footer: {
                    Text("复用上方 Bot Token 与 Chat ID（严格校验白名单，其他人指令直接忽略）。发送 /menu 即可打开按钮菜单：查状态、切卡、拉/断 VoWiFi；开启远程发信后支持 /sms <号码> <内容>。注意同一 Token 请勿在多台设备同时轮询。")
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
            .onChange(of: forwarder.telegramBotToken) { _, _ in
                if botController.isRemoteControlEnabled {
                    botController.startPollingIfConfigured()
                }
            }
            .onChange(of: forwarder.telegramChatID) { _, _ in
                if botController.isRemoteControlEnabled {
                    botController.startPollingIfConfigured()
                }
            }
        }
    }
}
