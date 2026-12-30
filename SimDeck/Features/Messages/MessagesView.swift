import SwiftUI

struct MessagesView: View {
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject var smsStore: SMSStore
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var forwarder = SMSForwarder.shared
    @ObservedObject private var botController = TelegramBotController.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var contacts = ContactLookupStore.shared
    @ObservedObject private var templateStore = SMSTemplateStore.shared

    @State private var searchText = ""
    @State private var showingCompose = false
    @State private var showingForwardSheet = false
    @State private var showingTemplates = false
    @State private var recipient = ""
    @State private var draftText = ""
    @State private var composeKey = "compose"
    @State private var quickReplyConv: SMSConversation?
    @State private var quickReplyText = ""
    @State private var showingClearAllConfirm = false
    @State private var sending = false
    @State private var sendError: String?
    @State private var confirmedLine: String?

    private var isVoWiFiReady: Bool { voWiFiManager.currentSMSLineID != nil }

    private var filteredConversations: [SMSConversation] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return smsStore.conversations }
        return smsStore.conversations.filter { conv in
            conv.peer.localizedCaseInsensitiveContains(q) ||
            conv.recipient.localizedCaseInsensitiveContains(q) ||
            conv.messages.contains { $0.body.localizedCaseInsensitiveContains(q) } ||
            metadataStore.lineBadge(forPhoneNumber: conv.recipient, plmn: conv.plmn, fallbackDisplay: conv.recipientDisplay)
                .localizedCaseInsensitiveContains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        SimDeckIconBadge(
                            systemImage: isVoWiFiReady ? "message.badge.waveform.fill" : "message.fill",
                            colors: isVoWiFiReady ? [.green, .mint] : [.gray, .secondary],
                            size: 38
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(isVoWiFiReady ? "VoWiFi 短信在线" : "VoWiFi 未连接")
                                    .font(.subheadline.weight(.semibold))
                                SimDeckStatusPill(
                                    title: isVoWiFiReady ? "可收发" : "离线",
                                    color: isVoWiFiReady ? .green : .secondary
                                )
                            }
                            let displaySelfPhone = privacyManager.isPrivacyMaskEnabled
                                ? CountryCardTheme.maskPhoneNumber(voWiFiManager.currentPhoneNumber)
                                : voWiFiManager.currentPhoneNumber
                            Text(isVoWiFiReady
                                 ? (voWiFiManager.currentPhoneNumber.isEmpty
                                    ? "已开启 \(max(10, voWiFiManager.keepaliveSeconds))s 保活与 SMS over IP 监听"
                                    : "当前监听：\(displaySelfPhone)（\(max(10, voWiFiManager.keepaliveSeconds))s 保活）")
                                 : "请先在「读卡器」页开启 Wi-Fi 通话开关")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section {
                    if filteredConversations.isEmpty {
                        ContentUnavailableView(
                            searchText.isEmpty ? "暂无短信" : "无匹配短信",
                            systemImage: searchText.isEmpty ? "message" : "magnifyingglass",
                            description: Text(searchText.isEmpty
                                ? "开启 Wi-Fi 通话后，收到的 SMS over IP 短信会自动显示在这里；点击右上角可发送新短信。"
                                : "尝试换个号码或关键词搜索。")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(filteredConversations) { conv in
                            conversationRow(for: conv)
                        }
                    }
                } header: {
                    HStack {
                        Text("会话 (\(filteredConversations.count))")
                        Spacer()
                        if contacts.authorizationStatus == .notDetermined {
                            Button("匹配通讯录姓名") {
                                Task { await contacts.requestAccessAndLoad() }
                            }
                            .font(.caption2.weight(.semibold))
                            .textCase(nil)
                        }
                    }
                }
            }
            .navigationTitle("信息")
            .searchable(text: $searchText, prompt: "搜索号码、内容或运营商标记")
            .onAppear { consumePendingRecipient() }
            .onChange(of: container.pendingSMSRecipient) { _, _ in
                consumePendingRecipient()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !smsStore.messages.isEmpty {
                        Menu("管理") {
                            Button("全部已读") { smsStore.markAllRead() }
                                .disabled(smsStore.unreadIDs.isEmpty)
                            Button("清空", role: .destructive) { showingClearAllConfirm = true }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 14) {
                        Button {
                            showingForwardSheet = true
                        } label: {
                            Image(systemName: (forwarder.activeChannelCount > 0 || botController.isPolling) ? "arrow.turn.up.forward.iphone" : "paperplane")
                                .foregroundStyle((forwarder.activeChannelCount > 0 || botController.isPolling) ? Color.green : Color.accentColor)
                        }
                        .accessibilityLabel("短信自动转发")

                        Button {
                            composeKey = "compose"
                            recipient = smsStore.draft("compose.to")
                            draftText = smsStore.draft("compose.body")
                            showingCompose = true
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                    }
                }
            }
            .confirmationDialog(
                "确定清空全部短信记录吗？",
                isPresented: $showingClearAllConfirm,
                titleVisibility: .visible
            ) {
                Button("清空全部短信（\(smsStore.messages.count) 条）", role: .destructive) {
                    smsStore.clear()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("清空后本地短信记录无法恢复，建议先在「卡片 → 备份与恢复」中备份。")
            }
            .sheet(isPresented: $showingForwardSheet) {
                SMSForwardSettingsSheet()
            }
            .sheet(isPresented: $showingTemplates) {
                SMSTemplateManagerSheet()
            }
            .sheet(item: $quickReplyConv) { conv in
                quickReplySheet(for: conv)
            }
            .sheet(isPresented: $showingCompose) {
                NavigationStack {
                    Form {
                        Section("收件人") {
                            TextField("例如 +447xxxxxxxxx 或 +86138xxxxxxxx", text: $recipient)
                                .onChange(of: recipient, initial: true) { _, _ in persistCompose() }
                                .keyboardType(.phonePad)
                        }
                        Section("内容") {
                            TextEditor(text: $draftText)
                                .onChange(of: draftText) { _, _ in persistCompose() }
                                .frame(minHeight: 120)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 8) {
                                    ForEach(templateStore.templates) { tpl in
                                        Button(tpl.title) {
                                            draftText = tpl.body
                                            if recipient.trimmingCharacters(in: .whitespaces).isEmpty && !tpl.suggestedRecipient.isEmpty {
                                                recipient = tpl.suggestedRecipient
                                            }
                                        }
                                        .font(.caption.weight(.medium))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(Color.accentColor.opacity(0.10))
                                        .clipShape(Capsule())
                                    }
                                    Button {
                                        showingCompose = false
                                        Task { @MainActor in
                                            try? await Task.sleep(nanoseconds: 250_000_000)
                                            showingTemplates = true
                                        }
                                    } label: {
                                        Label("管理", systemImage: "slider.horizontal.3")
                                            .font(.caption.weight(.medium))
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 5)
                                            .background(Color(.tertiarySystemFill))
                                            .clipShape(Capsule())
                                    }
                                }
                                .padding(.vertical, 2)
                            }
                            let partInfo = Self.validationHint(to: recipient, text: draftText)
                            Text("支持 UDH 超长短信自动分片拼接 · \(partInfo)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .disabled(sending)
                    .interactiveDismissDisabled(sending)
                    .alert("短信未确认", isPresented: errorPresented) {
                        Button("好") { sendError = nil }
                    } message: { Text(sendError ?? "") }
                    .navigationTitle("新短信")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingCompose = false }.disabled(sending)
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button(sending ? "发送中…" : "发送") {
                                sendDraft(to: recipient, text: draftText, line: voWiFiManager.currentSMSLineID, quickReply: false)
                            }
                            .disabled(sending || !isVoWiFiReady || !SMSPDU.canSubmit(to: recipient, text: draftText))
                        }
                    }
                }
            }
        }
    }

    private func lineLabel(for conversation: SMSConversation, display: String) -> String {
        guard let line = conversation.latest.localLineID else { return "历史线路 · " + display }
        if !privacyManager.isPrivacyMaskEnabled, let label = smsStore.lineLabel(line) { return label }
        if conversation.recipient.isEmpty { return "线路 \(line.prefix(6)) · \(display)" }
        return display
    }

    @ViewBuilder
    private func conversationRow(for conv: SMSConversation) -> some View {
        let lineBadge = metadataStore.lineBadge(
            forPhoneNumber: conv.recipient,
            plmn: conv.plmn,
            fallbackDisplay: conv.recipientDisplay
        )
        let maskedConvRecipient = (privacyManager.isPrivacyMaskEnabled && !conv.recipient.isEmpty)
            ? CountryCardTheme.maskPhoneNumber(conv.recipient)
            : conv.recipient
        let fallbackConvDisplay = privacyManager.isPrivacyMaskEnabled
            ? SMSMessage(
                peer: conv.peer,
                body: "",
                direction: .incoming,
                status: "",
                plmn: conv.plmn,
                recipient: maskedConvRecipient
            ).recipientDisplay
            : conv.recipientDisplay
        let displayLineBadge = privacyManager.isPrivacyMaskEnabled
            ? metadataStore.lineBadge(
                forPhoneNumber: conv.recipient,
                plmn: conv.plmn,
                fallbackDisplay: fallbackConvDisplay
            )
            : lineBadge
        let savedFlag = metadataStore.metadata(matchingPhoneNumber: conv.recipient)?.flag ?? ""
        let avatarFlag = savedFlag.isEmpty ? SMSMessage.flagFor(plmn: conv.plmn, number: conv.recipient) : savedFlag
        let contactName = privacyManager.isPrivacyMaskEnabled ? nil : contacts.displayName(forPhoneNumber: conv.peer)
        let displayPeer = privacyManager.isPrivacyMaskEnabled
            ? privacyManager.maskIdentifier(conv.peer, keepPrefix: 2, keepSuffix: 2)
            : (contactName.map { "\($0) (\(conv.peer))" } ?? conv.peer)

        NavigationLink {
            SMSThreadView(
                conversationID: conv.id,
                localLineID: conv.latest.localLineID,
                peer: conv.peer,
                recipient: conv.recipient,
                plmn: conv.plmn,
                recipientDisplay: lineBadge.isEmpty ? conv.recipientDisplay : lineBadge,
                voWiFiManager: voWiFiManager,
                smsStore: smsStore
            )
        } label: {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.12))
                        .frame(width: 42, height: 42)
                    Text(avatarFlag)
                        .font(.title3)
                }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        if conv.messages.contains(where: { smsStore.unreadIDs.contains($0.id) }) {
                            Circle().fill(.blue).frame(width: 7, height: 7)
                                .accessibilityLabel("有未读短信")
                        }
                        Text(displayPeer)
                            .font(.headline)
                            .lineLimit(1)
                        Spacer()
                        Text(conv.latest.timestamp, style: .time)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if conv.latest.localLineID == nil || !displayLineBadge.isEmpty || conv.recipient.isEmpty {
                        Text(lineLabel(for: conv, display: displayLineBadge))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.blue)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.10))
                            .clipShape(Capsule())
                    }
                    HStack(alignment: .bottom, spacing: 8) {
                        Text(privacyManager.isPrivacyMaskEnabled ? privacyManager.maskSMSPreview(conv.latest.body) : conv.latest.body)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        Button {
                            quickReplyText = smsStore.draft("quick." + conv.id)
                            quickReplyConv = conv
                        } label: {
                            Image(systemName: "arrowshape.turn.up.left.fill")
                                .font(.caption)
                                .foregroundStyle(isVoWiFiReady ? Color.accentColor : Color.secondary.opacity(0.5))
                                .padding(7)
                                .background(Color(.tertiarySystemFill))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(!isVoWiFiReady)
                        .accessibilityLabel("快捷回复")
                    }
                }
            }
            .padding(.vertical, 4)
        }
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) {
                smsStore.deleteConversation(id: conv.id)
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading) {
            Button {
                quickReplyText = smsStore.draft("quick." + conv.id)
                quickReplyConv = conv
            } label: {
                Label("回复", systemImage: "arrowshape.turn.up.left")
            }
            .tint(.blue)
            .disabled(!isVoWiFiReady)
        }
        .contextMenu {
                        Button {
                            SimDeckHaptics.light()
                            UIPasteboard.general.string = conv.peer
                        } label: {
                            Label("复制号码", systemImage: "doc.on.doc")
                        }
            Button {
                container.openDialer(number: conv.peer)
            } label: {
                Label("拨打电话", systemImage: "phone")
            }
            if isVoWiFiReady {
                Button {
                    quickReplyText = smsStore.draft("quick." + conv.id)
                    quickReplyConv = conv
                } label: {
                    Label("快捷回复", systemImage: "arrowshape.turn.up.left")
                }
            }
            Divider()
            Button(role: .destructive) {
                smsStore.deleteConversation(id: conv.id)
            } label: {
                Label("删除会话", systemImage: "trash")
            }
        }
    }

    @ViewBuilder
    private func quickReplySheet(for conv: SMSConversation) -> some View {
        let activeFallback = privacyManager.isPrivacyMaskEnabled
            ? CountryCardTheme.maskPhoneNumber(voWiFiManager.currentPhoneNumber)
            : voWiFiManager.currentPhoneNumber
        let activeLineBadge = metadataStore.lineBadge(
            forPhoneNumber: voWiFiManager.currentPhoneNumber,
            plmn: voWiFiManager.currentPLMN,
            fallbackDisplay: activeFallback
        )
        let origFallback = privacyManager.isPrivacyMaskEnabled
            ? SMSMessage(
                peer: conv.peer,
                body: "",
                direction: .incoming,
                status: "",
                plmn: conv.plmn,
                recipient: conv.recipient.isEmpty ? "" : CountryCardTheme.maskPhoneNumber(conv.recipient)
            ).recipientDisplay
            : conv.recipientDisplay
        let origLineBadge = metadataStore.lineBadge(
            forPhoneNumber: conv.recipient,
            plmn: conv.plmn,
            fallbackDisplay: origFallback
        )
        let quickReplyPeerDisplay = privacyManager.isPrivacyMaskEnabled
            ? CountryCardTheme.maskPhoneNumber(conv.peer)
            : conv.peer
        let lineMismatched = conv.latest.localLineID == nil || conv.latest.localLineID != voWiFiManager.currentSMSLineID
        NavigationStack {
            Form {
                Section("快捷回复") {
                    LabeledContent("收件人", value: quickReplyPeerDisplay)
                    if !activeLineBadge.isEmpty {
                        LabeledContent("当前发信线路", value: activeLineBadge)
                    } else if !origLineBadge.isEmpty {
                        LabeledContent("会话原线路", value: origLineBadge)
                    }
                    if lineMismatched {
                        Label("原线路不同或无法确认，发送将使用当前在线卡。", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    TextEditor(text: Binding(get: { quickReplyText }, set: { quickReplyText = $0; smsStore.setDraft($0, for: "quick." + conv.id) }))
                        .frame(minHeight: 110)
                    Text(Self.validationHint(to: conv.peer, text: quickReplyText)).font(.caption)
                    if !templateStore.templates.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(templateStore.templates) { tpl in
                                    Button(tpl.title) {
                                        quickReplyText = tpl.body
                                        smsStore.setDraft(tpl.body, for: "quick." + conv.id)
                                    }
                                    .font(.caption.weight(.medium))
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 5)
                                    .background(Color.accentColor.opacity(0.10))
                                    .clipShape(Capsule())
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .disabled(sending)
            .navigationTitle("快捷回复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { quickReplyConv = nil }.disabled(sending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(sending ? "发送中…" : "发送") {
                        guard let line = voWiFiManager.currentSMSLineID else { return }
                        if lineMismatched { confirmedLine = line }
                        else { sendDraft(to: conv.peer, text: quickReplyText, line: line, quickReply: true) }
                    }
                    .disabled(sending || !isVoWiFiReady || !SMSPDU.canSubmit(to: conv.peer, text: quickReplyText))
                }
            }
        }
        .interactiveDismissDisabled(sending)
        .confirmationDialog("使用当前在线卡发送？", isPresented: lineConfirmationPresented, titleVisibility: .visible) {
            Button("确认发送") {
                let line = confirmedLine
                confirmedLine = nil
                sendDraft(to: conv.peer, text: quickReplyText, line: line, quickReply: true)
            }
        } message: { Text("会话原线路与当前线路不同，或原线路来自历史记录。") }
        .alert("短信未确认", isPresented: errorPresented) {
            Button("好") { sendError = nil }
        } message: { Text(sendError ?? "") }
        .presentationDetents([.medium])
    }

    private func persistCompose() {
        guard showingCompose else { return }
        smsStore.setDraft(recipient, for: composeKey + ".to")
        smsStore.setDraft(draftText, for: composeKey + ".body")
    }

    private func consumePendingRecipient() {
        guard let pending = container.pendingSMSRecipient, !pending.isEmpty else { return }
        composeKey = "compose.contact." + pending
        recipient = pending
        draftText = smsStore.draft(composeKey + ".body")
        container.pendingSMSRecipient = nil
        showingCompose = true
    }

    private var lineConfirmationPresented: Binding<Bool> {
        Binding(get: { confirmedLine != nil }, set: { if !$0 { confirmedLine = nil } })
    }

    private var errorPresented: Binding<Bool> {
        Binding(get: { sendError != nil }, set: { if !$0 { sendError = nil } })
    }

    private func sendDraft(to: String, text: String, line: String?, quickReply: Bool) {
        guard !sending, let line else { return }
        let quickID = quickReplyConv?.id
        let submittedKey = composeKey
        sending = true
        Task {
            let result = await voWiFiManager.sendSMS(to: to, text: text, expectedLineID: line)
            sending = false
            if result.accepted {
                if quickReply, let quickID {
                    smsStore.setDraft("", for: "quick." + quickID)
                    quickReplyText = ""
                    quickReplyConv = nil
                } else {
                    for key in [submittedKey + ".to", submittedKey + ".body"] { smsStore.setDraft("", for: key) }
                    draftText = ""
                    showingCompose = false
                }
            } else {
                sendError = result.status
            }
        }
    }

    fileprivate static func validationHint(to: String, text: String) -> String {
        let summary = smsSegmentSummary(for: text)
        if !to.isEmpty && !SMSPDU.isValidDestination(to) { return "收件号码无效 · " + summary }
        if !text.isEmpty && text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "正文不能全为空白" }
        return summary
    }

    fileprivate static func smsSegmentSummary(for text: String) -> String {
        let m = SMSPDU.segmentMetrics(for: text)
        guard m.units > 0 else { return "0 字" }
        if m.segments > SMSPDU.maxSubmitParts { return "\(m.segments) 段，超过 \(SMSPDU.maxSubmitParts) 段上限" }
        if m.isGSM7 {
            return "\(m.units) 字符 · GSM-7 · \(m.segments) 段"
        } else {
            return "\(m.units) 码元 · UCS-2 · \(m.segments) 段"
        }
    }
}

private struct ThreadBottomKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

private struct SMSThreadView: View {
    @EnvironmentObject private var container: AppContainer
    @Environment(\.scenePhase) private var scenePhase
    let peer: String
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject var smsStore: SMSStore
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var contacts = ContactLookupStore.shared
    @State private var currentRecipient: String
    @State private var currentPLMN: String
    @State private var conversationID: String
    @State private var localLineID: String?
    @State private var confirmedLine: String?
    @State private var sending = false
    @State private var sendError: String?
    @State private var replyText = ""
    @State private var nearBottom = true
    @State private var isThreadVisible = false
    private let initialRecipientDisplay: String

    private var canMarkMessagesRead: Bool {
        scenePhase == .active && (!privacyManager.isAppLockEnabled || privacyManager.isUnlocked)
    }

    init(
        conversationID: String,
        localLineID: String?,
        peer: String,
        recipient: String,
        plmn: String,
        recipientDisplay: String,
        voWiFiManager: VoWiFiManager,
        smsStore: SMSStore
    ) {
        self.peer = peer
        self._conversationID = State(initialValue: conversationID)
        self._localLineID = State(initialValue: localLineID)
        self._currentRecipient = State(initialValue: recipient)
        self._currentPLMN = State(initialValue: plmn)
        self.initialRecipientDisplay = recipientDisplay
        self.voWiFiManager = voWiFiManager
        self.smsStore = smsStore
    }

    private var activeRecipientDisplay: String {
        if !privacyManager.isPrivacyMaskEnabled, let label = smsStore.lineLabel(localLineID) { return label }
        let maskedRecipient = (privacyManager.isPrivacyMaskEnabled && !currentRecipient.isEmpty)
            ? CountryCardTheme.maskPhoneNumber(currentRecipient)
            : currentRecipient
        let fallback = SMSMessage(
            peer: peer,
            body: "",
            direction: .incoming,
            status: "",
            plmn: currentPLMN,
            recipient: maskedRecipient
        ).recipientDisplay
        let badge = metadataStore.lineBadge(
            forPhoneNumber: currentRecipient,
            plmn: currentPLMN,
            fallbackDisplay: fallback
        )
        if !badge.isEmpty { return badge }
        return (privacyManager.isPrivacyMaskEnabled && !initialRecipientDisplay.isEmpty)
            ? CountryCardTheme.maskPhoneNumber(initialRecipientDisplay)
            : initialRecipientDisplay
    }

    private var lineMismatched: Bool {
        localLineID == nil || localLineID != voWiFiManager.currentSMSLineID
    }

    private var threadMessages: [SMSMessage] {
        smsStore.conversations.first { $0.id == conversationID }?.messages ?? []
    }

    private func markVisibleRead() {
        if nearBottom && isThreadVisible && canMarkMessagesRead { smsStore.markConversationRead(id: conversationID) }
    }

    private func sendReply(line: String?) {
        guard !sending, let line else { return }
        let text = replyText
        let recipient = voWiFiManager.currentPhoneNumber
        let plmn = voWiFiManager.currentPLMN
        sending = true
        Task {
            let result = await voWiFiManager.sendSMS(to: peer, text: text, expectedLineID: line)
            sending = false
            if result.accepted {
                smsStore.setDraft("", for: "thread." + conversationID)
                nearBottom = true
                localLineID = line
                currentRecipient = recipient
                currentPLMN = plmn
                conversationID = SMSMessage(peer: peer, body: text, direction: .outgoing, status: result.status,
                                            plmn: plmn, recipient: recipient, localLineID: line).conversationID
                replyText = smsStore.draft("thread." + conversationID)
                markVisibleRead()
            } else {
                sendError = result.status
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !activeRecipientDisplay.isEmpty {
                HStack {
                    Image(systemName: "simcard")
                        .font(.caption)
                    Text("接收/发送号码：\(activeRecipientDisplay)")
                        .font(.caption.weight(.medium))
                    Spacer()
                }
                .foregroundStyle(.blue)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color.blue.opacity(0.08))
            }
            GeometryReader { viewport in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(threadMessages) { msg in
                                HStack {
                                    if msg.direction == .outgoing { Spacer(minLength: 48) }
                                    VStack(alignment: msg.direction == .outgoing ? .trailing : .leading, spacing: 3) {
                                        Text(privacyManager.isPrivacyMaskEnabled ? privacyManager.maskSMSPreview(msg.body) : msg.body)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 8)
                                            .background(msg.direction == .outgoing ? Color.accentColor : Color(.secondarySystemBackground))
                                            .foregroundStyle(msg.direction == .outgoing ? .white : .primary)
                                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                                            .textSelection(.enabled)
                                            .contextMenu {
                                                Button {
                                                    SimDeckHaptics.light()
                                                    UIPasteboard.general.string = msg.body
                                                } label: {
                                                    Label("复制内容", systemImage: "doc.on.doc")
                                                }
                                                Button(role: .destructive) {
                                                    SimDeckHaptics.warning()
                                                    smsStore.deleteMessage(id: msg.id)
                                                } label: {
                                                    Label("删除此条", systemImage: "trash")
                                                }
                                            }
                                        Text("\(msg.timestamp.formatted(date: .omitted, time: .shortened)) · \(msg.status)")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                    if msg.direction == .incoming { Spacer(minLength: 48) }
                                }
                                .id(msg.id)
                            }
                        }
                        .padding()
                        .frame(maxWidth: 780)
                        .frame(maxWidth: .infinity)
                        .background(GeometryReader { frame in
                            Color.clear.preference(key: ThreadBottomKey.self, value: frame.frame(in: .named("smsViewport")).maxY)
                        })
                    }
                    .coordinateSpace(name: "smsViewport")
                    .onPreferenceChange(ThreadBottomKey.self) { bottom in
                        nearBottom = bottom <= viewport.size.height + 64
                        if nearBottom { markVisibleRead() }
                    }
                    .overlay(alignment: .bottom) {
                        let unread = threadMessages.filter { smsStore.unreadIDs.contains($0.id) }.count
                        if !nearBottom, unread > 0, let last = threadMessages.last {
                            Button("↓ \(unread) 条新消息") {
                                withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
                            }.buttonStyle(.borderedProminent).padding(.bottom, 8)
                        }
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .onAppear {
                        if let last = threadMessages.last {
                            proxy.scrollTo(last.id, anchor: .bottom)
                        }
                    }
                    .onChange(of: threadMessages.last?.id) { _, newLastID in
                        if nearBottom, let newLastID {
                            withAnimation(SimDeckMotion.outExpo) { proxy.scrollTo(newLastID, anchor: .bottom) }
                        }
                    }
                }
            }

            Divider()
            if voWiFiManager.imsRegistration == nil {
                Button {
                    SimDeckHaptics.selection()
                    container.selectedTab = .reader
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "wifi.slash")
                            .font(.caption2)
                        Text("VoWiFi 未连接，点此前往「读卡器」开启")
                            .font(.caption2.weight(.medium))
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                    }
                    .foregroundStyle(.orange)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10))
                }
                .buttonStyle(.plain)
            } else if lineMismatched {
                let activePhoneDisplay = privacyManager.isPrivacyMaskEnabled
                    ? CountryCardTheme.maskPhoneNumber(voWiFiManager.currentPhoneNumber)
                    : voWiFiManager.currentPhoneNumber
                let activeLine = metadataStore.lineBadge(
                    forPhoneNumber: voWiFiManager.currentPhoneNumber,
                    plmn: voWiFiManager.currentPLMN,
                    fallbackDisplay: activePhoneDisplay
                )
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                    Text("当前在线卡为 \(activeLine.isEmpty ? "其他线路" : activeLine)，回复将由当前在线卡发出")
                        .font(.caption2)
                    Spacer()
                }
                .foregroundStyle(.orange)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.10))
            }
            HStack(spacing: 8) {
                TextField("输入短信内容…", text: Binding(get: { replyText }, set: {
                    replyText = $0
                    smsStore.setDraft($0, for: "thread." + conversationID)
                }), axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .disabled(sending)
                let canSend = !sending && SMSPDU.canSubmit(to: peer, text: replyText) && voWiFiManager.currentSMSLineID != nil
                Button {
                    guard let line = voWiFiManager.currentSMSLineID else { return }
                    SimDeckHaptics.light()
                    if lineMismatched { confirmedLine = line }
                    else { sendReply(line: line) }
                } label: {
                    Image(systemName: "arrow.up.circle.fill")
                        .font(.title2)
                }
                .buttonStyle(SimDeckPressButtonStyle(scale: 0.88))
                .disabled(!canSend)
                .animation(SimDeckMotion.spring, value: canSend)
            }
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
            if sending || !replyText.isEmpty {
                Text(sending ? "等待 SMSC 确认…" : MessagesView.validationHint(to: peer, text: replyText))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(
            privacyManager.isPrivacyMaskEnabled
                ? privacyManager.maskIdentifier(peer, keepPrefix: 2, keepSuffix: 2)
                : (contacts.displayName(forPhoneNumber: peer) ?? peer)
        )
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 10) {
                    SimDeckCopyButton(textToCopy: peer)
                    Button {
                        SimDeckHaptics.light()
                        container.openDialer(number: peer)
                    } label: {
                        Image(systemName: "phone")
                    }
                }
            }
        }
        .confirmationDialog("使用当前在线卡发送？", isPresented: Binding(
            get: { confirmedLine != nil }, set: { if !$0 { confirmedLine = nil } }
        ), titleVisibility: .visible) {
            Button("确认发送") {
                let line = confirmedLine
                confirmedLine = nil
                sendReply(line: line)
            }
        } message: { Text("会话原线路与当前线路不同，或原线路来自历史记录。") }
        .alert("短信未确认", isPresented: Binding(
            get: { sendError != nil }, set: { if !$0 { sendError = nil } }
        )) {
            Button("好") { sendError = nil }
        } message: { Text(sendError ?? "") }
        .onAppear {
            replyText = smsStore.draft("thread." + conversationID)
            isThreadVisible = true
            markVisibleRead()
        }
        .onDisappear { isThreadVisible = false }
        .onChange(of: scenePhase) { _, _ in markVisibleRead() }
        .onChange(of: privacyManager.isUnlocked) { _, _ in markVisibleRead() }
        .onChange(of: smsStore.unreadIDs) { _, _ in markVisibleRead() }
    }
}
