import SwiftUI

struct MessagesView: View {
    @EnvironmentObject private var container: AppContainer
    @Environment(\.scenePhase) private var scenePhase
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
    @State private var quickReplyConv: SMSConversation?
    @State private var quickReplyText = ""
    @State private var showingClearAllConfirm = false
    @State private var isMessagesVisible = false

    private var isVoWiFiReady: Bool {
        voWiFiManager.imsRegistration != nil
    }

    private var canMarkMessagesRead: Bool {
        scenePhase == .active && (!privacyManager.isAppLockEnabled || privacyManager.isUnlocked)
    }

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
            .onAppear {
                isMessagesVisible = true
                if canMarkMessagesRead {
                    smsStore.markAllRead()
                }
                consumePendingRecipient()
            }
            .onDisappear {
                isMessagesVisible = false
            }
            .onChange(of: scenePhase) { _, _ in
                if isMessagesVisible && canMarkMessagesRead && smsStore.unreadCount > 0 {
                    smsStore.markAllRead()
                }
            }
            .onChange(of: privacyManager.isUnlocked) { _, _ in
                if isMessagesVisible && canMarkMessagesRead && smsStore.unreadCount > 0 {
                    smsStore.markAllRead()
                }
            }
            .onChange(of: smsStore.unreadCount) { _, newCount in
                if isMessagesVisible && canMarkMessagesRead && newCount > 0 {
                    smsStore.markAllRead()
                }
            }
            .onChange(of: container.pendingSMSRecipient) { _, _ in
                consumePendingRecipient()
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !smsStore.messages.isEmpty {
                        Button("清空", role: .destructive) {
                            showingClearAllConfirm = true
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
                            recipient = ""
                            draftText = ""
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
                                .keyboardType(.phonePad)
                        }
                        Section("内容") {
                            TextEditor(text: $draftText)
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
                            let partInfo = Self.smsSegmentSummary(for: draftText)
                            Text("支持 UDH 超长短信自动分片拼接 · \(partInfo)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .navigationTitle("新短信")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingCompose = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("发送") {
                                let to = recipient
                                let text = draftText
                                showingCompose = false
                                Task {
                                    await voWiFiManager.sendSMS(to: to, text: text)
                                }
                            }
                            .disabled(recipient.trimmingCharacters(in: .whitespaces).isEmpty || draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isVoWiFiReady)
                        }
                    }
                }
            }
        }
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
                        Text(displayPeer)
                            .font(.headline)
                            .lineLimit(1)
                        Spacer()
                        Text(conv.latest.timestamp, style: .time)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if !displayLineBadge.isEmpty {
                        Text(displayLineBadge)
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
                            quickReplyText = ""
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
                quickReplyText = ""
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
                    quickReplyText = ""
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
        let lineMismatched = Self.isLineMismatched(
            convRecipient: conv.recipient,
            convPLMN: conv.plmn,
            activePhone: voWiFiManager.currentPhoneNumber,
            activePLMN: voWiFiManager.currentPLMN
        )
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
                        Label("当前在线 VoWiFi 卡与该会话原卡不同，发送将使用当前在线卡。", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                    TextEditor(text: $quickReplyText)
                        .frame(minHeight: 110)
                    if !templateStore.templates.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(templateStore.templates) { tpl in
                                    Button(tpl.title) {
                                        quickReplyText = tpl.body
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
            .navigationTitle("快捷回复")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { quickReplyConv = nil }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("发送") {
                        let to = conv.peer
                        let text = quickReplyText
                        quickReplyConv = nil
                        Task {
                            await voWiFiManager.sendSMS(to: to, text: text)
                        }
                    }
                    .disabled(quickReplyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !isVoWiFiReady)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func consumePendingRecipient() {
        guard let pending = container.pendingSMSRecipient, !pending.isEmpty else { return }
        recipient = pending
        draftText = ""
        container.pendingSMSRecipient = nil
        showingCompose = true
    }

    fileprivate static func isLineMismatched(
        convRecipient: String,
        convPLMN: String,
        activePhone: String,
        activePLMN: String
    ) -> Bool {
        let convDigits = convRecipient.filter(\.isNumber)
        let activeDigits = activePhone.filter(\.isNumber)
        if convDigits.count >= 6 && activeDigits.count >= 6 {
            let tailLen = min(8, min(convDigits.count, activeDigits.count))
            return convDigits.suffix(tailLen) != activeDigits.suffix(tailLen)
        }
        if !convPLMN.isEmpty && !activePLMN.isEmpty {
            return convPLMN != activePLMN
        }
        return false
    }

    private static func smsSegmentSummary(for text: String) -> String {
        let m = SMSPDU.segmentMetrics(for: text)
        guard m.units > 0 else { return "0 字" }
        if m.isGSM7 {
            return "\(m.units) 字符 · GSM-7 · \(m.segments) 段"
        } else {
            return "\(m.units) 码元 · UCS-2 · \(m.segments) 段"
        }
    }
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
    @State private var switchedLineTarget: (recipient: String, plmn: String)?
    @State private var replyText = ""
    @State private var isThreadVisible = false
    private let initialRecipientDisplay: String

    private var canMarkMessagesRead: Bool {
        scenePhase == .active && (!privacyManager.isAppLockEnabled || privacyManager.isUnlocked)
    }

    init(
        peer: String,
        recipient: String,
        plmn: String,
        recipientDisplay: String,
        voWiFiManager: VoWiFiManager,
        smsStore: SMSStore
    ) {
        self.peer = peer
        self._currentRecipient = State(initialValue: recipient)
        self._currentPLMN = State(initialValue: plmn)
        self.initialRecipientDisplay = recipientDisplay
        self.voWiFiManager = voWiFiManager
        self.smsStore = smsStore
    }

    private var activeRecipientDisplay: String {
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

    private var switchedLineNotice: String? {
        guard let target = switchedLineTarget else { return nil }
        let displayRecipient = (privacyManager.isPrivacyMaskEnabled && !target.recipient.isEmpty)
            ? CountryCardTheme.maskPhoneNumber(target.recipient)
            : target.recipient
        let fallback = displayRecipient.isEmpty
            ? (target.plmn.isEmpty ? "当前在线卡" : "PLMN \(target.plmn)")
            : displayRecipient
        let lineLabel = metadataStore.lineBadge(
            forPhoneNumber: target.recipient,
            plmn: target.plmn,
            fallbackDisplay: fallback
        )
        return "已切换至当前发信线路：\(lineLabel.isEmpty ? "当前在线卡" : lineLabel)"
    }

    private var threadMessages: [SMSMessage] {
        let targetKey = currentRecipient.isEmpty ? currentPLMN : currentRecipient
        return smsStore.messages
            .filter { msg in
                let msgKey = msg.recipient.isEmpty ? msg.plmn : msg.recipient
                return msg.peer == peer && msgKey == targetKey
            }
            .sorted { $0.timestamp < $1.timestamp }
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
            if let notice = switchedLineNotice {
                HStack(spacing: 6) {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.caption2)
                    Text(notice)
                        .font(.caption2)
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal)
                .padding(.vertical, 5)
                .background(Color(.secondarySystemBackground))
            }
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
                }
                .scrollDismissesKeyboard(.interactively)
                .onAppear {
                    if let last = threadMessages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
                .onChange(of: threadMessages.last?.id) { _, newLastID in
                    if let newLastID {
                        withAnimation(SimDeckMotion.outExpo) { proxy.scrollTo(newLastID, anchor: .bottom) }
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
            } else if MessagesView.isLineMismatched(
                convRecipient: currentRecipient,
                convPLMN: currentPLMN,
                activePhone: voWiFiManager.currentPhoneNumber,
                activePLMN: voWiFiManager.currentPLMN
            ) {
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
                TextField("输入短信内容…", text: $replyText, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                let canSend = !replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && voWiFiManager.imsRegistration != nil
                Button {
                    SimDeckHaptics.light()
                    let text = replyText
                    replyText = ""
                    let sendRecipient = voWiFiManager.currentPhoneNumber
                    let sendPLMN = voWiFiManager.currentPLMN
                    let currentKey = currentRecipient.isEmpty ? currentPLMN : currentRecipient
                    let sendKey = sendRecipient.isEmpty ? sendPLMN : sendRecipient
                    if sendKey != currentKey {
                        currentRecipient = sendRecipient
                        currentPLMN = sendPLMN
                        switchedLineTarget = (recipient: sendRecipient, plmn: sendPLMN)
                    }
                    Task {
                        await voWiFiManager.sendSMS(to: peer, text: text)
                    }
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
        .onAppear {
            isThreadVisible = true
            if canMarkMessagesRead {
                smsStore.markAllRead()
            }
        }
        .onDisappear {
            isThreadVisible = false
        }
        .onChange(of: scenePhase) { _, _ in
            if isThreadVisible && canMarkMessagesRead && smsStore.unreadCount > 0 {
                smsStore.markAllRead()
            }
        }
        .onChange(of: privacyManager.isUnlocked) { _, _ in
            if isThreadVisible && canMarkMessagesRead && smsStore.unreadCount > 0 {
                smsStore.markAllRead()
            }
        }
        .onChange(of: smsStore.unreadCount) { _, newCount in
            if isThreadVisible && canMarkMessagesRead && newCount > 0 {
                smsStore.markAllRead()
            }
        }
    }
}
