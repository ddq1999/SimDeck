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
    private var composeSessions: [String: SMSComposeState] = [:]
    private var replyTargets: [String: String] = [:]
    private var replyTargetOrder: [String] = []
    private var replySeq: Int = 0
    private var cancellables: Set<AnyCancellable> = []
    private var hasSeenInitialReaderState = false
    private var lastObservedSlotName: String?
    private var heartbeatTask: Task<Void, Never>?
    private var activeActionTask: Task<Void, Never>?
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
            if voWiFiManager?.imsRegistration == nil && voWiFiManager?.isRunning != true && !LocalGatewayServer.shared.isToggleOn {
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
        let displayLine = Self.escapeHTML(lineDisplay.isEmpty ? fallbackLine : lineDisplay)
        let plmnEsc = Self.escapeHTML(cleanPLMN.isEmpty ? "—" : cleanPLMN)
        let reasonEsc = Self.escapeHTML(reason)
        let text = """
        <b>⚠️ Wi-Fi 通话已断开</b>  ·  <i>\(timeStr)</i>
        ━━━━━━━━━━━━━━━━━━━━
        <b>📱 号码</b>　\(displayLine)
        <b>🌐 PLMN</b>　<code>\(plmnEsc)</code>
        <blockquote><b>断线原因：</b>\(reasonEsc)</blockquote>
        """

        appendLog(command: "alert:drop", result: cleanNum.isEmpty ? (cleanPLMN.isEmpty ? "未知" : cleanPLMN) : cleanNum)

        Task {
            for target in targets {
                let markup: [String: Any]? = target.hasRemote
                    ? [
                        "inline_keyboard": [
                            [
                                ["text": "🚀 重新拉起 VoWiFi", "callback_data": "cmd:vowifi_on"],
                                ["text": "📡 打开控制台", "callback_data": "cmd:menu"]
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
        let displayLine = Self.escapeHTML(lineDisplay.isEmpty ? fallbackLine : lineDisplay)
        let plmnEsc = Self.escapeHTML(cleanPLMN.isEmpty ? "—" : cleanPLMN)
        let text = """
        <b>✅ Wi-Fi 通话已自动重连恢复</b>  ·  <i>\(timeStr)</i>
        ━━━━━━━━━━━━━━━━━━━━
        <b>📱 号码</b>　\(displayLine)
        <b>🌐 PLMN</b>　<code>\(plmnEsc)</code>
        <b>🔁 重试</b>　第 <code>\(attempt)</code> 次恢复在线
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
        <b>🛰 多卡巡检战报</b>  ·  <i>\(Date().formatted(date: .omitted, time: .shortened))</i>
        ━━━━━━━━━━━━━━━━━━━━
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
                        <b>⚠️ USB 读卡器已断开</b>  ·  <i>\(Date().formatted(date: .omitted, time: .standard))</i>
                        ━━━━━━━━━━━━━━━━━━━━
                        <blockquote>请检查拓展坞供电或 USB 连接线是否松动。</blockquote>
                        """
                    )
                    self.appendLog(command: "alert:reader", result: "已断开")
                } else if prev == nil, let slotName {
                    self.broadcastMonitorAlert(
                        text: """
                        <b>✅ USB 读卡器已重新连接</b>  ·  <i>\(Date().formatted(date: .omitted, time: .standard))</i>
                        ━━━━━━━━━━━━━━━━━━━━
                        <b>🔌 设备</b>　<code>\(Self.escapeHTML(slotName))</code>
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
        <b>🫀 SimDeck 每日心跳日报</b>  ·  <code>\(todayKey)</code>
        ━━━━━━━━━━━━━━━━━━━━
        \(buildStatusBodyLines(allowSMS: true))
        <b>📊 近24h</b>　收 <code>\(recentIn)</code> 条 · 发 <code>\(recentOut)</code> 条 · 待重试 <code>\(retryCount)</code>
        ━━━━━━━━━━━━━━━━━━━━
        <i>✨ 设备运行平稳，点击下方按钮可随时操作</i>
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

        await handleIncomingText(text.trimmingCharacters(in: .whitespacesAndNewlines), group: group, chatID: chatID)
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
                ProfilePatrolScheduler.shared.stopPatrol()
                reply = "已中止正在进行的多卡巡检。"
                nextPatrolState = false
            } else {
                reply = ProfilePatrolScheduler.shared.startPatrol(trigger: "Telegram 按钮")
                nextPatrolState = ProfilePatrolScheduler.shared.isPatrolling
            }
            await upsertPanel(
                text: """
                <b>🛰 多卡定时巡检</b>
                ━━━━━━━━━━━━━━━━━━━━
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
        case "sms:cancel":
            composeSessions.removeValue(forKey: sessionKey)
            await upsertPanel(
                text: "<i>已取消发短信</i>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))",
                replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        case "sms:confirm":
            if case .confirming(let recipient, let body) = composeSessions[sessionKey] {
                composeSessions.removeValue(forKey: sessionKey)
                await executeSendSMS(recipient: recipient, body: body, group: group, chatID: chatID, messageID: messageID)
            } else {
                await upsertPanel(text: "⏳ 发送会话已过期，请重新点「📨 发送短信」。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            }
        case "sms:edit_body":
            if case .confirming(let recipient, _) = composeSessions[sessionKey] {
                composeSessions[sessionKey] = .waitingForBody(recipient: recipient)
                await upsertPanel(
                    text: """
                    <b>📨 发送短信向导</b>
                    <i>① 号码 ✓  ›  </i><b>② 修改正文</b><i>  ›  ③ 确认</i>
                    ━━━━━━━━━━━━━━━━━━━━
                    <b>👤 收件人</b>　<code>\(Self.escapeHTML(recipient))</code>

                    ✏️ 请直接发送新的短信内容：
                    """,
                    replyMarkup: cancelWizardMarkup(),
                    token: group.token,
                    chatID: chatID,
                    messageID: messageID
                )
            } else {
                await upsertPanel(text: "⏳ 发送会话已过期，请重新点「📨 发送短信」。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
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
            if data.hasPrefix("rpl:") {
                let shortID = String(data.dropFirst(4))
                if let peer = replyTargets[shortID] {
                    await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: peer, messageID: nil)
                } else {
                    await sendMessage(text: "⏳ 该快捷回复已过期，请点「📨 发送短信」手动输入号码。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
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

    private func handleIncomingText(_ raw: String, group: MergedBotPollingGroup, chatID: String) async {
        let sessionKey = "\(group.token)|\(chatID)"

        // Quick-tap keyboard buttons always work and exit any active wizard
        switch raw {
        case "📡 控制台", "📊 状态", "🔄 刷新状态", "☰ 菜单", "菜单", "状态":
            composeSessions.removeValue(forKey: sessionKey)
            await sendMessage(text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)), replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            appendLog(command: "kb:menu", result: "打开控制台")
            return
        case "💳 切卡", "📇 卡槽/切卡", "切卡":
            composeSessions.removeValue(forKey: sessionKey)
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:list", result: "已回传卡列表")
            return
        case "🚀 拉起 VoWiFi", "📶 拉起 VoWiFi":
            composeSessions.removeValue(forKey: sessionKey)
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runVoWiFiConnect(group: group, chatID: chatID)
            }
            return
        case "🔌 断开 VoWiFi":
            composeSessions.removeValue(forKey: sessionKey)
            await runVoWiFiDisconnect(group: group, chatID: chatID)
            return
        case "💬 最近短信":
            composeSessions.removeValue(forKey: sessionKey)
            await sendRecentSMSPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:recent", result: "查看最近短信")
            return
        case "📨 发短信", "📨 发送短信":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: nil, messageID: nil)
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
                    await sendMessage(text: "⚠️ 请输入有效的对方手机号（例如 <code>+447884490307</code>）：", replyMarkup: cancelWizardMarkup(), token: group.token, chatID: chatID)
                    return
                }
                composeSessions[sessionKey] = .waitingForBody(recipient: recipient)
                await sendMessage(
                    text: """
                    <b>📨 发送短信向导</b>
                    <i>① 号码 ✓  ›  </i><b>② 填写正文</b><i>  ›  ③ 确认</i>
                    ━━━━━━━━━━━━━━━━━━━━
                    <b>👤 收件人</b>　<code>\(Self.escapeHTML(recipient))</code>

                    ✍️ 请直接回复短信正文内容：
                    """,
                    replyMarkup: cancelWizardMarkup(),
                    token: group.token,
                    chatID: chatID
                )
                return

            case .waitingForBody(let recipient):
                guard !raw.isEmpty else {
                    await sendMessage(text: "⚠️ 短信内容不能为空，请重新输入：", replyMarkup: cancelWizardMarkup(), token: group.token, chatID: chatID)
                    return
                }
                composeSessions[sessionKey] = .confirming(recipient: recipient, body: raw)
                let confirmText = """
                <b>📨 确认发送短信</b>
                <i>① 号码 ✓  ›  ② 正文 ✓  ›  </i><b>③ 确认发送</b>
                ━━━━━━━━━━━━━━━━━━━━
                <b>👤 收件人</b>　<code>\(Self.escapeHTML(recipient))</code>
                <b>📝 字符数</b>　<code>\(raw.count)</code> 字
                <blockquote>\(Self.escapeHTML(raw))</blockquote>
                """
                let markup: [String: Any] = [
                    "inline_keyboard": [
                        [
                            ["text": "✅ 立即发送", "callback_data": "sms:confirm"],
                            ["text": "✏️ 修改正文", "callback_data": "sms:edit_body"]
                        ],
                        [
                            ["text": "❌ 取消发送", "callback_data": "sms:cancel"]
                        ]
                    ]
                ]
                await sendMessage(text: confirmText, replyMarkup: markup, token: group.token, chatID: chatID)
                return

            case .confirming:
                await sendMessage(text: "👇 请点击上方消息中的 <b>「✅ 立即发送」</b> 或 <b>「❌ 取消发送」</b>。", replyMarkup: nil, token: group.token, chatID: chatID)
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
                    text: "✨ <b>SimDeck 远程快捷键盘已就绪</b>\n可点左下角 <b>「☰ 菜单」</b> 或下方快捷按键随时操控设备。",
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
                ProfilePatrolScheduler.shared.stopPatrol()
                await sendMessage(text: "⏹ <b>已中止多卡巡检</b>", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID), isPatrollingOverride: false), token: group.token, chatID: chatID)
                appendLog(command: "/patrol stop", result: "中止巡检")
            } else {
                let reply = ProfilePatrolScheduler.shared.startPatrol(trigger: "Telegram /patrol")
                await sendMessage(
                    text: "<b>🛰 多卡定时巡检</b>\n━━━━━━━━━━━━━━━━━━━━\n<blockquote>\(Self.escapeHTML(reply))</blockquote>",
                    replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID), isPatrollingOverride: ProfilePatrolScheduler.shared.isPatrolling),
                    token: group.token,
                    chatID: chatID
                )
                appendLog(command: "/patrol", result: reply)
            }

        case "/switch":
            guard parts.count >= 2, let idx = Int(parts[1]) else {
                await sendMessage(text: "💡 用法：<code>/switch &lt;序号&gt; [on]</code>\n先点「💳 切卡」或发 <code>/list</code> 查看序号", replyMarkup: nil, token: group.token, chatID: chatID)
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
                let body = String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
                await executeSendSMS(recipient: recipient, body: body, group: group, chatID: chatID, messageID: nil)
            }

        default:
            break
        }
    }

    // MARK: - Panels & Actions

    private func sendHelpCardPanel(token: String, chatID: String, messageID: Int64?) async {
        let text = """
        <b>📋 SimDeck 指令速查</b>
        ━━━━━━━━━━━━━━━━━━━━
        <code>/menu</code>　打开可视化主控台
        <code>/status</code>　刷新读卡器与隧道状态
        <code>/list</code>　查看卡槽与一键切卡
        <code>/slots</code>　多读卡器卡槽切换
        <code>/vowifi on|off</code>　拉起或断开 VoWiFi
        <code>/sms 号码 内容</code>　直发短信（不填则开向导）
        <code>/recent</code>　查看最近 5 条短信并快捷回复
        <code>/log</code>　查看最新 VoWiFi 运行日志
        <code>/patrol [stop]</code>　启动或中止多卡巡检
        ━━━━━━━━━━━━━━━━━━━━
        <i>💡 提示：直接点左下角「☰ 菜单」即可快速触发，无需手打。</i>
        """
        let nav: [String: Any] = [
            "inline_keyboard": [
                [
                    ["text": "🏠 返回主控台", "callback_data": "cmd:menu"]
                ]
            ]
        ]
        await upsertPanel(text: text, replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
    }

    private func startSMSWizard(group: MergedBotPollingGroup, chatID: String, prefilledRecipient: String?, messageID: Int64?) async {
        guard group.allowsSMS(for: chatID) else {
            await upsertPanel(
                text: """
                <b>🔒 远程发短信未开启</b>
                ━━━━━━━━━━━━━━━━━━━━
                <blockquote>请在 SimDeck「信息 → 转发与 TG 控制」中为该 Bot 开启 <b>「允许远程发短信」</b>。</blockquote>
                """,
                replyMarkup: ["inline_keyboard": [[["text": "🏠 返回主控台", "callback_data": "cmd:menu"]]]],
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
                <b>⚠️ VoWiFi 当前离线</b>
                ━━━━━━━━━━━━━━━━━━━━
                <blockquote>请先拉起 VoWiFi 并等待 IMS 注册成功后再发短信。</blockquote>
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
                <b>↩️ 快捷回复短信</b>
                <i>① 号码 ✓  ›  </i><b>② 填写正文</b><i>  ›  ③ 确认</i>
                ━━━━━━━━━━━━━━━━━━━━
                <b>👤 收件人</b>　<code>\(Self.escapeHTML(peer))</code>

                ✍️ 请直接发送短信正文内容：
                """,
                replyMarkup: cancelWizardMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        } else {
            composeSessions[sessionKey] = .waitingForRecipient
            await upsertPanel(
                text: """
                <b>📨 发送短信向导</b>
                <b>① 输入号码</b><i>  ›  ② 填写正文  ›  ③ 确认</i>
                ━━━━━━━━━━━━━━━━━━━━
                📱 请直接回复对方手机号（例如 <code>+447884490307</code>）：
                """,
                replyMarkup: cancelWizardMarkup(),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
        }
    }

    private func executeSendSMS(recipient: String, body: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        guard group.allowsSMS(for: chatID) else {
            await upsertPanel(text: "🔒 此 Bot 未开启远程发短信。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            return
        }
        guard let manager = voWiFiManager, manager.imsRegistration != nil else {
            await upsertPanel(text: "⚠️ VoWiFi 当前未注册成功，请先拉起 VoWiFi 后再发送短信。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            appendLog(command: "/sms", result: "失败：VoWiFi 离线")
            return
        }
        guard !recipient.isEmpty, !body.isEmpty else {
            await upsertPanel(text: "❌ 号码或短信内容不能为空", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID, messageID: messageID)
            return
        }

        let submitted = await manager.sendSMS(to: recipient, text: body)
        let latestOut = manager.smsStore.messages.last(where: { $0.direction == .outgoing && $0.peer == recipient && $0.body == body })
        let resultStatus = latestOut?.status ?? (submitted ? "已提交" : manager.statusSummary)
        let headerTitle = submitted ? "<b>📨 短信已提交</b>" : "<b>❌ 短信发送失败</b>"

        appendLog(command: "/sms \(recipient)", result: resultStatus)
        await upsertPanel(
            text: """
            \(headerTitle)  ·  <i>\(Date().formatted(date: .omitted, time: .shortened))</i>
            ━━━━━━━━━━━━━━━━━━━━
            <b>👤 收件人</b>　<code>\(Self.escapeHTML(recipient))</code>
            <b>📌 状态</b>　\(Self.escapeHTML(resultStatus))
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
                ["text": "📨 新建短信", "callback_data": "cmd:sms_start"],
                ["text": "🔄 刷新", "callback_data": "cmd:recent"],
                ["text": "🏠 主页", "callback_data": "cmd:menu"]
            ])
            await upsertPanel(
                text: "<b>💬 最近短信箱</b>\n━━━━━━━━━━━━━━━━━━━━\n<i>暂无短信记录</i>",
                replyMarkup: ["inline_keyboard": keyboard],
                token: token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }

        var blocks = [
            "<b>💬 最近短信箱</b>  ·  <code>\(total)</code> 条（未读 <code>\(unread)</code>）",
            "━━━━━━━━━━━━━━━━━━━━"
        ]
        var quickReplyRow: [[String: String]] = []
        var seenPeers = Set<String>()

        for m in msgs {
            let dir = m.direction == .incoming ? "📥" : "📤"
            let time = m.timestamp.formatted(date: .omitted, time: .shortened)
            let lineTag = m.recipientDisplay.isEmpty ? "" : " · \(Self.escapeHTML(m.recipientDisplay))"
            let rawSnippet = m.body.count > 110 ? String(m.body.prefix(109)) + "…" : m.body
            blocks.append(
                "\(dir) <code>\(Self.escapeHTML(m.peer))</code>  <i>\(time)\(lineTag)</i>\n<blockquote>\(Self.escapeHTML(rawSnippet))</blockquote>"
            )
            if m.direction == .incoming,
               quickReplyRow.count < 2,
               !m.peer.isEmpty,
               seenPeers.insert(m.peer).inserted {
                let shortID = registerReplyTarget(peer: m.peer)
                let shortLabel = m.peer.count > 12 ? String(m.peer.suffix(10)) : m.peer
                quickReplyRow.append(["text": "↩️ 回复 \(shortLabel)", "callback_data": "rpl:\(shortID)"])
            }
        }

        if !quickReplyRow.isEmpty {
            keyboard.append(quickReplyRow)
        }
        keyboard.append([
            ["text": "📨 新建短信", "callback_data": "cmd:sms_start"],
            ["text": "🔄 刷新", "callback_data": "cmd:recent"],
            ["text": "🏠 主页", "callback_data": "cmd:menu"]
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
                    ["text": "🔄 刷新日志", "callback_data": "cmd:log"],
                    ["text": "🏠 返回主页", "callback_data": "cmd:menu"]
                ]
            ]
        ]
        guard !recent.isEmpty else {
            await upsertPanel(
                text: "<b>🪵 VoWiFi 实时日志</b>\n━━━━━━━━━━━━━━━━━━━━\n<i>暂无运行日志</i>",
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
        <b>🪵 VoWiFi 实时日志</b>  ·  <i>最新 \(recent.count) 行</i>
        ━━━━━━━━━━━━━━━━━━━━
        <pre>\(Self.escapeHTML(clipped))</pre>
        """
        await upsertPanel(text: body, replyMarkup: nav, token: token, chatID: chatID, messageID: messageID)
    }

    private func sendProfileList(token: String, chatID: String, messageID: Int64?) async {
        let allowSMS = activeGroups[token]?.allowsSMS(for: chatID) ?? false
        guard let reader = usbReader else {
            await upsertPanel(text: "❌ 读卡器未初始化", replyMarkup: mainMenuMarkup(allowSMS: allowSMS), token: token, chatID: chatID, messageID: messageID)
            return
        }
        guard let slotName = reader.connectedSlotName else {
            await upsertPanel(
                text: "<b>💳 eSIM 卡槽管理</b>\n━━━━━━━━━━━━━━━━━━━━\n⚠️ <i>未检测到已连接的 USB 读卡器 / 卡槽</i>",
                replyMarkup: mainMenuMarkup(allowSMS: allowSMS),
                token: token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }
        if reader.profiles.isEmpty {
            await upsertPanel(
                text: "<b>💳 eSIM 卡槽管理</b>\n━━━━━━━━━━━━━━━━━━━━\n<i>当前卡内暂无 Profile（可在 App 内刷新读卡器）</i>",
                replyMarkup: mainMenuMarkup(allowSMS: allowSMS),
                token: token,
                chatID: chatID,
                messageID: messageID
            )
            return
        }

        let voOnline = voWiFiManager?.imsRegistration != nil
        var lines = [
            "<b>💳 eSIM 卡槽管理</b>  ·  <code>\(Self.escapeHTML(reader.displaySlotName(slotName)))</code>",
            "━━━━━━━━━━━━━━━━━━━━"
        ]
        var keyboard: [[[String: String]]] = []
        for (idx, p) in reader.profiles.enumerated() {
            let num = idx + 1
            let title = Self.escapeHTML(p.displayTitle)
            let shortTitle = String(p.displayTitle.prefix(9))
            if p.isEnabled {
                lines.append("🟢 <b>\(num). \(p.flagEmoji) \(title)</b>  <i>当前启用</i>\n      <code>\(Self.escapeHTML(p.maskedICCID))</code>")
                keyboard.append([
                    ["text": "✅ 当前 · \(p.flagEmoji) \(shortTitle)", "callback_data": "cmd:status"],
                    voOnline
                        ? ["text": "🟢 VoWiFi 在线", "callback_data": "cmd:status"]
                        : ["text": "🚀 拉起 VoWiFi", "callback_data": "cmd:vowifi_on"]
                ])
            } else {
                lines.append("⚪️ \(num). \(p.flagEmoji) \(title)\n      <code>\(Self.escapeHTML(p.maskedICCID))</code>")
                keyboard.append([
                    ["text": "💳 切至 \(num) · \(shortTitle)", "callback_data": "swi:\(p.iccid)"],
                    ["text": "⚡ 切 \(num)+VoWiFi", "callback_data": "swvi:\(p.iccid)"]
                ])
            }
        }
        lines.append("━━━━━━━━━━━━━━━━━━━━")
        lines.append("<i>💡 「切卡+VoWiFi」将自动断开旧隧道并拉起新卡 VoWiFi</i>")

        var footer: [[String: String]] = [
            ["text": "🔄 刷新", "callback_data": "cmd:list"]
        ]
        if reader.slots.count > 1 {
            footer.append(["text": "🔌 换读卡器 (\(reader.slots.count))", "callback_data": "cmd:slots"])
        }
        footer.append(["text": "🏠 主页", "callback_data": "cmd:menu"])
        keyboard.append(footer)

        await upsertPanel(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID, messageID: messageID)
    }

    private func sendSlotsPanel(token: String, chatID: String, messageID: Int64?) async {
        let allowSMS = activeGroups[token]?.allowsSMS(for: chatID) ?? false
        guard let reader = usbReader else { return }
        if reader.slots.isEmpty {
            await upsertPanel(text: "⚠️ 未检测到任何 USB 读卡器卡槽。", replyMarkup: mainMenuMarkup(allowSMS: allowSMS), token: token, chatID: chatID, messageID: messageID)
            return
        }
        var lines = [
            "<b>🔌 USB 读卡器卡槽</b>  ·  共 <code>\(reader.slots.count)</code> 个",
            "━━━━━━━━━━━━━━━━━━━━"
        ]
        var keyboard: [[[String: String]]] = []
        for (idx, slot) in reader.slots.enumerated() {
            let num = idx + 1
            let isCurrent = (reader.connectedSlotName == slot.name)
            let activeMark = isCurrent ? "🟢" : "⚪️"
            let label = reader.displaySlotName(slot.name)
            if let summary = reader.slotSummaries[slot.name], !summary.activeProfileTitle.isEmpty {
                lines.append("\(activeMark) <b>\(num). \(Self.escapeHTML(label))</b> · \(summary.activeFlag) \(Self.escapeHTML(summary.activeProfileTitle))")
            } else {
                lines.append("\(activeMark) <b>\(num). \(Self.escapeHTML(label))</b>")
            }
            let btnTitle = isCurrent ? "✅ 当前 · \(label.prefix(12))" : "🔀 切换至卡槽 \(num) · \(label.prefix(10))"
            keyboard.append([["text": btnTitle, "callback_data": isCurrent ? "cmd:list" : "slot:\(num)"]])
        }
        keyboard.append([
            ["text": "💳 返回卡列表", "callback_data": "cmd:list"],
            ["text": "🏠 主页", "callback_data": "cmd:menu"]
        ])
        await upsertPanel(text: lines.joined(separator: "\n"), replyMarkup: ["inline_keyboard": keyboard], token: token, chatID: chatID, messageID: messageID)
    }

    private func launchBackgroundAction(group: MergedBotPollingGroup, chatID: String, _ work: @escaping @MainActor () async -> Void) {
        if activeActionTask != nil {
            Task {
                await sendMessage(text: "⏳ 上一条切卡或拉起任务仍在进行中，可点「🛑 中止连接」取消后再试。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            }
            return
        }
        activeActionTask = Task { [weak self] in
            defer { self?.activeActionTask = nil }
            await work()
        }
    }

    private func syncActiveCardPolicy() {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        let activeICCID = reader.profiles.first(where: \.isEnabled)?.iccid ?? reader.fallbackICCID
        manager.loadPolicy(iccid: activeICCID, identity: reader.usimIdentity)
        if let id = reader.usimIdentity {
            manager.loadCachedRealEPDGIP(forPLMN: id.plmn)
        }
    }

    private func runSwitchReaderSlot(index: Int, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard !reader.isBusy && !reader.isDownloading else {
            await sendMessage(text: "⏳ 读卡器正忙或正在写卡，请稍后重试", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard index >= 1 && index <= reader.slots.count else {
            await sendMessage(text: "❌ 卡槽序号无效", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        let target = reader.slots[index - 1]
        let label = reader.displaySlotName(target.name)
        await sendMessage(text: "🔀 正在切换至读卡器 #\(index)（<code>\(Self.escapeHTML(label))</code>）…", replyMarkup: nil, token: group.token, chatID: chatID)
        if manager.isToggleOn {
            manager.stop()
        }
        await reader.switchToSlot(target.name)
        syncActiveCardPolicy()
        if reader.connectedSlotName != target.name || reader.lastError != nil {
            let reason = reader.lastError ?? "目标卡槽未就绪或未检测到卡片"
            appendLog(command: "slot:\(index)", result: "失败：\(reason)")
            await sendMessage(text: "❌ <b>切换读卡器失败</b>\n<blockquote>\(Self.escapeHTML(reason))</blockquote>", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        appendLog(command: "slot:\(index)", result: label)
        await sendMessage(text: "✅ <b>已切换至</b> <code>\(Self.escapeHTML(label))</code>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
    }

    private func runSwitchProfileByICCID(_ iccid: String, startVoWiFi: Bool, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader else { return }
        guard let idx = reader.profiles.firstIndex(where: { $0.iccid == iccid }) else {
            await sendMessage(text: "❌ 找不到指定卡片（列表可能已变更，请先刷新卡槽列表）", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        await runSwitchProfile(index: idx + 1, startVoWiFi: startVoWiFi, group: group, chatID: chatID)
    }

    private func runSwitchProfile(index: Int, startVoWiFi: Bool, group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard reader.connectedSlotName != nil else {
            await sendMessage(text: "⚠️ 未检测到已连接的 USB 读卡器", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard !reader.isBusy && !reader.isDownloading else {
            await sendMessage(text: "⏳ 读卡器正忙或正在写卡，请稍后重试", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard index >= 1 && index <= reader.profiles.count else {
            await sendMessage(text: "❌ 序号无效（有效范围 1~\(reader.profiles.count)）", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }

        let target = reader.profiles[index - 1]
        await sendMessage(text: "🔄 正在切换至 <b>#\(index) \(target.flagEmoji) \(Self.escapeHTML(target.displayTitle))</b>\(startVoWiFi ? "，完成后自动拉起 VoWiFi…" : "…")", replyMarkup: nil, token: group.token, chatID: chatID)

        if manager.isToggleOn {
            manager.stop()
        }

        await reader.setProfileEnabled(target, enabled: true)
        syncActiveCardPolicy()

        if let err = reader.lastError {
            appendLog(command: "/switch \(index)", result: "失败：\(err)")
            await sendMessage(text: "❌ <b>切卡失败</b>\n<blockquote>\(Self.escapeHTML(err))</blockquote>", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }

        let activeProfile = reader.profiles.first(where: { $0.isEnabled })
        guard activeProfile?.iccid == target.iccid else {
            appendLog(command: "/switch \(index)", result: "切卡未生效")
            await sendMessage(text: "❌ <b>切卡未生效</b>\n<blockquote>目标卡未能激活，请检查读卡器连接后重试。</blockquote>", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }

        let activeName = activeProfile?.displayTitle ?? target.displayTitle
        let plmnText = reader.usimIdentity.map { "PLMN \($0.plmn)" } ?? "未读到 USIM 身份"
        appendLog(command: "/switch \(index)\(startVoWiFi ? " on" : "")", result: "已切至 \(activeName)")

        if startVoWiFi {
            await sendMessage(text: "✅ 已切至 <b>\(Self.escapeHTML(activeName))</b>（<code>\(Self.escapeHTML(plmnText))</code>），正在拉起 VoWiFi…", replyMarkup: nil, token: group.token, chatID: chatID)
            await runVoWiFiConnect(group: group, chatID: chatID)
        } else {
            await sendMessage(text: "✅ 已切至 <b>\(Self.escapeHTML(activeName))</b>（<code>\(Self.escapeHTML(plmnText))</code>）\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
        }
    }

    private func runVoWiFiConnect(group: MergedBotPollingGroup, chatID: String) async {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        guard !reader.isDownloading else {
            await sendMessage(text: "⏳ 当前正在下载 eSIM 配置文件，请等待写卡完成后再拉起 VoWiFi。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        guard let identity = reader.usimIdentity else {
            appendLog(command: "/vowifi on", result: "失败：无 USIM 身份")
            await sendMessage(text: "⚠️ 未读到有效的 USIM 身份，请确认已启用支持 USIM 的 eSIM 卡。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        if manager.imsRegistration != nil {
            await sendMessage(text: "✅ <b>VoWiFi 已在线</b>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            return
        }
        if manager.isRunning {
            await sendMessage(text: "⏳ VoWiFi 正在握手中，请稍等…", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        if manager.isAutoReconnecting {
            manager.stop()
        }
        syncActiveCardPolicy()

        await sendMessage(text: "🚀 正在为 <code>PLMN \(Self.escapeHTML(identity.plmn))</code> 拉起 VoWiFi…", replyMarkup: nil, token: group.token, chatID: chatID)
        await manager.startHandshake(identity: identity) { rand, autn in
            try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
        }
        guard !Task.isCancelled else { return }

        let ok = manager.imsRegistration != nil
        let msg = ok
            ? "🎉 <b>VoWiFi 拉起成功！</b>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))"
            : "❌ <b>VoWiFi 拉起失败</b>\n<blockquote>\(Self.escapeHTML(manager.statusSummary))</blockquote>"
        appendLog(command: "/vowifi on", result: ok ? "成功" : "失败")
        await sendMessage(text: msg, replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
    }

    private func runVoWiFiDisconnect(group: MergedBotPollingGroup, chatID: String) async {
        guard let manager = voWiFiManager else { return }
        activeActionTask?.cancel()
        activeActionTask = nil
        manager.stop()
        appendLog(command: "/vowifi off", result: "已断开")
        await sendMessage(text: "🔌 <b>已断开 VoWiFi</b>\n\n\(buildMenuText(allowSMS: group.allowsSMS(for: chatID)))", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
    }

    // MARK: - Text & Keyboard Builders

    private func buildStatusBodyLines(allowSMS: Bool) -> String {
        let readerState: String
        if let slot = usbReader?.connectedSlotName {
            let label = usbReader?.displaySlotName(slot) ?? slot
            let slotCount = usbReader?.slots.count ?? 1
            let extra = slotCount > 1 ? " · 共 \(slotCount) 槽" : ""
            readerState = "🟢 <code>\(Self.escapeHTML(label))</code>\(extra)"
        } else {
            readerState = "⚪️ 未连接"
        }

        let activeProfile: String
        if let p = usbReader?.profiles.first(where: { $0.isEnabled }) {
            activeProfile = "\(p.flagEmoji) <b>\(Self.escapeHTML(p.displayTitle))</b> · <code>\(Self.escapeHTML(p.maskedICCID))</code>"
        } else {
            activeProfile = "<i>无启用 Profile</i>"
        }

        let plmnLine = usbReader?.usimIdentity.map { "<code>PLMN \($0.plmn)</code>" } ?? "<code>—</code>"

        let voState: String
        var tunnelLine: String? = nil
        if let manager = voWiFiManager {
            if manager.imsRegistration != nil {
                let num = manager.currentPhoneNumber.isEmpty ? "IMS 已注册" : manager.currentPhoneNumber
                voState = "🟢 <b>在线</b> · <code>\(Self.escapeHTML(num))</code>"
                if let t = manager.espTunnel {
                    let ip = t.innerIPv4.isEmpty ? t.innerIPv6 : t.innerIPv4
                    let cipher = t.espSuiteSummary.isEmpty ? (t.isAEAD ? "AES-GCM-16" : "AES-CBC") : t.espSuiteSummary
                    tunnelLine = "<b>🛡 隧道</b>　<code>\(Self.escapeHTML(ip))</code> · <code>\(Self.escapeHTML(cipher))</code>"
                }
            } else if manager.isRunning {
                voState = "🟡 <b>握手中…</b>"
            } else if manager.isAutoReconnecting {
                voState = "🟠 <b>自动重连中…</b>"
            } else {
                voState = "⚪️ 离线"
            }
        } else {
            voState = "—"
        }

        let smsCount = voWiFiManager?.smsStore.messages.count ?? 0
        let unreadCount = voWiFiManager?.smsStore.unreadCount ?? 0
        let smsLine = unreadCount > 0
            ? "共 <code>\(smsCount)</code> 条 · 🔴 未读 <code>\(unreadCount)</code>"
            : "共 <code>\(smsCount)</code> 条 · 全部已读"

        let patrol = ProfilePatrolScheduler.shared
        let patrolText = patrol.isPatrolling
            ? "🛰 巡检中 (\(patrol.currentIndex)/\(patrol.totalCount))"
            : "空闲"

        var rows: [String] = [
            "<b>🔌 读卡器</b>　\(readerState)",
            "<b>💳 当前卡</b>　\(activeProfile)",
            "<b>🌐 网络码</b>　\(plmnLine)",
            "<b>📶 VoWiFi</b>　\(voState)"
        ]
        if let tunnelLine {
            rows.append(tunnelLine)
        }
        rows.append("<b>💬 短信箱</b>　\(smsLine)")
        rows.append("<b>📨 远控发信</b>　\(allowSMS ? "✅ 已授权" : "🔒 未开")　｜　<b>🛰 巡检</b>　\(patrolText)")
        return rows.joined(separator: "\n")
    }

    private func buildStatusText(allowSMS: Bool) -> String {
        let nowStr = Date().formatted(date: .omitted, time: .standard)
        return """
        <b>📡 SimDeck 远程控制台</b>  ·  <i>\(nowStr)</i>
        ━━━━━━━━━━━━━━━━━━━━
        \(buildStatusBodyLines(allowSMS: allowSMS))
        """
    }

    private func buildMenuText(allowSMS: Bool) -> String {
        """
        \(buildStatusText(allowSMS: allowSMS))
        ━━━━━━━━━━━━━━━━━━━━
        <i>👇 点击下方按钮原地切换，不刷屏</i>
        """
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
                ["text": "🔌 断开 VoWiFi", "callback_data": "cmd:vowifi_off"],
                ["text": "🔄 刷新状态", "callback_data": "cmd:status"]
            ]
        } else if isConnecting {
            row1 = [
                ["text": "🛑 中止连接", "callback_data": "cmd:vowifi_off"],
                ["text": "🔄 刷新进度", "callback_data": "cmd:status"]
            ]
        } else {
            row1 = [
                ["text": "🚀 一键拉起 VoWiFi", "callback_data": "cmd:vowifi_on"],
                ["text": "🔄 刷新状态", "callback_data": "cmd:status"]
            ]
        }

        let cardLabel = profileCount > 0 ? "💳 切换 eSIM (\(profileCount))" : "💳 卡槽 / 切卡"
        let smsLabel = allowSMS ? "📨 发送短信" : "🔒 发信未开"
        let recentLabel = unread > 0 ? "💬 最近短信 (\(unread) 未读)" : "💬 最近短信"
        let patrolLabel = isPatrolling ? "⏹ 停止巡检" : "🛰 多卡巡检"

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
                ["text": "🔌 读卡器卡槽 (\(slotCount))", "callback_data": "cmd:slots"],
                ["text": "🪵 实时日志", "callback_data": "cmd:log"]
            ])
        } else {
            rows.append([
                ["text": "🪵 VoWiFi 日志", "callback_data": "cmd:log"],
                ["text": "📋 指令速查", "callback_data": "cmd:help_card"]
            ])
        }

        return ["inline_keyboard": rows]
    }

    private func cancelWizardMarkup() -> [String: Any] {
        [
            "inline_keyboard": [
                [["text": "❌ 取消并返回控制台", "callback_data": "sms:cancel"]]
            ]
        ]
    }

    private func persistentReplyKeyboardMarkup() -> [String: Any] {
        [
            "keyboard": [
                [
                    ["text": "📡 控制台"],
                    ["text": "💳 切卡"]
                ],
                [
                    ["text": "🚀 拉起 VoWiFi"],
                    ["text": "🔌 断开 VoWiFi"]
                ],
                [
                    ["text": "💬 最近短信"],
                    ["text": "📨 发短信"]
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
        case "cmd:menu", "cmd:status": return "🔄 已刷新控制台"
        case "cmd:list": return "💳 加载卡槽列表…"
        case "cmd:slots": return "🔌 加载读卡器…"
        case "cmd:recent": return "💬 读取最近短信…"
        case "cmd:log": return "🪵 读取运行日志…"
        case "cmd:vowifi_on": return "🚀 正在拉起 VoWiFi…"
        case "cmd:vowifi_off": return "🔌 正在断开 VoWiFi…"
        case "cmd:patrol": return "🛰 处理多卡巡检…"
        case "sms:confirm": return "📨 正在提交短信…"
        case "sms:cancel": return "已取消"
        default: return nil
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
                    ["command": "menu", "description": "📡 打开可视化控制台"],
                    ["command": "status", "description": "📊 刷新读卡器与 VoWiFi 状态"],
                    ["command": "list", "description": "💳 eSIM 卡槽列表与一键切卡"],
                    ["command": "slots", "description": "🔌 多读卡器卡槽切换"],
                    ["command": "vowifi", "description": "🚀 拉起或断开 VoWiFi（on/off）"],
                    ["command": "sms", "description": "📨 发短信（交互向导或直发）"],
                    ["command": "recent", "description": "💬 最近 5 条短信与快捷回复"],
                    ["command": "log", "description": "🪵 查看 VoWiFi 实时日志"],
                    ["command": "patrol", "description": "🛰 多卡定时巡检（stop 可中止）"],
                    ["command": "help", "description": "📋 指令速查表"]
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
