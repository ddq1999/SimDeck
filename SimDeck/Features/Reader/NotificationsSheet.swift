import SwiftUI

struct NotificationsSheet: View {
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @Environment(\.dismiss) private var dismiss
    @State private var deletingNotification: EUICCNotificationRecord?

    var body: some View {
        NavigationStack {
            List {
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
                        Text("安装、启用、停用、删除 Profile 后卡上产生的通知可手动发送给运营商（SM-DP+）；每条都在本机留存，只有你手动删除才会消失。")
                    }
                }
            }
            .navigationTitle("通知记录")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(usbReader.activeNotificationID != nil)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                        .disabled(usbReader.activeNotificationID != nil)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await usbReader.refreshNotifications() }
                    } label: {
                        if usbReader.isRefreshingNotifications {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(usbReader.isRefreshingNotifications || usbReader.activeNotificationID != nil || usbReader.isBusy || usbReader.connectedSlotName == nil)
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
                    Task { await usbReader.removeNotification(item) }
                }
                Button("取消", role: .cancel) {
                    deletingNotification = nil
                }
            } message: { item in
                Text(item.isOnCard && item.status == .pending
                     ? "该通知尚未发送给运营商，删除后将从卡内一并清除且无法恢复。"
                     : "将清除该通知记录（若仍在当前芯片内则同步从卡内删除）。")
            }
        }
    }

    @ViewBuilder
    private func notificationRow(_ item: EUICCNotificationRecord) -> some View {
        let isWorking = usbReader.activeNotificationID == item.id
        let isCurrentChip = !usbReader.euiccInfo.eid.isEmpty && item.eid == usbReader.euiccInfo.eid
        HStack(spacing: 12) {
            Text(item.flagEmoji)
                .font(.title2)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.operation.rawValue)
                        .font(.subheadline.weight(.semibold))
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
                if !item.iccid.isEmpty {
                    Text(item.iccid)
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
                let anyBusy = usbReader.activeNotificationID != nil || usbReader.isRefreshingNotifications || usbReader.isBusy
                HStack(spacing: 14) {
                    if item.isOnCard && isCurrentChip {
                        Button {
                            Task { await usbReader.sendNotification(item) }
                        } label: {
                            Image(systemName: "paperplane")
                                .foregroundStyle(anyBusy ? Color.secondary : Color.blue)
                        }
                        .buttonStyle(.plain)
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
