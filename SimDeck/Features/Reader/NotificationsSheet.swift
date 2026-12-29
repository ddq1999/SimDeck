import SwiftUI

struct NotificationsSheet: View {
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject private var metadataStore = ProfileMetadataStore.shared
    @ObservedObject private var privacyManager = PrivacyManager.shared
    @Environment(\.dismiss) private var dismiss
    @State private var deletingNotification: EUICCNotificationRecord?
    @State private var showClearAllConfirm = false
    @State private var showClearSentConfirm = false

    private var sentNotifications: [EUICCNotificationRecord] {
        usbReader.notifications.filter { $0.status == .sent }
    }

    private var isBusyAny: Bool {
        usbReader.activeNotificationID != nil ||
        usbReader.isRefreshingNotifications ||
        usbReader.isBatchRemovingNotifications ||
        usbReader.isBusy ||
        usbReader.isDownloading
    }

    var body: some View {
        NavigationStack {
            List {
                if usbReader.isBatchRemovingNotifications {
                    Section {
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("正在批量清理卡内通知，请稍候…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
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
                    Section {
                        ForEach(usbReader.notifications) { item in
                            notificationRow(item)
                        }
                    } footer: {
                        Text("安装、启用、停用、删除 Profile 后卡上产生的通知可手动发送给运营商（SM-DP+），也支持「上报并删除」或从右上角菜单一键批量清理卡内积压通知。")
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
                        if !usbReader.notifications.isEmpty {
                            Menu {
                                if !sentNotifications.isEmpty {
                                    Button {
                                        showClearSentConfirm = true
                                    } label: {
                                        Label("清理已发通知 (\(sentNotifications.count))", systemImage: "checkmark.circle")
                                    }
                                }
                                Button(role: .destructive) {
                                    showClearAllConfirm = true
                                } label: {
                                    Label("清空全部通知 (\(usbReader.notifications.count))", systemImage: "trash")
                                }
                            } label: {
                                Image(systemName: "ellipsis.circle")
                            }
                            .disabled(isBusyAny)
                            .accessibilityLabel("批量清理通知")
                        }

                        Button {
                            Task { await usbReader.refreshNotifications() }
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
                if usbReader.connectedSlotName != nil && !usbReader.isBusy && !usbReader.isDownloading {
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
                Button("删除通知 #\(item.seqNumber)", role: .destructive) {
                    deletingNotification = nil
                    Task { await usbReader.removeNotification(item, forceLocalOnly: false) }
                }
                if item.isOnCard && item.lastError != nil {
                    Button("仅从本机移除（跳过芯片）", role: .destructive) {
                        deletingNotification = nil
                        Task { await usbReader.removeNotification(item, forceLocalOnly: true) }
                    }
                }
                Button("取消", role: .cancel) {
                    deletingNotification = nil
                }
            } message: { item in
                Text(item.isOnCard && item.status == .pending
                     ? "该通知尚未发送给运营商，删除后将从卡内一并清除且无法恢复。"
                     : "将清除该通知记录（若仍在当前芯片内则同步从卡内删除）。")
            }
            .confirmationDialog(
                "批量清理已发通知？",
                isPresented: $showClearSentConfirm,
                titleVisibility: .visible
            ) {
                Button("清理 \(sentNotifications.count) 条已发通知", role: .destructive) {
                    let targets = sentNotifications
                    Task { await usbReader.removeNotifications(targets) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将同步从当前 eUICC 芯片移除这些已上报的通知，释放芯片存储空间。")
            }
            .confirmationDialog(
                "清空全部 \(usbReader.notifications.count) 条通知？",
                isPresented: $showClearAllConfirm,
                titleVisibility: .visible
            ) {
                Button("清空全部通知（含卡内）", role: .destructive) {
                    let targets = usbReader.notifications
                    Task { await usbReader.removeNotifications(targets) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将同步向当前 eUICC 芯片下发删除指令并清除所有本机历史记录，未发送的待发通知删除后不可恢复。")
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
                                Task { await usbReader.sendNotification(item, removeAfterSend: true) }
                            } label: {
                                Label("上报并从卡内删除", systemImage: "paperplane.fill")
                            }
                            Button {
                                Task { await usbReader.sendNotification(item, removeAfterSend: false) }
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
