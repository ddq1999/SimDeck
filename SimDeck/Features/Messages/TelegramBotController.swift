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
    let smsAllowedChatIDs: Set<String>

    func allowsSMS(for chatID: String) -> Bool {
        smsAllowedChatIDs.contains(chatID)
    }
}

private enum SMSComposeState {
    case waitingForRecipient
    case waitingForBody(recipient: String)
    case confirming(recipient: String, body: String, lineID: String, confirmationID: String)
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
            if dailyHeartbeatEnabled {
                ensureHeartbeatTaskRunning()
            } else {
                heartbeatTask?.cancel()
                heartbeatTask = nil
            }
        }
    }
    @Published var dailyHeartbeatHour: Int {
        didSet { UserDefaults.standard.set(dailyHeartbeatHour, forKey: Keys.heartbeatHour) }
    }

    private weak var usbReader: USBSmartCardReaderManager?
    private weak var voWiFiManager: VoWiFiManager?
    private var pollTasks: [String: Task<Void, Never>] = [:]
    private var pollTaskIDs: [String: UUID] = [:]
    private var activeGroups: [String: MergedBotPollingGroup] = [:]
    private var lastUpdateIDs: [String: Int64] = [:]
    private var seededTokens: Set<String> = []
    private var registeredMenuTokens: Set<String> = []
    private var wizardIDs: [String: String] = [:]
    private var sendingChats: Set<String> = []
    private var composeSessions: [String: SMSComposeState] = [:]
    private var replyTargets: [String: String] = [:]
    private var replyTargetOrder: [String] = []
    private var replySeq: Int = 0
    private var cancellables: Set<AnyCancellable> = []
    private var hasSeenInitialReaderState = false
    private var lastObservedSlotName: String?
    private var heartbeatTask: Task<Void, Never>?
    private var activeActionTask: Task<Void, Never>?
    private var activeActionID: UUID?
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
            pollTaskIDs.removeValue(forKey: token)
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
                let taskID = UUID()
                pollTaskIDs[token] = taskID
                pollTasks[token] = Task { [weak self] in
                    await self?.runPollLoop(forToken: token, taskID: taskID)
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
            BackgroundKeepAlive.stopIfAllSubsystemsIdle(voWiFiManager: voWiFiManager)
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
        let timeStr = Date().formatted(date: .omitted, time: .shortened)
        let displayLine = Self.escapeHTML(lineDisplay.isEmpty ? fallbackLine : lineDisplay)
        let plmnEsc = Self.escapeHTML(cleanPLMN.isEmpty ? "—" : cleanPLMN)
        let reasonEsc = Self.escapeHTML(reason)
        let text = """
        ⚪️ <b>VoWiFi 已断开</b>  ·  <i>\(timeStr)</i>

        <blockquote>号码　\(displayLine)
        网络　<code>\(plmnEsc)</code>
        原因　\(reasonEsc)</blockquote>
        """

        appendLog(command: "alert:drop", result: cleanNum.isEmpty ? (cleanPLMN.isEmpty ? "未知" : cleanPLMN) : cleanNum)

        Task {
            for target in targets {
                let markup: [String: Any]? = target.hasRemote
                    ? [
                        "inline_keyboard": [
                            [
                                ["text": "重新连接", "callback_data": "cmd:vowifi_on"],
                                ["text": "控制台", "callback_data": "cmd:menu"]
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
        let timeStr = Date().formatted(date: .omitted, time: .shortened)
        let displayLine = Self.escapeHTML(lineDisplay.isEmpty ? fallbackLine : lineDisplay)
        let plmnEsc = Self.escapeHTML(cleanPLMN.isEmpty ? "—" : cleanPLMN)
        let text = """
        🟢 <b>VoWiFi 已重连恢复</b>  ·  <i>\(timeStr)</i>

        <blockquote>号码　\(displayLine)
        网络　<code>\(plmnEsc)</code>
        重试　第 <code>\(attempt)</code> 次成功</blockquote>
        """
        appendLog(command: "alert:reconnected", result: cleanNum.isEmpty ? cleanPLMN : cleanNum)
        Task {
            for target in targets {
                let markup: [String: Any]? = target.hasRemote ? mainMenuMarkup(allowSMS: target.allowSMS) : nil
                await sendMessage(text: text, replyMarkup: markup, token: target.token, chatID: target.chatID)
            }
        }
    }

    func broadcastPatrolReport(_ text: String) {
        let targets = allNotificationTargets(includeForwardOnly: true)
        guard !targets.isEmpty else { return }
        appendLog(command: "patrol:report", result: "已推送巡检战报")
        let formatted = """
        <b>多卡巡检报告</b>  ·  <i>\(Date().formatted(date: .omitted, time: .shortened))</i>

        <blockquote>\(Self.escapeHTML(text))</blockquote>
        """
        Task {
            for target in targets {
                let markup: [String: Any]? = target.hasRemote ? mainMenuMarkup(allowSMS: target.allowSMS) : nil
                await sendMessage(text: formatted, replyMarkup: markup, token: target.token, chatID: target.chatID)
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
                        text: """
                        ⚪️ <b>USB 读卡器已断开</b>  ·  <i>\(Date().formatted(date: .omitted, time: .shortened))</i>

                        <blockquote>请检查拓展坞供电或 USB 连接线是否松动。</blockquote>
                        """
                    )
                    self.appendLog(command: "alert:reader", result: "已断开")
                } else if prev == nil, let slotName {
                    self.broadcastMonitorAlert(
                        text: """
                        🟢 <b>USB 读卡器已连接</b>  ·  <i>\(Date().formatted(date: .omitted, time: .shortened))</i>

                        <blockquote>设备　<code>\(Self.escapeHTML(slotName))</code></blockquote>
                        """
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
        <b>SimDeck 每日摘要</b>  ·  <i>\(todayKey)</i>

        \(buildStatusBodyLines(allowSMS: true, extraFooterLine: "近 24h　收 <code>\(recentIn)</code> · 发 <code>\(recentOut)</code> · 重试 <code>\(retryCount)</code>"))
        """
        appendLog(command: "heartbeat", result: todayKey)
        broadcastMonitorAlert(text: report)
    }

    private func broadcastMonitorAlert(text: String) {
        let targets = allNotificationTargets(includeForwardOnly: true)
        guard !targets.isEmpty else { return }
        Task {
            for target in targets {
                let markup: [String: Any]? = target.hasRemote ? mainMenuMarkup(allowSMS: target.allowSMS) : nil
                await sendMessage(text: text, replyMarkup: markup, token: target.token, chatID: target.chatID)
            }
        }
    }

    private func allNotificationTargets(includeForwardOnly: Bool) -> [(token: String, chatID: String, hasRemote: Bool, allowSMS: Bool)] {
        let bots = SMSForwarder.shared.telegramBots.filter { bot in
            guard bot.isValid else { return false }
            return includeForwardOnly ? (bot.forwardEnabled || bot.remoteControlEnabled) : bot.remoteControlEnabled
        }
        var targetMap: [String: (token: String, chatID: String, hasRemote: Bool, allowSMS: Bool)] = [:]
        var order: [String] = []
        for bot in bots {
            let token = bot.trimmedToken
            for chatID in bot.parsedChatIDs {
                let key = "\(token)|\(chatID)"
                if let existing = targetMap[key] {
                    targetMap[key] = (
                        token: token,
                        chatID: chatID,
                        hasRemote: existing.hasRemote || bot.remoteControlEnabled,
                        allowSMS: existing.allowSMS || (bot.remoteControlEnabled && bot.remoteSMSEnabled)
                    )
                } else {
                    order.append(key)
                    targetMap[key] = (
                        token: token,
                        chatID: chatID,
                        hasRemote: bot.remoteControlEnabled,
                        allowSMS: bot.remoteControlEnabled && bot.remoteSMSEnabled
                    )
                }
            }
        }
        return order.compactMap { targetMap[$0] }
    }

    // MARK: - Polling Loop

    private func mergedPollingGroups() -> [MergedBotPollingGroup] {
        var chatMap: [String: Set<String>] = [:]
        var smsChatMap: [String: Set<String>] = [:]

        for bot in SMSForwarder.shared.telegramBots where bot.remoteControlEnabled && bot.isValid {
            let token = bot.trimmedToken
            let chats = bot.parsedChatIDs
            chatMap[token, default: []].formUnion(chats)
            if bot.remoteSMSEnabled {
                smsChatMap[token, default: []].formUnion(chats)
            }
        }

        return chatMap.keys.sorted().map { token in
            MergedBotPollingGroup(
                token: token,
                allowedChatIDs: chatMap[token] ?? [],
                smsAllowedChatIDs: smsChatMap[token] ?? []
            )
        }
    }

    private func runPollLoop(forToken token: String, taskID: UUID) async {
        defer {
            if pollTaskIDs[token] == taskID {
                pollTasks.removeValue(forKey: token)
                pollTaskIDs.removeValue(forKey: token)
                isPolling = !pollTasks.isEmpty
            }
        }
        if !registeredMenuTokens.contains(token) {
            await registerBotMenu(token: token)
            registeredMenuTokens.insert(token)
        }
        while !Task.isCancelled, pollTaskIDs[token] == taskID, let group = activeGroups[token] {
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
            await answerCallback(id: cbID, text: Self.callbackToast(for: data), token: group.token)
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

        await handleIncomingText(text, group: group, chatID: chatID)
    }

    private func handleCallback(_ data: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        let sessionKey = "\(group.token)|\(chatID)"

        switch data {
        case "cmd:menu", "cmd:status":
            composeSessions.removeValue(forKey: sessionKey)
            await upsertPanel(
                text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)),
                replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: data == "cmd:menu" ? "btn:menu" : "btn:status", result: "已刷新控制台")
        case "cmd:help_card":
            await sendHelpCardPanel(token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "btn:help", result: "查看指令速查")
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
            let reply: String
            let nextPatrolState: Bool
            if ProfilePatrolScheduler.shared.isPatrolling {
                reply = ProfilePatrolScheduler.shared.stopPatrol()
                nextPatrolState = ProfilePatrolScheduler.shared.isPatrolling
            } else {
                reply = ProfilePatrolScheduler.shared.startPatrol(trigger: "Telegram 按钮")
                nextPatrolState = ProfilePatrolScheduler.shared.isPatrolling
            }
            await upsertPanel(
                text: """
                <b>多卡巡检</b>

                <blockquote>\(Self.escapeHTML(reply))</blockquote>
                """,
                replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID), isPatrollingOverride: nextPatrolState),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: "btn:patrol", result: reply)
        case "cmd:sms_start", "cmd:sms_help":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: nil, messageID: messageID)
        case let action where action.hasPrefix("sms:cancel:"):
            guard let id = wizardIDs[sessionKey], action == "sms:cancel:\(id)",
                  composeSessions.removeValue(forKey: sessionKey) != nil else { return }
            wizardIDs.removeValue(forKey: sessionKey)
            await upsertPanel(
                text: "<i>已取消发短信</i>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))",
                replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        case let action where action.hasPrefix("sms:confirm:") || action == "sms:confirm":
            if case .confirming(let recipient, let body, let lineID, let id) = composeSessions[sessionKey],
               action == "sms:confirm:\(id)" {
                composeSessions.removeValue(forKey: sessionKey)
                wizardIDs.removeValue(forKey: sessionKey)
                await executeSendSMS(recipient: recipient, body: body, group: group, chatID: chatID, messageID: messageID, expectedLineID: lineID)
            } else {
                await upsertPanel(text: "发送会话已过期，请重新点击「发短信」。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            }
        case let action where action.hasPrefix("sms:edit_body:") || action == "sms:edit_body":
            if case .confirming(let recipient, _, _, let id) = composeSessions[sessionKey],
               action == "sms:edit_body:\(id)" {
                composeSessions[sessionKey] = .waitingForBody(recipient: recipient)
                await upsertPanel(
                    text: """
                    <b>发送短信</b>  ·  <i>修改正文</i>

                    <blockquote>收件人　<code>\(Self.escapeHTML(recipient))</code></blockquote>
                    请直接回复新的短信内容：
                    """,
                    replyMarkup: cancelWizardMarkup(sessionKey),
                    token: group.token,
                    chatID: chatID,
                    messageID: messageID
                )
            } else {
                await upsertPanel(text: "发送会话已过期，请重新点击「发短信」。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            }
        case "cmd:vowifi_on":
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runVoWiFiConnect(group: group, chatID: chatID)
            }
        case "cmd:vowifi_off":
            await runVoWiFiDisconnect(group: group, chatID: chatID)
        case "cmd:noop":
            break
        default:
            if data.hasPrefix("listp:"), let page = Int(data.dropFirst(6)) {
                await sendProfileList(token: group.token, chatID: chatID, messageID: messageID, page: page)
                appendLog(command: "btn:listp:\(page + 1)", result: "翻页第 \(page + 1) 页")
            } else if data.hasPrefix("rpl:") {
                let shortID = String(data.dropFirst(4))
                if let peer = replyTargets[shortID] {
                    await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: peer, messageID: nil)
                } else {
                    await sendMessage(text: "该快捷回复已过期，请点击「发短信」手动输入号码。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
                }
            } else if data.hasPrefix("slot:"), let idx = Int(data.dropFirst(5)) {
                launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                    await self?.runSwitchReaderSlot(index: idx, group: group, chatID: chatID)
                }
            } else if data.hasPrefix("swvi:") {
                let iccid = String(data.dropFirst(5))
                launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                    await self?.runSwitchProfileByICCID(iccid, startVoWiFi: true, group: group, chatID: chatID)
                }
            } else if data.hasPrefix("swi:") {
                let iccid = String(data.dropFirst(4))
                launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                    await self?.runSwitchProfileByICCID(iccid, startVoWiFi: false, group: group, chatID: chatID)
                }
            } else if data.hasPrefix("swv:"), let idx = Int(data.dropFirst(4)) {
                launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                    await self?.runSwitchProfile(index: idx, startVoWiFi: true, group: group, chatID: chatID)
                }
            } else if data.hasPrefix("sw:"), let idx = Int(data.dropFirst(3)) {
                launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                    await self?.runSwitchProfile(index: idx, startVoWiFi: false, group: group, chatID: chatID)
                }
            }
        }
    }

    private func handleIncomingText(_ input: String, group: MergedBotPollingGroup, chatID: String) async {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionKey = "\(group.token)|\(chatID)"

        // Quick-tap keyboard buttons always work and exit any active wizard (supports both minimalist & legacy labels)
        switch raw {
        case "控制台", "📡 控制台", "📊 状态", "🔄 刷新状态", "☰ 菜单", "菜单", "状态":
            composeSessions.removeValue(forKey: sessionKey)
            await sendMessage(text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)), replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            appendLog(command: "kb:menu", result: "打开控制台")
            return
        case "切卡", "💳 切卡", "📇 卡槽/切卡":
            composeSessions.removeValue(forKey: sessionKey)
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:list", result: "已回传卡列表")
            return
        case "开启 VoWiFi", "🚀 拉起 VoWiFi", "📶 拉起 VoWiFi":
            composeSessions.removeValue(forKey: sessionKey)
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runVoWiFiConnect(group: group, chatID: chatID)
            }
            return
        case "断开 VoWiFi", "🔌 断开 VoWiFi":
            composeSessions.removeValue(forKey: sessionKey)
            await runVoWiFiDisconnect(group: group, chatID: chatID)
            return
        case "最近短信", "💬 最近短信":
            composeSessions.removeValue(forKey: sessionKey)
            await sendRecentSMSPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:recent", result: "查看最近短信")
            return
        case "发短信", "📨 发短信", "📨 发送短信":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: nil, messageID: nil)
            return
        default:
            break
        }

        // Slash commands always take priority over active compose wizard
        if raw.hasPrefix("/") {
            composeSessions.removeValue(forKey: sessionKey)
            await handleCommand(String(input.drop(while: { $0.isWhitespace })), group: group, chatID: chatID)
            return
        }

        // Continue interactive SMS wizard if active
        if let state = composeSessions[sessionKey] {
            switch state {
            case .waitingForRecipient:
                let recipient = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard SMSPDU.isValidDestination(recipient) else {
                    await sendMessage(text: "请输入有效的对方手机号（如 <code>+447884490307</code>）：", replyMarkup: cancelWizardMarkup(sessionKey), token: group.token, chatID: chatID)
                    return
                }
                composeSessions[sessionKey] = .waitingForBody(recipient: recipient)
                await sendMessage(
                    text: """
                    <b>发送短信</b>  ·  <i>② 填写正文</i>

                    <blockquote>收件人　<code>\(Self.escapeHTML(recipient))</code></blockquote>
                    请直接回复短信正文内容：
                    """,
                    replyMarkup: cancelWizardMarkup(sessionKey),
                    token: group.token,
                    chatID: chatID
                )
                return

            case .waitingForBody(let recipient):
                guard !raw.isEmpty else {
                    await sendMessage(text: "短信内容不能为空，请重新输入：", replyMarkup: cancelWizardMarkup(sessionKey), token: group.token, chatID: chatID)
                    return
                }
                guard let lineID = voWiFiManager?.currentSMSLineID else {
                    await sendMessage(text: "请先连接发信线路，再重新输入正文。", replyMarkup: cancelWizardMarkup(sessionKey), token: group.token, chatID: chatID)
                    return
                }
                guard SMSPDU.segmentMetrics(for: input).segments <= SMSPDU.maxSubmitParts else {
                    await sendMessage(text: "短信超过 \(SMSPDU.maxSubmitParts) 段，请缩短后重新输入。", replyMarkup: cancelWizardMarkup(sessionKey), token: group.token, chatID: chatID)
                    return
                }
                let confirmationID = UUID().uuidString
                wizardIDs[sessionKey] = confirmationID
                composeSessions[sessionKey] = .confirming(recipient: recipient, body: input, lineID: lineID, confirmationID: confirmationID)
                let confirmText = """
                <b>确认发送短信</b>  ·  <i>\(input.count) 字</i>
                发信线路　<code>\(lineID.prefix(6))</code>（当前在线卡）

                收件人　<code>\(Self.escapeHTML(recipient))</code>
                <blockquote>\(Self.escapeHTML(input))</blockquote>
                """
                let markup: [String: Any] = [
                    "inline_keyboard": [
                        [
                            ["text": "确认发送", "callback_data": "sms:confirm:\(confirmationID)"],
                            ["text": "修改正文", "callback_data": "sms:edit_body:\(confirmationID)"]
                        ],
                        [
                            ["text": "取消", "callback_data": "sms:cancel:\(confirmationID)"]
                        ]
                    ]
                ]
                await sendMessage(text: confirmText, replyMarkup: markup, token: group.token, chatID: chatID)
                return

            case .confirming:
                await sendMessage(text: "请点击上方消息中的「确认发送」或「取消」。", replyMarkup: nil, token: group.token, chatID: chatID)
                return
            }
        }
    }

    private func handleCommand(_ raw: String, group: MergedBotPollingGroup, chatID: String) async {
        let parts = raw.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard let first = parts.first else { return }
        let cmd = String(first).split(separator: "@").first.map(String.init)?.lowercased() ?? ""

        switch cmd {
        case "/start", "/menu":
            if cmd == "/start" {
                await sendMessage(
                    text: "<b>SimDeck 远程控制已就绪</b>\n使用下方快捷键盘或左下角菜单随时操作。",
                    replyMarkup: persistentReplyKeyboardMarkup(),
                    token: group.token,
                    chatID: chatID
                )
            }
            await sendMessage(text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)), replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            appendLog(command: cmd, result: "已发送可视化面板")

        case "/help":
            await sendHelpCardPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/help", result: "已发送指令速查")

        case "/cancel":
            composeSessions.removeValue(forKey: "\(group.token)|\(chatID)")
            await sendMessage(text: "<i>已取消当前操作</i>", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)

        case "/status":
            await sendMessage(text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)), replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            appendLog(command: "/status", result: "已回传状态")

        case "/list":
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/list", result: "已回传卡列表")

        case "/slots":
            await sendSlotsPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/slots", result: "查看读卡器卡槽")

        case "/recent":
            await sendRecentSMSPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/recent", result: "查看最近短信")

        case "/log":
            await sendVoWiFiLogPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/log", result: "查看运行日志")

        case "/patrol":
            let arg = parts.count >= 2 ? String(parts[1]).lowercased() : ""
            if arg == "stop" || arg == "cancel" {
                let result = ProfilePatrolScheduler.shared.stopPatrol()
                await sendMessage(text: result, replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID), isPatrollingOverride: false), token: group.token, chatID: chatID)
                appendLog(command: "/patrol stop", result: "中止巡检")
            } else {
                let reply = ProfilePatrolScheduler.shared.startPatrol(trigger: "Telegram /patrol")
                await sendMessage(
                    text: "<b>多卡巡检</b>\n\n<blockquote>\(Self.escapeHTML(reply))</blockquote>",
                    replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID), isPatrollingOverride: ProfilePatrolScheduler.shared.isPatrolling),
                    token: group.token,
                    chatID: chatID
                )
                appendLog(command: "/patrol", result: reply)
            }

        case "/switch":
            guard parts.count >= 2, let idx = Int(parts[1]) else {
                await sendMessage(text: "用法：<code>/switch &lt;序号&gt; [on]</code>\n可先发送 <code>/list</code> 查看卡片序号。", replyMarkup: nil, token: group.token, chatID: chatID)
                return
            }
            let autoOn = parts.count >= 3 && ["on", "vowifi", "1", "true"].contains(String(parts[2]).lowercased())
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runSwitchProfile(index: idx, startVoWiFi: autoOn, group: group, chatID: chatID)
            }

        case "/vowifi":
            let arg = parts.count >= 2 ? String(parts[1]).lowercased() : "status"
            if arg == "on" || arg == "start" || arg == "1" {
                launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                    await self?.runVoWiFiConnect(group: group, chatID: chatID)
                }
            } else if arg == "off" || arg == "stop" || arg == "0" {
                await runVoWiFiDisconnect(group: group, chatID: chatID)
            } else {
                await sendMessage(text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)), replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            }

        case "/sms":
            if parts.count < 3 {
                let prefill = parts.count == 2 ? String(parts[1]) : nil
                await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: prefill, messageID: nil)
            } else {
                let recipient = String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                let body = String(parts[2])
                await executeSendSMS(recipient: recipient, body: body, group: group, chatID: chatID, messageID: nil)
            }

        default:
            break
        }
    }

    // MARK: - Panels & Actions

    private func sendHelpCardPanel(token: String, chatID: String, messageID: Int64?) async {
        let text = """
        <b>指令速查</b>

        <blockquote><code>/menu</code>　打开主控台
        <code>/status</code>　刷新状态
        <code>/list</code>　eSIM 切卡
        <code>/slots</code>　读卡器卡槽
        <code>/vowifi on|off</code>　开启或断开 VoWiFi
        <code>/sms 号码 内容</code>　发送短信
        <code>/recent</code>　最近 5 条短信
        <code>/log</code>　VoWiFi 实时日志
        <code>/patrol [stop]</code>　多卡定时巡检</blockquote>
        <i>点左下角菜单或快捷键盘可直接触发。</i>
        """
        let nav: [String: Any] = [
            "inline_keyboard": [
                [
                    ["text": "← 返回控制台", "callback_data": "cmd:menu"]
                ]
            ]
        ]
        await upsertPanel(text: text, replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
    }

    private func startSMSWizard(group: MergedBotPollingGroup, chatID: String, prefilledRecipient: String?, messageID: Int64?) async {
        guard group.allowsSMS(for: chatID) else {
            await upsertPanel(
                text: """
                <b>远程发短信未开启</b>

                <blockquote>请在 SimDeck「信息 → 转发与 TG 控制」中为该 Bot 开启「允许远程发短信」。</blockquote>
                """,
                replyMarkup: ["inline_keyboard": [[["text": "← 返回控制台", "callback_data": "cmd:menu"]]]],
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: "sms:wizard", result: "已拦截（未开启）")
            return
        }
        guard voWiFiManager?.imsRegistration != nil else {
            await upsertPanel(
                text: """
                <b>VoWiFi 当前离线</b>

                <blockquote>请先开启 VoWiFi 并等待 IMS 注册成功后再发短信。</blockquote>
                """,
                replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)),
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
                text: """
                <b>快捷回复</b>  ·  <i>② 填写正文</i>

                <blockquote>收件人　<code>\(Self.escapeHTML(peer))</code></blockquote>
                请直接发送短信正文内容：
                """,
                replyMarkup: cancelWizardMarkup(sessionKey),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        } else {
            composeSessions[sessionKey] = .waitingForRecipient
            await upsertPanel(
                text: """
                <b>发送短信</b>  ·  <i>① 输入号码</i>

                请直接回复对方手机号（如 <code>+447884490307</code>）：
                """,
                replyMarkup: cancelWizardMarkup(sessionKey),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        }
    }

    private func executeSendSMS(recipient: String, body: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?, expectedLineID: String? = nil) async {
        guard group.allowsSMS(for: chatID) else {
            await upsertPanel(text: "此 Bot 未开启远程发短信。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            return
        }
        guard let manager = voWiFiManager, manager.imsRegistration != nil else {
            await upsertPanel(text: "VoWiFi 当前离线，请先开启 VoWiFi 后再发短信。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "/sms", result: "失败：VoWiFi 离线")
            return
        }
        guard SMSPDU.canSubmit(to: recipient, text: body) else {
            await upsertPanel(text: "请检查号码和短信内容（最多 8 段）。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            return
        }

        let key = "\(group.token)|\(chatID)"
        guard let line = expectedLineID ?? manager.currentSMSLineID, sendingChats.insert(key).inserted else {
            await sendMessage(text: "上一条短信仍在发送或线路不可用，请稍后重试。", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.sendingChats.remove(key) }
            guard self.activeGroups[group.token]?.allowsSMS(for: chatID) == true else { return }
            let result = await manager.sendSMS(to: recipient, text: body, expectedLineID: line)
            guard self.activeGroups[group.token]?.allowsSMS(for: chatID) == true else { return }
            await self.showSubmission(result, recipient: recipient, group: group, chatID: chatID, messageID: messageID)
        }
    }

    private func showSubmission(_ result: SMSSubmission, recipient: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        let resultStatus = result.status
        let headerTitle = result.accepted ? "🟢 <b>SMSC 已接受短信</b>" : "⚪️ <b>短信未全部确认</b>"

        appendLog(command: "/sms \(recipient)", result: resultStatus)
        await upsertPanel(
            text: """
            \(headerTitle)  ·  <i>\(Date().formatted(date: .omitted, time: .shortened))</i>

            <blockquote>收件人　<code>\(Self.escapeHTML(recipient))</code>
            状态　　\(Self.escapeHTML(resultStatus))</blockquote>
            """,
            replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)),
            token: group.token,
            chatID: chatID,
            messageID: messageID
        )
    }

    private func sendRecentSMSPanel(token: String, chatID: String, messageID: Int64?) async {
        let msgs = Array((voWiFiManager?.smsStore.messages ?? []).suffix(5).reversed())
        let total = voWiFiManager?.smsStore.messages.count ?? 0
        let unread = voWiFiManager?.smsStore.unreadCount ?? 0
        var keyboard: [[[String: String]]] = []

        guard !msgs.isEmpty else {
            keyboard.append([
                ["text": "新短信", "callback_data": "cmd:sms_start"],
                ["text": "↻ 刷新", "callback_data": "cmd:recent"],
                ["text": "← 返回", "callback_data": "cmd:menu"]
            ])
            await upsertPanel(
                text: "<b>最近短信</b>\n\n<i>暂无短信记录</i>",
                replyMarkup: ["inline_keyboard": keyboard],
                token: token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }

        let unreadTag = unread > 0 ? " · 未读 \(unread)" : ""
        var blocks = [
            "<b>最近短信</b>  ·  <i>共 \(total) 条\(unreadTag)</i>",
            ""
        ]
        var quickReplyRow: [[String: String]] = []
        var seenPeers = Set<String>()

        for m in msgs {
            let dir = m.direction == .incoming ? "收" : "发"
            let time = m.timestamp.formatted(date: .omitted, time: .shortened)
            let lineTag = m.recipientDisplay.isEmpty ? "" : " · \(Self.escapeHTML(m.recipientDisplay))"
            let rawSnippet = m.body.count > 110 ? String(m.body.prefix(109)) + "…" : m.body
            blocks.append(
                "<b>\(dir)</b> · <code>\(Self.escapeHTML(m.peer))</code>  <i>\(time)\(lineTag)</i>\n<blockquote>\(Self.escapeHTML(rawSnippet))</blockquote>"
            )
            if m.direction == .incoming,
               quickReplyRow.count < 2,
               !m.peer.isEmpty,
               seenPeers.insert(m.peer).inserted {
                let shortID = registerReplyTarget(peer: m.peer)
                let shortLabel = m.peer.count > 12 ? String(m.peer.suffix(10)) : m.peer
                quickReplyRow.append(["text": "回复 \(shortLabel)", "callback_data": "rpl:\(shortID)"])
            }
        }

        if !quickReplyRow.isEmpty {
            keyboard.append(quickReplyRow)
        }
        keyboard.append([
            ["text": "新短信", "callback_data": "cmd:sms_start"],
            ["text": "↻ 刷新", "callback_data": "cmd:recent"],
            ["text": "← 返回", "callback_data": "cmd:menu"]
        ])
        await upsertPanel(
            text: blocks.joined(separator: "\n"),
            replyMarkup: ["inline_keyboard": keyboard],
            token: token,
            chatID: chatID,
            messageID: messageID
        )
    }

    private func sendVoWiFiLogPanel(token: String, chatID: String, messageID: Int64?) async {
        let recent = Array((voWiFiManager?.logs ?? []).suffix(14))
        let nav: [String: Any] = [
            "inline_keyboard": [
                [
                    ["text": "↻ 刷新日志", "callback_data": "cmd:log"],
                    ["text": "← 返回控制台", "callback_data": "cmd:menu"]
                ]
            ]
        ]
        guard !recent.isEmpty else {
            await upsertPanel(
                text: "<b>VoWiFi 日志</b>\n\n<i>暂无运行日志</i>",
                replyMarkup: nav,
                token: token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }
        let joined = recent.joined(separator: "\n")
        let clipped = joined.count > 3200 ? "…\n" + String(joined.suffix(3180)) : joined
        let body = """
        <b>VoWiFi 日志</b>  ·  <i>最新 \(recent.count) 行</i>

        <pre>\(Self.escapeHTML(clipped))</pre>
        """
        await upsertPanel(text: body, replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
    }

    private func sendProfileList(token: String, chatID: String, messageID: Int64?, page: Int = 0) async {
        let allowSMS = activeGroups[token]?.allowsSMS(for: chatID) ?? false
        guard let reader = usbReader else {
            await upsertPanel(text: "读卡器未初始化。", replyMarkup: mainMenuMarkup(allowSMS: allowSMS), token: token, chatID: chatID, messageID: messageID)
            return
        }
        guard let slotName = reader.connectedSlotName else {
            await upsertPanel(
                text: "<b>eSIM 卡片</b>\n\n<i>未检测到已连接的 USB 读卡器</i>",
                replyMarkup: mainMenuMarkup(allowSMS: allowSMS),
                token: token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }
        if reader.profiles.isEmpty {
            await upsertPanel(
                text: "<b>eSIM 卡片</b>\n\n<i>当前卡内暂无 Profile</i>",
                replyMarkup: mainMenuMarkup(allowSMS: allowSMS),
                token: token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }

        let voOnline = voWiFiManager?.imsRegistration != nil
        let metaStore = ProfileMetadataStore.shared
        let pageSize = 12
        let total = reader.profiles.count
        let totalPages = max(1, (total + pageSize - 1) / pageSize)
        let safePage = max(0, min(page, totalPages - 1))
        let startIdx = safePage * pageSize
        let endIdx = min(startIdx + pageSize, total)

        let pageSuffix = totalPages > 1 ? "  ·  <i>第 \(safePage + 1)/\(totalPages) 页（共 \(total) 张）</i>" : ""
        var lines = [
            "<b>eSIM 卡片</b>  ·  <i>\(Self.escapeHTML(reader.displaySlotName(slotName)))</i>\(pageSuffix)",
            ""
        ]
        var keyboard: [[[String: String]]] = []
        for idx in startIdx..<endIdx {
            let p = reader.profiles[idx]
            let num = idx + 1
            let rawTitle = metaStore.displayTitle(for: p)
            let flag = metaStore.displayFlag(for: p)
            let title = Self.escapeHTML(rawTitle)
            let shortTitle = String(rawTitle.prefix(11))
            let tail = String(p.iccid.suffix(4))
            if p.isEnabled {
                lines.append("🟢 <b>\(num). \(flag) \(title)</b>  <i>当前</i>  <code>···\(tail)</code>")
                keyboard.append([
                    ["text": "当前 · \(flag) \(shortTitle)", "callback_data": "cmd:status"],
                    voOnline
                        ? ["text": "🟢 在线", "callback_data": "cmd:status"]
                        : ["text": "开启 VoWiFi", "callback_data": "cmd:vowifi_on"]
                ])
            } else {
                lines.append("⚪️ \(num). \(flag) \(title)  <code>···\(tail)</code>")
                keyboard.append([
                    ["text": "切至 \(num) · \(shortTitle)", "callback_data": "swi:\(p.iccid)"],
                    ["text": "切卡并连", "callback_data": "swvi:\(p.iccid)"]
                ])
            }
        }

        if totalPages > 1 {
            var navRow: [[String: String]] = []
            if safePage > 0 {
                navRow.append(["text": "◀ 上一页", "callback_data": "listp:\(safePage - 1)"])
            }
            navRow.append(["text": "\(safePage + 1) / \(totalPages)", "callback_data": "cmd:noop"])
            if safePage + 1 < totalPages {
                navRow.append(["text": "下一页 ▶", "callback_data": "listp:\(safePage + 1)"])
            }
            keyboard.append(navRow)
        }

        var footer: [[String: String]] = [
            ["text": "↻ 刷新", "callback_data": totalPages > 1 ? "listp:\(safePage)" : "cmd:list"]
        ]
        if reader.slots.count > 1 {
            footer.append(["text": "卡槽 (\(reader.slots.count))", "callback_data": "cmd:slots"])
        }
        footer.append(["text": "← 返回", "callback_data": "cmd:menu"])
        keyboard.append(footer)

        await upsertPanel(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID, messageID: messageID)
    }

    private func sendSlotsPanel(token: String, chatID: String, messageID: Int64?) async {
        let allowSMS = activeGroups[token]?.allowsSMS(for: chatID) ?? false
        guard let reader = usbReader else { return }
        if reader.slots.isEmpty {
            await upsertPanel(text: "未检测到 USB 读卡器卡槽。", replyMarkup: mainMenuMarkup(allowSMS: allowSMS), token: token, chatID: chatID, messageID: messageID)
            return
        }
        var lines = [
            "<b>读卡器卡槽</b>  ·  <i>共 \(reader.slots.count) 个</i>",
            ""
        ]
        var keyboard: [[[String: String]]] = []
        for (idx, slot) in reader.slots.enumerated() {
            let num = idx + 1
            let isCurrent = (reader.connectedSlotName == slot.name)
            let activeMark = isCurrent ? "🟢" : "⚪️"
            let label = reader.displaySlotName(slot.name)
            if let summary = reader.slotSummaries[slot.name], !summary.activeProfileTitle.isEmpty {
                lines.append("\(activeMark) <b>\(num). \(Self.escapeHTML(label))</b>  ·  \(summary.activeFlag) \(Self.escapeHTML(summary.activeProfileTitle))")
            } else {
                lines.append("\(activeMark) <b>\(num). \(Self.escapeHTML(label))</b>")
            }
            let btnTitle = isCurrent ? "当前 · \(label.prefix(14))" : "切换至卡槽 \(num) · \(label.prefix(10))"
            keyboard.append([["text": btnTitle, "callback_data": isCurrent ? "cmd:list" : "slot:\(num)"]])
        }
        keyboard.append([
            ["text": "卡列表", "callback_data": "cmd:list"],
            ["text": "← 返回", "callback_data": "cmd:menu"]
        ])
        await upsertPanel(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID, messageID: messageID)
    }

    private func launchBackgroundAction(group: MergedBotPollingGroup, chatID: String, _ work: @escaping @MainActor () async -> Void) {
        if activeActionTask != nil {
            Task {
                await sendMessage(text: "上一条任务仍在进行中，可点击「中止连接」取消后再试。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            }
            return
        }
        let myID = UUID()
        activeActionID = myID
        activeActionTask = Task { [weak self] in
            defer {
                if self?.activeActionID == myID {
                    self?.activeActionTask = nil
                    self?.activeActionID = nil
                }
            }
            await work()
        }
    }

    private func syncActiveCardPolicy() {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        let activeICCID = reader.profiles.first(where: \.isEnabled)?.iccid ?? reader.fallbackICCID
        manager.loadPolicy(iccid: activeICCID, identity: reader.usimIdentity)
        manager.loadCachedRealEPDGIP(for: reader.usimIdentity)
    }

    private func runSwitchReaderSlot(index: Int, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard !reader.hasActiveCardOperation else {
            await sendMessage(text: "读卡器正忙或正在写卡，请稍后重试。", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard index >= 1 && index <= reader.slots.count else {
            await sendMessage(text: "❌ 卡槽序号无效", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        let target = reader.slots[index - 1]
        let label = reader.displaySlotName(target.name)
        await sendMessage(text: "正在切换至读卡器 #\(index)（<code>\(Self.escapeHTML(label))</code>）…", replyMarkup: nil, token: group.token, chatID: chatID)
        if manager.isToggleOn {
            manager.stop()
        }
        await reader.switchToSlot(target.name)
        syncActiveCardPolicy()
        guard !Task.isCancelled else { return }
        if reader.connectedSlotName != target.name || reader.lastError != nil {
            let reason = reader.lastError ?? "目标卡槽未就绪或未检测到卡片"
            appendLog(command: "slot:\(index)", result: "失败：\(reason)")
            await sendMessage(text: "<b>切换读卡器失败</b>\n\n<blockquote>\(Self.escapeHTML(reason))</blockquote>", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        appendLog(command: "slot:\(index)", result: label)
        await sendMessage(text: "🟢 <b>已切换至</b> <code>\(Self.escapeHTML(label))</code>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
    }

    private func runSwitchProfileByICCID(_ iccid: String, startVoWiFi: Bool, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader else { return }
        guard let idx = reader.profiles.firstIndex(where: { $0.iccid == iccid }) else {
            await sendMessage(text: "找不到指定卡片（列表可能已变更，请先刷新）。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        await runSwitchProfile(index: idx + 1, startVoWiFi: startVoWiFi, group: group, chatID: chatID)
    }

    private func runSwitchProfile(index: Int, startVoWiFi: Bool, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard reader.connectedSlotName != nil else {
            await sendMessage(text: "未检测到已连接的 USB 读卡器。", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard !reader.hasActiveCardOperation else {
            await sendMessage(text: "读卡器正忙或正在写卡，请稍后重试。", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard index >= 1 && index <= reader.profiles.count else {
            await sendMessage(text: "序号无效（有效范围 1~\(reader.profiles.count)）。", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }

        let target = reader.profiles[index - 1]
        let metaStore = ProfileMetadataStore.shared
        let targetFlag = metaStore.displayFlag(for: target)
        let targetTitle = metaStore.displayTitle(for: target)
        await sendMessage(text: "正在切换至 <b>\(targetFlag) \(Self.escapeHTML(targetTitle))</b>\(startVoWiFi ? "，随后连接 VoWiFi…" : "…")", replyMarkup: nil, token: group.token, chatID: chatID)

        if manager.isToggleOn {
            manager.stop()
        }

        let switched = await reader.setProfileEnabled(target, enabled: true)
        syncActiveCardPolicy()
        guard !Task.isCancelled else { return }

        guard switched, reader.profiles.first(where: \.isEnabled)?.iccid == target.iccid else {
            let err = reader.lastError ?? "目标卡未能激活，请检查读卡器连接后重试。"
            appendLog(command: "/switch \(index)", result: "失败：\(err)")
            await sendMessage(text: "<b>切卡失败</b>\n\n<blockquote>\(Self.escapeHTML(err))</blockquote>", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }

        let activeProfile = reader.profiles.first(where: \.isEnabled)
        let activeName = activeProfile.map { metaStore.displayTitle(for: $0) } ?? targetTitle
        let plmnText = reader.usimIdentity.map { "PLMN \($0.plmn)" } ?? "未读到 USIM 身份"
        appendLog(command: "/switch \(index)\(startVoWiFi ? " on" : "")", result: "已切至 \(activeName)")

        if startVoWiFi {
            await sendMessage(text: "已切至 <b>\(targetFlag) \(Self.escapeHTML(activeName))</b>（<code>\(Self.escapeHTML(plmnText))</code>），正在连接 VoWiFi…", replyMarkup: nil, token: group.token, chatID: chatID)
            guard !Task.isCancelled else { return }
            await runVoWiFiConnect(group: group, chatID: chatID)
        } else {
            await sendMessage(text: "🟢 <b>已切至 \(targetFlag) \(Self.escapeHTML(activeName))</b>  ·  <code>\(Self.escapeHTML(plmnText))</code>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
        }
    }

    private func runVoWiFiConnect(group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard !reader.hasActiveCardOperation else {
            await sendMessage(text: "读卡器正忙或正在写卡，请等待完成后再连接 VoWiFi。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        guard let identity = reader.usimIdentity else {
            appendLog(command: "/vowifi on", result: "失败：无 USIM 身份")
            await sendMessage(text: "未读到有效的 USIM 身份，请确认已启用支持 USIM 的 eSIM 卡。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        if manager.imsRegistration != nil {
            await sendMessage(text: "🟢 <b>VoWiFi 已在线</b>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        if manager.isRunning {
            await sendMessage(text: "VoWiFi 正在握手中，请稍等…", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        if manager.isAutoReconnecting {
            manager.stop()
        }
        syncActiveCardPolicy()

        await sendMessage(text: "正在为 <code>PLMN \(Self.escapeHTML(identity.plmn))</code> 建立 VoWiFi 隧道…", replyMarkup: nil, token: group.token, chatID: chatID)
        await manager.startHandshake(identity: identity) { rand, autn in
            try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
        }
        guard !Task.isCancelled else { return }

        let ok = manager.imsRegistration != nil
        let msg = ok
            ? "🟢 <b>VoWiFi 已上线</b>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))"
            : "⚪️ <b>VoWiFi 连接失败</b>\n\n<blockquote>\(Self.escapeHTML(manager.statusSummary))</blockquote>"
        appendLog(command: "/vowifi on", result: ok ? "成功" : "失败")
        await sendMessage(text: msg, replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
    }

    private func runVoWiFiDisconnect(group: MergedBotPollingGroup, chatID: String) async {
        guard let manager = voWiFiManager else { return }
        activeActionTask?.cancel()
        activeActionTask = nil
        activeActionID = nil
        manager.stop()
        appendLog(command: "/vowifi off", result: "已断开")
        await sendMessage(text: "⚪️ <b>已断开 VoWiFi</b>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
    }

    // MARK: - Text & Keyboard Builders

    private func buildStatusBodyLines(allowSMS: Bool, extraFooterLine: String? = nil) -> String {
        let voLine: String
        var tunnelDetail: String? = nil
        if let manager = voWiFiManager {
            if manager.imsRegistration != nil {
                let num = manager.currentPhoneNumber.isEmpty ? "IMS 已注册" : manager.currentPhoneNumber
                voLine = "🟢 <b>VoWiFi 在线</b>  ·  <code>\(Self.escapeHTML(num))</code>"
                if let t = manager.espTunnel {
                    let ip = t.innerIPv4.isEmpty ? t.innerIPv6 : t.innerIPv4
                    let cipher = t.espSuiteSummary.isEmpty ? (t.isAEAD ? "AES-GCM-16" : "AES-CBC") : t.espSuiteSummary
                    tunnelDetail = "隧道　　<code>\(Self.escapeHTML(ip))</code> · <code>\(Self.escapeHTML(cipher))</code>"
                }
            } else if manager.isRunning {
                voLine = "🟡 <b>VoWiFi 握手中…</b>"
            } else if manager.isAutoReconnecting {
                voLine = "🟡 <b>VoWiFi 自动重连中…</b>"
            } else {
                voLine = "⚪️ <b>VoWiFi 离线</b>"
            }
        } else {
            voLine = "⚪️ <b>VoWiFi 未就绪</b>"
        }

        let cardLine: String
        if let p = usbReader?.profiles.first(where: { $0.isEnabled }) {
            let metaStore = ProfileMetadataStore.shared
            let flag = metaStore.displayFlag(for: p)
            let title = metaStore.displayTitle(for: p)
            let plmnPart = usbReader?.usimIdentity.map { "  ·  <code>PLMN \($0.plmn)</code>" } ?? ""
            cardLine = "\(flag) <b>\(Self.escapeHTML(title))</b>\(plmnPart)"
        } else if let id = usbReader?.usimIdentity {
            let flag = CountryLookup.flag(forPLMN: id.plmn, phoneNumber: "")
            cardLine = "\(flag.isEmpty ? "" : "\(flag) ")<code>PLMN \(Self.escapeHTML(id.plmn))</code>"
        } else {
            cardLine = "<i>未启用卡片</i>"
        }

        let readerVal: String
        if let slot = usbReader?.connectedSlotName {
            let label = usbReader?.displaySlotName(slot) ?? slot
            let slotCount = usbReader?.slots.count ?? 1
            let extra = slotCount > 1 ? "（\(slotCount) 槽）" : ""
            readerVal = "<code>\(Self.escapeHTML(label))</code>\(extra)"
        } else {
            readerVal = "未连接"
        }

        let smsCount = voWiFiManager?.smsStore.messages.count ?? 0
        let unreadCount = voWiFiManager?.smsStore.unreadCount ?? 0
        let smsVal = unreadCount > 0
            ? "<code>\(smsCount)</code> 条 · <b>\(unreadCount) 未读</b>"
            : "<code>\(smsCount)</code> 条 · 已读"

        let patrol = ProfilePatrolScheduler.shared
        let patrolVal = patrol.isPatrolling
            ? "巡检中 (\(patrol.currentIndex)/\(patrol.totalCount))"
            : "巡检空闲"
        let permVal = "\(allowSMS ? "发信已开" : "发信未开") · \(patrolVal)"

        var detailRows: [String] = ["读卡器　\(readerVal)"]
        if let tunnelDetail {
            detailRows.append(tunnelDetail)
        }
        detailRows.append("短信箱　\(smsVal)")
        detailRows.append("远控　　\(permVal)")
        if let extraFooterLine {
            detailRows.append(extraFooterLine)
        }

        return """
        \(voLine)
        \(cardLine)

        <blockquote>\(detailRows.joined(separator: "\n"))</blockquote>
        """
    }

    private func buildStatusText(allowSMS: Bool) -> String {
        let nowStr = Date().formatted(date: .omitted, time: .shortened)
        return """
        <b>SimDeck</b>  ·  <i>\(nowStr)</i>

        \(buildStatusBodyLines(allowSMS: allowSMS))
        """
    }

    private func buildMenuText(allowSMS: Bool) -> String {
        buildStatusText(allowSMS: allowSMS)
    }

    private func mainMenuMarkup(allowSMS: Bool = true, isPatrollingOverride: Bool? = nil) -> [String: Any] {
        let isOnline = voWiFiManager?.imsRegistration != nil
        let isConnecting = (voWiFiManager?.isRunning == true) || (voWiFiManager?.isAutoReconnecting == true)
        let profileCount = usbReader?.profiles.count ?? 0
        let slotCount = usbReader?.slots.count ?? 0
        let unread = voWiFiManager?.smsStore.unreadCount ?? 0
        let isPatrolling = isPatrollingOverride ?? ProfilePatrolScheduler.shared.isPatrolling

        let row1: [[String: String]]
        if isOnline {
            row1 = [
                ["text": "断开 VoWiFi", "callback_data": "cmd:vowifi_off"],
                ["text": "↻ 刷新", "callback_data": "cmd:status"]
            ]
        } else if isConnecting {
            row1 = [
                ["text": "中止连接", "callback_data": "cmd:vowifi_off"],
                ["text": "↻ 刷新进度", "callback_data": "cmd:status"]
            ]
        } else {
            row1 = [
                ["text": "开启 VoWiFi", "callback_data": "cmd:vowifi_on"],
                ["text": "↻ 刷新", "callback_data": "cmd:status"]
            ]
        }

        let cardLabel = profileCount > 0 ? "切卡 (\(profileCount))" : "切卡"
        let smsLabel = allowSMS ? "发短信" : "发短信 · 未开"
        let recentLabel = unread > 0 ? "短信 (\(unread) 未读)" : "最近短信"
        let patrolLabel = isPatrolling ? "停止巡检" : "多卡巡检"

        var rows: [[[String: String]]] = [
            row1,
            [
                ["text": cardLabel, "callback_data": "cmd:list"],
                ["text": smsLabel, "callback_data": "cmd:sms_start"]
            ],
            [
                ["text": recentLabel, "callback_data": "cmd:recent"],
                ["text": patrolLabel, "callback_data": "cmd:patrol"]
            ]
        ]

        if slotCount > 1 {
            rows.append([
                ["text": "卡槽 (\(slotCount))", "callback_data": "cmd:slots"],
                ["text": "日志", "callback_data": "cmd:log"]
            ])
        } else {
            rows.append([
                ["text": "日志", "callback_data": "cmd:log"],
                ["text": "帮助", "callback_data": "cmd:help_card"]
            ])
        }

        return ["inline_keyboard": rows]
    }

    private func cancelWizardMarkup(_ sessionKey: String) -> [String: Any] {
        let id = UUID().uuidString
        wizardIDs[sessionKey] = id
        return [
            "inline_keyboard": [
                [["text": "取消并返回", "callback_data": "sms:cancel:\(id)"]]
            ]
        ]
    }

    private func persistentReplyKeyboardMarkup() -> [String: Any] {
        [
            "keyboard": [
                [
                    ["text": "控制台"],
                    ["text": "切卡"]
                ],
                [
                    ["text": "开启 VoWiFi"],
                    ["text": "断开 VoWiFi"]
                ],
                [
                    ["text": "最近短信"],
                    ["text": "发短信"]
                ]
            ],
            "resize_keyboard": true,
            "is_persistent": true
        ]
    }

    static func escapeHTML(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func callbackToast(for data: String) -> String? {
        switch data {
        case "cmd:menu", "cmd:status": return "已刷新"
        case "cmd:list": return "加载卡片列表…"
        case "cmd:slots": return "加载卡槽…"
        case "cmd:recent": return "读取最近短信…"
        case "cmd:log": return "读取日志…"
        case "cmd:vowifi_on": return "正在连接 VoWiFi…"
        case "cmd:vowifi_off": return "正在断开 VoWiFi…"
        case "cmd:patrol": return "正在处理巡检…"
        case let action where action.hasPrefix("sms:confirm:"): return "正在核对发送信息…"
        case let action where action.hasPrefix("sms:cancel:"): return "正在核对会话…"
        default:
            if data.hasPrefix("listp:") { return "切换页面…" }
            return nil
        }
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
                    ["command": "menu", "description": "打开主控台"],
                    ["command": "status", "description": "刷新读卡器与 VoWiFi 状态"],
                    ["command": "list", "description": "eSIM 卡片列表与切卡"],
                    ["command": "slots", "description": "多读卡器卡槽切换"],
                    ["command": "vowifi", "description": "开启或断开 VoWiFi (on/off)"],
                    ["command": "sms", "description": "发送短信"],
                    ["command": "recent", "description": "最近 5 条短信"],
                    ["command": "log", "description": "VoWiFi 实时日志"],
                    ["command": "patrol", "description": "多卡巡检 (stop 可中止)"],
                    ["command": "help", "description": "指令速查"]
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

    private func upsertPanel(text: String, replyMarkup: [String: Any]?, token: String, chatID: String, messageID: Int64?, parseMode: String? = "HTML") async {
        if let messageID, await editMessageText(text: text, replyMarkup: replyMarkup, token: token, chatID: chatID, messageID: messageID, parseMode: parseMode) {
            return
        }
        await sendMessage(text: text, replyMarkup: replyMarkup, token: token, chatID: chatID, parseMode: parseMode)
    }

    private func editMessageText(text: String, replyMarkup: [String: Any]?, token: String, chatID: String, messageID: Int64, parseMode: String? = "HTML") async -> Bool {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/editMessageText") else { return false }
        let bodyText = parseMode == nil ? truncateForTG(text) : text
        func attempt(mode: String?) async -> (ok: Bool, status: Int) {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var payload: [String: Any] = [
                "chat_id": chatID,
                "message_id": messageID,
                "text": mode == nil ? truncateForTG(Self.stripHTMLTags(bodyText)) : bodyText,
                "disable_web_page_preview": true
            ]
            if let mode {
                payload["parse_mode"] = mode
            }
            if let replyMarkup {
                payload["reply_markup"] = replyMarkup
            }
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            do {
                let (data, response) = try await URLSession.shared.data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if (200...299).contains(code) { return (true, code) }
                if let str = String(data: data, encoding: .utf8), str.contains("message is not modified") {
                    return (true, code)
                }
                return (false, code)
            } catch {
                return (false, 0)
            }
        }
        let first = await attempt(mode: parseMode)
        if first.ok { return true }
        if parseMode != nil && first.status == 400 {
            return (await attempt(mode: nil)).ok
        }
        return false
    }

    private func sendMessage(text: String, replyMarkup: [String: Any]?, token: String, chatID: String, parseMode: String? = "HTML") async {
        guard let url = URL(string: "https://api.telegram.org/bot\(token)/sendMessage") else { return }
        func attempt(mode: String?) async -> Int {
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.timeoutInterval = 12
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            var payload: [String: Any] = [
                "chat_id": chatID,
                "text": mode == nil ? truncateForTG(Self.stripHTMLTags(text)) : text,
                "disable_web_page_preview": true
            ]
            if let mode {
                payload["parse_mode"] = mode
            }
            if let replyMarkup {
                payload["reply_markup"] = replyMarkup
            }
            req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
            if let (_, response) = try? await URLSession.shared.data(for: req),
               let http = response as? HTTPURLResponse {
                return http.statusCode
            }
            return 0
        }
        let status = await attempt(mode: parseMode)
        if parseMode != nil && status == 400 {
            _ = await attempt(mode: nil)
        }
    }

    private static func stripHTMLTags(_ html: String) -> String {
        html
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private func answerCallback(id: String, text: String? = nil, token: String) async {
        guard !id.isEmpty,
              let url = URL(string: "https://api.telegram.org/bot\(token)/answerCallbackQuery") else { return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = ["callback_query_id": id]
        if let text, !text.isEmpty {
            payload["text"] = text
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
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
