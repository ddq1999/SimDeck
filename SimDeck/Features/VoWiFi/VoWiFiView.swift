import SwiftUI

struct VoWiFiView: View {
    @ObservedObject var usbReader: USBSmartCardReaderManager
    @ObservedObject var voWiFiManager: VoWiFiManager
    @ObservedObject private var diag = VoWiFiDiagnosticsTracker.shared

    var body: some View {
        List {
                Section {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        let now = (voWiFiManager.isReady || voWiFiManager.isRunning) ? ctx.date : (diag.segments.last?.endedAt ?? ctx.date)
                        VStack(alignment: .leading, spacing: 12) {
                            HStack(spacing: 10) {
                                diagMetric(
                                    title: "连接成功率",
                                    value: diag.totalAttempts > 0 ? String(format: "%.0f%%", diag.successRatePercent) : "—",
                                    sub: "\(diag.successfulAttempts)/\(diag.totalAttempts)"
                                )
                                diagMetric(
                                    title: "注册耗时",
                                    value: diag.avgRegistrationSeconds.map { String(format: "%.2fs", $0) } ?? "—",
                                    sub: diag.lastRegistrationMs.map { String(format: "最近 %.2fs", Double($0) / 1000.0) } ?? "无采样"
                                )
                                diagMetric(
                                    title: "断线次数",
                                    value: "\(diag.disconnectCount)",
                                    sub: diag.disconnectCount == 0 ? "无中断" : "重连 \(diag.reconnectCount) 次"
                                )
                                diagMetric(
                                    title: "IMS 在线率",
                                    value: String(format: "%.1f%%", diag.imsUptimePercent(now: now)),
                                    sub: voWiFiManager.isReady ? diag.formattedUptime(at: now) : "离线"
                                )
                            }

                            if !diag.segments.isEmpty {
                                let recent = Array(diag.segments.suffix(24))
                                let rawDurs = recent.map { max(1.0, $0.durationSeconds(now: now)) }
                                let totalDur = max(1.0, rawDurs.reduce(0.0, +))
                                VStack(alignment: .leading, spacing: 6) {
                                    HStack {
                                        Text("状态时序（近 \(recent.count) 段）")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text(voWiFiManager.isReady ? "● 已注册" : "○ 未注册")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(voWiFiManager.isReady ? .green : .secondary)
                                    }
                                    GeometryReader { geo in
                                        let gap: CGFloat = 1.5
                                        let usable = max(1, geo.size.width - gap * CGFloat(max(0, recent.count - 1)))
                                        let minW: CGFloat = min(4, usable / CGFloat(max(1, recent.count)))
                                        let rawWidths = rawDurs.map { max(minW, usable * CGFloat($0 / totalDur)) }
                                        let widthSum = max(1, rawWidths.reduce(0, +))
                                        let scale = usable / widthSum
                                        HStack(spacing: gap) {
                                            ForEach(Array(recent.enumerated()), id: \.element.id) { idx, seg in
                                                RoundedRectangle(cornerRadius: 3)
                                                    .fill(segmentColor(seg.state))
                                                    .frame(width: max(2, rawWidths[idx] * scale))
                                            }
                                        }
                                        .animation(SimDeckMotion.outExpo, value: recent.count)
                                    }
                                    .frame(height: 10)
                                    .clipped()

                                    ForEach(Array(recent.suffix(4).reversed())) { seg in
                                        HStack(spacing: 6) {
                                            Circle()
                                                .fill(segmentColor(seg.state))
                                                .frame(width: 6, height: 6)
                                            Text("\(seg.startedAt.formatted(date: .omitted, time: .standard))–\((seg.endedAt ?? now).formatted(date: .omitted, time: .standard))")
                                                .font(.caption2.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                            Text(seg.detail)
                                                .font(.caption2)
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Spacer()
                                        }
                                    }
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    HStack {
                        Text("VoWiFi 诊断与状态时序")
                        Spacer()
                        if diag.totalAttempts > 0 || !diag.segments.isEmpty {
                            Button("重置统计") {
                                diag.resetStats()
                            }
                            .font(.caption)
                            .textCase(nil)
                        }
                    }
                }

                Section("当前卡身份 (USIM)") {
                    if let identity = usbReader.usimIdentity {
                        LabeledContent("PLMN", value: identity.plmn)
                        LabeledContent("MCC / MNC", value: "\(identity.mcc) / \(identity.mnc)")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("默认 ePDG 域名").font(.caption).foregroundStyle(.secondary)
                            Text(identity.defaultEPDGHost)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text("EAP-AKA NAI").font(.caption).foregroundStyle(.secondary)
                            Text(maskNAI(identity.eapAKANAI))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } else {
                        Text("尚未读取到活跃 USIM，请先在「读卡器」连接 USB 读卡器。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("ePDG 域名设置") {
                    TextField("留空自动按 PLMN 推导", text: $voWiFiManager.customEPDGOverride)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())
                }

                Section("IKEv2 + EAP-AKA 真鉴权与 ESP 隧道") {
                    Button {
                        voWiFiManager.toggle(
                            enabled: !voWiFiManager.isToggleOn,
                            identity: usbReader.usimIdentity,
                            usimAuth: { rand, autn in
                                try await usbReader.performUSIMAuthenticate(rand: rand, autn: autn)
                            }
                        )
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            if voWiFiManager.isRunning {
                                ProgressView().tint(.white)
                                Text("点击立即停止")
                                    .fontWeight(.semibold)
                            } else if voWiFiManager.isAutoReconnecting {
                                ProgressView().tint(.white)
                                Text("取消自动重连")
                                    .fontWeight(.semibold)
                            } else {
                                Image(systemName: voWiFiManager.isReady ? "wifi.slash" : "wifi")
                                Text(voWiFiManager.isReady ? "断开隧道" : "拉起 Wi-Fi 通话")
                                    .fontWeight(.semibold)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .animation(SimDeckMotion.springSoft, value: voWiFiManager.isRunning)
                        .animation(SimDeckMotion.springSoft, value: voWiFiManager.isReady)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(voWiFiManager.isToggleOn ? .red : .accentColor)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    .disabled(!voWiFiManager.isToggleOn && usbReader.usimIdentity == nil)

                    Text(voWiFiManager.statusSummary)
                        .font(.footnote)
                        .foregroundStyle(voWiFiManager.failedStage != nil ? .red : .secondary)

                    if let resolved = voWiFiManager.resolvedResult {
                        LabeledContent("DNS 耗时", value: "\(resolved.latencyMs) ms")
                        VStack(alignment: .leading, spacing: 2) {
                            Text("解析 IP").font(.caption).foregroundStyle(.secondary)
                            Text(resolved.allAddresses.joined(separator: "\n"))
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                        }
                    }

                    if let tunnel = voWiFiManager.espTunnel {
                        if !tunnel.innerIPv4.isEmpty || tunnel.innerIPv6.isEmpty {
                            LabeledContent("内网 IPv4", value: tunnel.innerIPv4.isEmpty ? "—" : tunnel.innerIPv4)
                        }
                        if !tunnel.innerIPv6.isEmpty {
                            LabeledContent("内网 IPv6", value: tunnel.innerIPv6)
                        }
                        let pcscfAll = tunnel.pcscfAddresses + tunnel.pcscfIPv6Addresses
                        let dnsAll = tunnel.dnsAddresses + tunnel.dnsIPv6Addresses
                        LabeledContent("P-CSCF", value: pcscfAll.isEmpty ? "—" : pcscfAll.joined(separator: ", "))
                        LabeledContent("DNS", value: dnsAll.isEmpty ? "—" : dnsAll.joined(separator: ", "))
                    }
                }

                if !voWiFiManager.logs.isEmpty {
                    Section {
                        ForEach(Array(voWiFiManager.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                    } header: {
                        HStack {
                            Text("开启过程日志 (\(voWiFiManager.logs.count))")
                            Spacer()
                            SimDeckCopyButton(textToCopy: voWiFiManager.formattedLogs(), label: "复制")
                                .textCase(nil)
                            Button("清空") {
                                voWiFiManager.clearLogs()
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                    }
                }

                Section("后续里程碑") {
                    Label("阶段 1：ePDG DNS 解析 + RFC 7296 IKE_SA_INIT", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 2：DH (ECP-256) + USIM EAP-AKA (00 88 00 81) 鉴权", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 3：用户态 IPsec ESP 隧道（免 VPN 权限）", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 4：ESP 内 SIP REGISTER 与 SMS over IP 收发", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Label("阶段 5：Wi-Fi Calling 语音通话 (SIP INVITE + AMR-WB/NB RTP)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
            .navigationTitle("VoWiFi 诊断")
            .navigationBarTitleDisplayMode(.inline)
    }

    private func diagMetric(title: String, value: String, sub: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.subheadline.weight(.bold))
                .simDeckNumericFlow(value: value)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(sub)
                .font(.system(size: 10))
                .simDeckNumericFlow(value: sub)
                .foregroundStyle(.tertiary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func segmentColor(_ state: VoWiFiTimelineSegment.State) -> Color {
        switch state {
        case .online: return .green
        case .connecting: return .orange
        case .disconnected: return .red
        case .offline: return .gray.opacity(0.4)
        }
    }

    private func maskNAI(_ nai: String) -> String {
        guard let atIdx = nai.firstIndex(of: "@") else { return nai }
        let user = String(nai[..<atIdx])
        let domain = String(nai[atIdx...])
        guard user.count >= 8 else { return nai }
        return "\(user.prefix(6))••••\(user.suffix(3))\(domain)"
    }
}
