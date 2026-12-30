import SwiftUI
import UniformTypeIdentifiers
import UIKit

/// Visual TLS/HTTPS certificate manager for `LocalGatewayServer`:
/// - Mode selector (HTTP / Self-Signed HTTPS / Imported .p12 / Cloudflare Let's Encrypt)
/// - One-tap self-signed ECDSA P-256 generation, SHA-256 fingerprint & `.cer` export
/// - `.p12 / .pfx` file importer with password verification
/// - Built-in Cloudflare DNS-01 + Let's Encrypt ACME v2 green-lock certificate issuance & A-record sync
struct LocalGatewayTLSSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var tlsManager = LocalTLSManager.shared
    @ObservedObject private var acmeClient = CloudflareACMEClient.shared
    @ObservedObject private var server = LocalGatewayServer.shared

    @State private var statusBanner: String?
    @State private var statusIsError = false
    @State private var exportedCERURL: URL?
    @State private var selectedSyncIP = ""
    @State private var resumeServerAfterCertReady = false

    // P12 import state
    @State private var showP12Picker = false
    @State private var pendingP12Data: Data?
    @State private var p12Password = ""
    @State private var showP12PasswordSheet = false
    @State private var p12Error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("加密模式", selection: $tlsManager.mode) {
                        ForEach(LocalTLSMode.allCases) { m in
                            Text(m.title).tag(m)
                        }
                    }
                    .onChange(of: tlsManager.mode) { _, newMode in
                        if tlsManager.hasUsableIdentity(for: newMode) {
                            if server.isToggleOn {
                                server.restartIfRunning()
                            } else if resumeServerAfterCertReady {
                                resumeServerAfterCertReady = false
                                server.start()
                            }
                        } else if server.isToggleOn {
                            resumeServerAfterCertReady = true
                            server.stop()
                            statusIsError = false
                            statusBanner = "已切换为「\(newMode.title)」并暂停原服务，防止明文暴露；请先在下方导入或签发证书后自动启用 HTTPS。"
                        }
                    }
                } header: {
                    Text("HTTPS / TLS 传输加密")
                } footer: {
                    Text("修改加密模式后若局域网服务正在运行会自动平滑重启生效。强烈建议在启用局域网服务时选择 HTTPS（TLS 1.2/1.3）以防同 Wi-Fi 抓包。")
                }

                // Option A: On-device self-signed certificate
                Section {
                    if tlsManager.hasSelfSignedCert {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("证书 SHA-256 指纹（首次浏览器访问可核对防中间人）")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Text(tlsManager.selfSignedFingerprint)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                        }
                    }

                    HStack(spacing: 12) {
                        Button {
                            server.refreshLocalAddresses()
                            do {
                                let wasSelfSigned = (tlsManager.mode == .selfSigned)
                                try tlsManager.generateSelfSignedCertificate(lanIPs: server.localAddresses)
                                exportedCERURL = tlsManager.exportSelfSignedCERFile()
                                tlsManager.mode = .selfSigned
                                if wasSelfSigned {
                                    if server.isToggleOn {
                                        server.restartIfRunning()
                                    } else if resumeServerAfterCertReady {
                                        resumeServerAfterCertReady = false
                                        server.start()
                                    }
                                }
                                statusIsError = false
                                statusBanner = "✅ 已生成自签 ECDSA P-256 证书并切换为自签 HTTPS"
                            } catch {
                                statusIsError = true
                                statusBanner = error.localizedDescription
                            }
                        } label: {
                            Label(tlsManager.hasSelfSignedCert ? "重新生成自签证书" : "一键生成自签证书", systemImage: "key.radiowaves.forward")
                        }

                        if tlsManager.hasSelfSignedCert, let url = exportedCERURL {
                            Spacer()
                            ShareLink(item: url) {
                                Label("导出 .cer", systemImage: "square.and.arrow.up")
                                    .font(.caption.weight(.semibold))
                            }
                        }
                    }
                } header: {
                    Text("方式一 A：内置自签 HTTPS（零配置）")
                } footer: {
                    Text("打开即可全程 TLS 加密。首次在电脑访问会提示未受信任证书，点「高级 → 继续访问」或将导出的 .cer 证书加入系统信任一次即可消除提示。")
                }

                // Option B: Import .p12 / .pfx certificate
                Section {
                    if tlsManager.hasImportedP12 {
                        Text(tlsManager.importedP12Summary)
                            .font(.caption)
                            .foregroundStyle(.green)
                    }
                    HStack {
                        Button {
                            showP12Picker = true
                        } label: {
                            Label(tlsManager.hasImportedP12 ? "重新导入 .p12 / .pfx" : "导入 .p12 / .pfx 证书", systemImage: "doc.badge.plus")
                        }
                        if tlsManager.hasImportedP12 {
                            Spacer()
                            Button("清除", role: .destructive) {
                                tlsManager.clearImportedP12()
                                statusIsError = false
                                statusBanner = "已清除导入的 .p12 证书"
                            }
                            .font(.caption)
                        }
                    }
                } header: {
                    Text("方式一 B：导入外部 .p12 / .pfx 证书")
                } footer: {
                    Text("适合已有电脑/NAS/acme.sh 签发的正式证书（打包为 PKCS#12 .p12/.pfx 后导入）。密码与证书仅存于本机 Keychain。")
                }

                // Option C: Cloudflare DNS-01 + Let's Encrypt ACME v2
                Section {
                    TextField("二级域名（如 sim.example.com）", text: $acmeClient.domain)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .font(.footnote.monospaced())

                    SecureField("Cloudflare API Token（需 Zone:Read + DNS:Edit）", text: $acmeClient.apiToken)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.footnote.monospaced())

                    Toggle("使用 Let's Encrypt 测试环境 (Staging)", isOn: $acmeClient.useStaging)
                        .font(.caption)

                    if acmeClient.useStaging && tlsManager.hasACMECert && !tlsManager.acmeIsStaging {
                        Text("当前已有正式绿锁证书，Staging 测试将不会覆盖现有正式证书。")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                    }

                    Toggle("到期前 25 天自动续签证书", isOn: $acmeClient.autoRenewEnabled)
                        .font(.caption)

                    if !acmeClient.lastAutoRenewSummary.isEmpty {
                        Text(acmeClient.lastAutoRenewSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if !server.localAddresses.isEmpty {
                        if server.localAddresses.count > 1 {
                            Picker("A 记录目标 IP", selection: $selectedSyncIP) {
                                ForEach(server.localAddresses, id: \.self) { ip in
                                    Text(ip.hasPrefix("100.") ? "\(ip) (Tailscale)" : "\(ip) (局域网)")
                                        .tag(ip)
                                }
                            }
                            .font(.caption)
                        }
                        let syncTarget = server.localAddresses.contains(selectedSyncIP)
                            ? selectedSyncIP
                            : (server.localAddresses.first ?? "")
                        Button {
                            Task {
                                await acmeClient.syncARecordToLANIP(syncTarget)
                                if !acmeClient.lastStatus.isEmpty {
                                    statusIsError = !acmeClient.lastStatus.hasPrefix("✅")
                                    statusBanner = acmeClient.lastStatus
                                }
                            }
                        } label: {
                            Label("顺便同步 A 记录 → \(syncTarget)（仅 DNS 灰云）", systemImage: "network")
                                .font(.caption)
                        }
                        .disabled(acmeClient.isWorking || syncTarget.isEmpty)
                    }

                    Button {
                        Task {
                            let wasACME = (tlsManager.mode == .cloudflareACME)
                            let ok = await acmeClient.issueCertificate()
                            if ok {
                                if wasACME {
                                    if server.isToggleOn {
                                        server.restartIfRunning()
                                    } else if resumeServerAfterCertReady {
                                        resumeServerAfterCertReady = false
                                        server.start()
                                    }
                                }
                                statusIsError = false
                                if tlsManager.acmeIsStaging {
                                    statusBanner = "⚠️ Staging 测试证书（非绿锁）已就绪，仅用于联调；请关闭 Staging 后申请正式绿锁证书。"
                                } else {
                                    statusBanner = "✅ 绿锁证书已就绪，可通过 https://\(tlsManager.acmeDomain):\(server.port) 访问"
                                }
                            } else if !acmeClient.lastStatus.isEmpty {
                                statusIsError = true
                                statusBanner = acmeClient.lastStatus
                            }
                        }
                    } label: {
                        let acmeButtonTitle = acmeClient.useStaging
                            ? "申请 Let's Encrypt 测试证书 (Staging)"
                            : (tlsManager.hasProductionACMECert ? "续期 / 重新签发正式绿锁证书" : "一键申请 Cloudflare 绿锁证书")
                        HStack {
                            Label(acmeButtonTitle, systemImage: "checkmark.seal.fill")
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            if acmeClient.isWorking {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(acmeClient.isWorking)

                    if tlsManager.hasACMECert {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                if tlsManager.acmeIsStaging {
                                    Text("⚠️ Staging 测试证书（非绿锁）：\(tlsManager.acmeDomain)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.orange)
                                } else {
                                    Text("已签发域名：\(tlsManager.acmeDomain)")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.green)
                                }
                                Spacer()
                                if tlsManager.acmeIsStaging {
                                    Text("待签发正式证书")
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                } else if let exp = tlsManager.acmeExpiresAt {
                                    Text("预计到期 \(exp.formatted(date: .abbreviated, time: .omitted))")
                                        .font(.caption2)
                                        .foregroundStyle(tlsManager.acmeNeedsRenewalSoon ? .orange : .secondary)
                                }
                            }
                            Text("指纹：\(tlsManager.acmeFingerprint)")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }

                    if !acmeClient.logs.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(Array(acmeClient.logs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                } header: {
                    Text("方式二：Cloudflare DNS-01 自动申请绿锁证书")
                } footer: {
                    Text("全程通过 DNS-01 写入并自动清理 _acme-challenge TXT 记录，无需公网 IP 或端口映射；首次联调建议先勾选 Staging 测试，验证无误后关闭 Staging 签发正式绿锁证书。")
                }

                if let statusBanner {
                    Section {
                        Text(statusBanner)
                            .font(.footnote)
                            .foregroundStyle(statusIsError ? .red : .green)
                    }
                }
            }
            .navigationTitle("HTTPS / TLS 证书设置")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(acmeClient.isWorking)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .disabled(acmeClient.isWorking)
                }
            }
            .onAppear {
                server.refreshLocalAddresses()
                if selectedSyncIP.isEmpty || !server.localAddresses.contains(selectedSyncIP) {
                    selectedSyncIP = server.localAddresses.first ?? ""
                }
                if tlsManager.hasSelfSignedCert && exportedCERURL == nil {
                    exportedCERURL = tlsManager.exportSelfSignedCERFile()
                }
            }
            .onChange(of: server.localAddresses) { _, addrs in
                if !addrs.contains(selectedSyncIP) {
                    selectedSyncIP = addrs.first ?? ""
                }
            }
            .fileImporter(
                isPresented: $showP12Picker,
                allowedContentTypes: [UTType.pkcs12, UTType.data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    if let data = try? Data(contentsOf: url), !data.isEmpty {
                        pendingP12Data = data
                        p12Password = ""
                        p12Error = nil
                        showP12PasswordSheet = true
                    } else {
                        statusIsError = true
                        statusBanner = "无法读取所选证书文件"
                    }
                case .failure(let err):
                    statusIsError = true
                    statusBanner = "选择文件失败：\(err.localizedDescription)"
                }
            }
            .sheet(isPresented: $showP12PasswordSheet) {
                NavigationStack {
                    Form {
                        Section {
                            SecureField("输入 .p12 证书密码（无密码可留空）", text: $p12Password)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } header: {
                            Text("验证 .p12 证书密码")
                        }
                        if let p12Error {
                            Section {
                                Text(p12Error).font(.footnote).foregroundStyle(.red)
                            }
                        }
                    }
                    .navigationTitle("导入 .p12 证书")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") {
                                showP12PasswordSheet = false
                                pendingP12Data = nil
                            }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("导入并启用") {
                                guard let data = pendingP12Data else { return }
                                do {
                                    let wasP12 = (tlsManager.mode == .importedP12)
                                    let summary = try tlsManager.importP12(data: data, password: p12Password)
                                    tlsManager.mode = .importedP12
                                    if wasP12 {
                                        if server.isToggleOn {
                                            server.restartIfRunning()
                                        } else if resumeServerAfterCertReady {
                                            resumeServerAfterCertReady = false
                                            server.start()
                                        }
                                    }
                                    statusIsError = false
                                    statusBanner = "✅ \(summary)"
                                    showP12PasswordSheet = false
                                    pendingP12Data = nil
                                } catch {
                                    p12Error = error.localizedDescription
                                }
                            }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }
}
