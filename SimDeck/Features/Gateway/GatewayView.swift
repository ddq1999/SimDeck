import SwiftUI
import SwiftData

struct GatewayView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer
    @ObservedObject var bonjourBrowser: BonjourServiceBrowser
    @ObservedObject private var localServer = LocalGatewayServer.shared
    @ObservedObject private var localTLS = LocalTLSManager.shared
    @Query(sort: \GatewayEndpoint.name) private var endpoints: [GatewayEndpoint]

    private struct AddGatewayDraft: Identifiable {
        let id = UUID()
        let name: String
        let url: String
    }

    @State private var addDraft: AddGatewayDraft?
    @State private var showingTLSSheet = false
    @State private var showRotateTokenConfirm = false
    @State private var probeResults: [UUID: GatewayHealthResult] = [:]
    @State private var probingIDs: Set<UUID> = []
    @State private var copiedBanner: String?
    @State private var bannerClearTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 12) {
                        SimDeckIconBadge(
                            systemImage: localServer.isRunning ? "lock.shield.fill" : "shield.lefthalf.filled",
                            colors: localServer.isRunning ? [.green, .teal] : [.gray, .secondary],
                            size: 36
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text("本机局域网 Web / API 网关")
                                .font(.subheadline.weight(.semibold))
                            Text(localServer.statusText)
                                .font(.caption)
                                .foregroundStyle(localServer.isRunning ? Color.green : (localServer.statusText.contains("失败") ? Color.red : Color.secondary))
                        }
                        Spacer()
                        if localServer.isStarting {
                            ProgressView().controlSize(.small)
                        }
                        Toggle("", isOn: Binding(
                            get: { localServer.isToggleOn },
                            set: { on in
                                withAnimation(SimDeckMotion.springSoft) {
                                    if on { localServer.start() } else { localServer.stop() }
                                }
                            }
                        ))
                        .labelsHidden()
                    }
                    .padding(.vertical, 2)

                    Picker("自动关闭倒计时", selection: $localServer.autoStopDuration) {
                        ForEach(LocalGatewayServer.AutoStopDuration.allCases) { opt in
                            Text(opt.label).tag(opt)
                        }
                    }
                    .disabled(localServer.isToggleOn)

                    Toggle("允许写操作（发短信 / 切卡 / 开关 VoWiFi）", isOn: $localServer.allowWriteActions)

                    Button {
                        showingTLSSheet = true
                    } label: {
                        let displayMode = localServer.effectiveDisplayTLSMode
                        let badgeText = localTLS.badgeText(for: displayMode)
                        let isInsecureOrStaging = (displayMode == .off) || (displayMode == .cloudflareACME && localTLS.acmeIsStaging)
                        HStack {
                            Label("HTTPS / TLS 证书设置", systemImage: displayMode == .off ? "lock.open" : "lock.fill")
                                .foregroundStyle(isInsecureOrStaging ? .orange : .green)
                            Spacer()
                            SimDeckStatusPill(
                                title: badgeText,
                                color: isInsecureOrStaging ? .orange : .green,
                                isPulsing: localServer.isRunning && !isInsecureOrStaging
                            )
                        }
                    }

                    if localServer.isRunning {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("访问地址：\(localServer.primaryURLString)")
                                    .font(.caption.monospaced())
                                    .textSelection(.enabled)
                                Spacer()
                                SimDeckCopyButton(
                                    textToCopy: localServer.primaryURLString,
                                    label: "复制"
                                ) {
                                    showBanner("已复制局域网地址")
                                }
                            }
                            HStack {
                                Text("Token：\(localServer.accessToken.prefix(6))••••\(localServer.accessToken.suffix(6))")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                Spacer()
                                SimDeckCopyButton(
                                    textToCopy: localServer.accessToken,
                                    label: "复制 Token"
                                ) {
                                    showBanner("已复制 Bearer Token（请妥善保管）")
                                }
                                Button("重置") {
                                    showRotateTokenConfirm = true
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }
                            HStack(spacing: 12) {
                                Text("已处理请求：\(localServer.requestCount)")
                                    .simDeckNumericFlow(value: localServer.requestCount)
                                if localServer.blockedAuthCount > 0 {
                                    Text("已拦截未授权：\(localServer.blockedAuthCount)")
                                        .simDeckNumericFlow(value: localServer.blockedAuthCount)
                                        .foregroundStyle(.orange)
                                }
                                if localServer.lockedIPCount > 0 {
                                    Button("解除 IP 锁定 (\(localServer.lockedIPCount))") {
                                        localServer.clearAuthLockouts()
                                        showBanner("已解除全部 IP 登录锁定")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                                if let stopAt = localServer.autoStopAt {
                                    Text("将于 \(stopAt.formatted(date: .omitted, time: .shortened)) 自动关闭")
                                }
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                    }

                    if let copiedBanner {
                        Text(copiedBanner)
                            .font(.caption2)
                            .foregroundStyle(.green)
                    }
                } header: {
                    Text("本机软网关服务（安全模式）")
                } footer: {
                    Text("默认关闭（零开放端口）。开启后仅允许私网/Tailscale IP 访问，支持多端同时登录；强制 256-bit Bearer Token 常量时间校验，连续错 8 次锁定 2 分钟，默认只读。")
                }

                Section("局域网发现 (Bonjour)") {
                    Button {
                        if bonjourBrowser.isSearching {
                            bonjourBrowser.stop()
                        } else {
                            bonjourBrowser.start()
                        }
                    } label: {
                        HStack(spacing: 12) {
                            SimDeckIconBadge(
                                systemImage: "dot.radiowaves.left.and.right",
                                colors: bonjourBrowser.isSearching ? [.green, .teal] : [.blue, .indigo],
                                size: 34
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                Text(bonjourBrowser.isSearching ? "正在搜索局域网网关…" : "搜索局域网网关")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("_simdeck._tcp · _http._tcp")
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if bonjourBrowser.isSearching {
                                ProgressView().controlSize(.small)
                            }
                        }
                        .padding(.vertical, 2)
                    }

                    if let err = bonjourBrowser.lastError {
                        Text(err).font(.caption).foregroundStyle(.red)
                    }

                    if !bonjourBrowser.services.isEmpty {
                        ForEach(bonjourBrowser.services) { svc in
                            Button {
                                let host = svc.name
                                    .lowercased()
                                    .replacingOccurrences(of: " ", with: "-")
                                    .filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                                    .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
                                let defaultPort = svc.type.lowercased().contains("_simdeck") ? 8765 : 8080
                                let url = host.isEmpty ? "http://192.168.1.1:\(defaultPort)" : "http://\(host).local:\(defaultPort)"
                                addDraft = AddGatewayDraft(name: svc.name, url: url)
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "wifi.router")
                                        .foregroundStyle(Color.accentColor)
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(svc.name)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                        Text("\(svc.type) · \(svc.domain)")
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "plus.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }

                Section("已保存的网关 (\(endpoints.count))") {
                    if endpoints.isEmpty {
                        ContentUnavailableView(
                            "暂无网关",
                            systemImage: "network",
                            description: Text("点击右上角 + 添加读卡器网关或蜂窝模块地址。")
                        )
                        .listRowBackground(Color.clear)
                    } else {
                        ForEach(endpoints) { endpoint in
                            HStack(alignment: .top, spacing: 12) {
                                let res = probeResults[endpoint.id]
                                SimDeckIconBadge(
                                    systemImage: "server.rack",
                                    colors: res == nil ? [.indigo, .blue] : (res!.isReachable ? [.green, .teal] : [.red, .orange]),
                                    size: 38
                                )
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(endpoint.name)
                                            .font(.subheadline.weight(.semibold))
                                            .lineLimit(1)
                                        Spacer()
                                        if probingIDs.contains(endpoint.id) {
                                            ProgressView().controlSize(.small)
                                        } else {
                                            Button("测速") {
                                                Task { await probe(endpoint) }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.mini)
                                        }
                                    }
                                    Text(endpoint.baseURLString)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    if let result = res {
                                        SimDeckStatusPill(
                                            title: result.message,
                                            color: result.isReachable ? .green : .red
                                        )
                                    }
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .onDelete(perform: deleteEndpoints)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("网关")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        addDraft = AddGatewayDraft(name: "", url: "http://192.168.1.1:8080")
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .sheet(item: $addDraft) { draft in
                AddGatewaySheet(initialName: draft.name, initialURL: draft.url)
            }
            .sheet(isPresented: $showingTLSSheet) {
                LocalGatewayTLSSheet()
            }
            .confirmationDialog("重置访问令牌", isPresented: $showRotateTokenConfirm, titleVisibility: .visible) {
                Button("确认重置并使旧令牌失效", role: .destructive) {
                    localServer.rotateToken()
                    showBanner("已生成新 Token，旧 Token 立即失效")
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("重置后所有已登录的手机/电脑 Web 控制台都需要使用新令牌重新登录。")
            }
            .onAppear {
                localServer.refreshLockoutCount()
            }
            .onDisappear {
                bonjourBrowser.stop()
                bannerClearTask?.cancel()
            }
        }
    }

    private func showBanner(_ text: String) {
        copiedBanner = text
        bannerClearTask?.cancel()
        bannerClearTask = Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            copiedBanner = nil
        }
    }

    private func probe(_ endpoint: GatewayEndpoint) async {
        let endpointID = endpoint.id
        probingIDs.insert(endpointID)
        let result = await container.gatewayClient.probe(endpoint: endpoint)
        probingIDs.remove(endpointID)
        guard !endpoint.isDeleted else { return }
        probeResults[endpointID] = result
        if result.isReachable {
            endpoint.lastConnectedAt = Date()
        }
    }

    private func deleteEndpoints(at offsets: IndexSet) {
        for idx in offsets {
            let endpoint = endpoints[idx]
            probeResults.removeValue(forKey: endpoint.id)
            probingIDs.remove(endpoint.id)
            container.gatewayClient.saveToken("", for: endpoint.id)
            modelContext.delete(endpoint)
        }
    }
}

private struct AddGatewaySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var container: AppContainer

    let initialName: String
    let initialURL: String
    @State private var name = ""
    @State private var urlString = "http://192.168.1.1:8080"
    @State private var token = ""

    init(initialName: String = "", initialURL: String = "http://192.168.1.1:8080") {
        self.initialName = initialName
        self.initialURL = initialURL
        _name = State(initialValue: initialName)
        _urlString = State(initialValue: initialURL)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("名称（如：家里软路由网关）", text: $name)
                TextField("服务地址 (URL)", text: $urlString)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                SecureField("Bearer Token（可选，存 Keychain）", text: $token)
            }
            .navigationTitle("添加网关")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        let cleanToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        let endpoint = GatewayEndpoint(
                            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                            baseURLString: urlString.trimmingCharacters(in: .whitespacesAndNewlines),
                            requiresToken: !cleanToken.isEmpty
                        )
                        modelContext.insert(endpoint)
                        if !cleanToken.isEmpty {
                            container.gatewayClient.saveToken(cleanToken, for: endpoint.id)
                        }
                        dismiss()
                    }
                    .disabled(
                        name.trimmingCharacters(in: .whitespaces).isEmpty ||
                        urlString.trimmingCharacters(in: .whitespaces).isEmpty
                    )
                }
            }
        }
    }
}
