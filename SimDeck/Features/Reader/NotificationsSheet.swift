import SwiftUI

struct NotificationsSheet: View {
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @ObservedObject private var patrolScheduler = ProfilePatrolScheduler.shared
    @Environment(\.dismiss) private var dismiss
    @State private var deletingNotification: EUICCNotificationRecord?
    @State private var showClearAllConfirm = false
    @State private var showClearSentConfirm = false
    @State private var showClearToggleConfirm = false
    @State private var actionFeedback: (message: String, isError: Bool)?

    private var currentEID: String {
        usbReader.euiccInfo.eid
    }

    private var isConnectedToCurrentChip: Bool {
        usbReader.connectedSlotName != nil && !currentEID.isEmpty
    }

    private var currentChipNotifications: [EUICCNotificationRecord] {
        guard isConnectedToCurrentChip else { return [] }
        return usbReader.notifications.filter { $0.eid == currentEID }
    }

    private var importantNotifications: [EUICCNotificationRecord] {
        usbReader.notifications.filter(\.isImportantLifecycle)
    }

    private var toggleNotifications: [EUICCNotificationRecord] {
        usbReader.notifications.filter { !$0.isImportantLifecycle }
    }

    private var importantSendable: [EUICCNotificationRecord] {
        guard isConnectedToCurrentChip else { return [] }
        return currentChipNotifications.filter { $0.isImportantLifecycle && $0.isOnCard && $0.status != .sent && !$0.address.isEmpty }
    }

    private var scopedToggleNotifications: [EUICCNotificationRecord] {
        isConnectedToCurrentChip
            ? currentChipNotifications.filter { !$0.isImportantLifecycle }
            : toggleNotifications
    }

    private var scopedSentNotifications: [EUICCNotificationRecord] {
        isConnectedToCurrentChip
            ? currentChipNotifications.filter { $0.status == .sent }
            : usbReader.notifications.filter { $0.status == .sent }
    }

    private var scopedClearAllTargets: [EUICCNotificationRecord] {
        isConnectedToCurrentChip ? currentChipNotifications : usbReader.notifications
    }

    private var isBusyAny: Bool {
        usbReader.hasActiveCardOperation || patrolScheduler.isPatrolling
    }

    var body: some View {
        NavigationStack {
            List {
                if usbReader.isBatchRemovingNotifications {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在批量处理卡内通知，请稍候…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if let banner = activeBanner {
                    Section {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                                .foregroundStyle(banner.isError ? .orange : .green)
                                .padding(.top, 2)
                            Text(banner.message)
                                .font(.footnote)
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                actionFeedback = nil
                                usbReader.clearLastError()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if usbReader.notifications.isEmpty {
                    ContentUnavailableView(
                        "暂无通知记录",
                        systemImage: "bell.slash",
                        description: Text("安装、启用、停用、删除 Profile 后卡上会产生通知，点击右上角刷新可从 eUICC 读取。")
                    )
                    .listRowBackground(Color.clear)
                } else {
                    if !importantNotifications.isEmpty {
                        Section {
                            ForEach(importantNotifications) { item in
                                notificationRow(item)
                            }
                        } header: {
                            HStack {
                                Label("安装 / 删除（重要 · \(importantNotifications.count)）", systemImage: "exclamationmark.shield.fill")
                                    .foregroundStyle(.orange)
                                Spacer()
                                if !importantSendable.isEmpty {
                                    Button("一键上报并删") {
                                        SimDeckHaptics.medium()
                                        let targets = importantSendable
                                        Task { await runSendBatch(targets) }
                                    }
                                    .font(.caption.weight(.semibold))
                                    .textCase(nil)
                                    .disabled(isBusyAny)
                                }
                            }
                        } footer: {
                            Text("安装与删除通知涉及部分运营商的原二维码重下或激活状态同步，建议优先上报并删，避免误清。")
                        }
                    }

                    if !toggleNotifications.isEmpty {
                        Section {
                            ForEach(toggleNotifications) { item in
                                notificationRow(item)
                            }
                        } header: {
                            HStack {
                                Text("启用 / 停用（日常切卡 · \(toggleNotifications.count)）")
                                Spacer()
                                if !scopedToggleNotifications.isEmpty {
                                    Button(isConnectedToCurrentChip ? "一键清理" : "清理本机历史") {
                                        SimDeckHaptics.light()
                                        showClearToggleConfirm = true
                                    }
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.red)
                                    .textCase(nil)
                                    .disabled(isBusyAny)
                                }
                            }
                        } footer: {
                            Text("日常切卡产生的启用/停用回执可随时安全清理，不会影响已写入的 eSIM 或号码。")
                        }
                    }
                }
            }
            .navigationTitle("通知记录 (\(usbReader.notifications.count))")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(usbReader.activeNotificationID != nil || usbReader.isBatchRemovingNotifications)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(usbReader.activeNotificationID != nil || usbReader.isBatchRemovingNotifications)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    HStack(spacing: 12) {
                        if !scopedClearAllTargets.isEmpty {
                            Menu {
                                if !importantSendable.isEmpty {
                                    Button {
                                        let targets = importantSendable
                                        Task { await runSendBatch(targets) }
                                    } label: {
                                        Label("上报并删「安装/删除」(\(importantSendable.count))", systemImage: "paperplane.fill")
                                    }
                                }
                                if !scopedToggleNotifications.isEmpty {
                                    Button {
                                        showClearToggleConfirm = true
                                    } label: {
                                        Label(
                                            isConnectedToCurrentChip
                                                ? "一键清理当前芯片「启用/停用」(\(scopedToggleNotifications.count))"
                                                : "清理本机历史「启用/停用」(\(scopedToggleNotifications.count))",
                                            systemImage: "sparkles"
                                        )
                                    }
                                }
                                if !scopedSentNotifications.isEmpty {
                                    Button {
                                        showClearSentConfirm = true
                                    } label: {
                                        Label(
                                            isConnectedToCurrentChip
                                                ? "清理当前芯片已发通知 (\(scopedSentNotifications.count))"
                                                : "清理本机已发历史 (\(scopedSentNotifications.count))",
                                            systemImage: "checkmark.circle"
                                        )
                                    }
                                }
                                Divider()
                                Button(role: .destructive) {
                                    showClearAllConfirm = true
                                } label: {
                                    Label(
                                        isConnectedToCurrentChip
                                            ? "清空当前芯片全部通知 (\(scopedClearAllTargets.count))"
                                            : "清空本机全部历史 (\(scopedClearAllTargets.count))",
                                        systemImage: "trash"
                                    )
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .disabled(isBusyAny)
                            .accessibilityLabel("批量清理通知")
                        }

                        Button {
                            SimDeckHaptics.light()
                            Task {
                                actionFeedback = nil
                                await usbReader.refreshNotifications()
                                if let err = usbReader.lastError {
                                    actionFeedback = (err, true)
                                }
                            }
                        } label: {
                            if usbReader.isRefreshingNotifications {
                                ProgressView()
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                        }
                        .disabled(isBusyAny || usbReader.connectedSlotName == nil)
                    }
                }
            }
            .task {
                if usbReader.connectedSlotName != nil && !usbReader.hasActiveCardOperation && !patrolScheduler.isPatrolling {
                    await usbReader.refreshNotifications()
                }
            }
            .confirmationDialog(
                "删除此通知记录？",
                isPresented: Binding(
                    get: { deletingNotification != nil },
                    set: { if !$0 { deletingNotification = nil } }
                ),
                titleVisibility: .visible,
                presenting: deletingNotification
            ) { item in
                let isCurrentChipItem = isConnectedToCurrentChip && item.eid == currentEID
                if !item.isOnCard || isCurrentChipItem {
                    Button("删除通知 #\(item.seqNumber)", role: .destructive) {
                        deletingNotification = nil
                        Task { await runRemoveSingle(item, forceLocalOnly: false) }
                    }
                }
                if item.isOnCard && (!isCurrentChipItem || item.lastError != nil) {
                    Button("仅从本机移除（跳过芯片）", role: .destructive) {
                        deletingNotification = nil
                        Task { await runRemoveSingle(item, forceLocalOnly: true) }
                    }
                }
                Button("取消", role: .cancel) {
                    deletingNotification = nil
                }
            } message: { item in
                let isCurrentChipItem = isConnectedToCurrentChip && item.eid == currentEID
                if item.isOnCard && !isCurrentChipItem {
                    Text("当前未连接该通知所属的 eUICC 芯片，无法从芯片中清除，仅可移除本机历史记录。")
                } else {
                    Text(item.isOnCard && item.status == .pending
                         ? (item.isImportantLifecycle
                            ? "该通知属于「\(item.operation.rawValue)」重要回执且尚未上报，删除后不可恢复，可能影响原二维码重下或激活状态。"
                            : "该通知为日常切卡回执，删除后将从卡内一并清除，不影响任何卡片与号码。")
                         : "将清除该通知记录（若仍在当前芯片内则同步从卡内删除）。")
                }
            }
            .confirmationDialog(
                isConnectedToCurrentChip ? "安全清理当前芯片「启用 / 停用」通知？" : "清理本机「启用 / 停用」历史记录？",
                isPresented: $showClearToggleConfirm,
                titleVisibility: .visible
            ) {
                Button(
                    isConnectedToCurrentChip
                        ? "清理 \(scopedToggleNotifications.count) 条启停通知"
                        : "仅移除本机 \(scopedToggleNotifications.count) 条历史（不操作芯片）",
                    role: .destructive
                ) {
                    SimDeckHaptics.medium()
                    let targets = scopedToggleNotifications
                    let localOnly = !isConnectedToCurrentChip
                    Task { await runRemoveBatch(targets, forceLocalOnly: localOnly) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(isConnectedToCurrentChip
                     ? "仅清理当前连接芯片上日常切卡产生的启用/停用通知并释放芯片空间，不影响其他芯片记录及所有「安装/删除」重要通知。"
                     : "当前未连接读卡器，此操作仅清除本机 App 历史记录，不会从任何 eUICC 芯片内删除通知。")
            }
            .confirmationDialog(
                isConnectedToCurrentChip ? "批量清理当前芯片已发通知？" : "清理本机已发通知历史？",
                isPresented: $showClearSentConfirm,
                titleVisibility: .visible
            ) {
                Button(
                    isConnectedToCurrentChip
                        ? "清理 \(scopedSentNotifications.count) 条已发通知"
                        : "仅移除本机 \(scopedSentNotifications.count) 条已发历史（不操作芯片）",
                    role: .destructive
                ) {
                    let targets = scopedSentNotifications
                    let localOnly = !isConnectedToCurrentChip
                    Task { await runRemoveBatch(targets, forceLocalOnly: localOnly) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text(isConnectedToCurrentChip
                     ? "将同步从当前 eUICC 芯片移除这些已上报的通知，释放芯片存储空间，不影响其他芯片的本地记录。"
                     : "当前未连接读卡器，此操作仅清除本机 App 历史记录，不会从 eUICC 芯片内删除通知。")
            }
            .confirmationDialog(
                isConnectedToCurrentChip
                    ? "清空当前芯片全部 \(scopedClearAllTargets.count) 条通知？"
                    : "清空本机全部 \(scopedClearAllTargets.count) 条历史记录？",
                isPresented: $showClearAllConfirm,
                titleVisibility: .visible
            ) {
                if !importantSendable.isEmpty {
                    Button("先上报并删「安装/删除」(\(importantSendable.count))") {
                        let targets = importantSendable
                        Task { await runSendBatch(targets) }
                    }
                }
                Button(
                    isConnectedToCurrentChip ? "仍要清空当前芯片全部（含卡内）" : "仅清空本机历史（不操作芯片）",
                    role: .destructive
                ) {
                    SimDeckHaptics.warning()
                    let targets = scopedClearAllTargets
                    let localOnly = !isConnectedToCurrentChip
                    Task { await runRemoveBatch(targets, forceLocalOnly: localOnly) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                if !isConnectedToCurrentChip {
                    Text("当前未连接读卡器，此操作仅清除本机保存的历史列表，不会向任何 eUICC 芯片下发删除指令。")
                } else {
                    Text(importantSendable.isEmpty
                         ? "将仅针对当前连接的 eUICC 芯片下发删除指令并清除对应记录，不影响其他芯片的历史记录。"
                         : "注意：当前芯片包含 \(importantSendable.count) 条未上报的「安装/删除」重要通知，建议先对其上报并删，避免影响原二维码重下。")
                }
            }
        }
    }

    @ViewBuilder
    private func notificationRow(_ item: EUICCNotificationRecord) -> some View {
        let _ = metadataStore.items
        let info = usbReader.notificationIdentity(
            for: item.iccid,
            activeVoWiFiPhone: container.voWiFiManager.currentPhoneNumber
        )
        let isWorking = usbReader.activeNotificationID == item.id
        let isCurrentChip = !usbReader.euiccInfo.eid.isEmpty && item.eid == usbReader.euiccInfo.eid
        let primaryLabel: String = {
            if !info.displayLabel.isEmpty {
                return privacyManager.isPrivacyMaskEnabled
                    ? CountryCardTheme.maskPhoneNumber(info.displayLabel)
                    : info.displayLabel
            }
            if !item.iccid.isEmpty {
                return "已删卡 / 尾号 \(item.iccid.suffix(4))"
            }
            return "未知卡片"
        }()

        HStack(spacing: 12) {
            Text(info.flag)
                .font(.title2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(primaryLabel)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(info.displayLabel.isEmpty ? .secondary : .primary)
                        .lineLimit(1)
                    Text(item.operation.rawValue)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color(.tertiarySystemFill))
                        .clipShape(Capsule())
                    statusBadge(item.status)
                    if !isCurrentChip {
                        Text("其他芯片")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color(.tertiarySystemFill))
                            .clipShape(Capsule())
                    }
                }
                if !info.carrier.isEmpty || !item.iccid.isEmpty {
                    let iccidStr = privacyManager.isPrivacyMaskEnabled
                        ? privacyManager.maskIdentifier(item.iccid, keepPrefix: 4, keepSuffix: 4)
                        : item.iccid
                    let sub = [info.carrier, iccidStr].filter { !$0.isEmpty }.joined(separator: " · ")
                    Text(sub)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if !item.address.isEmpty {
                    Text(item.address)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("#\(item.seqNumber) · \(item.timestamp.formatted(date: .numeric, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                if let err = item.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            if isWorking {
                ProgressView()
            } else {
                let anyBusy = isBusyAny
                HStack(spacing: 14) {
                    if item.isOnCard && isCurrentChip && item.status != .sent {
                        Menu {
                            Button {
                                Task { await runSendSingle(item, removeAfterSend: true) }
                            } label: {
                                Label("上报并从卡内删除", systemImage: "paperplane.fill")
                            }
                            Button {
                                Task { await runSendSingle(item, removeAfterSend: false) }
                            } label: {
                                Label("仅上报（保留记录）", systemImage: "paperplane")
                            }
                        } label: {
                            Image(systemName: "paperplane")
                                .foregroundStyle(anyBusy ? Color.secondary : Color.blue)
                        }
                        .disabled(anyBusy)
                    }
                    Button(role: .destructive) {
                        deletingNotification = item
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(anyBusy ? Color.secondary : Color.red)
                    }
                    .buttonStyle(.plain)
                    .disabled(anyBusy)
                }
            }
        }
        .padding(.vertical, 3)
    }

    private var activeBanner: (message: String, isError: Bool)? {
        if let feedback = actionFeedback {
            return feedback
        }
        if let err = usbReader.lastError, !err.isEmpty {
            return (err, true)
        }
        return nil
    }

    private func runSendSingle(_ item: EUICCNotificationRecord, removeAfterSend: Bool) async {
        actionFeedback = nil
        await usbReader.sendNotification(item, removeAfterSend: removeAfterSend)
        if let err = usbReader.lastError {
            actionFeedback = (err, true)
        } else {
            actionFeedback = (
                removeAfterSend ? "通知 #\(item.seqNumber) 已上报并从卡内删除" : "通知 #\(item.seqNumber) 已上报",
                false
            )
        }
    }

    private func runSendBatch(_ targets: [EUICCNotificationRecord]) async {
        actionFeedback = nil
        let res = await usbReader.sendNotificationsBatch(targets, removeAfterSend: true)
        if res.failed > 0 {
            let detail = res.error.map { "：\($0)" } ?? ""
            actionFeedback = ("批量上报完成：成功 \(res.succeeded) 条，失败 \(res.failed) 条\(detail)", true)
        } else if res.succeeded > 0 {
            actionFeedback = ("已成功上报并删除 \(res.succeeded) 条通知", false)
        }
    }

    private func runRemoveSingle(_ item: EUICCNotificationRecord, forceLocalOnly: Bool) async {
        actionFeedback = nil
        let res = await usbReader.removeNotification(item, forceLocalOnly: forceLocalOnly)
        if !res.removed {
            actionFeedback = (res.error ?? "删除通知 #\(item.seqNumber) 失败", true)
        } else {
            actionFeedback = (
                forceLocalOnly ? "已仅从本机移除通知 #\(item.seqNumber)" : "已删除通知 #\(item.seqNumber)",
                false
            )
        }
    }

    private func runRemoveBatch(_ targets: [EUICCNotificationRecord], forceLocalOnly: Bool) async {
        actionFeedback = nil
        let res = await usbReader.removeNotifications(targets, forceLocalOnly: forceLocalOnly)
        if res.failedCount > 0 {
            let detail = res.error.map { "：\($0)" } ?? ""
            actionFeedback = ("批量清理完成：成功 \(res.removedCount) 条，失败 \(res.failedCount) 条\(detail)", true)
        } else if res.removedCount > 0 {
            actionFeedback = (
                forceLocalOnly ? "已从本机移除 \(res.removedCount) 条历史记录" : "已清理 \(res.removedCount) 条通知",
                false
            )
        }
    }

    @ViewBuilder
    private func statusBadge(_ status: EUICCNotificationStatus) -> some View {
        let color: Color = {
            switch status {
            case .sent: return .green
            case .pending: return .blue
            case .failed: return .red
            case .unretrievable: return .orange
            }
        }()
        Text(status.rawValue)
            .font(.caption2.weight(.medium))
            .foregroundStyle(color)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(color.opacity(0.12))
            .clipShape(Capsule())
    }
}
