import Foundation
import SwiftUI

struct TGBotLogEntry: Identifiable, Codable {
    let id: UUID
    let timestamp: Date
    let command: String
    let result: String

    init(id: UUID = UUID(), timestamp: Date = Date(), command: String, result: String) {
        self.id = id
        self.timestamp = timestamp
        self.command = command
        self.result = result
    }
}

/// Long-polling Telegram Bot controller reusing the Bot Token and Chat ID configured in SMSForwarder.
/// Strictly restricts every command and callback button to the single whitelisted Chat ID.
@MainActor
final class TelegramBotController: ObservableObject {
    static let shared = TelegramBotController()

    @Published var isRemoteControlEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isRemoteControlEnabled, forKey: Keys.remoteEnabled)
            if isRemoteControlEnabled {
                startPollingIfConfigured()
            } else {
                stopPolling()
            }
        }
    }
    @Published var isRemoteSMSEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isRemoteSMSEnabled, forKey: Keys.remoteSMSEnabled)
        }
    }
    @Published private(set) var isPolling = false
    @Published private(set) var statusText = "未启用"
    @Published private(set) var logs: [TGBotLogEntry] = []

    private weak var usbReader: USBSmartCardReaderManager?
    private weak var voWiFiManager: VoWiFiManager?
    private var pollTask: Task<Void, Never>?
    private var lastUpdateID: Int64 = 0
    private var hasSeededOffset = false
    private let maxLogs = 12

    private enum Keys {
        static let remoteEnabled = "simdeck.tgbot.remote_enabled"
        static let remoteSMSEnabled = "simdeck.tgbot.remote_sms_enabled"
        static let logs = "simdeck.tgbot.logs.v1"
    }

    private init() {
        isRemoteControlEnabled = UserDefaults.standard.bool(forKey: Keys.remoteEnabled)
        isRemoteSMSEnabled = UserDefaults.standard.bool(forKey: Keys.remoteSMSEnabled)
        if let data = UserDefaults.standard.data(forKey: Keys.logs),
           let decoded = try? JSONDecoder().decode([TGBotLogEntry].self, from: data) {
            logs = decoded
        }
    }

    func attach(usbReader: USBSmartCardReaderManager, voWiFiManager: VoWiFiManager) {
        self.usbReader = usbReader
        self.voWiFiManager = voWiFiManager
        if isRemoteControlEnabled {
            usbReader.startMonitoring()
            startPollingIfConfigured()
        }
    }

    func startPollingIfConfigured() {
        guard isRemoteControlEnabled else {
            stopPolling()
            return
        }
        let token = SMSForwarder.shared.telegramBotToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let chatID = SMSForwarder.shared.telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, !chatID.isEmpty else {
            stopPolling(reason: "请先在下方填写 Telegram Bot Token 和 Chat ID")
            return
        }
        guard pollTask == nil else { return }

        isPolling = true
        statusText = "轮询运行中…"
        hasSeededOffset = false
        BackgroundKeepAlive.shared.start()
        usbReader?.startMonitoring()

        pollTask = Task { [weak self] in
            await self?.runPollLoop()
        }
    }

    func stopPolling(reason: String = "未启用") {
        pollTask?.cancel()
        pollTask = nil
        isPolling = false
        statusText = reason
        if voWiFiManager?.imsRegistration == nil && voWiFiManager?.isRunning != true {
            BackgroundKeepAlive.shared.stop()
        }
    }

    func clearLogs() {
        logs = []
        UserDefaults.standard.removeObject(forKey: Keys.logs)
    }

    private func runPollLoop() async {
        while !Task.isCancelled && isRemoteControlEnabled {
            let token = SMSForwarder.shared.telegramBotToken.trimmingCharacters(in: .whitespacesAndNewlines)
            let allowedChatID = SMSForwarder.shared.telegramChatID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !token.isEmpty, !allowedChatID.isEmpty else {
                statusText = "缺少 Token 或 Chat ID"
                isPolling = false
                pollTask = nil
                return
            }

            let timeout = hasSeededOffset ? 20 : 0
            let offsetParam = hasSeededOffset ? "&offset=\(lastUpdateID + 1)" : "&offset=-1"
            guard let url = URL(string: "https://api.telegram.org/bot\(token)/getUpdates?timeout=\(timeout)\(offsetParam)") else {
                statusText = "Bot Token 格式无效"
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                continue
            }

            var req = URLRequest(url: url)
            req.timeoutInterval = TimeInterval(timeout + 15)

            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard !Task.isCancelled && isRemoteControlEnabled else { break }

                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 409 {
                        statusText = "冲突 (HTTP 409)：请勿多端共用同一 Bot Token"
                        try? await Task.sleep(nanoseconds: 15_000_000_000)
                        continue
                    }
                    guard (200...299).contains(http.statusCode) else {
                        statusText = "TG 接口异常 (HTTP \(http.statusCode))"
                        try? await Task.sleep(nanoseconds: 8_000_000_000)
                        continue
                    }
                }

                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let ok = root["ok"] as? Bool, ok,
                      let updates = root["result"] as? [[String: Any]] else {
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }

                statusText = "在线监听指令中"

                if !hasSeededOffset {
                    if let last = updates.last, let uid = last["update_id"] as? Int64 {
                        lastUpdateID = uid
                    } else if let last = updates.last, let uidInt = last["update_id"] as? Int {
                        lastUpdateID = Int64(uidInt)
                    }
                    hasSeededOffset = true
                    continue
                }

                for update in updates {
                    if let uid = update["update_id"] as? Int64 {
                        lastUpdateID = max(lastUpdateID, uid)
                    } else if let uidInt = update["update_id"] as? Int {
                        lastUpdateID = max(lastUpdateID, Int64(uidInt))
                    }
                    await handleUpdate(update, token: token, allowedChatID: allowedChatID)
                }
            } catch {
                if Task.isCancelled || !isRemoteControlEnabled { break }
                let nsErr = error as NSError
                if nsErr.code == NSURLErrorCancelled { break }
                statusText = "网络重试中…"
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        isPolling = false
        pollTask = nil
    }

    private func handleUpdate(_ update: [String: Any], token: String, allowedChatID: String) async {
        // 1. Callback query (Inline Keyboard button tap)
        if let cb = update["callback_query"] as? [String: Any] {
            let cbID = cb["id"] as? String ?? ""
            let data = cb["data"] as? String ?? ""
            let fromID = stringifyID((cb["from"] as? [String: Any])?["id"])
            let msgChatID = stringifyID(((cb["message"] as? [String: Any])?["chat"] as? [String: Any])?["id"])
            guard fromID == allowedChatID || msgChatID == allowedChatID,
                  msgChatID == allowedChatID else {
                return
            }
            await answerCallback(id: cbID, token: token)
            await handleCallback(data, token: token, chatID: allowedChatID)
            return
        }

        // 2. Plain text command message
        guard let msg = update["message"] as? [String: Any],
              let text = msg["text"] as? String else {
            return
        }
        let chatID = stringifyID((msg["chat"] as? [String: Any])?["id"])
        let fromID = stringifyID((msg["from"] as? [String: Any])?["id"])
        guard chatID == allowedChatID && (fromID.isEmpty || fromID == allowedChatID) else {
            return
        }

        await handleCommand(text.trimmingCharacters(in: .whitespacesAndNewlines), token: token, chatID: allowedChatID)
    }

    private func handleCallback(_ data: String, token: String, chatID: String) async {
        switch data {
        case "cmd:status":
            await sendMessage(text: buildStatusText(), replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            appendLog(command: "btn:status", result: "已回传状态")
        case "cmd:list":
            await sendProfileList(token: token, chatID: chatID)
            appendLog(command: "btn:list", result: "已回传卡列表")
        case "cmd:vowifi_on":
            await runVoWiFiConnect(token: token, chatID: chatID)
        case "cmd:vowifi_off":
            await runVoWiFiDisconnect(token: token, chatID: chatID)
        default:
            if data.hasPrefix("swv:"), let idx = Int(data.dropFirst(4)) {
                await runSwitchProfile(index: idx, startVoWiFi: true, token: token, chatID: chatID)
            } else if data.hasPrefix("sw:"), let idx = Int(data.dropFirst(3)) {
                await runSwitchProfile(index: idx, startVoWiFi: false, token: token, chatID: chatID)
            }
        }
    }

    private func handleCommand(_ raw: String, token: String, chatID: String) async {
        let parts = raw.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard let first = parts.first else { return }
        // Strip optional @botname suffix from command
        let cmd = String(first).split(separator: "@").first.map(String.init)?.lowercased() ?? ""

        switch cmd {
        case "/start", "/menu", "/help":
            let help = """
            \(buildStatusText())

            可用指令：
            /status — 查看当前状态
            /list — 列出卡内 eSIM（带快捷按钮）
            /switch <序号> [on] — 切卡（加 on 自动拉起 VoWiFi）
            /vowifi on|off — 拉起或断开 VoWiFi
            /sms <号码> <内容> — 发送短信（需开启远程发信）
            """
            await sendMessage(text: help, replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            appendLog(command: cmd, result: "已发送菜单")

        case "/status":
            await sendMessage(text: buildStatusText(), replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            appendLog(command: "/status", result: "已回传状态")

        case "/list":
            await sendProfileList(token: token, chatID: chatID)
            appendLog(command: "/list", result: "已回传卡列表")

        case "/switch":
            guard parts.count >= 2, let idx = Int(parts[1]) else {
                await sendMessage(text: "用法：/switch <序号> [on]\n先发送 /list 查看序号", replyMarkup: nil, token: token, chatID: chatID)
                return
            }
            let autoOn = parts.count >= 3 && ["on", "vowifi", "1", "true"].contains(String(parts[2]).lowercased())
            await runSwitchProfile(index: idx, startVoWiFi: autoOn, token: token, chatID: chatID)

        case "/vowifi":
            let arg = parts.count >= 2 ? String(parts[1]).lowercased() : "status"
            if arg == "on" || arg == "start" || arg == "1" {
                await runVoWiFiConnect(token: token, chatID: chatID)
            } else if arg == "off" || arg == "stop" || arg == "0" {
                await runVoWiFiDisconnect(token: token, chatID: chatID)
            } else {
                await sendMessage(text: buildStatusText(), replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            }

        case "/sms":
            await runSendSMS(rawCommand: raw, token: token, chatID: chatID)

        default:
            break
        }
    }

    private func sendProfileList(token: String, chatID: String) async {
        guard let reader = usbReader else {
            await sendMessage(text: "❌ 读卡器未初始化", replyMarkup: nil, token: token, chatID: chatID)
            return
        }
        guard reader.connectedSlotName != nil else {
            await sendMessage(text: "⚠️ 未检测到已连接的 USB 读卡器 / 卡槽", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            return
        }
        if reader.profiles.isEmpty {
            await sendMessage(text: "当前卡内暂无 Profile（可点击 App 刷新）", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            return
        }

        var lines = ["📇 卡槽内 eSIM 列表："]
        var keyboard: [[[String: String]]] = []
        for (idx, p) in reader.profiles.enumerated() {
            let num = idx + 1
            let state = p.isEnabled ? "✅ [当前]" : "⚪️"
            lines.append("\(num). \(state) \(p.flagEmoji) \(p.displayTitle) (\(p.maskedICCID))")
            keyboard.append([
                ["text": "切至 \(num) (\(p.displayTitle.prefix(8)))", "callback_data": "sw:\(num)"],
                ["text": "切 \(num)+VoWiFi", "callback_data": "swv:\(num)"]
            ])
        }
        keyboard.append([["text": "🔄 刷新状态", "callback_data": "cmd:status"]])
        await sendMessage(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID)
    }

    private func runSwitchProfile(index: Int, startVoWiFi: Bool, token: String, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard reader.connectedSlotName != nil else {
            await sendMessage(text: "⚠️ 未检测到已连接的 USB 读卡器", replyMarkup: nil, token: token, chatID: chatID)
            return
        }
        guard !reader.isBusy else {
            await sendMessage(text: "⏳ 读卡器正忙，请稍后重试", replyMarkup: nil, token: token, chatID: chatID)
            return
        }
        guard index >= 1 && index <= reader.profiles.count else {
            await sendMessage(text: "❌ 序号无效（有效范围 1~\(reader.profiles.count)）", replyMarkup: nil, token: token, chatID: chatID)
            return
        }

        let target = reader.profiles[index - 1]
        await sendMessage(text: "🔄 正在切换至 #\(index) \(target.flagEmoji) \(target.displayTitle)\(startVoWiFi ? "，完成后自动拉起 VoWiFi…" : "…")", replyMarkup: nil, token: token, chatID: chatID)

        if manager.isEnabled || manager.isRunning || manager.imsRegistration != nil {
            manager.stop()
        }

        await reader.setProfileEnabled(target, enabled: true)

        if let err = reader.lastError {
            appendLog(command: "/switch \(index)", result: "失败：\(err)")
            await sendMessage(text: "❌ 切卡失败：\(err)", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            return
        }

        let activeName = reader.profiles.first(where: { $0.isEnabled })?.displayTitle ?? target.displayTitle
        let plmnText = reader.usimIdentity.map { "PLMN \($0.plmn)" } ?? "未读到 USIM 身份"
        appendLog(command: "/switch \(index)\(startVoWiFi ? " on" : "")", result: "已切至 \(activeName)")

        if startVoWiFi {
            await sendMessage(text: "✅ 已切至 \(activeName)（\(plmnText)），正在拉起 VoWiFi…", replyMarkup: nil, token: token, chatID: chatID)
            await runVoWiFiConnect(token: token, chatID: chatID)
        } else {
            await sendMessage(text: "✅ 已切至 \(activeName)（\(plmnText)）\n\n\(buildStatusText())", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
        }
    }

    private func runVoWiFiConnect(token: String, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard let identity = reader.usimIdentity else {
            appendLog(command: "/vowifi on", result: "失败：无 USIM 身份")
            await sendMessage(text: "⚠️ 未读到有效的 USIM 身份，请确认已启用支持 USIM 的 eSIM 卡。", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            return
        }
        if manager.imsRegistration != nil {
            await sendMessage(text: "✅ VoWiFi 已在线\n\n\(buildStatusText())", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            return
        }
        if manager.isRunning {
            await sendMessage(text: "⏳ VoWiFi 正在握手中，请稍等…", replyMarkup: nil, token: token, chatID: chatID)
            return
        }

        await sendMessage(text: "📶 正在为 PLMN \(identity.plmn) 拉起 VoWiFi…", replyMarkup: nil, token: token, chatID: chatID)
        await manager.startHandshake(identity: identity) { rand, autn in
            try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
        }

        let ok = manager.imsRegistration != nil
        let msg = ok
            ? "🎉 VoWiFi 拉起成功！\n\n\(buildStatusText())"
            : "❌ VoWiFi 拉起失败：\(manager.statusSummary)"
        appendLog(command: "/vowifi on", result: ok ? "成功" : "失败")
        await sendMessage(text: msg, replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
    }

    private func runVoWiFiDisconnect(token: String, chatID: String) async {
        guard let manager = voWiFiManager else { return }
        manager.stop()
        appendLog(command: "/vowifi off", result: "已断开")
        await sendMessage(text: "🔌 已断开 VoWiFi。\n\n\(buildStatusText())", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
    }

    private func runSendSMS(rawCommand: String, token: String, chatID: String) async {
        guard isRemoteSMSEnabled else {
            await sendMessage(text: "🔒 远程发短信未开启。\n请在 SimDeck「信息 → 转发/TG 设置」中手动开启「允许 TG 远程发短信」。", replyMarkup: nil, token: token, chatID: chatID)
            appendLog(command: "/sms", result: "已拦截（未开启）")
            return
        }
        guard let manager = voWiFiManager, manager.imsRegistration != nil else {
            await sendMessage(text: "⚠️ VoWiFi 当前未注册成功，请先 /vowifi on 后再发送短信。", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID)
            appendLog(command: "/sms", result: "失败：VoWiFi 离线")
            return
        }

        // Parse: /sms <recipient> <body...>
        let parts = rawCommand.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3 else {
            await sendMessage(text: "用法：/sms <对方号码> <短信内容>\n示例：/sms +447884490307 Hello", replyMarkup: nil, token: token, chatID: chatID)
            return
        }
        let recipient = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        let body = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recipient.isEmpty, !body.isEmpty else {
            await sendMessage(text: "❌ 号码或短信内容不能为空", replyMarkup: nil, token: token, chatID: chatID)
            return
        }

        let beforeCount = manager.smsStore.messages.count
        await manager.sendSMS(to: recipient, text: body)
        let resultStatus: String
        if manager.smsStore.messages.count > beforeCount, let latest = manager.smsStore.messages.last {
            resultStatus = latest.status
        } else {
            resultStatus = manager.statusSummary
        }

        appendLog(command: "/sms \(recipient)", result: resultStatus)
        await sendMessage(
            text: "📨 短信已提交\n收件人：\(recipient)\n状态：\(resultStatus)",
            replyMarkup: mainMenuMarkup(),
            token: token,
            chatID: chatID
        )
    }

    private func buildStatusText() -> String {
        let readerState: String
        if let slot = usbReader?.connectedSlotName {
            readerState = "已连接（\(slot)）"
        } else {
            readerState = "未连接"
        }

        let activeProfile: String
        if let p = usbReader?.profiles.first(where: { $0.isEnabled }) {
            activeProfile = "\(p.flagEmoji) \(p.displayTitle) (\(p.maskedICCID))"
        } else {
            activeProfile = "无启用 Profile"
        }

        let plmnLine = usbReader?.usimIdentity.map { "PLMN \($0.plmn)" } ?? "—"

        let voState: String
        if let manager = voWiFiManager {
            if manager.imsRegistration != nil {
                let num = manager.currentPhoneNumber.isEmpty ? "已注册" : manager.currentPhoneNumber
                voState = "🟢 在线（\(num)）"
            } else if manager.isRunning {
                voState = "🟡 握手中…"
            } else {
                voState = "⚪️ 离线（\(manager.statusSummary)）"
            }
        } else {
            voState = "—"
        }

        let smsFlag = isRemoteSMSEnabled ? "已开启" : "未开启"
        return """
        📡 SimDeck 状态
        读卡器：\(readerState)
        当前卡：\(activeProfile)
        身份：\(plmnLine)
        VoWiFi：\(voState)
        远程发信：\(smsFlag)
        """
    }

    private func mainMenuMarkup() -> [String: Any] {
        [
            "inline_keyboard": [
                [
                    ["text": "🔄 刷新状态", "callback_data": "cmd:status"],
                    ["text": "📇 卡槽列表/切卡", "callback_data": "cmd:list"]
                ],
                [
                    ["text": "📶 拉起 VoWiFi", "callback_data": "cmd:vowifi_on"],
                    ["text": "🔌 断开 VoWiFi", "callback_data": "cmd:vowifi_off"]
                ]
            ]
        ]
    }

    private func sendMessage(text: String, replyMarkup: [String: Any]?, token: String, chatID: String) async {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [
            "chat_id": chatID,
            "text": text,
            "disable_web_page_preview": true
        ]
        if let replyMarkup {
            payload["reply_markup"] = replyMarkup
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await URLSession.shared.data(for: req)
    }

    private func answerCallback(id: String, token: String) async {
        guard !id.isEmpty,
              let url = URL(string: "https://api.telegram.org/bot\(token)/answerCallbackQuery") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["callback_query_id": id])
        _ = try? await URLSession.shared.data(for: req)
    }

    private func appendLog(command: String, result: String) {
        logs.insert(TGBotLogEntry(command: command, result: result), at: 0)
        if logs.count > maxLogs {
            logs = Array(logs.prefix(maxLogs))
        }
        if let encoded = try? JSONEncoder().encode(logs) {
            UserDefaults.standard.set(encoded, forKey: Keys.logs)
        }
    }

    private func stringifyID(_ raw: Any?) -> String {
        if let s = raw as? String { return s }
        if let i = raw as? Int64 { return String(i) }
        if let i = raw as? Int { return String(i) }
        if let n = raw as? NSNumber { return n.stringValue }
        return ""
    }
}
