import Foundation
import SwiftUI

struct SMSAutomationRule: Identifiable, Codable, Equatable {
    enum ActionType: String, Codable, CaseIterable, Identifiable {
        case routeToBots = "定向转发到指定 Bot"
        case muteForward = "静音屏蔽转发"
        case customWebhook = "推送到自定义 Webhook"
        case autoReply = "自动回复短信"

        var id: String { rawValue }
    }

    let id: UUID
    var name: String
    var isEnabled: Bool
    var senderPattern: String
    var bodyPattern: String
    var useRegex: Bool
    /// Optional PLMN or phone number substring filter (empty matches all lines).
    var lineFilter: String
    var actionType: ActionType
    var targetBotIDs: [UUID]
    var autoReplyText: String
    var markAsRead: Bool

    init(
        id: UUID = UUID(),
        name: String,
        isEnabled: Bool = true,
        senderPattern: String = "",
        bodyPattern: String = "",
        useRegex: Bool = false,
        lineFilter: String = "",
        actionType: ActionType = .muteForward,
        targetBotIDs: [UUID] = [],
        autoReplyText: String = "",
        markAsRead: Bool = false
    ) {
        self.id = id
        self.name = name
        self.isEnabled = isEnabled
        self.senderPattern = senderPattern
        self.bodyPattern = bodyPattern
        self.useRegex = useRegex
        self.lineFilter = lineFilter
        self.actionType = actionType
        self.targetBotIDs = targetBotIDs
        self.autoReplyText = autoReplyText
        self.markAsRead = markAsRead
    }

    func matches(_ message: SMSMessage) -> Bool {
        guard isEnabled else { return false }
        let sp = senderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let bp = bodyPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let lf = lineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        // Require at least one condition to prevent accidental match-all rules
        guard !sp.isEmpty || !bp.isEmpty || !lf.isEmpty else { return false }

        if !lf.isEmpty {
            let lineText = "\(message.plmn) \(message.recipient)"
            if !lineText.localizedCaseInsensitiveContains(lf) {
                return false
            }
        }
        if !sp.isEmpty && !Self.matchField(message.peer, pattern: sp, useRegex: useRegex) {
            return false
        }
        if !bp.isEmpty && !Self.matchField(message.body, pattern: bp, useRegex: useRegex) {
            return false
        }
        return true
    }

    private static func matchField(_ text: String, pattern: String, useRegex: Bool) -> Bool {
        if useRegex {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                return false
            }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            return regex.firstMatch(in: text, options: [], range: range) != nil
        }
        // Support comma/pipe-separated keywords for convenience
        let tokens = pattern
            .components(separatedBy: CharacterSet(charactersIn: "|,，"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if tokens.isEmpty { return false }
        return tokens.contains { text.localizedCaseInsensitiveContains($0) }
    }
}

struct SMSRuleEvaluation {
    let matchedRules: [SMSAutomationRule]
    let suppressDefaultForward: Bool
    let restrictedBotIDs: Set<UUID>?
    let markAsRead: Bool
    let customWebhookRuleIDs: [UUID]
    let autoReplyText: String?
}

@MainActor
final class SMSRuleEngine: ObservableObject {
    static let shared = SMSRuleEngine()

    @Published private(set) var rules: [SMSAutomationRule] = []

    private let defaults: UserDefaults
    private let storageKey = "simdeck.sms_rules.v1"
    private let keychain = KeychainStore(service: "com.example.simdeck.smsrules")
    private var lastAutoReplyByPeer: [String: Date] = [:]
    private weak var voWiFiManager: VoWiFiManager?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([SMSAutomationRule].self, from: data) {
            rules = decoded
        }
    }

    func attach(voWiFiManager: VoWiFiManager) {
        self.voWiFiManager = voWiFiManager
    }

    func webhookURL(for ruleID: UUID) -> String {
        keychain.get(for: "rule.webhook.\(ruleID.uuidString)") ?? ""
    }

    func setWebhookURL(_ url: String, for ruleID: UUID) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = "rule.webhook.\(ruleID.uuidString)"
        if trimmed.isEmpty {
            keychain.delete(for: key)
        } else {
            keychain.set(trimmed, for: key)
        }
    }

    func add(_ rule: SMSAutomationRule, webhookURL: String = "") {
        rules.append(rule)
        if rule.actionType == .customWebhook {
            setWebhookURL(webhookURL, for: rule.id)
        }
        save()
    }

    func update(_ rule: SMSAutomationRule, webhookURL: String = "") {
        guard let idx = rules.firstIndex(where: { $0.id == rule.id }) else { return }
        rules[idx] = rule
        if rule.actionType == .customWebhook {
            setWebhookURL(webhookURL, for: rule.id)
        }
        save()
    }

    func toggle(id: UUID) {
        guard let idx = rules.firstIndex(where: { $0.id == id }) else { return }
        rules[idx].isEnabled.toggle()
        save()
    }

    func delete(id: UUID) {
        rules.removeAll { $0.id == id }
        keychain.delete(for: "rule.webhook.\(id.uuidString)")
        save()
    }

    func pruneDeletedBotID(_ botID: UUID) {
        var changed = false
        for idx in rules.indices {
            let before = rules[idx].targetBotIDs.count
            rules[idx].targetBotIDs.removeAll { $0 == botID }
            if rules[idx].targetBotIDs.count != before {
                changed = true
            }
        }
        if changed {
            save()
        }
    }

    func evaluate(message: SMSMessage) -> SMSRuleEvaluation {
        let matched = rules.filter { $0.matches(message) }
        guard !matched.isEmpty else {
            return SMSRuleEvaluation(
                matchedRules: [],
                suppressDefaultForward: false,
                restrictedBotIDs: nil,
                markAsRead: false,
                customWebhookRuleIDs: [],
                autoReplyText: nil
            )
        }

        var suppressDefault = false
        var restrictedBots: Set<UUID>? = nil
        var shouldMarkRead = false
        var webhookIDs: [UUID] = []
        var replyText: String? = nil

        for rule in matched {
            if rule.markAsRead { shouldMarkRead = true }
            switch rule.actionType {
            case .muteForward:
                suppressDefault = true
            case .routeToBots:
                // An empty set blocks delivery. Only nil allows the default channels.
                restrictedBots = (restrictedBots ?? []).union(rule.targetBotIDs)
            case .customWebhook:
                webhookIDs.append(rule.id)
            case .autoReply:
                let t = rule.autoReplyText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty && replyText == nil {
                    replyText = rule.autoReplyText
                }
            }
        }

        return SMSRuleEvaluation(
            matchedRules: matched,
            suppressDefaultForward: suppressDefault,
            restrictedBotIDs: restrictedBots,
            markAsRead: shouldMarkRead,
            customWebhookRuleIDs: webhookIDs,
            autoReplyText: replyText
        )
    }

    /// Executes side-effect actions (auto-reply with 60s anti-loop cooldown & custom webhooks).
    func executeSideEffects(for message: SMSMessage, eval: SMSRuleEvaluation) async {
        if eval.markAsRead {
            voWiFiManager?.smsStore.markRead(id: message.id)
        }

        for ruleID in eval.customWebhookRuleIDs {
            let urlStr = webhookURL(for: ruleID)
            guard let url = URL(string: urlStr),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http" else { continue }
            await sendAdaptiveWebhook(url: url, message: message)
        }

        if let reply = eval.autoReplyText,
           let lineID = message.localLineID,
           let voWiFiManager, voWiFiManager.currentSMSLineID == lineID,
           SMSPDU.isValidDestination(message.peer) {
            let now = Date()
            if let last = lastAutoReplyByPeer[message.conversationID], now.timeIntervalSince(last) < 60 {
                return
            }
            lastAutoReplyByPeer[message.conversationID] = now
            await voWiFiManager.sendSMS(to: message.peer, text: reply, expectedLineID: lineID)
        }
    }

    private func sendAdaptiveWebhook(url: URL, message: SMSMessage) async {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 12
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")

        let host = (url.host ?? "").lowercased()
        let lineTag = message.recipientDisplay.isEmpty ? "" : " [\(message.recipientDisplay)]"
        let fullText = "SimDeck 短信 · \(message.peer)\(lineTag)\n\n\(message.body)"
        let payload: [String: Any]
        if host.contains("feishu.cn") || host.contains("larksuite.com") {
            payload = ["msg_type": "text", "content": ["text": fullText]]
        } else if host.contains("dingtalk.com") || host.contains("weixin.qq.com") {
            payload = ["msgtype": "text", "text": ["content": fullText]]
        } else {
            payload = [
                "source": "SimDeck",
                "rule_webhook": true,
                "peer": message.peer,
                "body": message.body,
                "plmn": message.plmn,
                "recipient": message.recipient,
                "timestamp": ISO8601DateFormatter().string(from: message.timestamp)
            ]
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        _ = try? await URLSession.shared.data(for: req)
    }

    private func save() {
        if let data = try? JSONEncoder().encode(rules) {
            defaults.set(data, forKey: storageKey)
        }
    }
}

struct SMSRuleManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var engine = SMSRuleEngine.shared
    @State private var showingAddRule = false
    @State private var editingRule: SMSAutomationRule?
    @State private var testSender = ""
    @State private var testBody = ""
    @State private var testPLMN = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if engine.rules.isEmpty {
                        Text("暂无规则。可添加按发件人/关键词屏蔽广告短信、定向分流给指定 Telegram Bot、推送飞书/钉钉或自动回复。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(engine.rules) { rule in
                            HStack(spacing: 10) {
                                Button {
                                    editingRule = rule
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(spacing: 6) {
                                            Text(rule.name)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            SimDeckStatusPill(
                                                title: rule.actionType.rawValue,
                                                color: rule.actionType == .muteForward ? .orange : .blue
                                            )
                                        }
                                        if rule.actionType == .routeToBots && rule.targetBotIDs.isEmpty {
                                            Label("目标 Bot 已失效，已阻止默认转发，请重新配置", systemImage: "exclamationmark.triangle")
                                                .font(.caption).foregroundStyle(.orange)
                                        }
                                        Text(ruleConditionSummary(rule))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                .buttonStyle(.plain)
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { rule.isEnabled },
                                    set: { _ in engine.toggle(id: rule.id) }
                                ))
                                .labelsHidden()
                            }
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    engine.delete(id: rule.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                        }
                    }

                    Button {
                        showingAddRule = true
                    } label: {
                        Label("新建自动化规则", systemImage: "plus.circle.fill")
                    }
                } header: {
                    Text("规则列表 (\(engine.rules.count))")
                } footer: {
                    Text("关键词支持用 | 或逗号分隔多个条件；自动回复内置 60 秒同号码冷却以防死循环。")
                }

                Section("规则测试沙盒") {
                    TextField("模拟发件人（如 HSBC / +447700）", text: $testSender)
                    TextField("模拟短信内容", text: $testBody)
                    TextField("模拟 PLMN / 接收号（可选）", text: $testPLMN)
                    let sample = SMSMessage(
                        peer: testSender,
                        body: testBody,
                        direction: .incoming,
                        status: "测试",
                        plmn: testPLMN,
                        recipient: testPLMN
                    )
                    let eval = engine.evaluate(message: sample)
                    if testSender.isEmpty && testBody.isEmpty {
                        Text("输入模拟内容后将实时显示命中的规则与动作。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if eval.matchedRules.isEmpty {
                        Text("未命中任何规则 → 将按默认转发设置全渠道转发。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("命中规则：\(eval.matchedRules.map(\.name).joined(separator: "、"))")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                            if eval.suppressDefaultForward {
                                Text("• 静音屏蔽默认转发")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                            if let bots = eval.restrictedBotIDs {
                                Text("• 仅定向转发到 \(bots.count) 个指定 Bot")
                                    .font(.caption2)
                            }
                            if !eval.customWebhookRuleIDs.isEmpty {
                                Text("• 触发 \(eval.customWebhookRuleIDs.count) 个自定义 Webhook")
                                    .font(.caption2)
                            }
                            if let reply = eval.autoReplyText {
                                Text("• 自动回复：\(reply)")
                                    .font(.caption2)
                            }
                            if eval.markAsRead {
                                Text("• 自动标记为已读")
                                    .font(.caption2)
                            }
                        }
                    }
                }
            }
            .navigationTitle("短信自动化规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(isPresented: $showingAddRule) {
                SMSRuleEditorSheet(existing: nil)
            }
            .sheet(item: $editingRule) { rule in
                SMSRuleEditorSheet(existing: rule)
            }
        }
    }

    private func ruleConditionSummary(_ r: SMSAutomationRule) -> String {
        var parts: [String] = []
        if !r.senderPattern.isEmpty { parts.append("发件人:\(r.senderPattern)") }
        if !r.bodyPattern.isEmpty { parts.append("正文:\(r.bodyPattern)") }
        if !r.lineFilter.isEmpty { parts.append("线路:\(r.lineFilter)") }
        if r.useRegex { parts.append("正则") }
        return parts.joined(separator: " · ")
    }
}

private struct SMSRuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let existing: SMSAutomationRule?
    @ObservedObject private var engine = SMSRuleEngine.shared
    @ObservedObject private var forwarder = SMSForwarder.shared

    @State private var name = ""
    @State private var senderPattern = ""
    @State private var bodyPattern = ""
    @State private var lineFilter = ""
    @State private var useRegex = false
    @State private var actionType: SMSAutomationRule.ActionType = .muteForward
    @State private var selectedBotIDs: Set<UUID> = []
    @State private var webhookURL = ""
    @State private var autoReplyText = ""
    @State private var markAsRead = false

    private var validSelectedBotIDs: Set<UUID> {
        let existingIDs = Set(forwarder.telegramBots.map(\.id))
        return selectedBotIDs.intersection(existingIDs)
    }

    private func hasNonEmptyKeywordTokens(_ pattern: String) -> Bool {
        pattern
            .components(separatedBy: CharacterSet(charactersIn: "|,，"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .contains { !$0.isEmpty }
    }

    private var validationError: String? {
        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "请填写规则名称"
        }
        let sp = senderPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let bp = bodyPattern.trimmingCharacters(in: .whitespacesAndNewlines)
        let lf = lineFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if sp.isEmpty && bp.isEmpty && lf.isEmpty {
            return "请至少填写一项触发条件"
        }
        if useRegex {
            if !sp.isEmpty && (try? NSRegularExpression(pattern: sp)) == nil {
                return "发件人正则表达式语法无效"
            }
            if !bp.isEmpty && (try? NSRegularExpression(pattern: bp)) == nil {
                return "正文正则表达式语法无效"
            }
        } else {
            if !sp.isEmpty && !hasNonEmptyKeywordTokens(sp) {
                return "发件人关键词不能仅包含分隔符"
            }
            if !bp.isEmpty && !hasNonEmptyKeywordTokens(bp) {
                return "正文关键词不能仅包含分隔符"
            }
        }
        switch actionType {
        case .routeToBots:
            if validSelectedBotIDs.isEmpty {
                return "请至少选择一个定向转发的 Telegram Bot"
            }
        case .customWebhook:
            let trimmed = webhookURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  (scheme == "http" || scheme == "https"),
                  !(url.host ?? "").isEmpty else {
                return "请填写有效的 http/https Webhook 地址"
            }
        case .autoReply:
            if autoReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "请填写自动回复内容"
            }
        case .muteForward:
            break
        }
        return nil
    }

    private var canSave: Bool {
        validationError == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("基础信息") {
                    TextField("规则名称（如：屏蔽运营商广告 / 银行分流）", text: $name)
                }

                Section {
                    TextField("发件人包含（多关键词用 | 分隔）", text: $senderPattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("正文包含（多关键词用 | 分隔）", text: $bodyPattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("限定卡线路 PLMN 或本机号（可选）", text: $lineFilter)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("使用正则表达式匹配", isOn: $useRegex)
                } header: {
                    Text("触发条件（至少填一项）")
                }

                Section("执行动作") {
                    Picker("动作类型", selection: $actionType) {
                        ForEach(SMSAutomationRule.ActionType.allCases) { act in
                            Text(act.rawValue).tag(act)
                        }
                    }

                    switch actionType {
                    case .routeToBots:
                        if forwarder.telegramBots.isEmpty {
                            Text("请先在短信转发设置中添加至少一个 Telegram Bot。")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(forwarder.telegramBots) { bot in
                                Button {
                                    if selectedBotIDs.contains(bot.id) {
                                        selectedBotIDs.remove(bot.id)
                                    } else {
                                        selectedBotIDs.insert(bot.id)
                                    }
                                } label: {
                                    HStack {
                                        Image(systemName: selectedBotIDs.contains(bot.id) ? "checkmark.circle.fill" : "circle")
                                            .foregroundStyle(selectedBotIDs.contains(bot.id) ? Color.accentColor : .secondary)
                                        Text(bot.displayName).foregroundStyle(.primary)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    case .customWebhook:
                        SecureField("Webhook URL（自动适配飞书/钉钉/企微/通用）", text: $webhookURL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                    case .autoReply:
                        TextField("自动回复内容（如 YES）", text: $autoReplyText)
                    case .muteForward:
                        Text("命中后将跳过 Bark / Telegram / 默认 Webhook 转发。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    Toggle("命中后自动标为已读", isOn: $markAsRead)
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新建规则" : "编辑规则")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                if let r = existing {
                    name = r.name
                    senderPattern = r.senderPattern
                    bodyPattern = r.bodyPattern
                    lineFilter = r.lineFilter
                    useRegex = r.useRegex
                    actionType = r.actionType
                    let existingIDs = Set(forwarder.telegramBots.map(\.id))
                    selectedBotIDs = Set(r.targetBotIDs).intersection(existingIDs)
                    autoReplyText = r.autoReplyText
                    markAsRead = r.markAsRead
                    webhookURL = engine.webhookURL(for: r.id)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let rule = SMSAutomationRule(
                            id: existing?.id ?? UUID(),
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            isEnabled: existing?.isEnabled ?? true,
                            senderPattern: senderPattern.trimmingCharacters(in: .whitespacesAndNewlines),
                            bodyPattern: bodyPattern.trimmingCharacters(in: .whitespacesAndNewlines),
                            useRegex: useRegex,
                            lineFilter: lineFilter.trimmingCharacters(in: .whitespacesAndNewlines),
                            actionType: actionType,
                            targetBotIDs: Array(validSelectedBotIDs),
                            autoReplyText: autoReplyText,
                            markAsRead: markAsRead
                        )
                        if existing == nil {
                            engine.add(rule, webhookURL: webhookURL)
                        } else {
                            engine.update(rule, webhookURL: webhookURL)
                        }
                        dismiss()
                    }
                    .disabled(!canSave)
                }
            }
        }
    }
}
