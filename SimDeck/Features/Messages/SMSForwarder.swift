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

struct SMSForwardRetryItem: Identifiable, Codable {
    enum Channel: String, Codable {
        case bark
        case telegram
        case webhook
    }

    let id: UUID
    let channel: Channel
    let botID: UUID?
    let chatID: String?
    let title: String
    let message: SMSMessage
    var attempt: Int
    var nextRetryAt: Date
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
    @Published private(set) var pendingRetries: [SMSForwardRetryItem] = []

    private let keychain = KeychainStore(service: "com.example.simdeck.smsforwarder")
    private let maxLogs = 20
    private let maxRetries = 3
    private let maxPendingQueue = 50
    private let retryDelays: [TimeInterval] = [5, 30, 120]
    private var retryLoopTask: Task<Void, Never>?
    private var retryLoopID: UUID?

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
        static let retries = "simdeck.smsfwd.retries.v1"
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
        if let data = UserDefaults.standard.data(forKey: Keys.retries),
           let decoded = try? JSONDecoder().decode([SMSForwardRetryItem].self, from: data) {
            pendingRetries = decoded
        }
        if !pendingRetries.isEmpty {
            ensureRetryLoopRunning()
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
        pendingRetries.removeAll { $0.botID == id }
        saveRetries()
        SMSRuleEngine.shared.pruneDeletedBotID(id)
    }

    func forwardIfEnabled(message: SMSMessage) {
        guard message.direction == .incoming else { return }
        let eval = SMSRuleEngine.shared.evaluate(message: message)
        Task {
            await SMSRuleEngine.shared.executeSideEffects(for: message, eval: eval)
            guard isEnabled, activeChannelCount > 0 || eval.restrictedBotIDs != nil else { return }
            if eval.suppressDefaultForward {
                appendLog(channel: "规则静音", succeeded: true, summary: eval.matchedRules.map(\.name).joined(separator: ","))
                return
            }
            await dispatch(message: message, allowRetry: true, restrictedBotIDs: eval.restrictedBotIDs)
        }
    }

    func sendTest() async -> String {
        let sample = SMSMessage(
            peer: "SimDeck",
            body: "这是一条来自 SimDeck 的短信转发测试消息（原文转发，不做自动提码）。",
            direction: .incoming,
            status: "测试"
        )
        let results = await dispatch(message: sample, forceSend: true, allowRetry: false)
        if results.isEmpty {
            return "请至少启用并填写一个转发渠道"
        }
        return results.joined(separator: "\n")
    }

    func clearLogs() {
        logs = []
        UserDefaults.standard.removeObject(forKey: Keys.logs)
    }

    func clearPendingRetries() {
        pendingRetries = []
        saveRetries()
        retryLoopTask?.cancel()
        retryLoopTask = nil
        retryLoopID = nil
    }

    @discardableResult
    private func dispatch(
        message: SMSMessage,
        forceSend: Bool = false,
        allowRetry: Bool = true,
        restrictedBotIDs: Set<UUID>? = nil
    ) async -> [String] {
        var summaries: [String] = []
        let lineTag = message.recipientDisplay.isEmpty ? "" : " [\(message.recipientDisplay)]"
        let title = "SimDeck 短信 · \(message.peer)\(lineTag)"

        if restrictedBotIDs == nil, (isEnabled || forceSend), barkEnabled, !trimmed(barkURL).isEmpty {
            let res = await sendBark(title: title, body: message.body)
            appendLog(channel: "Bark", succeeded: res.ok, summary: res.detail)
            summaries.append("Bark: \(res.ok ? "✅ 成功" : "❌ \(res.detail)")")
            if !res.ok && res.retryable && allowRetry {
                enqueueRetry(channel: .bark, botID: nil, chatID: nil, title: title, message: message)
            }
        }

        if isEnabled || forceSend {
            let text = "\(title)\n\n\(message.body)"
            let replyMarkupForSMS: [String: Any]?
            if !forceSend, !message.peer.isEmpty, message.peer != "SimDeck" {
                let shortID = TelegramBotController.shared.registerReplyTarget(peer: message.peer)
                let shortPeer = message.peer.count > 16 ? String(message.peer.prefix(15)) + "…" : message.peer
                replyMarkupForSMS = [
                    "inline_keyboard": [
                        [["text": "↩️ 回复 \(shortPeer)", "callback_data": "rpl:\(shortID)"]]
                    ]
                ]
            } else {
                replyMarkupForSMS = nil
            }

            var matchedBotCount = 0
            for bot in telegramBots where bot.isValid {
                if let restrictedBotIDs {
                    guard restrictedBotIDs.contains(bot.id) else { continue }
                } else {
                    guard bot.forwardEnabled else { continue }
                }
                matchedBotCount += 1
                let markup = (bot.remoteControlEnabled && bot.remoteSMSEnabled) ? replyMarkupForSMS : nil
                for chatID in bot.parsedChatIDs {
                    let res = await sendTelegram(token: bot.trimmedToken, chatID: chatID, text: text, replyMarkup: markup)
                    let label = "TG(\(bot.displayName)→\(chatID.suffix(4)))"
                    appendLog(channel: label, succeeded: res.ok, summary: res.detail)
                    summaries.append("\(label): \(res.ok ? "✅ 成功" : "❌ \(res.detail)")")
                    if !res.ok && res.retryable && allowRetry {
                        enqueueRetry(channel: .telegram, botID: bot.id, chatID: chatID, title: title, message: message)
                    }
                }
            }
            if let restrictedBotIDs, !restrictedBotIDs.isEmpty, matchedBotCount == 0 {
                appendLog(channel: "规则定向转发", succeeded: false, summary: "目标 Bot 已删除或配置无效，短信未转发")
                summaries.append("规则定向转发: ⚠️ 目标 Bot 已删除或配置无效")
            }
        }

        if restrictedBotIDs == nil, (isEnabled || forceSend), webhookEnabled, !trimmed(webhookURL).isEmpty {
            let res = await sendWebhook(message: message)
            appendLog(channel: "Webhook", succeeded: res.ok, summary: res.detail)
            summaries.append("Webhook: \(res.ok ? "✅ 成功" : "❌ \(res.detail)")")
            if !res.ok && res.retryable && allowRetry {
                enqueueRetry(channel: .webhook, botID: nil, chatID: nil, title: title, message: message)
            }
        }

        return summaries
    }

    private func enqueueRetry(channel: SMSForwardRetryItem.Channel, botID: UUID?, chatID: String?, title: String, message: SMSMessage) {
        let item = SMSForwardRetryItem(
            id: UUID(),
            channel: channel,
            botID: botID,
            chatID: chatID,
            title: title,
            message: message,
            attempt: 0,
            nextRetryAt: Date().addingTimeInterval(retryDelays[0])
        )
        pendingRetries.append(item)
        if pendingRetries.count > maxPendingQueue {
            pendingRetries.removeFirst(pendingRetries.count - maxPendingQueue)
        }
        saveRetries()
        ensureRetryLoopRunning()
    }

    private func ensureRetryLoopRunning() {
        guard retryLoopTask == nil else { return }
        let loopID = UUID()
        retryLoopID = loopID
        retryLoopTask = Task { [weak self] in
            defer {
                if let self, self.retryLoopID == loopID {
                    self.retryLoopTask = nil
                    self.retryLoopID = nil
                }
            }
            while !Task.isCancelled {
                guard let self, self.retryLoopID == loopID else { break }
                if self.pendingRetries.isEmpty { break }
                await self.processDueRetries()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func processDueRetries() async {
        let now = Date()
        let due = pendingRetries.filter { $0.nextRetryAt <= now }
        guard !due.isEmpty else { return }

        for item in due {
            guard let idx = pendingRetries.firstIndex(where: { $0.id == item.id }) else { continue }
            let nextAttempt = item.attempt + 1
            let res: (ok: Bool, retryable: Bool, detail: String)
            let channelLabel: String

            switch item.channel {
            case .bark:
                channelLabel = "Bark(重试#\(nextAttempt))"
                res = await sendBark(title: item.title, body: item.message.body)
            case .telegram:
                guard let botID = item.botID,
                      let chatID = item.chatID,
                      let bot = telegramBots.first(where: { $0.id == botID }),
                      bot.isValid else {
                    pendingRetries.remove(at: idx)
                    saveRetries()
                    continue
                }
                channelLabel = "TG(\(bot.displayName) 重试#\(nextAttempt))"
                let text = "\(item.title)\n\n\(item.message.body)"
                let markup: [String: Any]?
                if bot.remoteControlEnabled && bot.remoteSMSEnabled && !item.message.peer.isEmpty {
                    let shortID = TelegramBotController.shared.registerReplyTarget(peer: item.message.peer)
                    let shortPeer = item.message.peer.count > 16 ? String(item.message.peer.prefix(15)) + "…" : item.message.peer
                    markup = ["inline_keyboard": [[["text": "↩️ 回复 \(shortPeer)", "callback_data": "rpl:\(shortID)"]]]]
                } else {
                    markup = nil
                }
                res = await sendTelegram(token: bot.trimmedToken, chatID: chatID, text: text, replyMarkup: markup)
            case .webhook:
                channelLabel = "Webhook(重试#\(nextAttempt))"
                res = await sendWebhook(message: item.message)
            }

            appendLog(channel: channelLabel, succeeded: res.ok, summary: res.detail)

            if res.ok || !res.retryable || nextAttempt >= maxRetries {
                if let currentIdx = pendingRetries.firstIndex(where: { $0.id == item.id }) {
                    pendingRetries.remove(at: currentIdx)
                }
            } else if let currentIdx = pendingRetries.firstIndex(where: { $0.id == item.id }) {
                pendingRetries[currentIdx].attempt = nextAttempt
                let delay = retryDelays[min(nextAttempt, retryDelays.count - 1)]
                pendingRetries[currentIdx].nextRetryAt = Date().addingTimeInterval(delay)
            }
            saveRetries()
        }
    }

    private func sendBark(title: String, body: String) async -> (ok: Bool, retryable: Bool, detail: String) {
        let base = trimmed(barkURL).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard var components = URLComponents(string: base),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return (false, false, "Bark 地址无效")
        }
        if !components.path.hasSuffix("/push") {
            let key = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !key.isEmpty else {
                return (false, false, "请填写含 Key 的完整 Bark 地址")
            }
            components.path = "/push"
            guard let url = components.url else { return (false, false, "URL 构建失败") }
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
            guard let url = components.url else { return (false, false, "URL 构建失败") }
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

    private static func splitForTelegram(_ text: String, maxUTF16Units: Int = 4000) -> [String] {
        guard text.utf16.count > maxUTF16Units else { return [text] }
        var chunks: [String] = []
        var current = ""
        var currentUnits = 0
        for ch in text {
            let chUnits = ch.utf16.count
            if currentUnits + chUnits > maxUTF16Units, !current.isEmpty {
                chunks.append(current)
                current = ""
                currentUnits = 0
            }
            current.append(ch)
            currentUnits += chUnits
        }
        if !current.isEmpty {
            chunks.append(current)
        }
        return chunks
    }

    private func sendTelegram(token: String, chatID: String, text: String, replyMarkup: [String: Any]?) async -> (ok: Bool, retryable: Bool, detail: String) {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage") else {
            return (false, false, "Bot Token 格式无效")
        }
        let chunks = Self.splitForTelegram(text, maxUTF16Units: 4000)
        var lastResult: (ok: Bool, retryable: Bool, detail: String) = (true, false, "HTTP 200")
        for (idx, chunk) in chunks.enumerated() {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 12
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var payload: [String: Any] = [
                "chat_id": chatID,
                "text": chunk,
                "disable_web_page_preview": true
            ]
            if idx == chunks.count - 1, let replyMarkup {
                payload["reply_markup"] = replyMarkup
            }
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            let res = await execute(req)
            if !res.ok {
                return chunks.count > 1
                    ? (false, res.retryable, "第 \(idx + 1)/\(chunks.count) 段失败: \(res.detail)")
                    : res
            }
            lastResult = res
        }
        if chunks.count > 1 {
            return (true, false, "\(lastResult.detail) (共 \(chunks.count) 段)")
        }
        return lastResult
    }

    private func sendWebhook(message: SMSMessage) async -> (ok: Bool, retryable: Bool, detail: String) {
        guard let url = URL(string: trimmed(webhookURL)),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            return (false, false, "Webhook URL 无效")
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

    private func execute(_ request: URLRequest) async -> (ok: Bool, retryable: Bool, detail: String) {
        do {
            let (_, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return (false, true, "无 HTTP 响应")
            }
            if (200...299).contains(http.statusCode) {
                return (true, false, "HTTP \(http.statusCode)")
            }
            let retryable = http.statusCode == 429 || (500...599).contains(http.statusCode)
            return (false, retryable, "HTTP \(http.statusCode)")
        } catch {
            return (false, true, error.localizedDescription)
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

    private func saveRetries() {
        if let encoded = try? JSONEncoder().encode(pendingRetries) {
            UserDefaults.standard.set(encoded, forKey: Keys.retries)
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
    @ObservedObject private var ruleEngine = SMSRuleEngine.shared
    @State private var isTesting = false
    @State private var testResult: String?
    @State private var showingAddBot = false
    @State private var editingBot: TelegramBotConfig?
    @State private var showingRuleManager = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("启用短信自动转发", isOn: $forwarder.isEnabled)
                    Button {
                        showingRuleManager = true
                    } label: {
                        HStack {
                            Label("短信自动化规则引擎（分流 / 静音 / 自动回复）", systemImage: "line.3.horizontal.decrease.circle")
                            Spacer()
                            Text("\(ruleEngine.rules.filter(\.isEnabled).count) 条生效")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !forwarder.pendingRetries.isEmpty {
                        HStack {
                            Label("待重试队列：\(forwarder.pendingRetries.count) 条", systemImage: "arrow.triangle.2.circlepath")
                                .font(.caption)
                                .foregroundStyle(.orange)
                            Spacer()
                            Button("清空") {
                                forwarder.clearPendingRetries()
                            }
                            .font(.caption)
                            .foregroundStyle(.red)
                        }
                    }
                } footer: {
                    Text("收到新短信后按原文转发（不做自动提码）。网络超时或 HTTP 5xx/429 会自动退避重试最多 3 次。密钥仅保存在本机 Keychain。")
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
                    Text("开启「发信」后，转发到 TG 的短信会自动附带「↩️ 回复」按钮，点击即可直接输入正文回复。同一 Token 多组配置会自动合并白名单防 409 冲突。")
                }

                Section("挂机监控通知（Telegram）") {
                    Toggle("读卡器插拔/掉线提醒", isOn: $botController.readerAlertEnabled)
                    Toggle("每日心跳日报", isOn: $botController.dailyHeartbeatEnabled)
                    if botController.dailyHeartbeatEnabled {
                        Picker("日报发送时间", selection: $botController.dailyHeartbeatHour) {
                            ForEach(0..<24, id: \.self) { h in
                                Text(String(format: "%02d:00", h)).tag(h)
                            }
                        }
                    }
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
            .sheet(isPresented: $showingRuleManager) {
                SMSRuleManagerSheet()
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
                        Toggle("允许远程发短信（含快捷回复）", isOn: $draft.remoteSMSEnabled)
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
