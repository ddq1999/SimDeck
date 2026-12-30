import SwiftUI
import SwiftData
import UIKit

struct CardDetailView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @Bindable var card: SimCardRecord
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var iconStore = CarrierIconStore.shared

    @State private var showingAddBill = false
    @State private var showKeepAliveAlert = false
    @State private var cycleDaysText: String
    @State private var leadDaysText: String
    @State private var showIconPicker = false
    @State private var showAppearancePicker = false
    @ObservedObject private var visualStore = CardVisualStore.shared
    @ObservedObject private var keepAliveStore = KeepAliveHistoryStore.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var orgStore = CardOrganizationStore.shared
    @ObservedObject private var linkedStore = LinkedAccountsStore.shared
    @State private var showGroupManager = false
    @State private var showAddLinkedAccount = false
    @State private var deletingLinkedAccount: LinkedAccountItem?
    @State private var reminderDebounceTask: Task<Void, Never>?
    @State private var lastSyncedICCID: String
    @State private var isLoaded = false
    @State private var didEditCardFields = false
    @State private var lastReconciledSnapshot: (nickname: String, carrier: String, phoneNumber: String)? = nil
    private let cyclePresets = [30, 60, 90, 120, 180, 365]
    private let successHaptic = UINotificationFeedbackGenerator()

    init(card: SimCardRecord) {
        self._card = Bindable(card)
        self._cycleDaysText = State(initialValue: String(max(1, card.renewalCycleDays)))
        self._leadDaysText = State(initialValue: String(max(1, card.reminderLeadDays)))
        self._lastSyncedICCID = State(initialValue: card.iccid.filter(\.isNumber))
    }

    private var meta: ProfileMetadata? {
        metadataStore.metadata(for: card.iccid)
    }

    private var keepAliveDates: [Date] {
        let _ = keepAliveStore.revision
        return keepAliveStore.dates(for: card.id)
    }

    private var lastKeepAliveDate: Date? {
        keepAliveDates.first
    }

    private var suggestedISOFromNumber: String? {
        guard card.countryCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return CountryLookup.iso(forPhoneNumber: card.phoneNumber) ?? CountryLookup.iso(forICCID: card.iccid)
    }

    var body: some View {
        Form {
            Section {
                Button {
                    showAppearancePicker = true
                } label: {
                    PhysicalSimCardView(
                        card: card,
                        metadataStore: metadataStore,
                        iconStore: iconStore,
                        visualStore: visualStore,
                        refreshToken: keepAliveStore.revision,
                        heightOverride: 186,
                        showKeepAliveButton: false,
                        showPrivacyToggle: false,
                        onKeepAlive: {}
                    )
                }
                .buttonStyle(SimDeckPressButtonStyle(scale: 0.985))
                .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section("卡片信息") {
                if !card.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack(spacing: 10) {
                        Button {
                            container.openDialer(number: card.phoneNumber)
                        } label: {
                            Label("拨打此号", systemImage: "phone.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.green)
                        .controlSize(.small)

                        Button {
                            container.openComposeSMS(to: card.phoneNumber)
                        } label: {
                            Label("发送短信", systemImage: "message.fill")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
                LabeledContent("运营商图标") {
                    Button {
                        showIconPicker = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "arrow.down.app")
                            Text(iconStore.iconURL(forKey: card.id.uuidString) == nil ? "从 App Store 获取" : "更换图标")
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
                LabeledContent("卡面样式") {
                    Button {
                        showAppearancePicker = true
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "photo.on.rectangle.angled")
                            Text(visualStore.hasCustomBackground(for: card.id) ? "已设自定义图片" : (visualStore.themeOverride(for: card.id) != nil ? "已选预设主题" : "自动匹配"))
                                .font(.caption.weight(.semibold))
                        }
                    }
                }
                LabeledContent("昵称") {
                    TextField("卡片昵称", text: $card.nickname)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: card.nickname) { _, _ in
                            handleCardFieldEdited()
                        }
                }
                LabeledContent("运营商") {
                    TextField("例如 Lebara UK / VOXI", text: $card.carrier)
                        .multilineTextAlignment(.trailing)
                        .onChange(of: card.carrier) { _, _ in
                            handleCardFieldEdited()
                        }
                }
                Picker("卡片类型", selection: Binding(
                    get: { card.kind },
                    set: { card.kind = $0 }
                )) {
                    ForEach(SimCardKind.allCases) { item in
                        Text(item.displayName).tag(item)
                    }
                }
                LabeledContent("卡片分组") {
                    Menu {
                        Button {
                            orgStore.setGroup("", for: card.id)
                        } label: {
                            Label("未分组", systemImage: orgStore.group(for: card.id).isEmpty ? "checkmark" : "circle")
                        }
                        ForEach(orgStore.allAvailableGroups, id: \.self) { g in
                            Button {
                                orgStore.setGroup(g, for: card.id)
                            } label: {
                                Label(g, systemImage: orgStore.group(for: card.id) == g ? "checkmark" : "folder")
                            }
                        }
                        Divider()
                        Button {
                            showGroupManager = true
                        } label: {
                            Label("新建/管理分组…", systemImage: "folder.badge.plus")
                        }
                    } label: {
                        let current = orgStore.group(for: card.id)
                        HStack(spacing: 4) {
                            Image(systemName: "folder")
                                .font(.caption)
                            Text(current.isEmpty ? "未分组" : current)
                                .font(.subheadline)
                        }
                    }
                }
                CountryInputRow(
                    countryCode: $card.countryCode,
                    phoneNumber: $card.phoneNumber,
                    suggestedISO: suggestedISOFromNumber,
                    onCommitISO: { _ in
                        lastReconciledSnapshot = nil
                        didEditCardFields = true
                        syncMetadataFromCard()
                    }
                )
                LabeledContent("手机号码") {
                    if privacyManager.isPrivacyMaskEnabled {
                        Text(CountryCardTheme.maskPhoneNumber(card.phoneNumber))
                            .font(.body.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("+63  9xxxxxxxxx", text: $card.phoneNumber)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.phonePad)
                            .onChange(of: card.phoneNumber) { _, newVal in
                                guard isLoaded else { return }
                                if let snap = lastReconciledSnapshot,
                                   snap.nickname == card.nickname,
                                   snap.carrier == card.carrier,
                                   snap.phoneNumber == newVal {
                                    return
                                }
                                let formatted = CountryLookup.formatPhoneWithTwoSpaces(newVal)
                                if formatted != newVal {
                                    card.phoneNumber = formatted
                                }
                                lastReconciledSnapshot = nil
                                didEditCardFields = true
                                syncMetadataFromCard()
                            }
                    }
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("ICCID").font(.caption).foregroundStyle(.secondary)
                    if privacyManager.isPrivacyMaskEnabled {
                        Text(privacyManager.maskIdentifier(card.iccid, keepPrefix: 4, keepSuffix: 4))
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("输入 ICCID", text: $card.iccid)
                            .font(.footnote.monospaced())
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onSubmit {
                                commitICCIDMetadataMigration()
                            }
                    }
                }
            }

            Section("保号提醒") {
                LabeledContent("保号周期（天）") {
                    TextField("输入天数", text: $cycleDaysText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .font(.body.monospacedDigit())
                        .onChange(of: cycleDaysText) { _, newVal in
                            guard isLoaded else { return }
                            let digits = newVal.filter(\.isNumber)
                            if digits != newVal { cycleDaysText = digits }
                            if let d = Int(digits), d >= 1, d <= 3650, card.renewalCycleDays != d {
                                card.renewalCycleDays = d
                            }
                        }
                }
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(cyclePresets, id: \.self) { preset in
                            Button("\(preset)天") {
                                card.renewalCycleDays = preset
                                cycleDaysText = String(preset)
                            }
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(card.renewalCycleDays == preset ? Color.accentColor.opacity(0.18) : Color(.tertiarySystemFill))
                            .foregroundStyle(card.renewalCycleDays == preset ? Color.accentColor : .primary)
                            .clipShape(Capsule())
                            .buttonStyle(.plain)
                        }
                    }
                }

                if let expiry = card.expiryDate {
                    DatePicker("到期日期", selection: Binding(
                        get: { card.expiryDate ?? expiry },
                        set: { newDate in
                            card.expiryDate = newDate
                            Task { await container.reminderScheduler.scheduleReminder(for: card) }
                        }
                    ), displayedComponents: .date)
                    if let days = card.daysUntilExpiry {
                        LabeledContent("倒计时", value: days < 0 ? "已过期 \(-days) 天" : "\(days) 天")
                    }
                    if let last = lastKeepAliveDate {
                        LabeledContent("上次保号", value: last.formatted(date: .abbreviated, time: .shortened))
                    }
                    Toggle("到期前本地提醒", isOn: $card.autoRenewReminderEnabled)
                        .onChange(of: card.autoRenewReminderEnabled) { _, _ in
                            Task {
                                await container.reminderScheduler.scheduleReminder(for: card)
                            }
                        }
                    if card.autoRenewReminderEnabled {
                        ReminderStatusView(scheduler: container.reminderScheduler, card: card)
                    }
                    LabeledContent("提前提醒（天）") {
                        TextField("天数", text: $leadDaysText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospacedDigit())
                            .onChange(of: leadDaysText) { _, newVal in
                                guard isLoaded else { return }
                                let digits = newVal.filter(\.isNumber)
                                if digits != newVal { leadDaysText = digits }
                                if let d = Int(digits), d >= 1, d <= 365, card.reminderLeadDays != d {
                                    card.reminderLeadDays = d
                                    reminderDebounceTask?.cancel()
                                    reminderDebounceTask = Task {
                                        try? await Task.sleep(nanoseconds: 500_000_000)
                                        guard !Task.isCancelled else { return }
                                        reminderDebounceTask = nil
                                        await container.reminderScheduler.scheduleReminder(for: card)
                                    }
                                }
                            }
                    }
                } else {
                    Button {
                        let days = max(1, card.renewalCycleDays)
                        card.expiryDate = Calendar.current.date(byAdding: .day, value: days, to: Date())
                        Task { await container.reminderScheduler.scheduleReminder(for: card) }
                    } label: {
                        Label("启用保号到期日（从今天 +\(max(1, card.renewalCycleDays)) 天）", systemImage: "calendar.badge.plus")
                    }
                }

                Button {
                    showKeepAliveAlert = true
                } label: {
                    HStack {
                        Spacer()
                        Label("立即保号（+\(max(1, card.renewalCycleDays)) 天）", systemImage: "checkmark.shield.fill")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .listRowBackground(Color.clear)
            }

            Section {
                if card.bills.isEmpty {
                    Text("暂无充值或账单记录")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(card.bills.sorted(by: { $0.date > $1.date })) { bill in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(bill.title)
                                Text(bill.date.formatted(date: .abbreviated, time: .omitted))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(bill.currency) \(bill.amount, specifier: "%.2f")")
                                .font(.subheadline.monospacedDigit())
                        }
                    }
                    .onDelete(perform: deleteBills)
                }
            } header: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text("账单 / 充值记录")
                        Spacer()
                        Button("记一笔") { showingAddBill = true }
                            .font(.caption)
                    }
                    if !billTotalsSummary.isEmpty {
                        Text("累计：\(billTotalsSummary)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .textCase(nil)
                    }
                }
            }

            if !keepAliveDates.isEmpty {
                Section("保号历史（最近 \(min(5, keepAliveDates.count)) 条）") {
                    ForEach(Array(keepAliveDates.prefix(5).enumerated()), id: \.offset) { idx, dt in
                        HStack {
                            Image(systemName: idx == 0 ? "checkmark.shield.fill" : "clock")
                                .font(.caption)
                                .foregroundStyle(idx == 0 ? .green : .secondary)
                            Text(dt.formatted(date: .abbreviated, time: .shortened))
                                .font(.subheadline.monospacedDigit())
                            Spacer()
                            if idx == 0 {
                                Text("最新")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.green)
                            }
                        }
                    }
                }
            }

            Section {
                let accounts = linkedStore.items(for: card.id)
                if accounts.isEmpty {
                    Text("记录该号码绑定的银行、Telegram、PayPal 等服务，防止误销号。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(accounts) { acc in
                        HStack(spacing: 10) {
                            Image(systemName: "link.circle.fill")
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(acc.service)
                                    .font(.subheadline.weight(.medium))
                                let hint = privacyManager.isPrivacyMaskEnabled && !acc.accountHint.isEmpty
                                    ? privacyManager.maskIdentifier(acc.accountHint, keepPrefix: 2, keepSuffix: 2)
                                    : acc.accountHint
                                if !hint.isEmpty || !acc.notes.isEmpty {
                                    Text([hint, acc.notes].filter { !$0.isEmpty }.joined(separator: " · "))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }
                            Spacer()
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                deletingLinkedAccount = acc
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
                Button {
                    showAddLinkedAccount = true
                } label: {
                    Label("添加绑定账号", systemImage: "plus.circle")
                        .font(.subheadline)
                }
            } header: {
                let count = linkedStore.items(for: card.id).count
                Text(count > 0 ? "绑定账号备忘 (\(count))" : "绑定账号备忘")
            }

            Section("备注") {
                TextField("输入备注信息", text: $card.notes, axis: .vertical)
                    .lineLimit(3...6)
            }
        }
        .navigationTitle(card.nickname)
        .onAppear {
            isLoaded = false
            didEditCardFields = false
            keepAliveStore.migrateLegacyIfNeeded(for: card.id)
            reconcileMetadataFromStoreIfNeeded()
            let expectedCycle = String(max(1, card.renewalCycleDays))
            if cycleDaysText != expectedCycle {
                cycleDaysText = expectedCycle
            }
            let expectedLead = String(max(1, card.reminderLeadDays))
            if leadDaysText != expectedLead {
                leadDaysText = expectedLead
            }
            lastSyncedICCID = card.iccid.filter(\.isNumber)
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            isLoaded = true
            await container.reminderScheduler.refreshPermissionStatus()
            if iconStore.iconURL(forKey: card.id.uuidString) == nil, !card.carrier.isEmpty {
                await iconStore.fetchAndAssignIfNeeded(
                    forKey: card.id.uuidString,
                    carrier: card.carrier,
                    countryCode: card.countryCode
                )
            }
        }
        .onDisappear {
            isLoaded = false
            commitICCIDMetadataMigration()
            if reminderDebounceTask != nil {
                reminderDebounceTask?.cancel()
                reminderDebounceTask = nil
                let scheduler = container.reminderScheduler
                let targetCard = card
                Task { await scheduler.scheduleReminder(for: targetCard) }
            }
        }
        .confirmationDialog(
            "删除绑定账号记录？",
            isPresented: Binding(
                get: { deletingLinkedAccount != nil },
                set: { if !$0 { deletingLinkedAccount = nil } }
            ),
            titleVisibility: .visible,
            presenting: deletingLinkedAccount
        ) { acc in
            Button("删除「\(acc.service)」", role: .destructive) {
                linkedStore.delete(id: acc.id, from: card.id)
                deletingLinkedAccount = nil
            }
            Button("取消", role: .cancel) {
                deletingLinkedAccount = nil
            }
        }
        .sheet(isPresented: $showAppearancePicker) {
            let iso = CountryCardTheme.resolveISO(countryCode: card.countryCode, phone: card.phoneNumber, iccid: card.iccid)
            CardAppearanceSheet(cardID: card.id, cardTitle: card.nickname, resolvedISO: iso)
        }
        .sheet(isPresented: $showIconPicker) {
            AppStoreIconPickerSheet(
                initialQuery: card.carrier.isEmpty ? card.nickname : card.carrier,
                countryCode: card.countryCode,
                selectedURL: iconStore.iconURL(forKey: card.id.uuidString)
            ) { picked in
                if let picked {
                    iconStore.setIconURL(picked, forKey: card.id.uuidString)
                } else {
                    iconStore.clearIcon(forKey: card.id.uuidString)
                }
            }
        }
        .alert("确认保号", isPresented: $showKeepAliveAlert) {
            Button("取消", role: .cancel) {}
            Button("确认保号") {
                let days = max(1, card.renewalCycleDays)
                let now = Date()
                card.expiryDate = Calendar.current.date(byAdding: .day, value: days, to: now) ?? now
                KeepAliveHistoryStore.shared.record(for: card.id, at: now)
                successHaptic.notificationOccurred(.success)
                Task { await container.reminderScheduler.scheduleReminder(for: card) }
            }
        } message: {
            let days = max(1, card.renewalCycleDays)
            let newDate = Calendar.current.date(byAdding: .day, value: days, to: Date()) ?? Date()
            let repeated = lastKeepAliveDate.map { Calendar.current.isDateInToday($0) } ?? false
            Text((repeated ? "今天已记录过保号，再次确认会新增一条记录。\n" : "") + "确认已完成「\(card.nickname)」保号？\n到期日期将按周期（\(days) 天）更新至 \(newDate.formatted(date: .abbreviated, time: .omitted))，并同步更新提醒。")
        }
        .sheet(isPresented: $showingAddBill) {
            AddBillSheet(card: card)
        }
        .sheet(isPresented: $showGroupManager) {
            CardGroupManagerSheet()
        }
        .sheet(isPresented: $showAddLinkedAccount) {
            AddLinkedAccountSheet(cardID: card.id)
        }
    }

    private func reconcileMetadataFromStoreIfNeeded() {
        let digits = card.iccid.filter(\.isNumber)
        guard !digits.isEmpty, let storeMeta = metadataStore.metadata(for: digits) else {
            lastReconciledSnapshot = nil
            return
        }
        let metaNick = storeMeta.nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        let metaCarrier = storeMeta.carrier.trimmingCharacters(in: .whitespacesAndNewlines)
        let metaPhone = storeMeta.phoneNumber.trimmingCharacters(in: .whitespacesAndNewlines)
        if !metaNick.isEmpty && card.nickname != metaNick {
            card.nickname = metaNick
        }
        if !metaCarrier.isEmpty && card.carrier != metaCarrier {
            card.carrier = metaCarrier
        }
        if !metaPhone.isEmpty && card.phoneNumber != metaPhone {
            card.phoneNumber = metaPhone
        }
        lastReconciledSnapshot = (card.nickname, card.carrier, card.phoneNumber)
    }

    private func handleCardFieldEdited() {
        guard isLoaded else { return }
        if let snap = lastReconciledSnapshot,
           snap.nickname == card.nickname,
           snap.carrier == card.carrier,
           snap.phoneNumber == card.phoneNumber {
            return
        }
        lastReconciledSnapshot = nil
        didEditCardFields = true
        syncMetadataFromCard()
    }

    private func syncMetadataFromCard() {
        let digits = card.iccid.filter(\.isNumber)
        guard !digits.isEmpty else { return }
        if !lastSyncedICCID.isEmpty && digits != lastSyncedICCID {
            return
        }
        var existing = metadataStore.metadata(for: digits) ?? ProfileMetadata()
        existing.nickname = card.nickname
        existing.carrier = card.carrier
        existing.phoneNumber = card.phoneNumber
        metadataStore.setMetadata(existing, for: digits)
        lastSyncedICCID = digits
    }

    private func commitICCIDMetadataMigration() {
        let newDigits = card.iccid.filter(\.isNumber)
        let oldDigits = lastSyncedICCID
        guard didEditCardFields || newDigits != oldDigits else { return }
        guard !newDigits.isEmpty else { return }
        var targetMeta = metadataStore.metadata(for: newDigits)
            ?? (!oldDigits.isEmpty ? metadataStore.metadata(for: oldDigits) : nil)
            ?? ProfileMetadata()
        targetMeta.nickname = card.nickname
        targetMeta.carrier = card.carrier
        targetMeta.phoneNumber = card.phoneNumber
        metadataStore.setMetadata(targetMeta, for: newDigits)
        if !oldDigits.isEmpty && oldDigits != newDigits {
            metadataStore.clearMetadata(for: oldDigits)
        }
        lastSyncedICCID = newDigits
        didEditCardFields = false
    }

    private var billTotalsSummary: String {
        guard !card.bills.isEmpty else { return "" }
        var totals: [String: Double] = [:]
        for b in card.bills {
            totals[b.currency, default: 0] += b.amount
        }
        return totals
            .sorted { $0.key < $1.key }
            .map { String(format: "%@ %.2f", $0.key, $0.value) }
            .joined(separator: " · ")
    }

    private func deleteBills(at offsets: IndexSet) {
        let sorted = card.bills.sorted(by: { $0.date > $1.date })
        for idx in offsets {
            let bill = sorted[idx]
            bill.card = nil
            modelContext.delete(bill)
        }
    }
}

private struct AddBillSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    let card: SimCardRecord

    @State private var title = "保号充值"
    @State private var amountText = ""
    @State private var currency = "CNY"
    @State private var date = Date()

    private var parsedAmount: Double? {
        let normalized = amountText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard let v = Double(normalized), v.isFinite, v > 0 else { return nil }
        return v
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("项目名称", text: $title)
                TextField("金额", text: $amountText)
                    .keyboardType(.decimalPad)
                Picker("币种", selection: $currency) {
                    ForEach(CountryLookup.supportedCurrencies, id: \.self) { code in
                        Text(code).tag(code)
                    }
                }
                DatePicker("日期", selection: $date, displayedComponents: .date)
            }
            .navigationTitle("新增账单")
            .onAppear {
                let iso = CountryCardTheme.resolveISO(
                    countryCode: card.countryCode,
                    phone: card.phoneNumber,
                    iccid: card.iccid
                )
                currency = CountryLookup.defaultCurrency(forISO: iso)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard let value = parsedAmount else { return }
                        let bill = CardBillRecord(
                            title: title.isEmpty ? "充值" : title,
                            amount: value,
                            currency: currency,
                            date: date,
                            card: card
                        )
                        modelContext.insert(bill)
                        dismiss()
                    }
                    .disabled(parsedAmount == nil)
                }
            }
        }
    }
}

private struct ReminderStatusView: View {
    @ObservedObject var scheduler: ReminderScheduler
    let card: SimCardRecord
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if scheduler.isPermissionDenied {
                Label("系统通知权限已关闭", systemImage: "bell.slash.fill").foregroundStyle(.orange)
                Button("前往设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
            } else if let error = scheduler.errors[card.id] {
                Text("提醒未排入系统：" + error).foregroundStyle(.orange)
            } else if let next = scheduler.nextDates[card.id] {
                LabeledContent("下次提醒", value: next.formatted(date: .abbreviated, time: .shortened))
            } else {
                Text((card.daysUntilExpiry ?? 0) < 0 ? "已过期，未安排提醒" : "暂无已确认的提醒")
            }
            if scheduler.errors[card.id] != nil || scheduler.nextDates[card.id] == nil {
                Button("重新安排提醒") { Task { await scheduler.scheduleReminder(for: card) } }
                    .buttonStyle(.borderless)
            }
        }
        .font(.caption)
        .task(id: scenePhase) { if scenePhase == .active { await scheduler.refreshStatus(for: card.id) } }
    }
}
