import Foundation
import SwiftUI
import Combine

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

private enum SMSComposeState {
    case waitingForRecipient
    case waitingForBody(recipient: String)
    case confirming(recipient: String, body: String)
}

/// Multi-bot long-polling Telegram Bot controller reusing Bot Token(s) and Chat ID(s) from SMSForwarder.
/// Features:
/// - Bottom-left ☰ menu (`setMyCommands` + `setChatMenuButton`) and persistent shortcut keyboard
/// - In-place visual panel updates (`editMessageText`)
/// - Interactive SMS compose wizard & 1-tap quick reply from forwarded SMS
/// - Reader plug/unplug alert & configurable daily heartbeat digest
/// - Remote `/recent` (latest 5 SMS) and `/log` (latest VoWiFi logs)
@MainActor
final class TelegramBotController: ObservableObject {
    static let shared = TelegramBotController()

    @Published private(set) var isPolling = false
    @Published private(set) var statusText = "未启用"
    @Published private(set) var tokenStatuses: [String: String] = [:]
    @Published private(set) var logs: [TGBotLogEntry] = []

    @Published var readerAlertEnabled: Bool {
        didSet { UserDefaults.standard.set(readerAlertEnabled, forKey: Keys.readerAlertEnabled) }
    }
    @Published var dailyHeartbeatEnabled: Bool {
        didSet {
            UserDefaults.standard.set(dailyHeartbeatEnabled, forKey: Keys.heartbeatEnabled)
            if dailyHeartbeatEnabled { ensureHeartbeatTaskRunning() }
        }
    }
    @Published var dailyHeartbeatHour: Int {
        didSet { UserDefaults.standard.set(dailyHeartbeatHour, forKey: Keys.heartbeatHour) }
    }

    private weak var usbReader: USBSmartCardReaderManager?
    private weak var voWiFiManager: VoWiFiManager?
    private var pollTasks: [String: Task<Void, Never>] = [:]
    private var activeGroups: [String: MergedBotPollingGroup] = [:]
    private var lastUpdateIDs: [String: Int64] = [:]
    private var seededTokens: Set<String> = []
    private var registeredMenuTokens: Set<String> = []
    private var composeSessions: [String: SMSComposeState] = [:]
    private var replyTargets: [String: String] = [:]
    private var replyTargetOrder: [String] = []
    private var replySeq: Int = 0
    private var cancellables: Set<AnyCancellable> = []
    private var hasSeenInitialReaderState = false
    private var lastObservedSlotName: String?
    private var heartbeatTask: Task<Void, Never>?
    private let maxLogs = 20

    private enum Keys {
        static let logs = "simdeck.tgbot.logs.v1"
        static let readerAlertEnabled = "simdeck.tgbot.reader_alert_enabled"
        static let heartbeatEnabled = "simdeck.tgbot.heartbeat_enabled"
        static let heartbeatHour = "simdeck.tgbot.heartbeat_hour"
        static let lastHeartbeatDate = "simdeck.tgbot.last_heartbeat_date"
    }

    var isRemoteControlEnabled: Bool {
        !mergedPollingGroups().isEmpty
    }

    private init() {
        if UserDefaults.standard.object(forKey: Keys.readerAlertEnabled) == nil {
            readerAlertEnabled = true
        } else {
            readerAlertEnabled = UserDefaults.standard.bool(forKey: Keys.readerAlertEnabled)
        }
        dailyHeartbeatEnabled = UserDefaults.standard.bool(forKey: Keys.heartbeatEnabled)
        if UserDefaults.standard.object(forKey: Keys.heartbeatHour) == nil {
            dailyHeartbeatHour = 9
        } else {
            dailyHeartbeatHour = UserDefaults.standard.integer(forKey: Keys.heartbeatHour)
        }
        if let data = UserDefaults.standard.data(forKey: Keys.logs),
           let decoded = try? JSONDecoder().decode([TGBotLogEntry].self, from: data) {
            logs = decoded
        }
    }

    func status(forToken token: String) -> String {
        tokenStatuses[token] ?? "未启动"
    }

    func registerReplyTarget(peer: String) -> String {
        if let existing = replyTargets.first(where: { $0.value == peer })?.key {
            return existing
        }
        replySeq &+= 1
        let shortID = String(replySeq, radix: 36)
        replyTargets[shortID] = peer
        replyTargetOrder.append(shortID)
        if replyTargetOrder.count > 120 {
            let dropped = replyTargetOrder.removeFirst()
            replyTargets.removeValue(forKey: dropped)
        }
        return shortID
    }

    func attach(usbReader: USBSmartCardReaderManager, voWiFiManager: VoWiFiManager) {
        self.usbReader = usbReader
        self.voWiFiManager = voWiFiManager
        observeReaderPlugEvents(usbReader)
        syncWithConfigs()
        if dailyHeartbeatEnabled {
            ensureHeartbeatTaskRunning()
        }
    }

    func syncWithConfigs() {
        let desired = mergedPollingGroups()
        let desiredMap = Dictionary(uniqueKeysWithValues: desired.map { ($0.token, $0) })

        for token in Array(pollTasks.keys) where desiredMap[token] == nil {
            pollTasks[token]?.cancel()
            pollTasks.removeValue(forKey: token)
            activeGroups.removeValue(forKey: token)
            tokenStatuses.removeValue(forKey: token)
            seededTokens.remove(token)
            registeredMenuTokens.remove(token)
        }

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
        if dailyHeartbeatEnabled {
            ensureHeartbeatTaskRunning()
        }
    }

    func clearLogs() {
        logs = []
        UserDefaults.standard.removeObject(forKey: Keys.logs)
    }

    func notifyVoWiFiDisconnected(phoneNumber: String, plmn: String, reason: String) {
        let targets = allNotificationTargets(includeForwardOnly: true)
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

    func notifyVoWiFiReconnected(phoneNumber: String, plmn: String, attempt: Int) {
        let targets = allNotificationTargets(includeForwardOnly: true)
        guard !targets.isEmpty else { return }

        let cleanNum = phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPLMN = plmn.trimmingCharacters(in: .whitespacesAndNewlines)
        let flag = CountryLookup.flag(forPLMN: cleanPLMN, phoneNumber: cleanNum)
        let fallbackLine = !cleanNum.isEmpty
            ? (flag.isEmpty ? cleanNum : "\(flag) \(cleanNum)")
            : (!cleanPLMN.isEmpty ? (flag.isEmpty ? "PLMN \(cleanPLMN)" : "\(flag) PLMN \(cleanPLMN)") : "未知号码")
        let lineDisplay = ProfileMetadataStore.shared.lineBadge(
            forPhoneNumber: cleanNum,
            plmn: cleanPLMN,
            fallbackDisplay: fallbackLine
        )
        let timeStr = Date().formatted(date: .omitted, time: .standard)
        let text = """
        ✅ Wi-Fi 通话已自动重连恢复
        号码：\(lineDisplay.isEmpty ? fallbackLine : lineDisplay)
        PLMN：\(cleanPLMN.isEmpty ? "—" : cleanPLMN)
        重试次数：第 \(attempt) 次
        时间：\(timeStr)
        """
        appendLog(command: "alert:reconnected", result: cleanNum.isEmpty ? cleanPLMN : cleanNum)
        Task {
            for target in targets {
                await sendMessage(text: text, replyMarkup: nil, token: target.token, chatID: target.chatID)
            }
        }
    }

    func broadcastPatrolReport(_ text: String) {
        let targets = allNotificationTargets(includeForwardOnly: true)
        guard !targets.isEmpty else { return }
        appendLog(command: "patrol:report", result: "已推送巡检战报")
        Task {
            for target in targets {
                await sendMessage(text: text, replyMarkup: nil, token: target.token, chatID: target.chatID)
            }
        }
    }

    // MARK: - Reader Plug/Unplug Monitor & Daily Heartbeat

    private func observeReaderPlugEvents(_ reader: USBSmartCardReaderManager) {
        cancellables.removeAll()
        reader.$connectedSlotName
            .removeDuplicates()
            .debounce(for: .seconds(2), scheduler: RunLoop.main)
            .sink { [weak self] slotName in
                guard let self else { return }
                if !self.hasSeenInitialReaderState {
                    self.hasSeenInitialReaderState = true
                    self.lastObservedSlotName = slotName
                    return
                }
                guard slotName != self.lastObservedSlotName else { return }
                let prev = self.lastObservedSlotName
                self.lastObservedSlotName = slotName
                guard self.readerAlertEnabled else { return }
                if prev != nil && slotName == nil {
                    self.broadcastMonitorAlert(
                        text: "⚠️ USB 读卡器已断开\n时间：\(Date().formatted(date: .omitted, time: .standard))\n请检查拓展坞供电或连接线。"
                    )
                    self.appendLog(command: "alert:reader", result: "已断开")
                } else if prev == nil, let slotName {
                    self.broadcastMonitorAlert(
                        text: "✅ USB 读卡器已重新连接\n设备：\(slotName)\n时间：\(Date().formatted(date: .omitted, time: .standard))"
                    )
                    self.appendLog(command: "alert:reader", result: "已重连")
                }
            }
            .store(in: &cancellables)
    }

    private func ensureHeartbeatTaskRunning() {
        guard heartbeatTask == nil else { return }
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { break }
                if self.dailyHeartbeatEnabled {
                    self.checkAndSendDailyHeartbeat()
                }
                try? await Task.sleep(nanoseconds: 60_000_000_000)
            }
            await MainActor.run {
                self?.heartbeatTask = nil
            }
        }
    }

    private func checkAndSendDailyHeartbeat() {
        let now = Date()
        let cal = Calendar.current
        let hour = cal.component(.hour, from: now)
        guard hour == dailyHeartbeatHour else { return }

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd"
        let todayKey = fmt.string(from: now)
        if UserDefaults.standard.string(forKey: Keys.lastHeartbeatDate) == todayKey {
            return
        }
        UserDefaults.standard.set(todayKey, forKey: Keys.lastHeartbeatDate)

        let targets = allNotificationTargets(includeForwardOnly: true)
        guard !targets.isEmpty else { return }

        let dayAgo = now.addingTimeInterval(-86400)
        let recentIn = voWiFiManager?.smsStore.messages.filter { $0.direction == .incoming && $0.timestamp >= dayAgo }.count ?? 0
        let recentOut = voWiFiManager?.smsStore.messages.filter { $0.direction == .outgoing && $0.timestamp >= dayAgo }.count ?? 0
        let retryCount = SMSForwarder.shared.pendingRetries.count
        let report = """
        🫀 SimDeck 每日心跳日报（\(todayKey)）
        \(buildStatusText(allowSMS: true))
        近24h 短信：收 \(recentIn) 条 / 发 \(recentOut) 条
        待重试转发：\(retryCount) 条
        """
        appendLog(command: "heartbeat", result: todayKey)
        broadcastMonitorAlert(text: report)
    }

    private func broadcastMonitorAlert(text: String) {
        let targets = allNotificationTargets(includeForwardOnly: true)
        guard !targets.isEmpty else { return }
        Task {
            for target in targets {
                let markup: [String: Any]? = target.hasRemote ? mainMenuMarkup() : nil
                await sendMessage(text: text, replyMarkup: markup, token: target.token, chatID: target.chatID)
            }
        }
    }

    private func allNotificationTargets(includeForwardOnly: Bool) -> [(token: String, chatID: String, hasRemote: Bool)] {
        let bots = SMSForwarder.shared.telegramBots.filter { bot in
            guard bot.isValid else { return false }
            return includeForwardOnly ? (bot.forwardEnabled || bot.remoteControlEnabled) : bot.remoteControlEnabled
        }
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
        return targets
    }

    // MARK: - Polling Loop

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

    // MARK: - Update Handling

    private func handleUpdate(_ update: [String: Any], group: MergedBotPollingGroup) async {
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

        await handleIncomingText(text.trimmingCharacters(in: .whitespacesAndNewlines), group: group, chatID: chatID)
    }

    private func handleCallback(_ data: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        let sessionKey = "\(group.token)|\(chatID)"

        switch data {
        case "cmd:menu":
            composeSessions.removeValue(forKey: sessionKey)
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
        case "cmd:slots":
            await sendSlotsPanel(token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "btn:slots", result: "查看读卡器卡槽")
        case "cmd:recent":
            await sendRecentSMSPanel(token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "btn:recent", result: "查看最近短信")
        case "cmd:log":
            await sendVoWiFiLogPanel(token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "btn:log", result: "查看运行日志")
        case "cmd:patrol":
            let reply = ProfilePatrolScheduler.shared.startPatrol(trigger: "Telegram 按钮")
            await upsertPanel(
                text: "🛰 \(reply)",
                replyMarkup: mainMenuMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: "btn:patrol", result: reply)
        case "cmd:sms_start", "cmd:sms_help":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: nil, messageID: messageID)
        case "sms:cancel":
            composeSessions.removeValue(forKey: sessionKey)
            await upsertPanel(
                text: "已取消发短信。\n\n\(buildMenuText(allowSMS: group.allowRemoteSMS))",
                replyMarkup: mainMenuMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        case "sms:confirm":
            if case .confirming(let recipient, let body) = composeSessions[sessionKey] {
                composeSessions.removeValue(forKey: sessionKey)
                await executeSendSMS(recipient: recipient, body: body, group: group, chatID: chatID, messageID: messageID)
            } else {
                await upsertPanel(text: "发送会话已过期，请重新点「📨 发短信」。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID, messageID: messageID)
            }
        case "sms:edit_body":
            if case .confirming(let recipient, _) = composeSessions[sessionKey] {
                composeSessions[sessionKey] = .waitingForBody(recipient: recipient)
                await upsertPanel(
                    text: "✏️ 请重新输入要发送给 \(recipient) 的短信内容：",
                    replyMarkup: cancelWizardMarkup(),
                    token: group.token,
                    chatID: chatID,
                    messageID: messageID
                )
            }
        case "cmd:vowifi_on":
            await runVoWiFiConnect(group: group, chatID: chatID)
        case "cmd:vowifi_off":
            await runVoWiFiDisconnect(group: group, chatID: chatID)
        default:
            if data.hasPrefix("rpl:") {
                let shortID = String(data.dropFirst(4))
                if let peer = replyTargets[shortID] {
                    await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: peer, messageID: nil)
                } else {
                    await sendMessage(text: "该快捷回复已过期，请直接点「📨 发短信」输入号码。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
                }
            } else if data.hasPrefix("slot:"), let idx = Int(data.dropFirst(5)) {
                await runSwitchReaderSlot(index: idx, group: group, chatID: chatID)
            } else if data.hasPrefix("swv:"), let idx = Int(data.dropFirst(4)) {
                await runSwitchProfile(index: idx, startVoWiFi: true, group: group, chatID: chatID)
            } else if data.hasPrefix("sw:"), let idx = Int(data.dropFirst(3)) {
                await runSwitchProfile(index: idx, startVoWiFi: false, group: group, chatID: chatID)
            }
        }
    }

    private func handleIncomingText(_ raw: String, group: MergedBotPollingGroup, chatID: String) async {
        let sessionKey = "\(group.token)|\(chatID)"

        // Quick-tap keyboard buttons always work and exit any active wizard
        switch raw {
        case "📊 状态", "🔄 刷新状态", "状态":
            composeSessions.removeValue(forKey: sessionKey)
            await sendMessage(text: buildStatusText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            appendLog(command: "kb:status", result: "已回传状态")
            return
        case "📇 卡槽/切卡", "切卡":
            composeSessions.removeValue(forKey: sessionKey)
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:list", result: "已回传卡列表")
            return
        case "📶 拉起 VoWiFi":
            composeSessions.removeValue(forKey: sessionKey)
            await runVoWiFiConnect(group: group, chatID: chatID)
            return
        case "🔌 断开 VoWiFi":
            composeSessions.removeValue(forKey: sessionKey)
            await runVoWiFiDisconnect(group: group, chatID: chatID)
            return
        case "📨 发短信":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: nil, messageID: nil)
            return
        case "☰ 菜单", "菜单":
            composeSessions.removeValue(forKey: sessionKey)
            await sendMessage(text: buildMenuText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            return
        default:
            break
        }

        // Slash commands always take priority over active compose wizard
        if raw.hasPrefix("/") {
            composeSessions.removeValue(forKey: sessionKey)
            await handleCommand(raw, group: group, chatID: chatID)
            return
        }

        // Continue interactive SMS wizard if active
        if let state = composeSessions[sessionKey] {
            switch state {
            case .waitingForRecipient:
                let recipient = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !recipient.isEmpty, recipient.count <= 32 else {
                    await sendMessage(text: "请输入有效的对方号码（例如 +447884490307）：", replyMarkup: cancelWizardMarkup(), token: group.token, chatID: chatID)
                    return
                }
                composeSessions[sessionKey] = .waitingForBody(recipient: recipient)
                await sendMessage(
                    text: "收件人：\(recipient)\n\n请输入短信正文：",
                    replyMarkup: cancelWizardMarkup(),
                    token: group.token,
                    chatID: chatID
                )
                return

            case .waitingForBody(let recipient):
                guard !raw.isEmpty else {
                    await sendMessage(text: "短信内容不能为空，请重新输入：", replyMarkup: cancelWizardMarkup(), token: group.token, chatID: chatID)
                    return
                }
                composeSessions[sessionKey] = .confirming(recipient: recipient, body: raw)
                let confirmText = """
                📨 请确认发送短信：
                收件人：\(recipient)
                内容：\(raw)
                """
                let markup: [String: Any] = [
                    "inline_keyboard": [
                        [
                            ["text": "✅ 确认发送", "callback_data": "sms:confirm"],
                            ["text": "✏️ 重写内容", "callback_data": "sms:edit_body"]
                        ],
                        [
                            ["text": "❌ 取消", "callback_data": "sms:cancel"]
                        ]
                    ]
                ]
                await sendMessage(text: confirmText, replyMarkup: markup, token: group.token, chatID: chatID)
                return

            case .confirming:
                await sendMessage(text: "请点击上方「✅ 确认发送」或「❌ 取消」。", replyMarkup: nil, token: group.token, chatID: chatID)
                return
            }
        }
    }

    private func handleCommand(_ raw: String, group: MergedBotPollingGroup, chatID: String) async {
        let parts = raw.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard let first = parts.first else { return }
        let cmd = String(first).split(separator: "@").first.map(String.init)?.lowercased() ?? ""

        switch cmd {
        case "/start", "/menu", "/help":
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

        case "/cancel":
            composeSessions.removeValue(forKey: "\(group.token)|\(chatID)")
            await sendMessage(text: "已取消当前操作。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)

        case "/status":
            await sendMessage(text: buildStatusText(allowSMS: group.allowRemoteSMS), replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
            appendLog(command: "/status", result: "已回传状态")

        case "/list":
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/list", result: "已回传卡列表")

        case "/recent":
            await sendRecentSMSPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/recent", result: "查看最近短信")

        case "/log":
            await sendVoWiFiLogPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/log", result: "查看运行日志")

        case "/patrol":
            let arg = parts.count >= 2 ? String(parts[1]).lowercased() : ""
            if arg == "stop" || arg == "cancel" {
                ProfilePatrolScheduler.shared.stopPatrol()
                await sendMessage(text: "⏹ 已发送中止多卡巡检指令。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
                appendLog(command: "/patrol stop", result: "中止巡检")
            } else {
                let reply = ProfilePatrolScheduler.shared.startPatrol(trigger: "Telegram /patrol")
                await sendMessage(text: "🛰 \(reply)", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
                appendLog(command: "/patrol", result: reply)
            }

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
            if parts.count < 3 {
                let prefill = parts.count == 2 ? String(parts[1]) : nil
                await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: prefill, messageID: nil)
            } else {
                let recipient = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                let body = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                await executeSendSMS(recipient: recipient, body: body, group: group, chatID: chatID, messageID: nil)
            }

        default:
            break
        }
    }

    // MARK: - Panels & Actions

    private func startSMSWizard(group: MergedBotPollingGroup, chatID: String, prefilledRecipient: String?, messageID: Int64?) async {
        guard group.allowRemoteSMS else {
            await upsertPanel(
                text: "🔒 此 Bot 未开启远程发短信。\n请在 SimDeck「信息 → 转发与 TG 控制」中为该 Bot 开启「允许远程发短信」。",
                replyMarkup: ["inline_keyboard": [[["text": "⬅️ 返回主菜单", "callback_data": "cmd:menu"]]]],
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: "sms:wizard", result: "已拦截（未开启）")
            return
        }
        guard voWiFiManager?.imsRegistration != nil else {
            await upsertPanel(
                text: "⚠️ VoWiFi 当前未注册成功，请先拉起 VoWiFi 后再发短信。",
                replyMarkup: mainMenuMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }

        let sessionKey = "\(group.token)|\(chatID)"
        if let peer = prefilledRecipient?.trimmingCharacters(in: .whitespacesAndNewlines), !peer.isEmpty {
            composeSessions[sessionKey] = .waitingForBody(recipient: peer)
            await upsertPanel(
                text: "↩️ 快捷回复\n收件人：\(peer)\n\n请直接发送短信正文：",
                replyMarkup: cancelWizardMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        } else {
            composeSessions[sessionKey] = .waitingForRecipient
            await upsertPanel(
                text: "📨 发送短信（第 1/2 步）\n请直接发送对方手机号（如 +447884490307）：",
                replyMarkup: cancelWizardMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        }
    }

    private func executeSendSMS(recipient: String, body: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        guard group.allowRemoteSMS else {
            await upsertPanel(text: "🔒 此 Bot 未开启远程发短信。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID, messageID: messageID)
            return
        }
        guard let manager = voWiFiManager, manager.imsRegistration != nil else {
            await upsertPanel(text: "⚠️ VoWiFi 当前未注册成功，请先 /vowifi on 后再发送短信。", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "/sms", result: "失败：VoWiFi 离线")
            return
        }
        guard !recipient.isEmpty, !body.isEmpty else {
            await upsertPanel(text: "❌ 号码或短信内容不能为空", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID, messageID: messageID)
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
        await upsertPanel(
            text: "📨 短信已提交\n收件人：\(recipient)\n状态：\(resultStatus)",
            replyMarkup: mainMenuMarkup(),
            token: group.token,
            chatID: chatID,
            messageID: messageID
        )
    }

    private func sendRecentSMSPanel(token: String, chatID: String, messageID: Int64?) async {
        let msgs = Array((voWiFiManager?.smsStore.messages ?? []).suffix(5).reversed())
        let nav: [String: Any] = [
            "inline_keyboard": [
                [
                    ["text": "🔄 刷新短信", "callback_data": "cmd:recent"],
                    ["text": "⬅️ 返回主菜单", "callback_data": "cmd:menu"]
                ]
            ]
        ]
        guard !msgs.isEmpty else {
            await upsertPanel(text: "💬 暂无短信记录。", replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
            return
        }
        var lines = ["💬 最近 \(msgs.count) 条短信："]
        for m in msgs {
            let dir = m.direction == .incoming ? "⬇️" : "⬆️"
            let time = m.timestamp.formatted(date: .omitted, time: .shortened)
            let lineTag = m.recipientDisplay.isEmpty ? "" : " [\(m.recipientDisplay)]"
            let snippet = m.body.count > 120 ? String(m.body.prefix(119)) + "…" : m.body
            lines.append("\n\(dir) \(time) · \(m.peer)\(lineTag)\n\(snippet)")
        }
        await upsertPanel(text: truncateForTG(lines.joined(separator: "\n")), replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
    }

    private func sendVoWiFiLogPanel(token: String, chatID: String, messageID: Int64?) async {
        let recent = Array((voWiFiManager?.logs ?? []).suffix(12))
        let nav: [String: Any] = [
            "inline_keyboard": [
                [
                    ["text": "🔄 刷新日志", "callback_data": "cmd:log"],
                    ["text": "⬅️ 返回主菜单", "callback_data": "cmd:menu"]
                ]
            ]
        ]
        guard !recent.isEmpty else {
            await upsertPanel(text: "🪵 暂无 VoWiFi 运行日志。", replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
            return
        }
        let body = "🪵 最近 VoWiFi 日志（最新 \(recent.count) 行）：\n\n" + recent.joined(separator: "\n")
        await upsertPanel(text: truncateForTG(body), replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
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
        if (usbReader?.slots.count ?? 0) > 1 {
            keyboard.append([["text": "🔀 切换读卡器卡槽", "callback_data": "cmd:slots"]])
        }
        await upsertPanel(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID, messageID: messageID)
    }

    private func sendSlotsPanel(token: String, chatID: String, messageID: Int64?) async {
        guard let reader = usbReader else { return }
        if reader.slots.isEmpty {
            await upsertPanel(text: "⚠️ 未检测到任何 USB 读卡器卡槽。", replyMarkup: mainMenuMarkup(), token: token, chatID: chatID, messageID: messageID)
            return
        }
        var lines = ["🔀 USB 读卡器卡槽（共 \(reader.slots.count) 个）："]
        var keyboard: [[[String: String]]] = []
        for (idx, slot) in reader.slots.enumerated() {
            let num = idx + 1
            let activeMark = (reader.connectedSlotName == slot.name) ? "✅ [当前]" : "⚪️"
            let label = reader.displaySlotName(slot.name)
            if let summary = reader.slotSummaries[slot.name], !summary.activeProfileTitle.isEmpty {
                lines.append("\(num). \(activeMark) \(label) · \(summary.activeFlag) \(summary.activeProfileTitle)")
            } else {
                lines.append("\(num). \(activeMark) \(label)")
            }
            keyboard.append([["text": "切换至卡槽 \(num) (\(label.prefix(10)))", "callback_data": "slot:\(num)"]])
        }
        keyboard.append([["text": "⬅️ 返回主菜单", "callback_data": "cmd:menu"]])
        await upsertPanel(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID, messageID: messageID)
    }

    private func runSwitchReaderSlot(index: Int, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard !reader.isBusy else {
            await sendMessage(text: "⏳ 读卡器正忙，请稍后重试", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard index >= 1 && index <= reader.slots.count else {
            await sendMessage(text: "❌ 卡槽序号无效", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        let target = reader.slots[index - 1]
        let label = reader.displaySlotName(target.name)
        await sendMessage(text: "🔀 正在切换至读卡器 #\(index)（\(label)）…", replyMarkup: nil, token: group.token, chatID: chatID)
        if manager.isEnabled || manager.isRunning || manager.imsRegistration != nil {
            manager.stop()
        }
        await reader.switchToSlot(target.name)
        appendLog(command: "slot:\(index)", result: label)
        await sendMessage(text: "✅ 已切换至 \(label)\n\n\(buildStatusText(allowSMS: group.allowRemoteSMS))", replyMarkup: mainMenuMarkup(), token: group.token, chatID: chatID)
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

    // MARK: - Text & Keyboard Builders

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
                    ["text": "💬 最近短信", "callback_data": "cmd:recent"],
                    ["text": "🪵 运行日志", "callback_data": "cmd:log"]
                ],
                [
                    ["text": "📨 发短信（向导）", "callback_data": "cmd:sms_start"],
                    ["text": "🛰 多卡巡检", "callback_data": "cmd:patrol"]
                ]
            ]
        ]
    }

    private func cancelWizardMarkup() -> [String: Any] {
        [
            "inline_keyboard": [
                [["text": "❌ 取消", "callback_data": "sms:cancel"]]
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
                    ["text": "📨 发短信"],
                    ["text": "☰ 菜单"]
                ]
            ],
            "resize_keyboard": true,
            "is_persistent": true
        ]
    }

    // MARK: - Telegram HTTP Helpers

    private func registerBotMenu(token: String) async {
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
                    ["command": "sms", "description": "发短信（交互向导或直发）"],
                    ["command": "recent", "description": "查看最近 5 条短信"],
                    ["command": "log", "description": "查看 VoWiFi 最近日志"],
                    ["command": "patrol", "description": "多卡巡检收积压短信（stop 可中止）"]
                ]
            ]
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            _ = try? await URLSession.shared.data(for: req)
        }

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
            "text": truncateForTG(text),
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
            "text": truncateForTG(text),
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

    private func truncateForTG(_ text: String) -> String {
        guard text.count > 3900 else { return text }
        return String(text.prefix(3890)) + "\n…（已截断）"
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
