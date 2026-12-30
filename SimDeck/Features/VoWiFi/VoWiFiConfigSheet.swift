import SwiftUI

struct VoWiFiConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var voWiFiManager: VoWiFiManager
    let identity: USIMIdentity?
    @State private var showEPDGChecker = false
    @State private var showPresetPicker = false
    @State private var presetAppliedToast: String?
    @State private var pcapURL: URL?
    @State private var pcapStatus: String?
    @State private var socks5PasswordDraft = ""
    @State private var isSyncingPassword = false
    @State private var isTestingSocks5 = false
    @State private var socks5TestResult: String?
    @State private var socks5TestTask: Task<Void, Never>?

    private var matchingPresets: [CarrierVoWiFiPreset] {
        guard let plmn = identity?.plmn, !plmn.isEmpty else { return [] }
        return CarrierVoWiFiPreset.builtIn.filter { $0.plmn == plmn }
    }

    private func syncPasswordForActivePolicy() {
        isSyncingPassword = true
        defer { isSyncingPassword = false }
        if !voWiFiManager.activePolicyKey.isEmpty {
            socks5PasswordDraft = VoWiFiCardPolicyStore.shared.socks5Password(forKey: voWiFiManager.activePolicyKey)
        } else {
            socks5PasswordDraft = ""
        }
    }

    private func applyPreset(_ preset: CarrierVoWiFiPreset) {
        voWiFiManager.customAPN = preset.apn
        voWiFiManager.customSMSC = preset.smsc
        voWiFiManager.useDoHBypassFakeIP = preset.recommendDoH

        var notes: [String] = []
        if let activePLMN = identity?.plmn, !activePLMN.isEmpty, activePLMN != preset.plmn {
            // Avoid poisoning IMS Domain with a mismatched PLMN (e.g. applying 23415 preset to a 23487 SIM)
            voWiFiManager.customIMSDomain = ""
            notes.append("当前卡 PLMN \(activePLMN) 与预设 \(preset.plmn) 不同，IMS Domain 保持自动推导")
        } else {
            voWiFiManager.customIMSDomain = preset.imsDomain
        }

        let isUKOrLebara = preset.plmn.hasPrefix("234") || preset.id.hasPrefix("lebara-")
        if isUKOrLebara,
           voWiFiManager.deviceModelPreset == .custom,
           voWiFiManager.customIMEI.filter(\.isNumber).isEmpty {
            voWiFiManager.deviceModelPreset = .iPhone16Pro
            notes.append("已自动启用 iPhone 16 Pro 模拟 IMEI 以防 403 拒签")
        }

        if notes.isEmpty {
            presetAppliedToast = "已套用 \(preset.name) 推荐配置"
        } else {
            presetAppliedToast = "已套用 \(preset.name)（\(notes.joined(separator: "；"))）"
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "simcard.2.fill")
                            .foregroundStyle(Color.accentColor)
                        Text(voWiFiManager.activePolicyLabel)
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text("自动按卡记忆")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("卡策略作用域")
                }

                Section {
                    Picker("VoWiFi 终端机型", selection: $voWiFiManager.deviceModelPreset) {
                        ForEach(VoWiFiDeviceModelPreset.allCases) { model in
                            Text(model.displayName).tag(model)
                        }
                    }
                    if voWiFiManager.deviceModelPreset == .custom {
                        TextField("可选：自定义 15 位 IMEI（仅存本机，留空使用默认）", text: $voWiFiManager.customIMEI)
                            .keyboardType(.numberPad)
                            .font(.footnote.monospaced())
                        let digits = voWiFiManager.customIMEI.filter(\.isNumber)
                        if !digits.isEmpty && digits.count != 15 {
                            Text("当前已输入 \(digits.count) 位数字，需满 15 位才会在 IKEv2/SIP 中生效")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                        }
                    } else {
                        let gen = voWiFiManager.effectiveIMEI(for: identity)
                        LabeledContent("机型模拟 IMEI") {
                            Text(gen.count >= 8 ? "\(gen.prefix(8))•••\(gen.suffix(4))" : gen)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("设备标识 (IMEI / 终端机型)")
                } footer: {
                    Text("按当前 SIM 卡独立保存。选择预设机型会为该卡生成固定且通过 Luhn 校验的 15 位 IMEI（用于 IKEv2 DEVICE_IDENTITY 与 SIP +sip.instance）；也可切回「自定义」手动填写或留空。")
                }

                Section("IMS") {
                    LabeledContent("Domain") {
                        TextField(identity?.defaultIMSDomain ?? "自动按 PLMN 推导", text: $voWiFiManager.customIMSDomain)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    LabeledContent("APN (IDr)") {
                        TextField("ims", text: $voWiFiManager.customAPN)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    LabeledContent("ePDG") {
                        TextField(identity?.defaultEPDGHost ?? "自动按 PLMN 推导", text: $voWiFiManager.customEPDGOverride)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    Toggle("连接时自动用 DoH 绕过 Fake-IP", isOn: $voWiFiManager.useDoHBypassFakeIP)
                        .font(.caption)
                    HStack {
                        Text("真实 ePDG IP (DoH)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if voWiFiManager.isRefreshingEPDG {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(voWiFiManager.cachedRealEPDGIP.isEmpty ? "未获取" : voWiFiManager.cachedRealEPDGIP)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Button("更新") {
                                Task { await voWiFiManager.refreshRealEPDGIP(for: identity) }
                            }
                            .font(.caption)
                            .disabled(identity == nil)
                        }
                    }
                    Button {
                        showEPDGChecker = true
                    } label: {
                        Label("检测号码能否拉起 Wi-Fi Calling (ePDG)", systemImage: "antenna.radiowaves.left.and.right")
                            .font(.caption)
                    }
                    LabeledContent("P-CSCF") {
                        TextField("留空自动获取", text: $voWiFiManager.customPCSCFOverride)
                            .multilineTextAlignment(.trailing)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.caption.monospaced())
                    }
                    LabeledContent("SMSC") {
                        TextField(identity.flatMap { $0.smsc.isEmpty ? nil : $0.smsc } ?? "自动读取卡内/预设", text: $voWiFiManager.customSMSC)
                            .multilineTextAlignment(.trailing)
                            .keyboardType(.phonePad)
                            .font(.caption.monospaced())
                    }
                    LabeledContent("IP", value: "IPv4 / IPv6 双栈")
                    LabeledContent("IPsec", value: "on (CBC / GCM-16)")
                    if let identity {
                        VStack(alignment: .leading, spacing: 3) {
                            Text("NAI").font(.caption).foregroundStyle(.secondary)
                            Text(identity.eapAKANAI)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }
                }

                Section("IKE / ESP") {
                    LabeledContent("IKE", value: voWiFiManager.negotiatedIKESummary)
                        .font(.caption.monospaced())
                    LabeledContent("ESP", value: voWiFiManager.negotiatedESPSummary)
                        .font(.caption.monospaced())
                    Stepper("Keepalive: \(voWiFiManager.keepaliveSeconds)s", value: $voWiFiManager.keepaliveSeconds, in: 10...60, step: 5)
                    Toggle("后台保活（切后台不掉线）", isOn: $voWiFiManager.enableBackgroundKeepAlive)
                    Text("开启后在 VoWiFi 运行期间使用静音混音维持 UDP 隧道，不打断音乐/视频；断开 VoWiFi 后自动释放。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Toggle("断线自动重连（默认关闭）", isOn: $voWiFiManager.autoReconnectEnabled)
                    if voWiFiManager.autoReconnectEnabled {
                        Stepper("最多自动重试：\(voWiFiManager.autoReconnectMaxAttempts) 次", value: $voWiFiManager.autoReconnectMaxAttempts, in: 1...5)
                        Text("意外断线后将按指数退避（5s → 15s → 45s…）自动重连；重连成功或耗尽次数后向 Telegram 汇报结果。手动断开或切卡会立即取消重连。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("关闭状态下，断线将直接发送 Telegram 通知，不自动重连。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Toggle("为此卡启用 SOCKS5 UDP 前置代理", isOn: $voWiFiManager.socks5ProxyEnabled)
                    if voWiFiManager.socks5ProxyEnabled {
                        LabeledContent("代理地址") {
                            TextField("如 192.168.1.2 或 100.x.y.z", text: $voWiFiManager.socks5ProxyHost)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption.monospaced())
                        }
                        LabeledContent("端口") {
                            TextField("1080", value: $voWiFiManager.socks5ProxyPort, format: .number.grouping(.never))
                                .multilineTextAlignment(.trailing)
                                .keyboardType(.numberPad)
                                .font(.caption.monospaced())
                        }
                        if !(1...65535).contains(voWiFiManager.socks5ProxyPort) {
                            Text("端口号须在 1–65535 之间")
                                .font(.caption2)
                                .foregroundStyle(.red)
                        }
                        LabeledContent("用户名") {
                            TextField("可选", text: $voWiFiManager.socks5ProxyUsername)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption.monospaced())
                        }
                        LabeledContent("密码") {
                            SecureField("可选（存 Keychain）", text: $socks5PasswordDraft)
                                .multilineTextAlignment(.trailing)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.caption.monospaced())
                                .onChange(of: socks5PasswordDraft) { _, newValue in
                                    guard !isSyncingPassword, !voWiFiManager.activePolicyKey.isEmpty else { return }
                                    VoWiFiCardPolicyStore.shared.setSocks5Password(newValue, forKey: voWiFiManager.activePolicyKey)
                                }
                        }
                        Button {
                            socks5TestTask?.cancel()
                            isTestingSocks5 = true
                            socks5TestResult = nil
                            let policyKey = voWiFiManager.activePolicyKey
                            let cfg = SOCKS5ProxyConfig(
                                host: voWiFiManager.socks5ProxyHost,
                                port: UInt16(clamping: voWiFiManager.socks5ProxyPort),
                                username: voWiFiManager.socks5ProxyUsername,
                                password: socks5PasswordDraft
                            )
                            socks5TestTask = Task {
                                let res = await SOCKS5UDPClient.testUDPAssociate(proxy: cfg)
                                await MainActor.run {
                                    guard !Task.isCancelled, policyKey == voWiFiManager.activePolicyKey else { return }
                                    isTestingSocks5 = false
                                    socks5TestResult = res.summary
                                    socks5TestTask = nil
                                    if res.ok {
                                        SimDeckHaptics.success()
                                    } else {
                                        SimDeckHaptics.error()
                                    }
                                }
                            }
                        } label: {
                            HStack {
                                if isTestingSocks5 {
                                    ProgressView().controlSize(.small)
                                } else {
                                    Image(systemName: "network.badge.shield.half.filled")
                                }
                                Text(isTestingSocks5 ? "正在测试 UDP Associate…" : "测试 SOCKS5 UDP 连通性")
                            }
                            .font(.caption.weight(.semibold))
                        }
                        .disabled(
                            isTestingSocks5
                            || voWiFiManager.socks5ProxyHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !(1...65535).contains(voWiFiManager.socks5ProxyPort)
                        )

                        if let socks5TestResult {
                            Text(socks5TestResult)
                                .font(.caption2)
                                .foregroundStyle(socks5TestResult.hasPrefix("✅") ? .green : .red)
                        }
                    }
                } header: {
                    Text("按卡 SOCKS5 UDP 代理 (RFC 1928)")
                } footer: {
                    Text("仅对当前 SIM 卡的 IKEv2 / ESP 流量生效，可为欧美/亚太等不同运营商卡分别指向局域网/软路由中支持 UDP Associate 的 SOCKS5 节点。")
                }

                Section {
                    if !matchingPresets.isEmpty {
                        ForEach(matchingPresets) { preset in
                            Button {
                                applyPreset(preset)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text("✨ 匹配当前卡：\(preset.flag) \(preset.name)")
                                            .font(.subheadline.weight(.semibold))
                                            .foregroundStyle(.blue)
                                        Spacer()
                                        Text("PLMN \(preset.plmn)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(preset.tip)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    Button {
                        showPresetPicker = true
                    } label: {
                        HStack {
                            Label("浏览全球 \(CarrierVoWiFiPreset.builtIn.count) 家运营商预设（支持搜索）", systemImage: "globe.asia.australia")
                                .font(.subheadline)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    if let presetAppliedToast {
                        Text("✅ \(presetAppliedToast)")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                } header: {
                    Text("运营商 VoWiFi 一键预设")
                } footer: {
                    Text("覆盖欧洲、北美（3位 MNC）、港澳台、日韩、东南亚、澳新及中东主流与小众运营商。")
                }

                Section {
                    HStack {
                        Text("已捕获诊断帧（脱敏 SIP + RTP 头）")
                            .font(.caption)
                        Spacer()
                        Text("\(VoWiFiPacketTracer.shared.frameCount) 帧")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 12) {
                        Button {
                            if let url = VoWiFiPacketTracer.shared.exportPCAPFile() {
                                pcapURL = url
                                pcapStatus = "已生成脱敏抓包文件，可拖入 Wireshark 分析"
                            } else {
                                pcapStatus = "暂无可导出的 SIP/RTP 抓包记录，请先拉起 VoWiFi"
                            }
                        } label: {
                            Label("生成 .pcap 文件", systemImage: "waveform.path.ecg.rectangle")
                        }
                        if let pcapURL {
                            ShareLink(item: pcapURL) {
                                Label("分享 .pcap", systemImage: "square.and.arrow.up")
                            }
                        }
                        Spacer()
                        Button("清空", role: .destructive) {
                            VoWiFiPacketTracer.shared.clear()
                            pcapURL = nil
                            pcapStatus = "已清空抓包缓冲"
                        }
                        .font(.caption)
                    }
                    if let pcapStatus {
                        Text(pcapStatus)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Wireshark 抓包诊断 (PCAP)")
                } footer: {
                    Text("仅记录脱敏后的内层 SIP 信令与 12 字节 RTP 头，不包含 IKE/ESP 私钥及语音音频内容。")
                }

                if let tunnel = voWiFiManager.espTunnel {
                    Section("当前隧道信息") {
                        if !tunnel.innerIPv4.isEmpty {
                            LabeledContent("内网 IPv4", value: tunnel.innerIPv4)
                        }
                        if !tunnel.innerIPv6.isEmpty {
                            LabeledContent("内网 IPv6", value: tunnel.innerIPv6)
                        }
                        if !tunnel.pcscfAddresses.isEmpty {
                            LabeledContent("P-CSCF (IPv4)", value: tunnel.pcscfAddresses.joined(separator: ", "))
                        }
                        if !tunnel.pcscfIPv6Addresses.isEmpty {
                            LabeledContent("P-CSCF (IPv6)", value: tunnel.pcscfIPv6Addresses.joined(separator: ", "))
                        }
                        LabeledContent("ESP 加密模式", value: tunnel.isAEAD ? "AEAD (AES-GCM-16)" : "AES-CBC + HMAC")
                        LabeledContent("ESP Out SPI", value: tunnel.responderSPI.map { String(format: "%02X", $0) }.joined())
                        LabeledContent("ESP In SPI", value: tunnel.initiatorSPI.map { String(format: "%02X", $0) }.joined())
                    }
                }
            }
            .navigationTitle("查看 / 修改配置")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                syncPasswordForActivePolicy()
            }
            .onChange(of: voWiFiManager.activePolicyKey) { _, _ in
                socks5TestTask?.cancel()
                socks5TestTask = nil
                isTestingSocks5 = false
                syncPasswordForActivePolicy()
                socks5TestResult = nil
                presetAppliedToast = nil
            }
            .onChange(of: voWiFiManager.socks5ProxyEnabled) { _, enabled in
                if !enabled {
                    socks5TestTask?.cancel()
                    socks5TestTask = nil
                    isTestingSocks5 = false
                }
            }
            .onDisappear {
                socks5TestTask?.cancel()
                socks5TestTask = nil
                isTestingSocks5 = false
            }
            .sheet(isPresented: $showEPDGChecker) {
                EPDGCheckSheet(voWiFiManager: voWiFiManager, activeIdentity: identity)
            }
            .sheet(isPresented: $showPresetPicker) {
                CarrierPresetPickerSheet(currentPLMN: identity?.plmn) { preset in
                    applyPreset(preset)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

private struct CarrierPresetPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let currentPLMN: String?
    let onSelect: (CarrierVoWiFiPreset) -> Void
    @State private var query = ""

    private var filtered: [CarrierVoWiFiPreset] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = CarrierVoWiFiPreset.builtIn
        guard !q.isEmpty else {
            if let plmn = currentPLMN, !plmn.isEmpty {
                let matched = base.filter { $0.plmn == plmn }
                let others = base.filter { $0.plmn != plmn }
                return matched + others
            }
            return base
        }
        return base.filter {
            $0.name.lowercased().contains(q)
                || $0.plmn.contains(q)
                || $0.imsDomain.lowercased().contains(q)
                || $0.tip.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List(filtered) { preset in
                Button {
                    onSelect(preset)
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text("\(preset.flag) \(preset.name)")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer()
                            if let plmn = currentPLMN, preset.plmn == plmn {
                                Text("匹配当前卡")
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.blue.opacity(0.15), in: Capsule())
                                    .foregroundStyle(.blue)
                            }
                            Text("PLMN \(preset.plmn)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Text(preset.tip)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
            }
            .searchable(text: $query, prompt: "搜索国家、运营商或 PLMN（如 310260 / 德国 / AIS）")
            .navigationTitle("全球运营商预设 (\(CarrierVoWiFiPreset.builtIn.count))")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }
}
