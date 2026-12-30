import SwiftUI
import UIKit
import CryptoKit

/// Advanced eUICC / USIM Engineering Toolbox:
/// 1. eUICCInfo2 Inspector (SGP.22 version, firmware, NV/RAM, trusted GSMA CI list)
/// 2. Legacy USIM EF_SMS reader (reads SMS stored on physical SIM cards and imports into SimDeck)
/// 3. Interactive APDU console with presets & SW status decoder
struct EUICCToolboxSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject private var patrolScheduler = ProfilePatrolScheduler.shared

    enum ToolTab: String, CaseIterable, Identifiable {
        case info2 = "芯片 Info2"
        case efSMS = "卡内短信"
        case apdu = "APDU 终端"

        var id: String { rawValue }
    }

    @State private var tab: ToolTab = .info2

    // Tab 1: Info2
    @State private var info2: USBSmartCardReaderManager.EUICCInfo2Report?
    @State private var info2Loading = false
    @State private var info2Error: String?

    // Tab 2: EF_SMS
    @State private var storedSMS: [USBSmartCardReaderManager.StoredSIMSMSItem] = []
    @State private var smsLoading = false
    @State private var smsStatus: String?
    @State private var hasImportedCardSMS = false

    // Tab 3: APDU Console
    @State private var apduInput = "00 A4 04 00 10 A0 00 00 05 59 10 10 FF FF FF FF 89 00 00 01 00"
    @State private var apduRunning = false
    @State private var apduError: String?
    @State private var apduHistory: [USBSmartCardReaderManager.APDUConsoleResult] = []

    private let presets: [(title: String, hex: String)] = [
        ("选择 ISD-R (eUICC)", "00 A4 04 00 10 A0 00 00 05 59 10 10 FF FF FF FF 89 00 00 01 00"),
        ("查询 EID (ES10c)", "80 E2 91 00 06 BF 3E 03 5C 01 5A 00"),
        ("查询 eUICCInfo2", "80 E2 91 00 03 BF 22 00 00"),
        ("选择 USIM AID", "00 A4 04 04 07 A0 00 00 00 87 10 02"),
        ("选择 EF_ICCID (2FE2)", "00 A4 00 0C 02 2F E2")
    ]

    private var isAnyOperationRunning: Bool {
        info2Loading || smsLoading || apduRunning || usbReader.hasActiveCardOperation || patrolScheduler.isPatrolling
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("工具", selection: $tab) {
                    ForEach(ToolTab.allCases) { t in
                        Text(t.rawValue).tag(t)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(isAnyOperationRunning)
                .padding(.horizontal)
                .padding(.vertical, 10)
                .background(Color(.systemGroupedBackground))

                if patrolScheduler.isPatrolling {
                    HStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text("多卡巡检进行中，已暂时锁定工程箱操作")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("停止巡检") {
                            patrolScheduler.stopPatrol()
                        }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(.orange)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.12))
                }

                switch tab {
                case .info2: info2View
                case .efSMS: efSMSView
                case .apdu: apduView
                }
            }
            .navigationTitle("eUICC 工程工具箱")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(info2Loading || smsLoading || apduRunning)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .disabled(info2Loading || smsLoading || apduRunning)
                }
            }
        }
    }

    // MARK: - Tab 1: EUICCInfo2

    private var info2View: some View {
        Form {
            Section {
                Button {
                    Task { await loadInfo2() }
                } label: {
                    HStack {
                        Label("读取 eUICCInfo2 (BF22)", systemImage: "cpu")
                        Spacer()
                        if info2Loading { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isAnyOperationRunning || usbReader.connectedSlotName == nil)

                if let info2Error {
                    Text(info2Error).font(.caption).foregroundStyle(.red)
                }
            } footer: {
                Text("通过 ES10b GetEUICCInfo2 查询芯片 SGP.22 版本、固件版本、剩余存储及内置信任的 GSMA 根证书（CI）列表。")
            }

            if let r = info2 {
                Section("芯片基础信息") {
                    LabeledContent("SGP.22 SVN", value: r.svn)
                    LabeledContent("Profile 版本", value: r.profileVersion)
                    LabeledContent("固件版本", value: r.firmwareVersion)
                    if let nv = r.freeNonVolatileBytes {
                        LabeledContent("空闲 NV 存储", value: ByteCountFormatter.string(fromByteCount: Int64(nv), countStyle: .binary))
                    }
                    if let ram = r.freeVolatileBytes {
                        LabeledContent("空闲 RAM", value: ByteCountFormatter.string(fromByteCount: Int64(ram), countStyle: .binary))
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text("ATR").font(.caption).foregroundStyle(.secondary)
                        Text(r.atr).font(.caption2.monospaced()).textSelection(.enabled)
                    }
                }

                Section("已信任根证书 CI（验证 \(r.ciPKIDsForVerification.count) / 签名 \(r.ciPKIDsForSigning.count)）") {
                    if r.ciPKIDsForVerification.isEmpty && r.ciPKIDsForSigning.isEmpty {
                        Text("未解析到 CI 列表").font(.caption).foregroundStyle(.secondary)
                    } else {
                        let allCIs = Array(Set(r.ciPKIDsForVerification + r.ciPKIDsForSigning)).sorted()
                        ForEach(allCIs, id: \.self) { ci in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(Self.knownCIName(ci))
                                    .font(.caption.weight(.semibold))
                                Text(ci)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }

                Section("原始 TLV (Hex)") {
                    Text(r.rawHex)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                        .lineLimit(8)
                    Button("复制原始 Hex") {
                        UIPasteboard.general.string = r.rawHex
                    }
                    .font(.caption)
                }
            }
        }
    }

    // MARK: - Tab 2: EF_SMS

    private var efSMSView: some View {
        Form {
            Section {
                Button {
                    Task { await loadCardSMS() }
                } label: {
                    HStack {
                        Label("读取 SIM 卡内残留短信 (EF_SMS)", systemImage: "tray.and.arrow.down")
                        Spacer()
                        if smsLoading { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isAnyOperationRunning || usbReader.connectedSlotName == nil)

                if !storedSMS.isEmpty {
                    Button {
                        importAllCardSMS()
                    } label: {
                        Label(
                            hasImportedCardSMS ? "已导入全部 \(storedSMS.count) 条到信息页" : "一键导入全部 \(storedSMS.count) 条到信息页",
                            systemImage: hasImportedCardSMS ? "checkmark.circle.fill" : "square.and.arrow.down.on.square"
                        )
                    }
                    .disabled(hasImportedCardSMS)
                }

                if let smsStatus {
                    Text(smsStatus).font(.caption).foregroundStyle(.secondary)
                }
            } footer: {
                Text("适用于实体 SIM 卡或启用中的 USIM，直接读取芯片 6F3C (EF_SMS) 存储槽中保存的历史传统短信。")
            }

            if !storedSMS.isEmpty {
                Section("卡内短信记录 (\(storedSMS.count))") {
                    ForEach(storedSMS) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("#\(item.id) · \(item.sender)")
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(String(format: "0x%02X", item.statusByte))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.text)
                                .font(.caption)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
    }

    // MARK: - Tab 3: APDU Console

    private var apduView: some View {
        Form {
            Section("快捷指令模板") {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(presets, id: \.title) { p in
                            Button(p.title) {
                                apduInput = p.hex
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(isAnyOperationRunning)
                        }
                    }
                    .padding(.vertical, 2)
                }
            }

            Section {
                TextField("输入十六进制 APDU（如 00 A4 04 00 ...）", text: $apduInput, axis: .vertical)
                    .font(.footnote.monospaced())
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .lineLimit(2...4)
                    .disabled(isAnyOperationRunning)

                Button {
                    Task { await sendAPDU() }
                } label: {
                    HStack {
                        Label("发送 APDU 指令", systemImage: "paperplane.fill")
                        Spacer()
                        if apduRunning { ProgressView().controlSize(.small) }
                    }
                }
                .disabled(isAnyOperationRunning || usbReader.connectedSlotName == nil || apduInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let apduError {
                    Text(apduError).font(.caption).foregroundStyle(.red)
                }
            } header: {
                Text("交互式 APDU 发送")
            } footer: {
                Text("仅建议极客排障使用。请勿随意发送含删除/擦除语义的专有指令。")
            }

            if !apduHistory.isEmpty {
                Section("响应历史") {
                    ForEach(apduHistory) { rec in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("SW: \(rec.swHex)")
                                    .font(.caption.weight(.bold).monospaced())
                                    .foregroundStyle(rec.isSuccess ? .green : .orange)
                                Text(rec.swMeaning)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Text("TX: \(rec.commandHex)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                            Text("RX: \(rec.responseHex)")
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                    }
                    Button("清空历史", role: .destructive) {
                        apduHistory.removeAll()
                    }
                    .font(.caption)
                }
            }
        }
    }

    // MARK: - Actions

    private func loadInfo2() async {
        guard !isAnyOperationRunning else { return }
        info2Loading = true
        info2Error = nil
        defer { info2Loading = false }
        do {
            info2 = try await usbReader.readEUICCInfo2()
        } catch {
            info2Error = error.localizedDescription
        }
    }

    private func loadCardSMS() async {
        guard !isAnyOperationRunning else { return }
        smsLoading = true
        smsStatus = nil
        hasImportedCardSMS = false
        defer { smsLoading = false }
        do {
            let list = try await usbReader.readCardStoredSMS()
            storedSMS = list
            smsStatus = list.isEmpty ? "芯片 EF_SMS 中未发现残留短信" : "成功读取 \(list.count) 条卡内历史短信"
        } catch {
            smsStatus = "读取失败：\(error.localizedDescription)"
        }
    }

    private func importAllCardSMS() {
        guard !hasImportedCardSMS else { return }
        let iccid = usbReader.profiles.first(where: \.isEnabled)?.iccid ?? usbReader.fallbackICCID ?? usbReader.usimIdentity?.imsi ?? ""
        let plmn = usbReader.usimIdentity?.plmn ?? ""
        let msgs = storedSMS.map { item in
            SMSMessage(
                id: Self.deterministicSMSUUID(iccid: iccid, recordIndex: item.id, sender: item.sender, body: item.text),
                peer: item.sender,
                body: item.text,
                direction: .incoming,
                status: "卡内导入(#\(item.id))",
                plmn: plmn,
                recipient: voWiFiManager.currentPhoneNumber
            )
        }
        let res = voWiFiManager.smsStore.mergeAll(msgs)
        hasImportedCardSMS = true
        if res.skippedDuplicates > 0 {
            smsStatus = "✅ 新增导入 \(res.addedKept) 条，自动跳过 \(res.skippedDuplicates) 条重复短信"
        } else {
            smsStatus = "✅ 已导入 \(res.addedKept) 条卡内短信到「信息」页"
        }
    }

    private static func deterministicSMSUUID(iccid: String, recordIndex: Int, sender: String, body: String) -> UUID {
        let key = "\(iccid)|\(recordIndex)|\(sender)|\(body)"
        let digest = Array(SHA256.hash(data: Data(key.utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // RFC 4122 version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private func sendAPDU() async {
        guard !isAnyOperationRunning else { return }
        apduRunning = true
        apduError = nil
        defer { apduRunning = false }
        do {
            let res = try await usbReader.sendRawAPDUHex(apduInput)
            apduHistory.insert(res, at: 0)
            if apduHistory.count > 20 { apduHistory = Array(apduHistory.prefix(20)) }
        } catch {
            apduError = error.localizedDescription
        }
    }

    private static func knownCIName(_ hex: String) -> String {
        let upper = hex.uppercased()
        if upper.hasPrefix("81370F5125D0B1D4") { return "GSMA RSP2 Root CI1 (Symantec/DigiCert 商用主根)" }
        if upper.hasPrefix("B9E5C9B6") { return "GSMA RSP2 Root CI2 (商用根)" }
        if upper.hasPrefix("F54172BDF98A95D6") { return "GSMA Test CI (测试根证书)" }
        return "根证书 PKID"
    }
}
