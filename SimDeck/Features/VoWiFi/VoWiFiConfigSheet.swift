import SwiftUI

struct VoWiFiConfigSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var voWiFiManager: VoWiFiManager
    let identity: USIMIdentity?
    @State private var showEPDGChecker = false
    @State private var presetAppliedToast: String?
    @State private var pcapURL: URL?
    @State private var pcapStatus: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("可选：自定义 IMEI（仅存本机，留空使用默认）", text: $voWiFiManager.customIMEI)
                        .keyboardType(.numberPad)
                        .font(.footnote.monospaced())
                } header: {
                    Text("设备标识 (IMEI)")
                } footer: {
                    Text("部分运营商在认证阶段会核对设备标识；如不需要可留空，仅保存在本机。")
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
                    LabeledContent("IP", value: "ipv4")
                    LabeledContent("IPsec", value: "on")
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
                    ForEach(CarrierVoWiFiPreset.builtIn) { preset in
                        Button {
                            voWiFiManager.customAPN = preset.apn
                            voWiFiManager.customIMSDomain = preset.imsDomain
                            voWiFiManager.customSMSC = preset.smsc
                            voWiFiManager.useDoHBypassFakeIP = preset.recommendDoH
                            presetAppliedToast = "已套用 \(preset.name) 推荐配置"
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text("\(preset.flag) \(preset.name)")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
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
                    if let presetAppliedToast {
                        Text("✅ \(presetAppliedToast)")
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                } header: {
                    Text("运营商 VoWiFi 一键预设")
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
                        LabeledContent("内网 IPv4", value: tunnel.innerIPv4)
                        LabeledContent("P-CSCF", value: tunnel.pcscfAddresses.joined(separator: ", "))
                        LabeledContent("ESP Out SPI", value: tunnel.responderSPI.map { String(format: "%02X", $0) }.joined())
                        LabeledContent("ESP In SPI", value: tunnel.initiatorSPI.map { String(format: "%02X", $0) }.joined())
                    }
                }
            }
            .navigationTitle("查看 / 修改配置")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showEPDGChecker) {
                EPDGCheckSheet(voWiFiManager: voWiFiManager, activeIdentity: identity)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
