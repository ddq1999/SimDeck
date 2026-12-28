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

private struct MergedBotPollingGroup: Equatable {
    let token: String
    let allowedChatIDs: Set<String>
    let allowRemoteSMS: Bool
}

/// Multi-bot long-polling Telegram Bot controller reusing Bot Token(s) and Chat ID(s) from SMSForwarder.
/// Automatically merges duplicate Bot Tokens into a single `getUpdates` loop to prevent HTTP 409 conflicts.
/// Strictly restricts every command and callback button to the whitelisted Chat IDs.
@MainActor
final class TelegramBotController: ObservableObject {
    static let shared = TelegramBotController()

    @Published private(set) var isPolling = false
    @Published private(set) var statusText = "未启用"
    @Published private(set) var tokenStatuses: [String: String] = [:]
    @Published private(set) var logs: [TGBotLogEntry] = []

    private weak var usbReader: USBSmartCardReaderManager?
    private weak var voWiFiManager: VoWiFiManager?
    private var pollTasks: [String: Task<Void, Never>] = [:]
    private var activeGroups: [String: MergedBotPollingGroup] = [:]
    private var lastUpdateIDs: [String: Int64] = [:]
    private var seededTokens: Set<String> = []
    private var registeredMenuTokens: Set<String> = []
    private let maxLogs = 15

    private enum Keys {
        static let logs = "simdeck.tgbot.logs.v1"
    }

    var isRemoteControlEnabled: Bool {
        !mergedPollingGroups().isEmpty
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Keys.logs),
           let decoded = try? JSONDecoder().decode([TGBotLogEntry].self, from: data) {
            logs = decoded
        }
    }

    func status(forToken token: String) -> String {
        tokenStatuses[token] ?? "未启动"
    }

    func attach(usbReader: USBSmartCardReaderManager, voWiFiManager: VoWiFiManager) {
        self.usbReader = usbReader
        self.voWiFiManager = voWiFiManager
        syncWithConfigs()
    }

    func syncWithConfigs() {
        let desired = mergedPollingGroups()
        let desiredMap = Dictionary(uniqueKeysWithValues: desired.map { ($0.token, $0) })

        // Cancel polling tasks for tokens removed or disabled
        for token in Array(pollTasks.keys) where desiredMap[token] == nil {
            pollTasks[token]?.cancel()
            pollTasks.removeValue(forKey: token)
            activeGroups.removeValue(forKey: token)
            tokenStatuses.removeValue(forKey: token)
            seededTokens.remove(token)
            registeredMenuTokens.remove(token)
        }

        // Update merged permissions for active tokens & start new ones
        for group in desired {
            activeGroups[group.token] = group
            if pollTasks[group.token] == nil {
                tokenStatuses[group.token] = "轮询启动中…"
                let token = group.token
                pollTasks[token] = Task { [weak self] in
                    await self?.runPollLoop(forToken: token)
                }
            }
        }

        let running = !pollTasks.isEmpty
        isPolling = running
        if running {
            BackgroundKeepAlive.shared.start()
            usbReader?.startMonitoring()
            statusText = "正在监听 \(pollTasks.count) 个 Bot"
        } else {
            statusText = "未启用"
            if voWiFiManager?.imsRegistration == nil && voWiFiManager?.isRunning != true {
                BackgroundKeepAlive.shared.stop()
            }
        }
    }

    func clearLogs() {
        logs = []
        UserDefaults.standard.removeObject(forKey: Keys.logs)
    }

    func notifyVoWiFiDisconnected(phoneNumber: String, plmn: String, reason: String) {
        let bots = SMSForwarder.shared.telegramBots.filter { $0.isValid && ($0.forwardEnabled || $0.remoteControlEnabled) }
        guard !bots.isEmpty else { return }

        var targets: [(token: String, chatID: String, hasRemote: Bool)] = []
        var seen = Set<String>()
        for bot in bots {
            let token = bot.trimmedToken
            for chatID in bot.parsedChatIDs {
                let key = "\(token)|\(chatID)"
                if seen.insert(key).inserted {
                    targets.append((token: token, chatID: chatID, hasRemote: bot.remoteControlEnabled))
                }
            }
        }
        guard !targets.isEmpty else { return }

        let cleanNum = phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPLMN = plmn.trimmingCharacters(in: .whitespacesAndNewlines)
        let flag = CountryLookup.flag(forPLMN: cleanPLMN, phoneNumber: cleanNum)
        let fallbackLine: String
        if !cleanNum.isEmpty {
            fallbackLine = flag.isEmpty ? cleanNum : "\(flag) \(cleanNum)"
        } else if !cleanPLMN.isEmpty {
            fallbackLine = flag.isEmpty ? "PLMN \(cleanPLMN)" : "\(flag) PLMN \(cleanPLMN)"
        } else {
            fallbackLine = "未知号码"
        }
        let lineDisplay = ProfileMetadataStore.shared.lineBadge(
            forPhoneNumber: cleanNum,
            plmn: cleanPLMN,
            fallbackDisplay: fallbackLine
        )
        let timeStr = Date().formatted(date: .omitted, time: .standard)
        let text = """
        ⚠️ Wi-Fi 通话已断开
        号码：\(lineDisplay.isEmpty ? fallbackLine : lineDisplay)
        PLMN：\(cleanPLMN.isEmpty ? "—" : cleanPLMN)
        时间：\(timeStr)
        原因：\(reason)
        """

        appendLog(command: "alert:drop", result: cleanNum.isEmpty ? (cleanPLMN.isEmpty ? "未知" : cleanPLMN) : cleanNum)

        Task {
            for target in targets {
                let markup: [String: Any]? = target.hasRemote
                    ? [
                        "inline_keyboard": [
                            [
                                ["text": "📶 重新拉起 VoWiFi", "callback_data": "cmd:vowifi_on"],
                                ["text": "📊 查看状态", "callback_data": "cmd:status"]
                            ]
                        ]
                    ]
                    : nil
                await sendMessage(text: text, replyMarkup: markup, token: target.token, chatID: target.chatID)
            }
        }
    }

    private func mergedPollingGroups() -> [MergedBotPollingGroup] {
        var chatMap: [String: Set<String>] = [:]
        var smsMap: [String: Bool] = [:]

        for bot in SMSForwarder.shared.telegramBots where bot.remoteControlEnabled && bot.isValid {
            let token = bot.trimmedToken
            chatMap[token, default: []].formUnion(bot.parsedChatIDs)
            if bot.remoteSMSEnabled {
                smsMap[token] = true
            } else if smsMap[token] == nil {
                smsMap[token] = false
            }
        }

        return chatMap.keys.sorted().map { token in
            MergedBotPollingGroup(
                token: token,
                allowedChatIDs: chatMap[token] ?? [],
                allowRemoteSMS: smsMap[token] ?? false
            )
        }
    }

    private func runPollLoop(forToken token: String) async {
        if !registeredMenuTokens.contains(token) {
            await registerBotMenu(token: token)
            registeredMenuTokens.insert(token)
        }
        while !Task.isCancelled, let group = activeGroups[token] {
            let isSeeded = seededTokens.contains(token)
            let timeout = isSeeded ? 20 : 0
            let lastID = lastUpdateIDs[token] ?? 0
            let offsetParam = isSeeded ? "&offset=\(lastID + 1)" : "&offset=-1"

            guard let url = URL(string: "https://api.telegram.org/bot\(token)/getUpdates?timeout=\(timeout)\(offsetParam)") else {
                tokenStatuses[token] = "Bot Token 格式无效"
                try? await Task.sleep(nanoseconds: 6_000_000_000)
                continue
            }

            var req = URLRequest(url: url)
            req.timeoutInterval = TimeInterval(timeout + 15)

            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                guard !Task.isCancelled, activeGroups[token] != nil else { break }

                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 409 {
                        tokenStatuses[token] = "冲突 (HTTP 409)：请勿多端共用 Token"
                        try? await Task.sleep(nanoseconds: 15_000_000_000)
                        continue
                    }
                    guard (200...299).contains(http.statusCode) else {
                        tokenStatuses[token] = "接口异常 (HTTP \(http.statusCode))"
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

                tokenStatuses[token] = "在线监听中（\(group.allowedChatIDs.count) 个白名单）"

                if !isSeeded {
                    if let last = updates.last {
                        lastUpdateIDs[token] = extractUpdateID(last)
                    }
                    seededTokens.insert(token)
                    continue
                }

                for update in updates {
                    let uid = extractUpdateID(update)
                    if uid > (lastUpdateIDs[token] ?? 0) {
                        lastUpdateIDs[token] = uid
                    }
                    let latestGroup = activeGroups[token] ?? group
                    await handleUpdate(update, group: latestGroup)
                }
            } catch {
                if Task.isCancelled || activeGroups[token] == nil { break }
                let nsErr = error as NSError
                if nsErr.code == NSURLErrorCancelled { break }
                tokenStatuses[token] = "网络重试中…"
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }

        pollTasks.removeValue(forKey: token)
        isPolling = !pollTasks.isEmpty
    }

    private func handleUpdate(_ update: [String: Any], group: MergedBotPollingGroup) async {
        // 1. Inline Keyboard callback
        if let cb = update["callback_query"] as? [String: Any] {
            let cbID = cb["id"] as? String ?? ""
            let data = cb["data"] as? String ?? ""
            let fromID = stringifyID((cb["from"] as? [String: Any])?["id"])
            let msgDict = cb["message"] as? [String: Any]
            let msgChatID = stringifyID((msgDict?["chat"] as? [String: Any])?["id"])
            let msgID = (msgDict?["message_id"] as? Int64) ?? (msgDict?["message_id"] as? Int).map(Int64.init)
            guard group.allowedChatIDs.contains(msgChatID),
                  fromID.isEmpty || group.allowedChatIDs.contains(fromID) || msgChatID.hasPrefix("-") else {
                return
            }
            await answerCallback(id: cbID, token: group.token)
            await handleCallback(data, group: group, chatID: msgChatID, messageID: msgID)
            return
        }

        // 2. Plain text command
        guard let msg = update["message"] as? [String: Any],
              let text = msg["text"] as? String else {
            return
        }
        let chatID = stringifyID((msg["chat"] as? [String: Any])?["id"])
        let fromID = stringifyID((msg["from"] as? [String: Any])?["id"])
        guard group.allowedChatIDs.contains(chatID),
              fromID.isEmpty || group.allowedChatIDs.contains(fromID) || chatID.hasPrefix("-") else {
            return
        }

        await handleCommand(text.trimmingCharacters(in: .whitespacesAndNewlines), group: group, chatID: chatID)
    }

    private func handleCallback(_ data: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        switch data {
        case "cmd:menu":
            await upsertPanel(
                text: buildMenuText(allowSMS: group.allowRemoteSMS),
                replyMarkup: mainMenuMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: "btn:menu", result: "打开主菜单")
        case "cmd:status":
            await upsertPanel(
                text: buildStatusText(allowSMS: group.allowRemoteSMS),
                replyMarkup: mainMenuMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: "btn:status", result: "已刷新状态")
        case "cmd:list":
            await sendProfileList(token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "btn:list", result: "已打开卡列表")
        case "cmd:sms_help":
            let tip = group.allowRemoteSMS
                ? "📨 远程发短信格式：\n/sms <对方号码> <短信内容>\n\n示例：\n/sms +447884490307 Hello"
                : "🔒 此 Bot 尚未开启远程发短信。\n请在 SimDeck「信息 → 转发与 TG 控制」中开启「允许远程发短信」。"
            await upsertPanel(
                text: tip,
                replyMarkup: ["inline_keyboard": [[["text": "⬅️ 返回主菜单", "callback_data": "cmd:menu"]]]],
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        case "cmd:vowifi_on":
            await runVoWiFiConnect(group: group, chatID: chatID)
        case "cmd:vowifi_off":
            await runVoWiFiDisconnect(group: group, chatID: chatID)
        default:
            if data.hasPrefix("swv:"), let idx = Int(data.dropFirst(4)) {
                await runSwitchProfile(index: idx, startVoWiFi: true, group: group, chatID: chatID)
            } else if data.hasPrefix("sw:"), let idx = Int(data.dropFirst(3)) {
                await runSwitchProfile(index: idx, startVoWiFi: false, group: group, chatID: chatID)
            }
        }
    }

    private func handleCommand(_ raw: String, group: MergedBotPollingGroup, chatID: String) async {
        // Support direct taps on persistent Reply Keyboard buttons
        switch raw {
        case "📊 状态", "🔄 刷新状态", "状态":
            await sendMessage(text: buildStatusText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            appendLog(command: "kb:status", result: "已回传状态")
            return
        case "📇 卡槽/切卡", "切卡":
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:list", result: "已回传卡列表")
            return
        case "📶 拉起 VoWiFi":
            await runVoWiFiConnect(group: group, chatID: chatID)
            return
        case "🔌 断开 VoWiFi":
            await runVoWiFiDisconnect(group: group, chatID: chatID)
            return
        case "☰ 菜单", "菜单":
            await sendMessage(text: buildMenuText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            return
        default:
            break
        }

        let parts = raw.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard let first = parts.first else { return }
        let cmd = String(first).split(separator: "@").first.map(String.init)?.lowercased() ?? ""

        switch cmd {
        case "/start", "/menu", "/help":
            // Send persistent bottom shortcut keyboard on /start, then inline visual panel
            if cmd == "/start" {
                await sendMessage(
                    text: "已启用快捷控制面板，可直接点左下角「☰ 菜单」或下方按钮操作。",
                    replyMarkup: persistentReplyKeyboardMarkup(),
                    token: group.token,
                    chatID: chatID
                )
            }
            await sendMessage(text: buildMenuText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            appendLog(command: cmd, result: "已发送可视化面板")

        case "/status":
            await sendMessage(text: buildStatusText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            appendLog(command: "/status", result: "已回传状态")

        case "/list":
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/list", result: "已回传卡列表")

        case "/switch":
            guard parts.count >= 2, let idx = Int(parts[1]) else {
                await sendMessage(text: "用法：/switch <序号> [on]\n先发送 /list 查看序号", replyMarkup: nil, token: group.token, chatID: chatID)
                return
            }
            let autoOn = parts.count >= 3 && ["on", "vowifi", "1", "true"].contains(String(parts[2]).lowercased())
            await runSwitchProfile(index: idx, startVoWiFi: autoOn, group: group, chatID: chatID)

        case "/vowifi":
            let arg = parts.count >= 2 ? String(parts[1]).lowercased() : "status"
            if arg == "on" || arg == "start" || arg == "1" {
                await runVoWiFiConnect(group: group, chatID: chatID)
            } else if arg == "off" || arg == "stop" || arg == "0" {
                await runVoWiFiDisconnect(group: group, chatID: chatID)
            } else {
                await sendMessage(text: buildStatusText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            }

        case "/sms":
            await runSendSMS(rawCommand: raw, group: group, chatID: chatID)

        default:
            break
        }
    }

    private func sendProfileList(token: String, chatID: String, messageID: Int64?) async {
        guard let reader = usbReader else {
            await upsertPanel(text: "❌ 读卡器未初始化", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID, messageID: messageID)
            return
        }
        guard reader.connectedSlotName != nil else {
            await upsertPanel(text: "⚠️ 未检测到已连接的 USB 读卡器 / 卡槽", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID, messageID: messageID)
            return
        }
        if reader.profiles.isEmpty {
            await upsertPanel(text: "当前卡内暂无 Profile（可在 App 内刷新读卡器）", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID, messageID: messageID)
            return
        }

        var lines = ["📇 卡槽内 eSIM 列表（点击按钮直接操作）："]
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
        keyboard.append([
            ["text": "🔄 刷新列表", "callback_data": "cmd:list"],
            ["text": "⬅️ 返回主菜单", "callback_data": "cmd:menu"]
        ])
        await upsertPanel(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID, messageID: messageID)
    }

    private func runSwitchProfile(index: Int, startVoWiFi: Bool, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard reader.connectedSlotName != nil else {
            await sendMessage(text: "⚠️ 未检测到已连接的 USB 读卡器", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard !reader.isBusy else {
            await sendMessage(text: "⏳ 读卡器正忙，请稍后重试", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard index >= 1 && index <= reader.profiles.count else {
            await sendMessage(text: "❌ 序号无效（有效范围 1~\(reader.profiles.count)）", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }

        let target = reader.profiles[index - 1]
        await sendMessage(text: "🔄 正在切换至 #\(index) \(target.flagEmoji) \(target.displayTitle)\(startVoWiFi ? "，完成后自动拉起 VoWiFi…" : "…")", replyMarkup: nil, token: group.token, chatID: chatID)

        if manager.isEnabled || manager.isRunning || manager.imsRegistration != nil {
            manager.stop()
        }

        await reader.setProfileEnabled(target, enabled: true)

        if let err = reader.lastError {
            appendLog(command: "/switch \(index)", result: "失败：\(err)")
            await sendMessage(text: "❌ 切卡失败：\(err)", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            return
        }

        let activeName = reader.profiles.first(where: { $0.isEnabled })?.displayTitle ?? target.displayTitle
        let plmnText = reader.usimIdentity.map { "PLMN \($0.plmn)" } ?? "未读到 USIM 身份"
        appendLog(command: "/switch \(index)\(startVoWiFi ? " on" : "")", result: "已切至 \(activeName)")

        if startVoWiFi {
            await sendMessage(text: "✅ 已切至 \(activeName)（\(plmnText)），正在拉起 VoWiFi…", replyMarkup: nil, token: group.token, chatID: chatID)
            await runVoWiFiConnect(group: group, chatID: chatID)
        } else {
            await sendMessage(text: "✅ 已切至 \(activeName)（\(plmnText)）\n\n\(buildStatusText(allowSMS: group.allowRemoteSMS))", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
        }
    }

    private func runVoWiFiConnect(group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard let identity = reader.usimIdentity else {
            appendLog(command: "/vowifi on", result: "失败：无 USIM 身份")
            await sendMessage(text: "⚠️ 未读到有效的 USIM 身份，请确认已启用支持 USIM 的 eSIM 卡。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            return
        }
        if manager.imsRegistration != nil {
            await sendMessage(text: "✅ VoWiFi 已在线\n\n\(buildStatusText(allowSMS: group.allowRemoteSMS))", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            return
        }
        if manager.isRunning {
            await sendMessage(text: "⏳ VoWiFi 正在握手中，请稍等…", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }

        await sendMessage(text: "📶 正在为 PLMN \(identity.plmn) 拉起 VoWiFi…", replyMarkup: nil, token: group.token, chatID: chatID)
        await manager.startHandshake(identity: identity) { rand, autn in
            try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
        }

        let ok = manager.imsRegistration != nil
        let msg = ok
            ? "🎉 VoWiFi 拉起成功！\n\n\(buildStatusText(allowSMS: group.allowRemoteSMS))"
            : "❌ VoWiFi 拉起失败：\(manager.statusSummary)"
        appendLog(command: "/vowifi on", result: ok ? "成功" : "失败")
        await sendMessage(text: msg, replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
    }

    private func runVoWiFiDisconnect(group: MergedBotPollingGroup, chatID: String) async {
        guard let manager = voWiFiManager else { return }
        manager.stop()
        appendLog(command: "/vowifi off", result: "已断开")
        await sendMessage(text: "🔌 已断开 VoWiFi。\n\n\(buildStatusText(allowSMS: group.allowRemoteSMS))", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
    }

    private func runSendSMS(rawCommand: String, group: MergedBotPollingGroup, chatID: String) async {
        guard group.allowRemoteSMS else {
            await sendMessage(text: "🔒 此 Bot 未开启远程发短信。\n请在 SimDeck「转发与 TG 控制」中为该 Bot 开启「允许远程发短信」。", replyMarkup: nil, token: group.token, chatID: chatID)
            appendLog(command: "/sms", result: "已拦截（未开启）")
            return
        }
        guard let manager = voWiFiManager, manager.imsRegistration != nil else {
            await sendMessage(text: "⚠️ VoWiFi 当前未注册成功，请先 /vowifi on 后再发送短信。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            appendLog(command: "/sms", result: "失败：VoWiFi 离线")
            return
        }

        let parts = rawCommand.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count == 3 else {
            await sendMessage(text: "用法：/sms <对方号码> <短信内容>\n示例：/sms +447884490307 Hello", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        let recipient = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
        let body = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !recipient.isEmpty, !body.isEmpty else {
            await sendMessage(text: "❌ 号码或短信内容不能为空", replyMarkup: nil, token: group.token, chatID: chatID)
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
            token: group.token,
            chatID: chatID
        )
    }

    private func buildStatusText(allowSMS: Bool) -> String {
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

        return """
        📡 SimDeck 状态
        读卡器：\(readerState)
        当前卡：\(activeProfile)
        身份：\(plmnLine)
        VoWiFi：\(voState)
        远程发信：\(allowSMS ? "已开启" : "未开启")
        """
    }

    private func buildMenuText(allowSMS: Bool) -> String {
        """
        \(buildStatusText(allowSMS: allowSMS))

        👇 直接点击下方按钮操作，或点左下角「☰ 菜单」快速选择指令：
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
                ],
                [
                    ["text": "📨 发短信说明", "callback_data": "cmd:sms_help"]
                ]
            ]
        ]
    }

    private func persistentReplyKeyboardMarkup() -> [String: Any] {
        [
            "keyboard": [
                [
                    ["text": "📊 状态"],
                    ["text": "📇 卡槽/切卡"]
                ],
                [
                    ["text": "📶 拉起 VoWiFi"],
                    ["text": "🔌 断开 VoWiFi"]
                ],
                [
                    ["text": "☰ 菜单"]
                ]
            ],
            "resize_keyboard": true,
            "is_persistent": true
        ]
    }

    private func registerBotMenu(token: String) async {
        // 1. Register localized commands shown when tapping Telegram's bottom-left ☰ Menu button
        if let cmdURL = URL(string: "https://api.telegram.org/bot\(token)/setMyCommands") {
            var req = URLRequest(url: cmdURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "commands": [
                    ["command": "menu", "description": "打开可视化控制面板"],
                    ["command": "status", "description": "查看读卡器与 VoWiFi 状态"],
                    ["command": "list", "description": "eSIM 卡槽列表与一键切卡"],
                    ["command": "vowifi", "description": "拉起或断开 VoWiFi（on/off）"],
                    ["command": "sms", "description": "远程发送短信（号码 内容）"]
                ]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            _ = try? await URLSession.shared.data(for: req)
        }

        // 2. Ensure the bottom-left button displays the commands menu (☰)
        if let btnURL = URL(string: "https://api.telegram.org/bot\(token)/setChatMenuButton") {
            var req = URLRequest(url: btnURL)
            req.httpMethod = "POST"
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let payload: [String: Any] = [
                "menu_button": ["type": "commands"]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            _ = try? await URLSession.shared.data(for: req)
        }
    }

    private func upsertPanel(text: String, replyMarkup: [String: Any]?, token: String, chatID: String, messageID: Int64?) async {
        if let messageID, await editMessageText(text: text, replyMarkup: replyMarkup, token: token, chatID: chatID, messageID: messageID) {
            return
        }
        await sendMessage(text: text, replyMarkup: replyMarkup, token: token, chatID: chatID)
    }

    private func editMessageText(text: String, replyMarkup: [String: Any]?, token: String, chatID: String, messageID: Int64) async -> Bool {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/editMessageText") else { return false }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [
            "chat_id": chatID,
            "message_id": messageID,
            "text": text,
            "disable_web_page_preview": true
        ]
        if let replyMarkup {
            payload["reply_markup"] = replyMarkup
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            if let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) {
                return true
            }
            // Treat "message is not modified" as success to avoid spamming duplicate panels
            if let str = String(data: data, encoding: .utf8), str.contains("message is not modified") {
                return true
            }
            return false
        } catch {
            return false
        }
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

    private func extractUpdateID(_ update: [String: Any]) -> Int64 {
        if let uid = update["update_id"] as? Int64 { return uid }
        if let uidInt = update["update_id"] as? Int { return Int64(uidInt) }
        return 0
    }

    private func stringifyID(_ raw: Any?) -> String {
        if let s = raw as? String { return s }
        if let i = raw as? Int64 { return String(i) }
        if let i = raw as? Int { return String(i) }
        if let n = raw as? NSNumber { return n.stringValue }
        return ""
    }
}
