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
    var senderID = ""

    func chat(_ id: String) -> TelegramChat { TelegramChat(token: token, chatID: id) }
    func composer(_ id: String) -> Composer { Composer(chat: chat(id), senderID: senderID) }

    func allowsSMS(for chatID: String) -> Bool {
        smsAllowedChatIDs.contains(chatID)
    }
}

private struct Composer: Hashable {
    let chat: TelegramChat
    let senderID: String
}

private struct ReplyTarget {
    let peer: String
    let lineID: String?
    let lineLabel: String
}

private struct SMSDraft {
    enum Step {
        case recipient, body(String), review(recipient: String, text: String, line: String?)
    }
    let step: Step
    let source: ReplyTarget?
    let id = UUID().uuidString
    let expires = Date().addingTimeInterval(900)
}

private struct ReaderSnapshot: Equatable {
    let target: USBSmartCardReaderManager.DownloadTarget?
    let slot: String?
    let active: String?
    let slots: [String]
    let line: String?
    let connected: Bool
}

private enum DeviceAction {
    case card(iccid: String, page: Int)
    case slot(String)
    case disconnect
}

private struct DeviceSelection {
    let snapshot: ReaderSnapshot
    let action: DeviceAction
    var confirmedOptions = false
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
    private var menuTasks: [String: Task<Void, Never>] = [:]
    private var sendingChats: Set<TelegramChat> = []
    private var drafts: [Composer: SMSDraft] = [:]
    private var replyTargets = TelegramReferences<ReplyTarget>(capacity: 256, lifetime: 86_400)
    private var selections = TelegramReferences<DeviceSelection>(lifetime: 1800)
    private typealias Menu = TelegramMenu
    private var cancellables: Set<AnyCancellable> = []
    private var hasSeenInitialReaderState = false
    private var lastObservedSlotName: String?
    private var heartbeatTask: Task<Void, Never>?
    private var activeActionTask: Task<Void, Never>?
    private var activeActionID: UUID?
    private var activeActionChat: TelegramChat?
    private let maxLogs = 20

    private let pollSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 35
        config.timeoutIntervalForResource = 45
        config.httpMaximumConnectionsPerHost = 2
        return URLSession(configuration: config)
    }()

    private let apiSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpMaximumConnectionsPerHost = 6
        return URLSession(configuration: config)
    }()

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

    func quickReplyButton(for message: SMSMessage, token: String, chatID: String) -> [String: String]? {
        guard message.direction == .incoming, !message.isPartial, let peer = SMSPDU.normalizedDestination(message.peer),
              activeGroups[token]?.allowsSMS(for: chatID) == true else { return nil }
        let chat = TelegramChat(token: token, chatID: chatID)
        let label = voWiFiManager?.smsStore.lineLabel(message.localLineID) ?? message.recipientDisplay
        let target = ReplyTarget(peer: peer, lineID: message.localLineID, lineLabel: label)
        let id = replyTargets.insert(target, for: chat)
        return Menu.button("回复 \(peer)", "rpl:\(id)")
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

        let chats = Set(desired.flatMap { group in group.allowedChatIDs.map { group.chat($0) } })
        let senders = Set(desired.flatMap { group in group.smsAllowedChatIDs.map { group.chat($0) } })
        drafts = drafts.filter { senders.contains($0.key.chat) && $0.value.expires > Date() }
        replyTargets.retain(senders)
        selections.retain(chats)
        if let activeChat = activeActionChat, !chats.contains(activeChat) {
            activeActionTask?.cancel()
            activeActionTask = nil
            activeActionID = nil
            activeActionChat = nil
        }

        for token in Array(activeGroups.keys) where desiredMap[token] == nil {
            pollTasks[token]?.cancel()
            pollTasks.removeValue(forKey: token)
            pollTaskIDs.removeValue(forKey: token)
            activeGroups.removeValue(forKey: token)
            tokenStatuses.removeValue(forKey: token)
            seededTokens.remove(token)
            menuTasks.removeValue(forKey: token)?.cancel()
            lastUpdateIDs.removeValue(forKey: token)
        }

        for group in desired {
            let changed = activeGroups[group.token] != group
            activeGroups[group.token] = group
            if changed {
                menuTasks[group.token]?.cancel()
                menuTasks[group.token] = Task { [weak self] in
                    var delay: UInt64 = 30
                    while !Task.isCancelled {
                        guard let self, self.activeGroups[group.token] == group else { return }
                        if await self.registerBotMenu(group: group) { return }
                        guard !Task.isCancelled else { return }
                        self.appendLog(command: "menu", result: "菜单同步失败，稍后重试")
                        try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                        delay = min(delay * 2, 1800)
                    }
                }
            }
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

        \(buildStatusBodyLines(extraFooterLine: "近 24h　收 <code>\(recentIn)</code> · 发 <code>\(recentOut)</code> · 重试 <code>\(retryCount)</code>"))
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
        let backoffSeconds: [UInt64] = [1, 2, 5]
        var transientErrorCount = 0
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
                let (data, response) = try await pollSession.data(for: req)
                guard !Task.isCancelled, pollTaskIDs[token] == taskID, activeGroups[token] != nil else { break }

                if let http = response as? HTTPURLResponse {
                    if http.statusCode == 409 {
                        tokenStatuses[token] = "冲突 (HTTP 409)：请勿多端共用 Token"
                        try? await Task.sleep(nanoseconds: 15_000_000_000)
                        continue
                    }
                    if http.statusCode == 429 {
                        let retryAfter = Self.extractRetryAfter(from: data) ?? 2
                        let delay = min(max(retryAfter, 1), 15)
                        tokenStatuses[token] = "限流 (HTTP 429)，\(Int(ceil(delay)))s 后重试"
                        try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                        continue
                    }
                    guard (200...299).contains(http.statusCode) else {
                        tokenStatuses[token] = "接口异常 (HTTP \(http.statusCode))"
                        let delay = backoffSeconds[min(transientErrorCount, backoffSeconds.count - 1)]
                        transientErrorCount += 1
                        try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                        continue
                    }
                }

                guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let ok = root["ok"] as? Bool, ok,
                      let updates = root["result"] as? [[String: Any]] else {
                    let delay = backoffSeconds[min(transientErrorCount, backoffSeconds.count - 1)]
                    transientErrorCount += 1
                    try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                    continue
                }

                transientErrorCount = 0
                tokenStatuses[token] = "在线监听中（\(group.allowedChatIDs.count) 个白名单）"

                if !isSeeded {
                    if let last = updates.last {
                        lastUpdateIDs[token] = extractUpdateID(last)
                    }
                    seededTokens.insert(token)
                    continue
                }

                for update in updates {
                    guard !Task.isCancelled, pollTaskIDs[token] == taskID, let latestGroup = activeGroups[token] else { return }
                    let uid = extractUpdateID(update)
                    guard uid > (lastUpdateIDs[token] ?? 0) else { continue }
                    lastUpdateIDs[token] = uid
                    await handleUpdate(update, group: latestGroup)
                }
            } catch {
                if Task.isCancelled || activeGroups[token] == nil { break }
                guard pollTaskIDs[token] == taskID else { break }
                tokenStatuses[token] = "网络重试中…"
                let delay = backoffSeconds[min(transientErrorCount, backoffSeconds.count - 1)]
                transientErrorCount += 1
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
            }
        }
    }

    // MARK: - Update Handling

    private func handleUpdate(_ update: [String: Any], group: MergedBotPollingGroup) async {
        drafts = drafts.filter { $0.value.expires > Date() }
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
            let toast = Self.callbackToast(for: data)
            let token = group.token
            Task { [weak self] in
                await self?.answerCallback(id: cbID, text: toast, token: token)
            }
            guard !Task.isCancelled, var latest = activeGroups[group.token],
                  latest.allowedChatIDs.contains(msgChatID) else { return }
            latest.senderID = fromID
            await handleCallback(data, group: latest, chatID: msgChatID, messageID: msgID)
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

        var request = group
        request.senderID = fromID
        await handleIncomingText(text, group: request, chatID: chatID)
    }

    private func handleCallback(_ data: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        let chat = group.chat(chatID)
        let owner = group.composer(chatID)
        let canSend = group.allowsSMS(for: chatID)
        switch data {
        case "cmd:menu", "cmd:status":
            if data == "cmd:menu" { drafts[owner] = nil }
            await upsertPanel(
                text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)),
                replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)),
                token: group.token,
                chatID: chatID,
                messageID: messageID
            )
            appendLog(command: data == "cmd:menu" ? "btn:menu" : "btn:status", result: "请求刷新首页")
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
        case "cmd:more":
            let count = usbReader?.slots.count ?? 0
            let rows = Menu.moreRows(slotCount: count)
            await upsertPanel(text: "<b>SimDeck</b>　/　更多\n\n<blockquote>设备与工具　·　\(patrolState.label)</blockquote>",
                              replyMarkup: Menu.keyboard(rows), token: chat.token, chatID: chatID, messageID: messageID)
        case "cmd:patrol", "patrol:start", "patrol:stop":
            await showPatrol(data, chat: chat, messageID: messageID)
        case "cmd:sms_start", "cmd:sms_help":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: nil, messageID: messageID)
        case let action where action.hasPrefix("sms:"):
            await handleDraftAction(action, group: group, chatID: chatID, messageID: messageID)
        case "cmd:connection", "cmd:vowifi_off":
            await showConnection(chat: chat, messageID: messageID)
        case "cmd:vowifi_on":
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runVoWiFiConnect(group: group, chatID: chatID, messageID: messageID)
            }
        case "cmd:vowifi_on_new":
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runVoWiFiConnect(group: group, chatID: chatID, messageID: nil)
            }
        case "cmd:noop": break
        default:
            let fields = data.split(separator: ":", maxSplits: 1)
            let verb = fields.first.map(String.init) ?? ""
            let id = fields.count == 2 ? String(fields[1]) : ""
            if verb == "listp", let page = Int(id) {
                await sendProfileList(token: chat.token, chatID: chatID, messageID: messageID, page: page)
            } else if verb == "rpl" {
                guard canSend, let target = replyTargets.lookup(id, for: chat) else {
                    await sendMessage(text: "此回复按钮已失效，请从收件箱重新选择。", replyMarkup: Menu.keyboard([[Menu.button("收件箱", "cmd:recent"), Menu.home]]), token: chat.token, chatID: chatID)
                    return
                }
                await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: target.peer, messageID: nil, source: target)
            } else if ["pick", "change", "connect", "disconnect"].contains(verb),
                      let selection = selections.lookup(id, for: chat, consume: verb != "pick"),
                      selection.snapshot == readerSnapshot,
                      (verb == "pick") != selection.confirmedOptions {
                await handleSelection(selection, verb: verb, group: group, chatID: chatID, messageID: messageID)
            } else {
                await upsertPanel(text: "卡片、连接或菜单已更新，请重新选择。", replyMarkup: mainMenuMarkup(allowSMS: canSend), token: chat.token, chatID: chatID, messageID: messageID)
            }
        }
    }

    private func handleIncomingText(_ input: String, group: MergedBotPollingGroup, chatID: String) async {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let owner = group.composer(chatID)
        // A keyboard label or slash command may be the literal body of an SMS.
        if case .body(let recipient) = drafts[owner]?.step, raw.lowercased() != "/cancel" {
            guard SMSPDU.canSubmit(to: recipient, text: input) else {
                await sendMessage(text: "请输入非空正文，最多 \(SMSPDU.maxSubmitParts) 段。", replyMarkup: cancelWizardMarkup(owner), token: group.token, chatID: chatID)
                return
            }
            await reviewDraft(owner, recipient: recipient, body: input, messageID: nil)
            return
        }

        // Retain shortcuts from older reply keyboards.
        switch raw {
        case "控制台", "📡 控制台", "📊 状态", "🔄 刷新状态", "☰ 菜单", "菜单", "状态":
            drafts[owner] = nil
            await sendMessage(text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)), replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            appendLog(command: "kb:menu", result: "打开控制台")
            return
        case "卡片", "切卡", "💳 切卡", "📇 卡槽/切卡":
            drafts[owner] = nil
            await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:list", result: "已回传卡列表")
            return
        case "开启 VoWiFi", "连接 VoWiFi", "🚀 拉起 VoWiFi", "📶 拉起 VoWiFi":
            drafts[owner] = nil
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runVoWiFiConnect(group: group, chatID: chatID)
            }
            return
        case "断开 VoWiFi", "🔌 断开 VoWiFi":
            drafts[owner] = nil
            await showConnection(chat: owner.chat, messageID: nil)
            return
        case "收件箱", "最近短信", "💬 最近短信":
            drafts[owner] = nil
            await sendRecentSMSPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "kb:recent", result: "查看最近短信")
            return
        case "写短信", "发短信", "📨 发短信", "📨 发送短信":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: nil, messageID: nil)
            return
        default:
            break
        }

        if raw.hasPrefix("/") {
            drafts[owner] = nil
            await handleCommand(String(input.drop(while: { $0.isWhitespace })), group: group, chatID: chatID)
            return
        }
        switch drafts[owner]?.step {
        case .recipient:
            guard let peer = SMSPDU.normalizedDestination(raw) else {
                await sendMessage(text: "请输入有效的手机号或运营商短码。", replyMarkup: cancelWizardMarkup(owner), token: group.token, chatID: chatID)
                return
            }
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: peer, messageID: nil)
        case .review:
            await sendMessage(text: "请使用上方按钮核对或修改短信。输入 /cancel 可取消。", replyMarkup: nil, token: group.token, chatID: chatID)
        default: break
        }
    }

    private func handleCommand(_ raw: String, group: MergedBotPollingGroup, chatID: String) async {
        let parts = raw.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard let first = parts.first else { return }
        let cmd = String(first).split(separator: "@").first.map(String.init)?.lowercased() ?? ""

        switch cmd {
        case "/start", "/menu":
            await sendMessage(text: buildMenuText(allowSMS: group.allowsSMS(for: chatID)), replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            appendLog(command: cmd, result: "已发送可视化面板")

        case "/keyboard":
            await sendMessage(text: "快捷键盘已开启，用 /hide 收起。", replyMarkup: persistentReplyKeyboardMarkup(), token: group.token, chatID: chatID)
        case "/hide":
            await sendMessage(text: "快捷键盘已收起，用 /menu 打开首页。", replyMarkup: ["remove_keyboard": true], token: group.token, chatID: chatID)
        case "/help":
            await sendHelpCardPanel(token: group.token, chatID: chatID, messageID: nil)
            appendLog(command: "/help", result: "已发送指令速查")

        case "/cancel":
            drafts[group.composer(chatID)] = nil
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
            let action: String
            switch arg {
            case "stop", "cancel": action = "patrol:stop"
            case "start", "": action = "patrol:start"
            default: action = "cmd:patrol"
            }
            await showPatrol(action, chat: group.chat(chatID), messageID: nil)

        case "/switch":
            guard parts.count >= 2, let idx = Int(parts[1]) else {
                await sendMessage(text: "用法：<code>/switch &lt;序号&gt; [on]</code>\n可先发送 <code>/list</code> 查看卡片序号。", replyMarkup: nil, token: group.token, chatID: chatID)
                return
            }
            let autoOn = parts.count >= 3 && ["on", "vowifi", "1", "true"].contains(String(parts[2]).lowercased())
            guard let reader = usbReader, idx > 0, idx <= reader.profiles.count else {
                await sendProfileList(token: group.token, chatID: chatID, messageID: nil)
                return
            }
            let action = DeviceAction.card(iccid: reader.profiles[idx - 1].iccid, page: (idx - 1) / Self.pageSize)
            let selection = DeviceSelection(snapshot: readerSnapshot, action: action)
            await handleSelection(selection, verb: autoOn ? "connect" : "change", group: group, chatID: chatID, messageID: nil)

        case "/vowifi":
            let arg = parts.count >= 2 ? String(parts[1]).lowercased() : "status"
            if arg == "on" || arg == "start" || arg == "1" {
                launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                    await self?.runVoWiFiConnect(group: group, chatID: chatID)
                }
            } else if arg == "off" || arg == "stop" || arg == "0" {
                await runVoWiFiDisconnect(group: group, chatID: chatID, messageID: nil)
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
        var lines = [
            "/menu　首页与状态", "/list　查看卡片", "/slots　查看卡槽", "/recent　最近 5 条短信",
            "/vowifi on 或 off　连接或断开", "/log　运行日志",
            "/patrol status　查看巡检", "/patrol　开始巡检", "/patrol stop　停止巡检"
        ]
        if activeGroups[token]?.allowsSMS(for: chatID) == true {
            lines += ["/sms　分步写短信", "/sms 号码 正文　直接发送", "/cancel　取消编辑"]
        }
        lines += ["/keyboard　显示快捷键盘", "/hide　收起快捷键盘"]
        let text = "<b>指令帮助</b>\n\n<blockquote>\(lines.joined(separator: "\n"))</blockquote>"
        await upsertPanel(text: text, replyMarkup: Menu.keyboard([[Menu.more, Menu.home]]), token: token, chatID: chatID, messageID: messageID)
    }

    private func startSMSWizard(group: MergedBotPollingGroup, chatID: String, prefilledRecipient: String?,
                                messageID: Int64?, source: ReplyTarget? = nil) async {
        let owner = group.composer(chatID)
        guard group.allowsSMS(for: chatID) else {
            drafts[owner] = nil
            await upsertPanel(text: "短信仅可查看。可在 SimDeck 的「转发与 TG 控制」中开启远程发信。",
                              replyMarkup: Menu.keyboard([[Menu.home]]), token: group.token, chatID: chatID, messageID: messageID)
            return
        }
        let peer = prefilledRecipient.flatMap(SMSPDU.normalizedDestination)
        let text: String
        if let peer {
            drafts[owner] = SMSDraft(step: .body(peer), source: source)
            let lines = lineDetails(source: source, line: onlineLine)
            text = """
            <b>\(source == nil ? "写短信" : "快捷回复")</b>  ·  正文

            <blockquote>收件人　<code>\(Self.escapeHTML(peer))</code>
            \(lines)</blockquote>
            直接输入正文，下一步核对。输入 /cancel 可取消。
            """
        } else {
            drafts[owner] = SMSDraft(step: .recipient, source: nil)
            text = "<b>写短信</b>  ·  收件人\n\n请输入有效的手机号或运营商短码。\n<i>输入 /cancel 可取消。</i>"
        }
        await upsertPanel(text: text, replyMarkup: cancelWizardMarkup(owner), token: group.token, chatID: chatID, messageID: messageID)
    }

    private var onlineLine: String? {
        voWiFiManager?.imsRegistration == nil ? nil : voWiFiManager?.currentSMSLineID
    }

    private func lineDetails(source: ReplyTarget?, line: String?) -> String {
        let current = line.map { voWiFiManager?.smsStore.lineLabel($0) ?? activeCardLabel } ?? "尚未连接"
        var lines = ["发信　\(Self.escapeHTML(Menu.compact(current)))"]
        if let source {
            let label = source.lineLabel.isEmpty ? "未知" : Menu.compact(source.lineLabel)
            lines.append("收信　\(Self.escapeHTML(label))")
            if source.lineID == nil { lines.append("⚠ 无法核对原收信线路") }
            else if line != nil && source.lineID != line { lines.append("⚠ 收信与发信线路不同") }
        }
        return lines.joined(separator: "\n")
    }

    private func reviewDraft(_ owner: Composer, recipient: String, body: String, messageID: Int64?, notice: String? = nil) async {
        guard let previous = drafts[owner] else { return }
        let chat = owner.chat
        let line = onlineLine
        let draft = SMSDraft(step: .review(recipient: recipient, text: body, line: line), source: previous.source)
        drafts[owner] = draft
        let id = draft.id
        let parts = SMSPDU.segmentMetrics(for: body).segments
        let changed = draft.source?.lineID != nil && draft.source?.lineID != line
        var rows: Menu.Rows = []
        if line != nil, !sendingChats.contains(chat), notice == nil {
            rows.append([Menu.button(changed ? "确认换线发送" : "确认发送", "sms:confirm:\(id)")])
        } else {
            rows.append([Menu.button("重新核对", "sms:review:\(id)")])
            if line == nil { rows.append([Menu.button("连接 VoWiFi", "cmd:vowifi_on_new")]) }
        }
        rows.append([Menu.button("修改正文", "sms:edit_body:\(id)"), Menu.button("取消", "sms:cancel:\(id)")])
        var text = """
        <b>核对短信</b>  ·  \(parts) 段

        收件人　<code>\(Self.escapeHTML(recipient))</code>
        \(lineDetails(source: draft.source, line: line))
        <blockquote>\(Self.escapeHTML(body))</blockquote>
        """
        if let notice { text += "\n\(Self.escapeHTML(notice))" }
        else if line == nil { text += "\n草稿已保留，请连接后重新核对。" }
        else if sendingChats.contains(chat) { text += "\n上一条短信仍在发送，请稍后重新核对。" }
        await upsertPanel(text: text, replyMarkup: Menu.keyboard(rows), token: chat.token, chatID: chat.chatID, messageID: messageID)
    }

    private func handleDraftAction(_ action: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        let owner = group.composer(chatID)
        let fields = action.split(separator: ":")
        guard group.allowsSMS(for: chatID), let draft = drafts[owner], draft.expires > Date(),
              fields.count == 3, fields[2] == draft.id else {
            // Never overwrite another participant's draft or a newer confirmation.
            await sendMessage(text: "此按钮已过期或属于其他人的草稿，请使用最新的短信面板。", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        if fields[1] == "cancel" {
            drafts[owner] = nil
            await upsertPanel(text: "<i>已取消编辑</i>\n\n" + buildMenuText(allowSMS: true), replyMarkup: mainMenuMarkup(allowSMS: true), token: group.token, chatID: chatID, messageID: messageID)
            return
        }
        guard case let .review(recipient, body, line) = draft.step else { return }
        switch fields[1] {
        case "edit_body":
            await startSMSWizard(group: group, chatID: chatID, prefilledRecipient: recipient, messageID: messageID, source: draft.source)
        case "review":
            await reviewDraft(owner, recipient: recipient, body: body, messageID: messageID)
        case "confirm":
            guard let line, line == onlineLine, !sendingChats.contains(owner.chat) else {
                await reviewDraft(owner, recipient: recipient, body: body, messageID: messageID, notice: "线路已变化或正在发信，草稿已保留，请重新核对。")
                return
            }
            await executeSendSMS(recipient: recipient, body: body, group: group, chatID: chatID, messageID: messageID, expectedLineID: line)
        default: break
        }
    }

    private func executeSendSMS(recipient: String, body: String, group: MergedBotPollingGroup, chatID: String,
                                messageID: Int64?, expectedLineID: String? = nil) async {
        let owner = group.composer(chatID)
        let chat = owner.chat
        guard group.allowsSMS(for: chatID), activeGroups[group.token]?.allowsSMS(for: chatID) == true else {
            await upsertPanel(text: "此会话未开启远程发信。", replyMarkup: mainMenuMarkup(allowSMS: false), token: group.token, chatID: chatID, messageID: messageID)
            return
        }
        guard SMSPDU.canSubmit(to: recipient, text: body) else {
            await sendMessage(text: "请检查号码和正文，最多 \(SMSPDU.maxSubmitParts) 段。", replyMarkup: nil, token: group.token, chatID: chatID)
            return
        }
        guard let manager = voWiFiManager, let line = onlineLine, expectedLineID == nil || expectedLineID == line,
              activeActionTask == nil, !ProfilePatrolScheduler.shared.isPatrolling,
              sendingChats.insert(chat).inserted else {
            let reason = "线路离线、忙碌或正在巡检，请稍后重试。"
            if expectedLineID != nil {
                await reviewDraft(owner, recipient: recipient, body: body, messageID: messageID, notice: reason)
            } else {
                await sendMessage(text: reason, replyMarkup: nil, token: group.token, chatID: chatID)
            }
            return
        }
        let pending = drafts.removeValue(forKey: owner)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.sendingChats.remove(chat) }
            guard self.activeGroups[group.token]?.allowsSMS(for: chatID) == true else { return }
            let result = await manager.sendSMS(to: recipient, text: body, expectedLineID: line)
            guard self.activeGroups[group.token]?.allowsSMS(for: chatID) == true else { return }
            // Only a locally rejected submission is safe to offer for review. A partial send may already have arrived.
            if !result.accepted, result.conversationID == nil, let pending, pending.expires > Date(), self.drafts[owner] == nil {
                self.drafts[owner] = pending
                await self.reviewDraft(owner, recipient: recipient, body: body, messageID: messageID, notice: result.status)
                return
            }
            await self.showSubmission(result, recipient: recipient, group: group, chatID: chatID, messageID: messageID)
        }
    }

    private func showSubmission(_ result: SMSSubmission, recipient: String, group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        let resultStatus = result.status
        let headerTitle = result.accepted ? "🟢 <b>SMSC 已接受短信</b>" : "⚪️ <b>短信未全部确认</b>"

        appendLog(command: "/sms", result: result.accepted ? "SMSC 已接受" : "短信未全部确认")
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
        let allowSMS = activeGroups[token]?.allowsSMS(for: chatID) == true
        var keyboard: Menu.Rows = []
        let unreadTag = unread > 0 ? " · 未读 \(unread)" : ""
        var blocks = ["<b>收件箱</b>  ·  <i>共 \(total) 条\(unreadTag)</i>", ""]
        if msgs.isEmpty { blocks.append("<i>暂无短信记录</i>") }
        var seen = Set<String>()
        var replyCount = 0
        for m in msgs {
            let dir = m.direction == .incoming ? "收" : "发"
            let time = m.timestamp.formatted(date: .omitted, time: .shortened)
            let label = voWiFiManager?.smsStore.lineLabel(m.localLineID) ?? m.recipientDisplay
            let lineTag = label.isEmpty ? "" : " · \(Self.escapeHTML(Menu.compact(label)))"
            let rawSnippet = m.body.count > 110 ? String(m.body.prefix(109)) + "…" : m.body
            blocks.append(
                "<b>\(dir)</b> · <code>\(Self.escapeHTML(m.peer))</code>  <i>\(time)\(lineTag)</i>\n<blockquote>\(Self.escapeHTML(rawSnippet))</blockquote>"
            )
            if allowSMS, m.direction == .incoming, replyCount < 2, seen.insert(m.conversationID).inserted,
               var button = quickReplyButton(for: m, token: token, chatID: chatID) {
                if !label.isEmpty { button["text"] = "回复 \(m.peer) · \(Menu.compact(label, limit: 10))" }
                keyboard.append([button])
                replyCount += 1
            }
        }
        if allowSMS { keyboard.append([Menu.button("写短信", "cmd:sms_start")]) }
        keyboard.append([Menu.home, Menu.refresh("cmd:recent")])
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
        let nav = Menu.keyboard([[Menu.more, Menu.refresh("cmd:log")]])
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

    private static let pageSize = 8

    private var readerSnapshot: ReaderSnapshot {
        ReaderSnapshot(target: usbReader?.downloadTarget, slot: usbReader?.connectedSlotName,
                       active: usbReader?.profiles.first(where: \.isEnabled)?.iccid ?? usbReader?.fallbackICCID,
                       slots: usbReader?.slots.map(\.name).sorted() ?? [], line: onlineLine,
                       connected: connectionActive)
    }

    private func selectionID(_ action: DeviceAction, chat: TelegramChat, confirmedOptions: Bool = false) -> String {
        selections.insert(DeviceSelection(snapshot: readerSnapshot, action: action, confirmedOptions: confirmedOptions), for: chat)
    }

    private func cardLabel(_ profile: EUICCProfile) -> String {
        let store = ProfileMetadataStore.shared
        let title = Menu.compact(store.displayTitle(for: profile), limit: 14)
        let flag = store.displayFlag(for: profile)
        return Menu.compact("\(flag) \(title) · \(profile.iccid.suffix(4))")
    }

    private var activeCardLabel: String {
        if usbReader?.profilesStale == true { return "卡片状态待刷新" }
        if let active = usbReader?.profiles.first(where: \.isEnabled) { return cardLabel(active) }
        if let id = usbReader?.usimIdentity { return "SIM · PLMN \(id.plmn)" }
        return "未启用卡片"
    }

    private func sendProfileList(token: String, chatID: String, messageID: Int64?, page: Int = 0) async {
        let chat = TelegramChat(token: token, chatID: chatID)
        let total = usbReader?.profiles.count ?? 0
        let pages = max(1, (total + Self.pageSize - 1) / Self.pageSize)
        let page = min(max(0, page), pages - 1)
        var text = "<b>卡片</b>  ·  共 \(total) 张\n\n"
        var rows: Menu.Rows = []
        if let reader = usbReader, reader.connectedSlotName != nil {
            if reader.profilesStale || (total > 0 && reader.downloadTarget == nil) {
                text += "请在 SimDeck 重新读取卡片和 EID。"
            } else if total == 0 {
                text += "当前读卡器没有可切换的 eSIM。"
            } else {
                let connected = connectionActive
                let hint = connected
                    ? "选择卡片查看切换选项"
                    : "点击当前卡直接连接 VoWiFi，点击其他卡直接切卡并连接"
                text += "<blockquote>当前使用　<b>\(Self.escapeHTML(activeCardLabel))</b></blockquote>\n<i>\(hint)</i>"
                let start = page * Self.pageSize
                for i in start..<min(total, start + Self.pageSize) {
                    let profile = reader.profiles[i]
                    let label = "\(profile.isEnabled ? "✓ " : "")\(i + 1)　\(cardLabel(profile))"
                    if connected {
                        let id = selectionID(.card(iccid: profile.iccid, page: page), chat: chat)
                        rows.append([Menu.button(label, "pick:\(id)")])
                    } else if profile.isEnabled {
                        rows.append([Menu.button(label, "cmd:vowifi_on")])
                    } else {
                        let id = selectionID(.card(iccid: profile.iccid, page: page), chat: chat, confirmedOptions: true)
                        rows.append([Menu.button(label, "connect:\(id)")])
                    }
                }
                if pages > 1 {
                    var nav: [Menu.Button] = []
                    if page > 0 { nav.append(Menu.button("‹ 上一页", "listp:\(page - 1)")) }
                    nav.append(Menu.button("\(page + 1) / \(pages)", "cmd:noop"))
                    if page + 1 < pages { nav.append(Menu.button("下一页 ›", "listp:\(page + 1)")) }
                    rows.append(nav)
                }
            }
        } else { text += "请连接 USB 读卡器。" }
        var footer = [Menu.home, Menu.refresh("listp:\(page)")]
        if (usbReader?.slots.count ?? 0) > 1 { footer.insert(Menu.button("卡槽", "cmd:slots"), at: 1) }
        rows.append(footer)
        await upsertPanel(text: text, replyMarkup: Menu.keyboard(rows), token: token, chatID: chatID, messageID: messageID)
    }

    private func sendSlotsPanel(token: String, chatID: String, messageID: Int64?) async {
        let chat = TelegramChat(token: token, chatID: chatID)
        var rows: Menu.Rows = []
        if let reader = usbReader {
            for slot in reader.slots {
                let current = slot.name == reader.connectedSlotName
                let name = Menu.compact(reader.displaySlotName(slot.name), limit: 14)
                let title = reader.slotSummaries[slot.name]?.activeProfileTitle ?? ""
                let label = (current ? "✓ " : "") + name + (title.isEmpty ? "" : " · " + Menu.compact(title, limit: 10))
                let callback = current ? "cmd:list" : "pick:" + selectionID(.slot(slot.name), chat: chat)
                rows.append([Menu.button(label, callback)])
            }
        }
        let text = "<b>读卡器卡槽</b>\n\n" + (rows.isEmpty ? "未检测到 USB 读卡器。" : "<i>选择卡槽查看切换选项</i>")
        rows.append([Menu.more, Menu.refresh("cmd:slots")])
        await upsertPanel(text: text, replyMarkup: Menu.keyboard(rows), token: token, chatID: chatID, messageID: messageID)
    }

    private func handleSelection(_ selection: DeviceSelection, verb: String, group: MergedBotPollingGroup,
                                 chatID: String, messageID: Int64?) async {
        let chat = group.chat(chatID)
        if case .disconnect = selection.action, verb == "disconnect" {
            await runVoWiFiDisconnect(group: group, chatID: chatID, messageID: messageID)
            return
        }
        guard let reader = usbReader, selection.snapshot == readerSnapshot else { return }
        let title: String
        let label: String
        let back: Menu.Button
        let isCard: Bool
        switch selection.action {
        case let .card(iccid, page):
            guard let profile = reader.profiles.first(where: { $0.iccid == iccid }), !profile.isEnabled else {
                if verb == "connect", reader.profiles.first(where: \.isEnabled)?.iccid == iccid {
                    launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                        guard let self, self.readerSnapshot == selection.snapshot else { return }
                        await self.runVoWiFiConnect(group: group, chatID: chatID, messageID: messageID)
                    }
                } else { await showConnection(chat: chat, messageID: messageID) }
                return
            }
            isCard = true
            title = "切换卡片"
            label = cardLabel(profile)
            back = Menu.button("‹ 卡片", "listp:\(page)")
        case .slot(let name):
            isCard = false
            title = "切换卡槽"
            label = Menu.compact(reader.displaySlotName(name))
            back = Menu.button("‹ 卡槽", "cmd:slots")
        case .disconnect: return
        }
        if verb == "pick" {
            var rows: Menu.Rows = []
            var note = "切换会中断当前连接。"
            if let reason = deviceBlockReason {
                note = reason
                if patrolState != .idle { rows.append([Menu.button("查看巡检", "cmd:patrol")]) }
            } else {
                var confirmation = selection
                confirmation.confirmedOptions = true
                let id = selections.insert(confirmation, for: chat)
                var options = [Menu.button(isCard ? "仅切卡" : "确认切换卡槽", "change:\(id)")]
                if isCard { options.append(Menu.button("切卡并连接", "connect:\(id)")) }
                rows.append(options)
            }
            rows.append([back, Menu.home])
            let text = """
            <b>\(title)</b>

            <blockquote>当前　\(Self.escapeHTML(activeCardLabel))
            目标　<b>\(Self.escapeHTML(label))</b></blockquote>
            <i>\(Self.escapeHTML(note))</i>
            """
            await upsertPanel(text: text, replyMarkup: Menu.keyboard(rows), token: chat.token, chatID: chatID, messageID: messageID)
        } else if verb == "change" || (verb == "connect" && isCard) {
            launchBackgroundAction(group: group, chatID: chatID) { [weak self] in
                await self?.runSwitch(selection, label: label, connect: verb == "connect", group: group, chatID: chatID, messageID: messageID)
            }
        }
    }

    private func launchBackgroundAction(group: MergedBotPollingGroup, chatID: String, _ work: @escaping @MainActor () async -> Void) {
        if activeActionTask != nil {
            Task {
                await sendMessage(text: "上一条任务仍在进行中，请稍后重试。", replyMarkup: mainMenuMarkup(allowSMS: group.allowsSMS(for: chatID)), token: group.token, chatID: chatID)
            }
            return
        }
        let myID = UUID()
        activeActionID = myID
        activeActionChat = group.chat(chatID)
        activeActionTask = Task { [weak self] in
            defer {
                if self?.activeActionID == myID {
                    self?.activeActionTask = nil
                    self?.activeActionID = nil
                    self?.activeActionChat = nil
                }
            }
            guard let self, self.isCurrent(group.chat(chatID)) else { return }
            await work()
        }
    }

    private func syncActiveCardPolicy() {
        guard let reader = usbReader, let manager = voWiFiManager else { return }
        let activeICCID = reader.profiles.first(where: \.isEnabled)?.iccid ?? reader.fallbackICCID
        manager.loadPolicy(iccid: activeICCID, identity: reader.usimIdentity)
        manager.loadCachedRealEPDGIP(for: reader.usimIdentity)
    }

    private func isCurrent(_ chat: TelegramChat) -> Bool {
        !Task.isCancelled && activeGroups[chat.token]?.allowedChatIDs.contains(chat.chatID) == true
    }

    private var deviceBlockReason: String? {
        guard let manager = voWiFiManager else { return "VoWiFi 服务尚未就绪。" }
        if manager.callState != .idle || manager.isCallActionInProgress { return "正在通话或拨号，请稍后再试。" }
        if !sendingChats.isEmpty { return "短信正在发送，请稍后再试。" }
        if patrolState != .idle { return "\(patrolState.label)，请先完成巡检或恢复主卡。" }
        if usbReader?.hasActiveCardOperation == true { return "读卡器正在操作，请稍后再试。" }
        return nil
    }

    private func showResult(_ message: String, chat: TelegramChat, messageID: Int64? = nil) async {
        guard isCurrent(chat) else { return }
        let canSend = activeGroups[chat.token]?.allowsSMS(for: chat.chatID) == true
        await upsertPanel(text: "<i>\(Self.escapeHTML(message))</i>\n\n" + buildMenuText(allowSMS: canSend),
                          replyMarkup: mainMenuMarkup(allowSMS: canSend), token: chat.token, chatID: chat.chatID, messageID: messageID)
    }

    private func runSwitch(_ selection: DeviceSelection, label: String, connect: Bool, group: MergedBotPollingGroup,
                           chatID: String, messageID: Int64?) async {
        let chat = group.chat(chatID)
        guard let reader = usbReader, let manager = voWiFiManager, isCurrent(chat) else { return }
        if let reason = deviceBlockReason {
            await showResult(reason, chat: chat, messageID: messageID)
            return
        }
        guard readerSnapshot == selection.snapshot, !reader.profilesStale else {
            await showResult("设备状态已变化，请重新选择。", chat: chat, messageID: messageID)
            return
        }

        let targetProfile: EUICCProfile?
        let targetSlotName: String?
        switch selection.action {
        case .card(let iccid, _):
            guard reader.downloadTarget != nil,
                  let target = reader.profiles.first(where: { $0.iccid == iccid }), !target.isEnabled else {
                await showResult("卡片列表已变化，请刷新后重试。", chat: chat, messageID: messageID)
                return
            }
            targetProfile = target
            targetSlotName = nil
        case .slot(let name):
            guard name != reader.connectedSlotName, reader.slots.contains(where: { $0.name == name }) else {
                await showResult("卡槽已变化，请重新选择。", chat: chat, messageID: messageID)
                return
            }
            targetProfile = nil
            targetSlotName = name
        case .disconnect:
            return
        }

        let progressText = connect
            ? "正在切换至 <b>\(Self.escapeHTML(label))</b> 并连接 VoWiFi…"
            : "正在切换至 <b>\(Self.escapeHTML(label))</b>…"
        let progressTask = Task<Int64?, Never> { [weak self] in
            guard let self else { return messageID }
            return await self.upsertPanel(
                text: progressText,
                replyMarkup: nil,
                token: chat.token,
                chatID: chatID,
                messageID: messageID
            ) ?? messageID
        }

        let succeeded: Bool
        if let target = targetProfile {
            if manager.isToggleOn { manager.stop() }
            let switched = await reader.setProfileEnabled(target, enabled: true, refreshNotifications: !connect)
            succeeded = switched && reader.profiles.first(where: \.isEnabled)?.iccid == target.iccid && !reader.profilesStale
        } else if let name = targetSlotName {
            if manager.isToggleOn { manager.stop() }
            await reader.switchToSlot(name)
            succeeded = reader.connectedSlotName == name && reader.lastError == nil
        } else {
            succeeded = false
        }

        syncActiveCardPolicy()
        guard isCurrent(chat) else {
            progressTask.cancel()
            _ = await progressTask.value
            return
        }
        appendLog(command: "/switch", result: succeeded ? "已切至 \(label)" : "切换失败")
        if !succeeded {
            progressTask.cancel()
            let resolvedMessageID = await progressTask.value ?? messageID
            await showResult(reader.lastError ?? "切换失败，请检查读卡器连接。", chat: chat, messageID: resolvedMessageID)
        } else if connect {
            await runVoWiFiConnect(group: group, chatID: chatID, messageID: messageID, existingProgressTask: progressTask)
        } else {
            progressTask.cancel()
            let resolvedMessageID = await progressTask.value ?? messageID
            await showResult("已切至 \(label)", chat: chat, messageID: resolvedMessageID)
        }
    }

    private func runVoWiFiConnect(
        group: MergedBotPollingGroup,
        chatID: String,
        messageID: Int64? = nil,
        existingProgressTask: Task<Int64?, Never>? = nil
    ) async {
        func cancelAndResolve(_ task: Task<Int64?, Never>?) async -> Int64? {
            task?.cancel()
            guard let task else { return messageID }
            return await task.value ?? messageID
        }

        let chat = group.chat(chatID)
        guard let reader = usbReader, let manager = voWiFiManager, isCurrent(chat) else {
            _ = await cancelAndResolve(existingProgressTask)
            return
        }
        guard let identity = reader.usimIdentity, !reader.profilesStale else {
            let resolvedMessageID = await cancelAndResolve(existingProgressTask)
            await showResult("请先重新读取有效的 USIM 卡片。", chat: chat, messageID: resolvedMessageID)
            return
        }
        if let reason = deviceBlockReason {
            let resolvedMessageID = await cancelAndResolve(existingProgressTask)
            await showResult(reason, chat: chat, messageID: resolvedMessageID)
            return
        }
        if manager.isAutoReconnecting {
            manager.stop()
        }
        guard !manager.isToggleOn, manager.imsRegistration == nil else {
            let resolvedMessageID = await cancelAndResolve(existingProgressTask)
            await showResult("已连接或正在连接，请查看当前状态。", chat: chat, messageID: resolvedMessageID)
            return
        }
        syncActiveCardPolicy()

        let currentCardLabel = activeCardLabel
        let progressTask = Task<Int64?, Never> { [weak self] in
            let existingID: Int64?
            if let existingProgressTask {
                existingID = await existingProgressTask.value
            } else {
                existingID = nil
            }
            let baseID = existingID ?? messageID
            guard let self, !Task.isCancelled else { return baseID }
            let text = existingProgressTask == nil
                ? "正在为 <b>\(Self.escapeHTML(currentCardLabel))</b> 连接 VoWiFi…"
                : "已切至 <b>\(Self.escapeHTML(currentCardLabel))</b>，正在连接 VoWiFi…"
            return await self.upsertPanel(
                text: text,
                replyMarkup: nil,
                token: chat.token,
                chatID: chatID,
                messageID: baseID
            ) ?? baseID
        }

        await manager.startHandshake(identity: identity) { rand, autn in
            try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
        }
        existingProgressTask?.cancel()
        progressTask.cancel()
        let resolvedMessageID = await progressTask.value ?? messageID
        guard isCurrent(chat) else { return }
        let ok = manager.imsRegistration != nil
        appendLog(command: "/vowifi on", result: ok ? "成功" : "失败")
        await showResult(ok ? "VoWiFi 已连接" : manager.statusSummary, chat: chat, messageID: resolvedMessageID)
    }

    private func runVoWiFiDisconnect(group: MergedBotPollingGroup, chatID: String, messageID: Int64?) async {
        let chat = group.chat(chatID)
        guard let manager = voWiFiManager, isCurrent(chat) else { return }
        if let reason = deviceBlockReason {
            await showResult(reason, chat: chat, messageID: messageID)
            return
        }
        activeActionTask?.cancel()
        activeActionTask = nil
        activeActionID = nil
        activeActionChat = nil
        if manager.isToggleOn || manager.imsRegistration != nil { manager.stop() }
        appendLog(command: "/vowifi off", result: "已断开")
        await showResult("VoWiFi 已断开", chat: chat, messageID: messageID)
    }

    // MARK: - Text & Keyboard Builders

    private func buildStatusBodyLines(extraFooterLine: String? = nil) -> String {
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
            let plmnPart = usbReader?.usimIdentity.map { "  ·  <code>PLMN \(Self.escapeHTML($0.plmn))</code>" } ?? ""
            cardLine = "\(Self.escapeHTML(flag)) <b>\(Self.escapeHTML(title))</b>\(plmnPart)"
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

        var detailRows: [String] = ["读卡器　\(readerVal)"]
        if let tunnelDetail {
            detailRows.append(tunnelDetail)
        }
        detailRows.append("短信箱　\(smsVal)")
        detailRows.append("巡检　　\(patrolState.label)")
        if let extraFooterLine {
            detailRows.append(extraFooterLine)
        }

        return """
        \(voLine)
        \(cardLine)

        <blockquote>\(detailRows.joined(separator: "\n"))</blockquote>
        """
    }

    private var patrolState: Menu.Patrol {
        let patrol = ProfilePatrolScheduler.shared
        return Menu.Patrol(running: patrol.isPatrolling, stopping: patrol.stopping,
                           restoring: patrol.restoring, pendingRestore: patrol.needsRestore)
    }

    private func showPatrol(_ action: String, chat: TelegramChat, messageID: Int64?) async {
        let patrol = ProfilePatrolScheduler.shared
        var feedback: String?
        if action == "patrol:start" {
            if patrolState != .idle { feedback = "巡检状态已变化，请查看当前进度。" }
            else if activeActionTask != nil || !sendingChats.isEmpty || voWiFiManager?.isCallActionInProgress == true {
                feedback = "设备正在执行其他任务，请稍后再试。"
            } else { feedback = patrol.startPatrol(trigger: "Telegram") }
        } else if action == "patrol:stop" {
            feedback = patrolState == .running ? patrol.stopPatrol() : "当前没有可停止的巡检。"
        }
        let state = patrolState
        var lines: [String] = []
        switch state {
        case .idle:
            let count = patrol.effectiveTargets(from: usbReader?.profiles ?? []).count
            lines = ["待检查 \(count) 张　·　每张 \(patrol.dwellSeconds) 秒",
                     patrol.restorePrimaryCard ? "结束后恢复原主卡" : "结束后保留最后一张卡"]
        case .pendingRestore:
            lines = ["请在 SimDeck 中恢复原主卡或保留当前卡。"]
        case .running, .stopping, .restoring:
            lines = ["进度 \(patrol.currentIndex) / \(patrol.totalCount)　·　已收 \(patrol.receivedCount) 条",
                     Menu.compact(patrol.currentStepText, limit: 60)]
            if state == .running { lines.append("预计剩余 \(patrol.estimatedSeconds) 秒") }
        }
        if let original = patrol.originalLine { lines.append("原主卡　\(original)") }
        var text = "<b>多卡巡检</b>  ·  \(state.label)\n\n<blockquote>\(Self.escapeHTML(lines.joined(separator: "\n")))</blockquote>"
        if let feedback {
            appendLog(command: action, result: feedback)
            text += "\n<i>\(Self.escapeHTML(feedback))</i>"
        }
        await upsertPanel(text: text, replyMarkup: Menu.keyboard(state.rows), token: chat.token, chatID: chat.chatID, messageID: messageID)
    }

    private var connectionActive: Bool {
        voWiFiManager?.isToggleOn == true || voWiFiManager?.imsRegistration != nil
    }

    private func showConnection(chat: TelegramChat, messageID: Int64?) async {
        var rows: Menu.Rows = []
        var text = buildStatusBodyLines()
        if let reason = deviceBlockReason {
            text += "\n<i>\(Self.escapeHTML(reason))</i>"
        } else if connectionActive {
            let confirm = DeviceSelection(snapshot: readerSnapshot, action: .disconnect, confirmedOptions: true)
            let id = selections.insert(confirm, for: chat)
            let label = voWiFiManager?.imsRegistration != nil ? "确认断开" : "中止连接"
            text += "\n<i>断开后该线路将无法收发短信。</i>"
            rows.append([Menu.button(label, "disconnect:\(id)")])
        } else {
            rows.append([Menu.button("确认连接", "cmd:vowifi_on")])
        }
        rows.append([Menu.home, Menu.refresh("cmd:connection")])
        await upsertPanel(text: text, replyMarkup: Menu.keyboard(rows), token: chat.token, chatID: chat.chatID, messageID: messageID)
    }

    private func buildMenuText(allowSMS: Bool) -> String {
        let status: (String, String)
        if voWiFiManager?.imsRegistration != nil { status = ("🟢 在线", "已连接") }
        else if voWiFiManager?.isAutoReconnecting == true { status = ("🟡 重连中", "自动重连中") }
        else if connectionActive { status = ("🟡 连接中", "连接中") }
        else { status = ("⚪ 离线", "未连接") }
        let slot = usbReader?.connectedSlotName.flatMap { usbReader?.displaySlotName($0) } ?? "未连接读卡器"
        let patrol = ProfilePatrolScheduler.shared
        let progress = patrolState == .running ? " \(patrol.currentIndex)/\(patrol.totalCount)" : ""
        return Menu.dashboard(status: status.0, card: activeCardLabel, connection: status.1, slot: slot,
                              unread: voWiFiManager?.smsStore.unreadCount ?? 0, patrol: patrolState.label + progress, allowSMS: allowSMS)
    }

    private func mainMenuMarkup(allowSMS: Bool) -> [String: Any] {
        Menu.keyboard(Menu.mainRows(cards: usbReader?.profiles.count ?? 0, unread: voWiFiManager?.smsStore.unreadCount ?? 0,
                                    connected: connectionActive, allowSMS: allowSMS))
    }

    private func cancelWizardMarkup(_ owner: Composer) -> [String: Any]? {
        guard let id = drafts[owner]?.id else { return nil }
        return Menu.keyboard([[Menu.button("取消并返回", "sms:cancel:\(id)")]])
    }

    private func persistentReplyKeyboardMarkup() -> [String: Any] {
        ["keyboard": [
            [["text": "控制台"], ["text": "开启 VoWiFi"]],
            [["text": "卡片"], ["text": "收件箱"]]
        ],
         "resize_keyboard": true, "is_persistent": true]
    }

    static func escapeHTML(_ text: String) -> String { Menu.escape(text) }

    private static func callbackToast(for data: String) -> String? {
        switch data {
        case "cmd:menu", "cmd:status": return "正在刷新…"
        case "cmd:list": return "加载卡片列表…"
        case "cmd:slots": return "加载卡槽…"
        case "cmd:recent": return "读取最近短信…"
        case "cmd:log": return "读取日志…"
        case "cmd:vowifi_on", "cmd:vowifi_on_new": return "正在连接 VoWiFi…"
        case "cmd:connection", "cmd:vowifi_off": return "正在读取连接状态…"
        case "cmd:patrol": return "正在读取巡检状态…"
        case "patrol:start": return "正在启动多卡巡检…"
        case "patrol:stop": return "正在停止巡检…"
        case let action where action.hasPrefix("sms:confirm:"): return "正在核对发送信息…"
        case let action where action.hasPrefix("sms:cancel:"): return "正在核对会话…"
        case let action where action.hasPrefix("pick:"): return "加载选项…"
        case let action where action.hasPrefix("change:"): return "正在切换…"
        case let action where action.hasPrefix("connect:"): return "正在切卡并连接…"
        case let action where action.hasPrefix("disconnect:"): return "正在断开 VoWiFi…"
        case let action where action.hasPrefix("listp:"): return "切换页面…"
        default:
            return nil
        }
    }

    // MARK: - Telegram HTTP Helpers

    private func registerBotMenu(group: MergedBotPollingGroup) async -> Bool {
        var commands = [
            ["command": "menu", "description": "SimDeck 首页"],
            ["command": "status", "description": "查看当前状态"],
            ["command": "list", "description": "卡片与切换"],
            ["command": "recent", "description": "最近 5 条短信"],
            ["command": "vowifi", "description": "连接状态 · on / off"],
            ["command": "slots", "description": "读卡器卡槽"],
            ["command": "patrol", "description": "开始巡检 · stop 停止"],
            ["command": "log", "description": "运行日志"],
            ["command": "help", "description": "指令帮助"]
        ]
        // A token's default command list is shared. Mixed-permission chats use their own inline buttons.
        if group.allowedChatIDs == group.smsAllowedChatIDs {
            commands.insert(["command": "sms", "description": "写短信"], at: 4)
            commands.append(["command": "cancel", "description": "取消编辑"])
        }
        guard await post("setMyCommands", token: group.token, payload: ["commands": commands]) == .delivered,
              !Task.isCancelled, activeGroups[group.token] == group else { return false }
        return await post("setChatMenuButton", token: group.token, payload: ["menu_button": ["type": "commands"]]) == .delivered
    }

    private func post(_ method: String, token: String, payload: [String: Any]) async -> TelegramDelivery {
        await postWithResult(method, token: token, payload: payload).delivery
    }

    private func postWithResult(_ method: String, token: String, payload: [String: Any]) async -> (delivery: TelegramDelivery, messageID: Int64?) {
        guard !Task.isCancelled, let url = URL(string: "https://api.telegram.org/bot\(token)/\(method)"),
              let body = try? JSONSerialization.data(withJSONObject: payload) else { return (.failed, nil) }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        for attempt in 0..<2 {
            guard !Task.isCancelled else { return (.failed, nil) }
            do {
                let (data, response) = try await apiSession.data(for: req)
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                if code == 429, attempt == 0 {
                    let retryAfter = Self.extractRetryAfter(from: data) ?? 1
                    let delay = min(max(retryAfter, 1), 5)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    continue
                }
                let delivery = TelegramDelivery.result(
                    status: code,
                    data: data,
                    editing: method == "editMessageText",
                    html: payload["parse_mode"] != nil
                )
                let msgID = delivery == .delivered ? Self.extractMessageID(from: data) : nil
                return (delivery, msgID)
            } catch {
                return (.failed, nil)
            }
        }
        return (.failed, nil)
    }

    private static func extractRetryAfter(from data: Data) -> TimeInterval? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let params = json["parameters"] as? [String: Any] else { return nil }
        if let sec = params["retry_after"] as? Double { return sec }
        if let sec = params["retry_after"] as? Int { return TimeInterval(sec) }
        if let num = params["retry_after"] as? NSNumber { return num.doubleValue }
        return nil
    }

    private static func extractMessageID(from data: Data) -> Int64? {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let result = json["result"] as? [String: Any] else { return nil }
        if let id = result["message_id"] as? Int64 { return id }
        if let id = result["message_id"] as? Int { return Int64(id) }
        if let num = result["message_id"] as? NSNumber { return num.int64Value }
        return nil
    }

    @discardableResult
    private func upsertPanel(text: String, replyMarkup: [String: Any]?, token: String, chatID: String, messageID: Int64?) async -> Int64? {
        var payload: [String: Any] = ["chat_id": chatID, "text": text, "parse_mode": "HTML", "disable_web_page_preview": true]
        if let replyMarkup { payload["reply_markup"] = replyMarkup }
        if let messageID { payload["message_id"] = messageID }
        let method = messageID == nil ? "sendMessage" : "editMessageText"
        var response = await postWithResult(method, token: token, payload: payload)
        if response.delivery == .retryPlain {
            payload["parse_mode"] = nil
            payload["text"] = truncateForTG(Self.stripHTMLTags(text))
            response = await postWithResult(method, token: token, payload: payload)
        }
        if response.delivery == .replaceMissing, messageID != nil {
            return await sendMessage(text: text, replyMarkup: replyMarkup, token: token, chatID: chatID)
        } else if response.delivery != .delivered, !Task.isCancelled {
            appendLog(command: method, result: "Telegram 未确认消息，请检查连接后刷新")
        }
        return response.messageID ?? messageID
    }

    @discardableResult
    private func sendMessage(text: String, replyMarkup: [String: Any]?, token: String, chatID: String) async -> Int64? {
        await upsertPanel(text: text, replyMarkup: replyMarkup, token: token, chatID: chatID, messageID: nil)
    }

    private static func stripHTMLTags(_ html: String) -> String {
        html
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    private func answerCallback(id: String, text: String? = nil, token: String) async {
        guard !id.isEmpty else { return }
        var payload: [String: Any] = ["callback_query_id": id]
        if let text, !text.isEmpty { payload["text"] = text }
        _ = await post("answerCallbackQuery", token: token, payload: payload)
    }

    private func truncateForTG(_ text: String) -> String {
        guard text.utf16.count > 3900 else { return text }
        return String(decoding: text.utf16.prefix(3890), as: UTF16.self) + "\n…（已截断）"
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
