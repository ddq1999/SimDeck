import Foundation
import CryptoKit
import AVFoundation
import AudioToolbox
import UserNotifications
import Darwin

@MainActor
final class VoWiFiManager: ObservableObject {
    @Published var isEnabled = false
    @Published private(set) var isRunning = false
    @Published private(set) var completedStageIndex: Int = -1
    @Published private(set) var activeStage: VoWiFiStage?
    @Published private(set) var failedStage: VoWiFiStage?
    @Published var customEPDGOverride = "" { didSet { saveCurrentPolicyIfActive() } }
    @Published var customIMSDomain = "" { didSet { saveCurrentPolicyIfActive() } }
    @Published var customPCSCFOverride = "" { didSet { saveCurrentPolicyIfActive() } }
    @Published var customAPN = "ims" { didSet { saveCurrentPolicyIfActive() } }
    @Published var deviceModelPreset: VoWiFiDeviceModelPreset = .custom { didSet { saveCurrentPolicyIfActive() } }
    @Published var customIMEI = "" {
        didSet {
            if !isLoadingPolicy && (activePolicyKey.isEmpty || activePolicyKey == "global") {
                UserDefaults.standard.set(customIMEI, forKey: Self.customIMEIKey)
            }
            saveCurrentPolicyIfActive()
        }
    }
    @Published var customSMSC = "" { didSet { saveCurrentPolicyIfActive() } }
    @Published var keepaliveSeconds = 20 { didSet { saveCurrentPolicyIfActive() } }
    @Published var useDoHBypassFakeIP = false { didSet { saveCurrentPolicyIfActive() } }
    @Published var socks5ProxyEnabled = false { didSet { saveCurrentPolicyIfActive() } }
    @Published var socks5ProxyHost = "" { didSet { saveCurrentPolicyIfActive() } }
    @Published var socks5ProxyPort = 1080 { didSet { saveCurrentPolicyIfActive() } }
    @Published var socks5ProxyUsername = "" { didSet { saveCurrentPolicyIfActive() } }
    @Published private(set) var activePolicyKey: String = ""
    @Published private(set) var activePolicyLabel: String = "全局默认"
    private var isLoadingPolicy = false
    @Published var enableBackgroundKeepAlive: Bool = true {
        didSet {
            UserDefaults.standard.set(enableBackgroundKeepAlive, forKey: Self.backgroundKeepAliveKey)
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
        }
    }
    @Published var autoReconnectEnabled: Bool = false {
        didSet {
            UserDefaults.standard.set(autoReconnectEnabled, forKey: Self.autoReconnectKey)
            if !autoReconnectEnabled {
                cancelAutoReconnect()
            }
        }
    }
    @Published var autoReconnectMaxAttempts: Int = 3 {
        didSet {
            let clamped = max(1, min(5, autoReconnectMaxAttempts))
            if autoReconnectMaxAttempts != clamped {
                autoReconnectMaxAttempts = clamped
                return
            }
            UserDefaults.standard.set(clamped, forKey: Self.autoReconnectMaxKey)
        }
    }
    @Published private(set) var isAutoReconnecting = false
    @Published private(set) var cachedRealEPDGIP: String = ""
    @Published private(set) var isRefreshingEPDG = false
    @Published private(set) var negotiatedIKESummary = "自动协商 (CBC/GCM-16 + SHA1/256/384 + MODP/ECP)"
    @Published private(set) var negotiatedESPSummary = "自动协商 (CBC/GCM-16 + SHA1/256/384)"
    @Published private(set) var resolvedResult: EPDGResolveResult?
    @Published private(set) var espTunnel: UserspaceESPTunnel?
    @Published private(set) var imsRegistration: IMSRegistrationResult?
    @Published private(set) var statusSummary: String = "未启动"
    @Published private(set) var logs: [String] = []

    let smsStore = SMSStore()
    @Published private(set) var currentPhoneNumber: String = ""
    @Published private(set) var needsReconnectAfterSwitch: Bool = false
    @Published private(set) var callState: VoWiFiCallState = .idle
    @Published private(set) var isCallMuted: Bool = false
    @Published private(set) var isCallSpeaker: Bool = false
    @Published private(set) var callHistory: [VoWiFiCallRecord] = []

    private var activeSession: IKEv2Session?
    private var activeIMSClient: IMSClient?
    private var keepaliveTask: Task<Void, Never>?
    private var reRegisterTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    private var handshakeGeneration: UInt64 = 0
    private var autoReconnectTask: Task<Void, Never>?
    private var autoReconnectGeneration: UInt64 = 0

    var isToggleOn: Bool {
        isEnabled || isRunning || isAutoReconnecting
    }

    var isReady: Bool {
        imsRegistration != nil
    }
    private var lastIdentity: USIMIdentity?
    private var lastUSIMAuth: ((_ rand: Data, _ autn: Data) async throws -> USIMAuthResult)?
    private let maxLogEntries = 800
    @Published private(set) var currentPLMN: String = ""
    private var currentIMSI: String = ""

    var currentSMSLineID: String? {
        guard activeIMSClient != nil, !currentIMSI.isEmpty else { return nil }
        return SHA256.hash(data: Data("SimDeck SMS line:\(currentIMSI)".utf8))
            .map { String(format: "%02x", $0) }.joined()
    }
    private var pendingCallNumber: String = ""
    private var pendingCallDirection: VoWiFiCallRecord.Direction = .outgoing
    private var pendingCallStartDate: Date?
    private var callEndedResetTask: Task<Void, Never>?
    private var incomingRingTask: Task<Void, Never>?
    private let callHistoryKey = "simdeck.call_history.v1"
    private static let customIMEIKey = "simdeck.custom_imei.v1"
    private static let backgroundKeepAliveKey = "simdeck.vowifi.bg_keepalive.v1"
    private static let autoReconnectKey = "simdeck.vowifi.auto_reconnect.v1"
    private static let autoReconnectMaxKey = "simdeck.vowifi.auto_reconnect_max.v1"

    init() {
        if UserDefaults.standard.object(forKey: Self.backgroundKeepAliveKey) != nil {
            enableBackgroundKeepAlive = UserDefaults.standard.bool(forKey: Self.backgroundKeepAliveKey)
        }
        autoReconnectEnabled = UserDefaults.standard.bool(forKey: Self.autoReconnectKey)
        let savedMax = UserDefaults.standard.integer(forKey: Self.autoReconnectMaxKey)
        autoReconnectMaxAttempts = (1...5).contains(savedMax) ? savedMax : 3
        loadCallHistory()
        loadPolicy(iccid: nil, identity: nil)
    }

    func toggle(
        enabled: Bool,
        identity: USIMIdentity?,
        usimAuth: @escaping (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult
    ) {
        if enabled {
            handshakeGeneration &+= 1
            cancelAutoReconnect()
            handshakeTask?.cancel()
            handshakeTask = nil
            stopIncomingRing()
            CallRecorder.shared.stopRecording(
                finalTranscript: CallTranslator.shared.liveTranscript,
                finalTranslation: CallTranslator.shared.liveTranslation
            )
            CallTranslator.shared.stopLive()
            BackgroundKeepAlive.shared.setVoiceCallActive(false)
            callEndedResetTask?.cancel()
            callState = .idle
            pendingCallNumber = ""
            pendingCallStartDate = nil
            isCallMuted = false
            isCallSpeaker = false
            activeIMSClient?.setCallMuted(false)
            activeIMSClient?.setCallSpeaker(false)
            keepaliveTask?.cancel()
            keepaliveTask = nil
            reRegisterTask?.cancel()
            reRegisterTask = nil
            activeIMSClient?.stopIncomingListener()
            activeIMSClient = nil
            activeSession?.setConnectionClosedHandler(nil)
            activeSession?.close()
            activeSession = nil

            guard let identity else {
                resolvedResult = nil
                espTunnel = nil
                imsRegistration = nil
                currentPhoneNumber = ""
                currentPLMN = ""
                currentIMSI = ""
                isEnabled = false
                isRunning = false
                activeStage = nil
                completedStageIndex = -1
                failedStage = .resolve
                statusSummary = "请先在「读卡器」读取包含有效 USIM 的 eSIM 卡"
                BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
                return
            }

            let gen = handshakeGeneration
            isEnabled = true
            isRunning = true
            needsReconnectAfterSwitch = false
            completedStageIndex = -1
            failedStage = nil
            activeStage = .resolve
            resolvedResult = nil
            espTunnel = nil
            imsRegistration = nil
            currentPhoneNumber = ""
            currentPLMN = ""
            currentIMSI = ""
            statusSummary = "正在准备连接 VoWiFi…"
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)

            handshakeTask = Task {
                await startHandshake(identity: identity, usimAuth: usimAuth, generation: gen)
            }
        } else {
            stop()
        }
    }

    func refreshRealEPDGIP(for identity: USIMIdentity?) async {
        guard let identity, !isRefreshingEPDG else { return }
        isRefreshingEPDG = true
        defer { isRefreshingEPDG = false }
        let host = identity.defaultEPDGHost
        if let ips = try? await EPDGResolver.resolveRealViaDoH(host: host), let first = ips.first {
            cachedRealEPDGIP = first
            UserDefaults.standard.set(first, forKey: "simdeck.real_epdg.\(identity.plmn)")
            logs.append("[\(Self.timestamp())] ✅ DoH 获取真实 ePDG IP (\(identity.plmn)): \(ips.joined(separator: ", "))")
        } else {
            logs.append("[\(Self.timestamp())] ⚠️ DoH 未能获取 \(host) 的真实 IP")
        }
    }

    func loadCachedRealEPDGIP(for identity: USIMIdentity?) {
        guard let identity else { cachedRealEPDGIP = ""; return }
        cachedRealEPDGIP = UserDefaults.standard.string(forKey: "simdeck.real_epdg.\(identity.plmn)") ?? ""
    }

    func loadPolicy(iccid: String?, identity: USIMIdentity?, forceReload: Bool = false) {
        let key = VoWiFiCardPolicyStore.makeKey(iccid: iccid, plmn: identity?.plmn)
        guard forceReload || key != activePolicyKey else { return }
        activePolicyKey = key
        if let iccid, iccid.filter(\.isNumber).count >= 10 {
            activePolicyLabel = "按卡保存 · ICCID 尾号 \(iccid.suffix(4))"
        } else if let plmn = identity?.plmn, !plmn.isEmpty {
            activePolicyLabel = "按运营商保存 · PLMN \(plmn)"
        } else {
            activePolicyLabel = "全局默认"
        }

        applyPolicy(forKey: key)
    }

    func reloadActivePolicy() {
        let key = activePolicyKey.isEmpty ? "global" : activePolicyKey
        applyPolicy(forKey: key)
    }

    private func applyPolicy(forKey key: String) {
        isLoadingPolicy = true
        defer { isLoadingPolicy = false }
        if let saved = VoWiFiCardPolicyStore.shared.policy(forKey: key) {
            customEPDGOverride = saved.customEPDGOverride
            customIMSDomain = saved.customIMSDomain
            customPCSCFOverride = saved.customPCSCFOverride
            customAPN = saved.customAPN.isEmpty ? "ims" : saved.customAPN
            customSMSC = saved.customSMSC
            deviceModelPreset = saved.deviceModelPreset
            customIMEI = saved.customIMEI
            useDoHBypassFakeIP = saved.useDoHBypassFakeIP
            keepaliveSeconds = (10...60).contains(saved.keepaliveSeconds) ? saved.keepaliveSeconds : 20
            socks5ProxyEnabled = saved.socks5Enabled
            socks5ProxyHost = saved.socks5Host
            socks5ProxyPort = (1...65535).contains(saved.socks5Port) ? saved.socks5Port : 1080
            socks5ProxyUsername = saved.socks5Username
        } else {
            customEPDGOverride = ""
            customIMSDomain = ""
            customPCSCFOverride = ""
            customAPN = "ims"
            customSMSC = ""
            deviceModelPreset = .custom
            customIMEI = UserDefaults.standard.string(forKey: Self.customIMEIKey) ?? ""
            useDoHBypassFakeIP = false
            keepaliveSeconds = 20
            socks5ProxyEnabled = false
            socks5ProxyHost = ""
            socks5ProxyPort = 1080
            socks5ProxyUsername = ""
        }
    }

    private func saveCurrentPolicyIfActive() {
        guard !isLoadingPolicy, !activePolicyKey.isEmpty else { return }
        let policy = VoWiFiCardPolicy(
            customEPDGOverride: customEPDGOverride,
            customIMSDomain: customIMSDomain,
            customPCSCFOverride: customPCSCFOverride,
            customAPN: customAPN,
            customSMSC: customSMSC,
            deviceModelPreset: deviceModelPreset,
            customIMEI: customIMEI,
            useDoHBypassFakeIP: useDoHBypassFakeIP,
            keepaliveSeconds: keepaliveSeconds,
            socks5Enabled: socks5ProxyEnabled,
            socks5Host: socks5ProxyHost,
            socks5Port: socks5ProxyPort,
            socks5Username: socks5ProxyUsername
        )
        VoWiFiCardPolicyStore.shared.save(policy, forKey: activePolicyKey)
    }

    func effectiveIMEI(for identity: USIMIdentity?) -> String {
        if deviceModelPreset != .custom {
            let seed = activePolicyKey.isEmpty ? (identity?.imsi ?? "simdeck") : activePolicyKey
            return deviceModelPreset.deterministicIMEI(seed: seed)
        }
        return customIMEI.filter(\.isNumber)
    }

    func effectiveEPDGHost(for identity: USIMIdentity?) -> String {
        let override = customEPDGOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !override.isEmpty { return override }
        return identity?.defaultEPDGHost ?? ""
    }

    func handleIdentityChanged(_ newIdentity: USIMIdentity?) {
        loadCachedRealEPDGIP(for: newIdentity)
        guard let newIdentity else {
            if isEnabled || isRunning || isAutoReconnecting {
                stop()
            }
            needsReconnectAfterSwitch = false
            return
        }
        let activeIMSI = currentIMSI.isEmpty ? (lastIdentity?.imsi ?? "") : currentIMSI
        let switched = !activeIMSI.isEmpty && activeIMSI != newIdentity.imsi
        if switched && (isEnabled || isRunning || isAutoReconnecting) {
            stop()
            needsReconnectAfterSwitch = true
            statusSummary = "已切卡至 PLMN \(newIdentity.plmn)，点击可重新连接 VoWiFi"
            logs.append("[\(Self.timestamp())] ℹ️ 检测到切卡（PLMN \(newIdentity.plmn)），已断开旧卡隧道")
        }
    }

    func startHandshake(
        identity: USIMIdentity?,
        usimAuth: @escaping (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult,
        preserveLogs: Bool = false,
        generation: UInt64? = nil,
        isReconnect: Bool = false
    ) async {
        if !isReconnect {
            cancelAutoReconnect()
        }
        let gen: UInt64
        if let provided = generation {
            guard provided == handshakeGeneration else { return }
            gen = provided
        } else {
            guard !isRunning else { return }
            handshakeGeneration &+= 1
            gen = handshakeGeneration
        }

        guard let identity else {
            if handshakeGeneration == gen {
                isRunning = false
                isEnabled = false
                activeStage = nil
                completedStageIndex = -1
                failedStage = .resolve
                statusSummary = "请先在「读卡器」读取包含有效 USIM 的 eSIM 卡"
            }
            return
        }

        func isStale() -> Bool {
            Task.isCancelled || self.handshakeGeneration != gen
        }

        lastIdentity = identity
        lastUSIMAuth = usimAuth
        isRunning = true
        isEnabled = true
        needsReconnectAfterSwitch = false
        completedStageIndex = -1
        failedStage = nil
        resolvedResult = nil
        espTunnel = nil
        imsRegistration = nil
        negotiatedIKESummary = "自动协商 (CBC/GCM-16 + SHA1/256/384 + MODP/ECP)"
        negotiatedESPSummary = "自动协商 (CBC/GCM-16 + SHA1/256/384)"
        if !preserveLogs {
            logs = []
        }

        func log(_ msg: String) {
            let line = "[\(Self.timestamp())] \(msg)"
            Task { @MainActor in
                self.appendLogLine(line)
            }
        }

        defer {
            if self.handshakeGeneration == gen {
                self.isRunning = false
                if self.imsRegistration == nil {
                    self.isEnabled = false
                    self.activeStage = nil
                    BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
                }
            }
        }

        // Validate per-card SOCKS5 config BEFORE Stage 1 DNS (fail closed — never silently leak direct ePDG traffic)
        let activeSocks5: SOCKS5ProxyConfig?
        if socks5ProxyEnabled {
            let host = socks5ProxyHost.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty, (1...65535).contains(socks5ProxyPort) else {
                guard !isStale() else { return }
                failedStage = .ike
                activeStage = nil
                isEnabled = false
                let msg = "已开启按卡 SOCKS5 代理，但代理地址为空或端口无效（1–65535）"
                statusSummary = msg
                log("❌ \(msg)")
                VoWiFiDiagnosticsTracker.shared.recordHandshakeFailed(plmn: identity.plmn, reason: msg)
                return
            }
            let pwd = activePolicyKey.isEmpty ? "" : VoWiFiCardPolicyStore.shared.socks5Password(forKey: activePolicyKey)
            activeSocks5 = SOCKS5ProxyConfig(
                host: host,
                port: UInt16(socks5ProxyPort),
                username: socks5ProxyUsername.trimmingCharacters(in: .whitespacesAndNewlines),
                password: pwd
            )
        } else {
            activeSocks5 = nil
        }

        let trimmedOverride = customEPDGOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        let overrideIsIPLiteral: Bool = {
            guard !trimmedOverride.isEmpty else { return false }
            var a4 = in_addr(); var a6 = in6_addr()
            return inet_pton(AF_INET, trimmedOverride, &a4) == 1 || inet_pton(AF_INET6, trimmedOverride, &a6) == 1
        }()

        // Stage 1: Resolve ePDG FQDN (with DoH / SOCKS5 ATYP=0x03 remote DNS fallback)
        VoWiFiDiagnosticsTracker.shared.recordHandshakeStarted(plmn: identity.plmn, isReconnect: isReconnect)
        let activeIMEI = effectiveIMEI(for: identity)
        activeStage = .resolve
        let targetHost = effectiveEPDGHost(for: identity)
        statusSummary = "正在解析 ePDG: \(targetHost)…"
        log("IMSI: \(maskIMSI(identity.imsi))  PLMN: \(identity.plmn)")
        if !identity.smsc.isEmpty {
            log("卡内 SMSC (EF_SMSP): \(identity.smsc)")
        } else {
            log("卡内 SMSC (EF_SMSP): 未读到，将使用预设/手动配置")
        }
        log("NAI: \(identity.eapAKANAI)")
        log("1/4 DNS 解析 \(targetHost)…")

        var rawCandidates: [String] = []
        do {
            let resolved = try await EPDGResolver.resolve(host: targetHost)
            guard !isStale() else { return }
            resolvedResult = resolved
            completedStageIndex = VoWiFiStage.resolve.rawValue
            log("✅ DNS 成功 (\(resolved.latencyMs) ms): \(resolved.allAddresses.joined(separator: ", "))")
            rawCandidates = resolved.allAddresses

            if let first = rawCandidates.first,
               EPDGResolver.isFakeIP(first) && !overrideIsIPLiteral && (useDoHBypassFakeIP || activeSocks5 != nil) {
                log("ℹ️ 检测到 Fake-IP (\(first))，自动通过 DoH 查询真实 ePDG IP…")
                if let realIPs = try? await EPDGResolver.resolveRealViaDoH(host: targetHost), !realIPs.isEmpty {
                    guard !isStale() else { return }
                    cachedRealEPDGIP = realIPs[0]
                    UserDefaults.standard.set(realIPs[0], forKey: "simdeck.real_epdg.\(identity.plmn)")
                    log("✅ DoH 真实 ePDG IP: \(realIPs.joined(separator: ", "))")
                    rawCandidates = realIPs
                } else if let cached = UserDefaults.standard.string(forKey: "simdeck.real_epdg.\(identity.plmn)"), !cached.isEmpty {
                    guard !isStale() else { return }
                    cachedRealEPDGIP = cached
                    log("ℹ️ DoH 无响应，使用缓存的真实 ePDG IP: \(cached)")
                    rawCandidates = [cached]
                } else if activeSocks5 != nil {
                    // Never forward local Fake-IP (198.18.x.x) to a remote SOCKS5 proxy; let SOCKS5 resolve the FQDN (ATYP=0x03)
                    log("ℹ️ DoH 无响应，改为通过 SOCKS5 代理远程解析域名 \(targetHost) (ATYP=0x03)")
                    rawCandidates = [targetHost]
                } else {
                    guard !isStale() else { return }
                    log("⚠️ DoH 未获取到真实 IP，继续尝试 \(first)")
                }
            }
        } catch {
            guard !isStale() else { return }
            if activeSocks5 != nil && !overrideIsIPLiteral {
                log("ℹ️ 本地 DNS 失败（\(error.localizedDescription)），已开启 SOCKS5 代理，尝试 DoH 或交由代理远程解析…")
                if let realIPs = try? await EPDGResolver.resolveRealViaDoH(host: targetHost), !realIPs.isEmpty {
                    guard !isStale() else { return }
                    cachedRealEPDGIP = realIPs[0]
                    UserDefaults.standard.set(realIPs[0], forKey: "simdeck.real_epdg.\(identity.plmn)")
                    let v4 = realIPs.filter { !$0.contains(":") }
                    let v6 = realIPs.filter { $0.contains(":") }
                    resolvedResult = EPDGResolveResult(host: targetHost, ipv4Addresses: v4, ipv6Addresses: v6, latencyMs: 0)
                    completedStageIndex = VoWiFiStage.resolve.rawValue
                    log("✅ DoH 获取真实 ePDG IP: \(realIPs.joined(separator: ", "))")
                    rawCandidates = realIPs
                } else {
                    guard !isStale() else { return }
                    completedStageIndex = VoWiFiStage.resolve.rawValue
                    log("ℹ️ DoH 无响应，直接通过 SOCKS5 代理远程解析 \(targetHost) (ATYP=0x03)")
                    rawCandidates = [targetHost]
                }
            } else {
                failedStage = .resolve
                activeStage = nil
                isEnabled = false
                statusSummary = error.localizedDescription
                log("❌ \(error.localizedDescription)")
                VoWiFiDiagnosticsTracker.shared.recordHandshakeFailed(plmn: identity.plmn, reason: error.localizedDescription)
                return
            }
        }

        // Deduplicate up to 3 candidate ePDG servers, preferring the last working IP if present
        var dedupedServers: [String] = []
        for addr in rawCandidates where !addr.isEmpty && !dedupedServers.contains(addr) {
            dedupedServers.append(addr)
        }
        let workingCacheKey = "simdeck.last_working_epdg.\(identity.plmn)"
        if let preferred = UserDefaults.standard.string(forKey: workingCacheKey),
           let idx = dedupedServers.firstIndex(of: preferred), idx > 0 {
            dedupedServers.remove(at: idx)
            dedupedServers.insert(preferred, at: 0)
        }
        let candidateServers = Array(dedupedServers.prefix(3))
        guard !candidateServers.isEmpty else {
            guard !isStale() else { return }
            failedStage = .resolve
            activeStage = nil
            isEnabled = false
            statusSummary = "ePDG DNS 未返回可用 IP 地址"
            VoWiFiDiagnosticsTracker.shared.recordHandshakeFailed(plmn: identity.plmn, reason: "ePDG DNS 未返回可用 IP 地址")
            return
        }

        // Stages 2-4: Real IKEv2 (ECP-256) + USIM EAP-AKA (00 88 00 81) + ESP Tunnel (with multi-IP failover)
        activeStage = .ike
        statusSummary = "正在建立 IKEv2 + EAP-AKA 鉴权隧道…"

        let portsToTry: [UInt16] = [4500, 500]
        var lastError: Error?
        var abortIPFailover = false

        for (serverIdx, serverIP) in candidateServers.enumerated() {
            if serverIdx > 0 {
                log("↻ 切换候选 ePDG (\(serverIdx + 1)/\(candidateServers.count)): \(serverIP)…")
                statusSummary = "正在尝试备用 ePDG (\(serverIP))…"
            }
            for port in portsToTry {
                let session = IKEv2Session(
                    serverIP: serverIP,
                    port: port,
                    identity: identity,
                    customIMEI: activeIMEI,
                    apn: customAPN,
                    socks5Proxy: activeSocks5,
                    usimAuth: { rand, autn in
                        await MainActor.run {
                            guard self.handshakeGeneration == gen else { return }
                            self.completedStageIndex = max(self.completedStageIndex, VoWiFiStage.ike.rawValue)
                            self.activeStage = .auth
                            self.statusSummary = "正在通过 USB 读卡器执行 USIM EAP-AKA 鉴权…"
                        }
                        return try await usimAuth(rand, autn)
                    },
                    log: log
                )
                self.activeSession = session

                do {
                    let tunnel = try await session.establishTunnel()
                    guard !isStale() else {
                        session.close()
                        return
                    }
                    if !EPDGResolver.isFakeIP(serverIP) {
                        UserDefaults.standard.set(serverIP, forKey: workingCacheKey)
                    }
                    self.espTunnel = tunnel
                    if !tunnel.ikeSuiteSummary.isEmpty {
                        self.negotiatedIKESummary = tunnel.ikeSuiteSummary
                    }
                    if !tunnel.espSuiteSummary.isEmpty {
                        self.negotiatedESPSummary = tunnel.espSuiteSummary
                    }
                    self.completedStageIndex = VoWiFiStage.tunnel.rawValue
                    self.activeStage = .ims

                    // Resolve P-CSCF: manual override -> CP-assigned -> independent IPv4 & IPv6 internal DNS lookup over ESP
                    var effectivePCSCF = tunnel.pcscfAddresses
                    var effectivePCSCFv6 = tunnel.pcscfIPv6Addresses
                    let manualPCSCF = customPCSCFOverride.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !manualPCSCF.isEmpty {
                        if manualPCSCF.contains(":") {
                            effectivePCSCF = []
                            effectivePCSCFv6 = [manualPCSCF]
                        } else {
                            effectivePCSCF = [manualPCSCF]
                        }
                        log("   使用手动配置的 P-CSCF: \(manualPCSCF)")
                    } else {
                        let needV4PCSCF = !tunnel.innerIPv4.isEmpty && effectivePCSCF.isEmpty && !tunnel.dnsAddresses.isEmpty
                        let needV6PCSCF = !tunnel.innerIPv6.isEmpty && effectivePCSCFv6.isEmpty && !tunnel.dnsIPv6Addresses.isEmpty
                        if needV4PCSCF || needV6PCSCF {
                            let domain = customIMSDomain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? identity.defaultIMSDomain
                                : customIMSDomain.trimmingCharacters(in: .whitespacesAndNewlines)
                            let candidates = ["pcscf.\(domain)", "sip.\(domain)", domain]

                            if needV4PCSCF {
                                log("   CP 未下发 IPv4 P-CSCF，尝试通过隧道内 IPv4 DNS (\(tunnel.dnsAddresses.joined(separator: ", "))) 查询 A 记录…")
                                for dnsIP in tunnel.dnsAddresses where effectivePCSCF.isEmpty {
                                    for host in candidates where effectivePCSCF.isEmpty {
                                        if let ips = try? await Self.queryInternalDNS(session: session, tunnel: tunnel, dnsIP: dnsIP, host: host), !ips.isEmpty {
                                            effectivePCSCF = ips
                                            log("   ✅ 内网 IPv4 DNS 解析 \(host) → \(ips.joined(separator: ", "))")
                                        }
                                    }
                                }
                            }

                            if needV6PCSCF {
                                log("   CP 未下发 IPv6 P-CSCF，尝试通过隧道内 IPv6 DNS (\(tunnel.dnsIPv6Addresses.joined(separator: ", "))) 查询 AAAA 记录…")
                                for dnsIP6 in tunnel.dnsIPv6Addresses where effectivePCSCFv6.isEmpty {
                                    for host in candidates where effectivePCSCFv6.isEmpty {
                                        if let ips = try? await Self.queryInternalDNSv6(session: session, tunnel: tunnel, dnsIPv6: dnsIP6, host: host), !ips.isEmpty {
                                            effectivePCSCFv6 = ips
                                            log("   ✅ 内网 IPv6 DNS 解析 \(host) → \(ips.joined(separator: ", "))")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    let resolvedTunnel = UserspaceESPTunnel(
                        initiatorSPI: tunnel.initiatorSPI,
                        responderSPI: tunnel.responderSPI,
                        encKeyOut: tunnel.encKeyOut,
                        intKeyOut: tunnel.intKeyOut,
                        encKeyIn: tunnel.encKeyIn,
                        intKeyIn: tunnel.intKeyIn,
                        integAlg: tunnel.integAlg,
                        isAEAD: tunnel.isAEAD,
                        saltOut: tunnel.saltOut,
                        saltIn: tunnel.saltIn,
                        innerIPv4: tunnel.innerIPv4,
                        innerIPv6: tunnel.innerIPv6,
                        pcscfAddresses: effectivePCSCF,
                        pcscfIPv6Addresses: effectivePCSCFv6,
                        dnsAddresses: tunnel.dnsAddresses,
                        dnsIPv6Addresses: tunnel.dnsIPv6Addresses,
                        ikeSuiteSummary: tunnel.ikeSuiteSummary,
                        espSuiteSummary: tunnel.espSuiteSummary,
                        initialOutboundSeq: tunnel.currentOutboundSeq()
                    )
                    self.espTunnel = resolvedTunnel
                    let innerDisplay = resolvedTunnel.innerIPv4.isEmpty ? resolvedTunnel.innerIPv6 : resolvedTunnel.innerIPv4
                    self.statusSummary = "ESP 隧道已通 (\(innerDisplay))，正在发起 IMS SIP REGISTER…"

                    // Stage 5: IMS SIP REGISTER over userspace ESP tunnel
                    let ims = IMSClient(
                        session: session,
                        tunnel: resolvedTunnel,
                        identity: identity,
                        homeDomainOverride: customIMSDomain,
                        customIMEI: activeIMEI,
                        customSMSC: customSMSC,
                        usimAuth: usimAuth,
                        log: log
                    )
                    do {
                        guard !isStale() && self.isEnabled else {
                            session.close()
                            if self.activeSession === session { self.activeSession = nil }
                            return
                        }
                        let reg = try await ims.register()
                        guard !isStale() && self.isEnabled else {
                            ims.stopIncomingListener()
                            session.close()
                            if self.activeSession === session { self.activeSession = nil }
                            return
                        }
                        self.imsRegistration = reg
                        self.activeIMSClient = ims
                        self.currentPLMN = identity.plmn
                        self.currentIMSI = identity.imsi
                        self.currentPhoneNumber = Self.extractPhoneNumber(from: reg.associatedURI)
                        self.completedStageIndex = VoWiFiStage.ready.rawValue
                        self.activeStage = nil
                        VoWiFiDiagnosticsTracker.shared.recordHandshakeSucceeded(plmn: identity.plmn, isReconnect: isReconnect)
                        let uriPart = reg.associatedURI.map { " · \($0)" } ?? ""
                        self.statusSummary = "✅ IMS 已注册就绪！\(innerDisplay)\(uriPart)"
                        log("🎉 VoWiFi 已就绪！IMS 注册成功 (\(reg.pcscfIP))\(uriPart)")

                        // Start SMS over IP + Voice Call listener & best-effort SUBSCRIBE reg
                        ims.setCallStateHandler { [weak self, weak ims] newState, event in
                            Task { @MainActor [weak self, weak ims] in
                                guard let self, let ims, self.activeIMSClient === ims, ims.isCurrentCallEvent(event) else { return }
                                self.handleCallStateUpdate(newState)
                            }
                        }
                        let receivingLine = self.currentSMSLineID
                        let receivingNumber = self.currentPhoneNumber
                        let receivingPLMN = self.currentPLMN
                        if let receivingLine {
                            let iccid = self.activePolicyKey.hasPrefix("iccid:") ? String(self.activePolicyKey.dropFirst(6)) : ""
                            let meta = ProfileMetadataStore.shared.metadata(for: iccid)
                            let flag = meta?.flag.isEmpty == false ? (meta?.flag ?? "") : SMSMessage.flagFor(plmn: receivingPLMN, number: receivingNumber)
                            let number = receivingNumber.isEmpty ? (meta?.phoneNumber ?? "") : receivingNumber
                            let label = [meta?.nickname ?? "", meta?.carrier ?? ""].first { !$0.isEmpty } ?? ""
                            let suffix = number.isEmpty ? "线路 \(receivingLine.prefix(6))" : "尾号 \(number.suffix(4))"
                            self.smsStore.rememberLine(receivingLine, label: [flag, label, suffix].filter { !$0.isEmpty }.joined(separator: " "))
                        }
                        ims.startIncomingListener { [weak self] sender, text, concat in
                            Task { @MainActor [weak self] in
                                self?.smsStore.receive(SMSMessage(
                                    peer: sender, body: text, direction: .incoming, status: "已收到",
                                    plmn: receivingPLMN, recipient: receivingNumber, localLineID: receivingLine
                                ), concat: concat)
                            }
                        }
                        Task {
                            await ims.sendSubscribeReg()
                        }

                        // Start RFC 3948 NAT-T keepalive loop (default 20s) + optional background keepalive
                        if self.enableBackgroundKeepAlive {
                            BackgroundKeepAlive.shared.start()
                            log("   已启用后台保活（静音音频，不打断其他 App 播放）")
                        }
                        session.setConnectionClosedHandler { [weak self, weak session] errMsg in
                            Task { @MainActor [weak self, weak session] in
                                guard let self, let session,
                                      self.activeSession === session,
                                      self.handshakeGeneration == gen,
                                      self.isEnabled else { return }
                                self.handleUnexpectedDisconnect(reason: errMsg)
                            }
                        }
                        self.keepaliveTask?.cancel()
                        let interval = max(10, self.keepaliveSeconds)
                        log("   已启动 \(interval)s NAT-T 保活与短信监听")
                        self.keepaliveTask = Task { [weak self, weak session] in
                            var beatTick = 0
                            while !Task.isCancelled {
                                try? await Task.sleep(nanoseconds: UInt64(interval) * 1_000_000_000)
                                guard !Task.isCancelled else { break }
                                beatTick += 1
                                await MainActor.run {
                                    guard let self, let session, self.activeSession === session, self.handshakeGeneration == gen else { return }
                                    session.sendNATKeepalive()
                                    if beatTick % 3 == 0 {
                                        VoWiFiDiagnosticsTracker.shared.recordHeartbeat()
                                    }
                                }
                            }
                        }

                        // Periodic SIP re-REGISTER + SUBSCRIBE reg refresh before IMS Expires lapses overnight
                        self.reRegisterTask?.cancel()
                        let refreshInterval = max(180, Int(Double(reg.expiresSeconds) * 0.75))
                        log("   已启动 SIP 注册续期（每 \(refreshInterval)s，Expires=\(reg.expiresSeconds)s）")
                        self.reRegisterTask = Task { [weak self, weak ims] in
                            while !Task.isCancelled {
                                try? await Task.sleep(nanoseconds: UInt64(refreshInterval) * 1_000_000_000)
                                guard !Task.isCancelled else { break }
                                guard let self, let ims, self.isEnabled, self.activeIMSClient === ims else { break }
                                await ims.sendReRegister()
                                await ims.sendSubscribeReg()
                            }
                        }
                    } catch {
                        ims.stopIncomingListener()
                        session.close()
                        if self.activeSession === session {
                            self.activeSession = nil
                        }
                        if isStale() || !self.isEnabled { return }
                        self.espTunnel = nil
                        self.imsRegistration = nil
                        self.isEnabled = false
                        self.failedStage = .ims
                        self.activeStage = nil
                        self.statusSummary = "ESP 隧道已通，但 IMS 注册失败：\(error.localizedDescription)"
                        log("❌ IMS 注册失败：\(error.localizedDescription)")
                        VoWiFiDiagnosticsTracker.shared.recordHandshakeFailed(plmn: identity.plmn, reason: "IMS: \(error.localizedDescription)")
                    }
                    return
                } catch {
                    session.close()
                    if isStale() || !self.isEnabled {
                        return
                    }
                    lastError = error
                    let desc = error.localizedDescription
                    log("⚠️ \(serverIP) UDP/\(port) 失败：\(desc)")

                    let isFatalProtocolOrAuth = error is SOCKS5Error
                        || desc.contains("DH Group")
                        || desc.contains("EAP-AKA")
                        || desc.contains("AUTHENTICATION_FAILED")
                        || (desc.contains("ePDG 拒绝") && !desc.contains("TEMPORARY_FAILURE"))

                    if isFatalProtocolOrAuth {
                        abortIPFailover = true
                        break
                    }
                    if desc.contains("TEMPORARY_FAILURE") {
                        break
                    }
                }
            }
            if abortIPFailover { break }
        }

        guard !isStale() else { return }
        activeSession = nil
        espTunnel = nil
        imsRegistration = nil
        activeStage = nil
        isEnabled = false
        failedStage = (completedStageIndex >= VoWiFiStage.ike.rawValue) ? .auth : .ike
        let finalMsg = lastError?.localizedDescription ?? "IKEv2/EAP-AKA 隧道建立失败"
        statusSummary = finalMsg
        log("❌ 最终失败：\(finalMsg)")
        VoWiFiDiagnosticsTracker.shared.recordHandshakeFailed(plmn: identity.plmn, reason: finalMsg)
    }

    @discardableResult
    func sendSMS(to recipient: String, text: String, expectedLineID: String? = nil) async -> SMSSubmission {
        guard let cleanPeer = SMSPDU.normalizedDestination(recipient) else {
            return .failed("请输入有效的电话号码或运营商短码")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("短信内容为空")
        }
        guard SMSPDU.segmentMetrics(for: text).segments <= SMSPDU.maxSubmitParts else {
            return .failed("短信最多支持 \(SMSPDU.maxSubmitParts) 段，请缩短正文")
        }
        guard let ims = activeIMSClient, let lineID = currentSMSLineID else {
            return .failed("VoWiFi 未连接，请连接后重试")
        }
        guard expectedLineID == nil || expectedLineID == lineID else {
            return .failed("在线线路已变化，请确认发信线路后重试")
        }
        let msg = SMSMessage(
            peer: cleanPeer, body: text, direction: .outgoing, status: "发送中…",
            plmn: currentPLMN, recipient: currentPhoneNumber, localLineID: lineID
        )
        smsStore.append(msg)
        var result = await ims.sendSMS(to: cleanPeer, text: text) { [smsStore] in
            smsStore.updateStatus(id: msg.id, status: "已从本机发出，等待 SMSC 确认")
        }
        smsStore.updateStatus(id: msg.id, status: result.status)
        result.conversationID = msg.conversationID
        return result
    }

    // MARK: - VoWiFi Voice Calling (SIP INVITE + RTP)

    @Published var showMicrophoneSettings = false
    @Published private(set) var isCallActionInProgress = false
    private var callActionGeneration: UInt64 = 0

    @discardableResult
    func makeCall(to number: String) async -> String? {
        guard !isCallActionInProgress, !callState.isActive else { return "当前已有通话或拨号请求" }
        guard let clean = DialAddress.normalize(number) else { return "号码格式无效" }
        guard let ims = activeIMSClient, isEnabled else {
            callState = .ended("请先开启 Wi-Fi 通话")
            scheduleCallIdleReset()
            return "请先开启 Wi-Fi 通话"
        }

        isCallActionInProgress = true
        defer { isCallActionInProgress = false }
        let generation = callActionGeneration
        let granted = await ensureMicrophonePermission()
        guard let activeIMS = activeIMSClient, activeIMS === ims, isEnabled, !callState.isActive,
              callActionGeneration == generation else { return "通话或线路状态已变化，请重新确认" }
        guard granted else { showMicrophoneSettings = true; return "请在设备上允许麦克风访问" }
        callEndedResetTask?.cancel()
        pendingCallNumber = clean
        pendingCallDirection = .outgoing
        pendingCallStartDate = nil
        isCallMuted = false
        isCallSpeaker = false
        activeIMS.setCallMuted(false)
        activeIMS.setCallSpeaker(false)
        do {
            try await activeIMS.makeCall(to: clean)
            guard activeIMSClient === activeIMS, callActionGeneration == generation else { return "通话已取消或线路已变化" }
            return nil
        } catch {
            let errorText = "呼叫失败：\(error.localizedDescription)"
            if activeIMSClient === activeIMS, callActionGeneration == generation, !callState.isActive {
                handleCallStateUpdate(.ended(errorText))
            }
            return errorText
        }
    }

    func answerCall() async {
        guard !isCallActionInProgress, case .incoming = callState,
              let ims = activeIMSClient, let callID = ims.incomingCallID else { return }
        isCallActionInProgress = true
        defer { isCallActionInProgress = false }
        let generation = callActionGeneration
        let granted = await ensureMicrophonePermission()
        guard activeIMSClient === ims, ims.incomingCallID == callID,
              callActionGeneration == generation else { return }
        guard granted else { showMicrophoneSettings = true; return }
        await ims.answerIncomingCall(expectedCallID: callID)
    }

    func hangupCall() async {
        callActionGeneration &+= 1
        guard let ims = activeIMSClient else {
            callState = .idle
            return
        }
        await ims.hangupCall()
    }

    func toggleMute() {
        isCallMuted.toggle()
        activeIMSClient?.setCallMuted(isCallMuted)
    }

    func toggleSpeaker() {
        isCallSpeaker.toggle()
        activeIMSClient?.setCallSpeaker(isCallSpeaker)
    }

    func sendDTMF(_ digit: Character) {
        activeIMSClient?.sendDTMF(digit)
    }

    func clearCallHistory() {
        callHistory = []
        UserDefaults.standard.removeObject(forKey: callHistoryKey)
    }

    struct CallMergeResult {
        let addedKept: Int
        let skippedDuplicates: Int
        let evicted: Int
    }

    @discardableResult
    func mergeCallHistory(_ incoming: [VoWiFiCallRecord]) -> CallMergeResult {
        var existingIDs = Set(callHistory.map(\.id))
        var addedIDs = Set<UUID>()
        var skipped = 0
        var merged = callHistory
        var changed = false
        for rec in incoming {
            if existingIDs.contains(rec.id) {
                skipped += 1
                continue
            }
            existingIDs.insert(rec.id)
            addedIDs.insert(rec.id)
            merged.append(rec)
            changed = true
        }
        if changed {
            merged.sort { $0.timestamp > $1.timestamp }
            var evicted = 0
            if merged.count > 100 {
                evicted = merged.count - 100
                merged = Array(merged.prefix(100))
            }
            callHistory = merged
            if let data = try? JSONEncoder().encode(callHistory) {
                UserDefaults.standard.set(data, forKey: callHistoryKey)
            }
            let validIDs = Set(callHistory.map(\.id))
            return CallMergeResult(addedKept: addedIDs.intersection(validIDs).count, skippedDuplicates: skipped, evicted: evicted)
        }
        return CallMergeResult(addedKept: 0, skippedDuplicates: skipped, evicted: 0)
    }

    private func handleCallStateUpdate(_ newState: VoWiFiCallState) {
        callEndedResetTask?.cancel()
        switch newState {
        case .calling, .ringing:
            BackgroundKeepAlive.shared.setVoiceCallActive(true)
            NotificationCenter.default.post(name: .simDeckVoiceCallBecameActive, object: nil)
        case .incoming(let number):
            BackgroundKeepAlive.shared.setVoiceCallActive(true)
            NotificationCenter.default.post(name: .simDeckVoiceCallBecameActive, object: nil)
            pendingCallNumber = number
            pendingCallDirection = .incoming
            pendingCallStartDate = nil
            isCallMuted = false
            isCallSpeaker = false
            activeIMSClient?.setCallMuted(false)
            activeIMSClient?.setCallSpeaker(false)
            startIncomingRingAndNotification(caller: number)
        case .connected(_, let start):
            BackgroundKeepAlive.shared.setVoiceCallActive(true)
            NotificationCenter.default.post(name: .simDeckVoiceCallBecameActive, object: nil)
            stopIncomingRing()
            pendingCallStartDate = start
        case .ended:
            stopIncomingRing()
            CallRecorder.shared.stopRecording(
                finalTranscript: CallTranslator.shared.liveTranscript,
                finalTranslation: CallTranslator.shared.liveTranslation
            )
            CallTranslator.shared.stopLive()
            BackgroundKeepAlive.shared.setVoiceCallActive(false)
            if !pendingCallNumber.isEmpty {
                let dur = pendingCallStartDate.map { max(0, Int(Date().timeIntervalSince($0))) } ?? 0
                let dir: VoWiFiCallRecord.Direction = (pendingCallDirection == .incoming && pendingCallStartDate == nil) ? .missed : pendingCallDirection
                appendCallRecord(VoWiFiCallRecord(
                    number: pendingCallNumber,
                    direction: dir,
                    durationSeconds: dur,
                    localLine: currentPhoneNumber
                ))
            }
            pendingCallNumber = ""
            pendingCallStartDate = nil
            isCallMuted = false
            isCallSpeaker = false
            activeIMSClient?.setCallMuted(false)
            activeIMSClient?.setCallSpeaker(false)
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
            scheduleCallIdleReset()
        case .idle:
            BackgroundKeepAlive.shared.setVoiceCallActive(false)
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
        }
        callState = newState
    }

    private func startIncomingRingAndNotification(caller: String) {
        stopIncomingRing()
        let shouldMaskPrivacy = PrivacyManager.shared.isPrivacyMaskEnabled || PrivacyManager.shared.isAppLockEnabled
        let displayCaller: String
        if shouldMaskPrivacy {
            let masked = CountryCardTheme.maskPhoneNumber(caller)
            displayCaller = masked.isEmpty ? "未知来电" : masked
        } else {
            displayCaller = caller.isEmpty ? "未知来电" : caller
        }
        let lineFallback = shouldMaskPrivacy
            ? CountryCardTheme.maskPhoneNumber(currentPhoneNumber)
            : currentPhoneNumber
        let lineBadge = ProfileMetadataStore.shared.lineBadge(
            forPhoneNumber: currentPhoneNumber,
            plmn: currentPLMN,
            fallbackDisplay: lineFallback
        )
        let notificationBody: String
        if shouldMaskPrivacy {
            notificationBody = lineBadge.isEmpty
                ? "\(displayCaller) 正在呼叫…（隐私保护）"
                : "\(displayCaller) → \(lineBadge)"
        } else {
            notificationBody = lineBadge.isEmpty
                ? "\(displayCaller) 正在呼叫…"
                : "\(displayCaller) → \(lineBadge)"
        }
        // Fire immediate local notification (works when app is in background with keepalive active)
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            let deliver = {
                let content = UNMutableNotificationContent()
                content.title = "VoWiFi 来电"
                content.body = notificationBody
                content.sound = .default
                if #available(iOS 15.0, *) {
                    content.interruptionLevel = .timeSensitive
                }
                let req = UNNotificationRequest(identifier: "simdeck.incoming_call", content: content, trigger: nil)
                center.add(req, withCompletionHandler: nil)
            }
            if settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional {
                deliver()
            } else if settings.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
                    if granted { deliver() }
                }
            }
        }
        // Subtle repeating ring/vibrate loop while incoming call is unanswered
        incomingRingTask = Task { @MainActor in
            while !Task.isCancelled {
                AudioServicesPlaySystemSound(1005)
                AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
                try? await Task.sleep(nanoseconds: 2_200_000_000)
            }
        }
    }

    private func stopIncomingRing() {
        incomingRingTask?.cancel()
        incomingRingTask = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["simdeck.incoming_call"])
    }

    private func scheduleCallIdleReset() {
        callEndedResetTask?.cancel()
        callEndedResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if case .ended = self?.callState {
                    self?.callState = .idle
                }
            }
        }
    }

    private func appendCallRecord(_ record: VoWiFiCallRecord) {
        callHistory.insert(record, at: 0)
        if callHistory.count > 100 {
            callHistory = Array(callHistory.prefix(100))
        }
        if let data = try? JSONEncoder().encode(callHistory) {
            UserDefaults.standard.set(data, forKey: callHistoryKey)
        }
    }

    private func loadCallHistory() {
        guard let data = UserDefaults.standard.data(forKey: callHistoryKey),
              let decoded = try? JSONDecoder().decode([VoWiFiCallRecord].self, from: data) else {
            return
        }
        callHistory = decoded
    }

    private func ensureMicrophonePermission() async -> Bool {
        if #available(iOS 17.0, *) {
            switch AVAudioApplication.shared.recordPermission {
            case .granted:
                return true
            case .denied:
                return false
            case .undetermined:
                return await withCheckedContinuation { cont in
                    AVAudioApplication.requestRecordPermission { granted in
                        cont.resume(returning: granted)
                    }
                }
            @unknown default:
                return false
            }
        }
        return true
    }

    private func handleUnexpectedDisconnect(reason: String) {
        let wasActive = (imsRegistration != nil || isEnabled)
        let droppedNumber = currentPhoneNumber
        let droppedPLMN = currentPLMN

        stopIncomingRing()
        CallRecorder.shared.stopRecording(
            finalTranscript: CallTranslator.shared.liveTranscript,
            finalTranslation: CallTranslator.shared.liveTranslation
        )
        CallTranslator.shared.stopLive()
        BackgroundKeepAlive.shared.setVoiceCallActive(false)
        callEndedResetTask?.cancel()
        callState = .idle
        pendingCallNumber = ""
        pendingCallStartDate = nil
        isCallMuted = false
        isCallSpeaker = false
        activeIMSClient?.setCallMuted(false)
        activeIMSClient?.setCallSpeaker(false)
        keepaliveTask?.cancel()
        keepaliveTask = nil
        reRegisterTask?.cancel()
        reRegisterTask = nil
        activeIMSClient?.stopIncomingListener()
        activeIMSClient = nil
        activeSession?.close()
        activeSession = nil
        espTunnel = nil
        imsRegistration = nil
        negotiatedIKESummary = "自动协商 (CBC/GCM-16 + SHA1/256/384 + MODP/ECP)"
        negotiatedESPSummary = "自动协商 (CBC/GCM-16 + SHA1/256/384)"
        completedStageIndex = -1
        isEnabled = false
        isRunning = false
        activeStage = nil
        failedStage = .tunnel
        let willAutoReconnect = wasActive && autoReconnectEnabled && lastIdentity != nil && lastUSIMAuth != nil
        statusSummary = "连接已断开：\(reason)"
        appendLogLine("[\(Self.timestamp())] ⚠️ 隧道意外断开：\(reason)")
        VoWiFiDiagnosticsTracker.shared.recordUnexpectedDisconnect(plmn: droppedPLMN, reason: reason, willAutoReconnect: willAutoReconnect)

        if willAutoReconnect, let savedIdentity = lastIdentity, let savedAuth = lastUSIMAuth {
            scheduleAutoReconnect(
                identity: savedIdentity,
                usimAuth: savedAuth,
                droppedNumber: droppedNumber,
                droppedPLMN: droppedPLMN,
                reason: reason
            )
        } else if wasActive {
            TelegramBotController.shared.notifyVoWiFiDisconnected(
                phoneNumber: droppedNumber,
                plmn: droppedPLMN,
                reason: reason
            )
        }
        BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
    }

    private func scheduleAutoReconnect(
        identity: USIMIdentity,
        usimAuth: @escaping (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult,
        droppedNumber: String,
        droppedPLMN: String,
        reason: String
    ) {
        cancelAutoReconnect()
        let maxAttempts = max(1, min(5, autoReconnectMaxAttempts))
        let backoffs: [UInt64] = [5, 15, 45, 90, 120]
        autoReconnectGeneration &+= 1
        let recGen = autoReconnectGeneration
        isAutoReconnecting = true

        autoReconnectTask = Task { [weak self] in
            defer {
                if let self, self.autoReconnectGeneration == recGen {
                    self.isAutoReconnecting = false
                    self.autoReconnectTask = nil
                }
            }
            for attempt in 1...maxAttempts {
                guard !Task.isCancelled, let self, self.autoReconnectEnabled, self.autoReconnectGeneration == recGen else { return }
                let delay = backoffs[min(attempt - 1, backoffs.count - 1)]
                self.statusSummary = "断线自动重连中：\(delay)s 后第 \(attempt)/\(maxAttempts) 次尝试…"
                self.appendLogLine("[\(Self.timestamp())] ↻ \(delay)s 后开始第 \(attempt)/\(maxAttempts) 次自动重连…")
                try? await Task.sleep(nanoseconds: delay * 1_000_000_000)
                guard !Task.isCancelled, self.autoReconnectEnabled, self.autoReconnectGeneration == recGen else { return }

                await self.startHandshake(identity: identity, usimAuth: usimAuth, preserveLogs: true, isReconnect: true)
                if self.imsRegistration != nil {
                    self.appendLogLine("[\(Self.timestamp())] ✅ 自动重连成功（第 \(attempt) 次）")
                    TelegramBotController.shared.notifyVoWiFiReconnected(
                        phoneNumber: self.currentPhoneNumber.isEmpty ? droppedNumber : self.currentPhoneNumber,
                        plmn: self.currentPLMN.isEmpty ? droppedPLMN : self.currentPLMN,
                        attempt: attempt
                    )
                    return
                }
            }
            guard !Task.isCancelled, let self, self.autoReconnectGeneration == recGen else { return }
            self.isAutoReconnecting = false
            VoWiFiDiagnosticsTracker.shared.recordAutoReconnectExhausted(plmn: droppedPLMN)
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
            self.statusSummary = "连接已断开（已自动重连 \(maxAttempts) 次失败）"
            self.appendLogLine("[\(Self.timestamp())] ❌ 已自动重连 \(maxAttempts) 次均失败，发送断线通知")
            TelegramBotController.shared.notifyVoWiFiDisconnected(
                phoneNumber: droppedNumber,
                plmn: droppedPLMN,
                reason: "\(reason)（已自动重连 \(maxAttempts) 次失败）"
            )
        }
    }

    private func cancelAutoReconnect() {
        autoReconnectGeneration &+= 1
        autoReconnectTask?.cancel()
        autoReconnectTask = nil
        isAutoReconnecting = false
    }

    func stop() {
        handshakeGeneration &+= 1
        cancelAutoReconnect()
        lastIdentity = nil
        lastUSIMAuth = nil
        stopIncomingRing()
        CallRecorder.shared.stopRecording(
            finalTranscript: CallTranslator.shared.liveTranscript,
            finalTranslation: CallTranslator.shared.liveTranslation
        )
        CallTranslator.shared.stopLive()
        BackgroundKeepAlive.shared.setVoiceCallActive(false)
        callEndedResetTask?.cancel()
        callState = .idle
        pendingCallNumber = ""
        pendingCallStartDate = nil
        isCallMuted = false
        isCallSpeaker = false
        activeIMSClient?.setCallMuted(false)
        activeIMSClient?.setCallSpeaker(false)
        keepaliveTask?.cancel()
        keepaliveTask = nil
        reRegisterTask?.cancel()
        reRegisterTask = nil
        activeIMSClient?.stopIncomingListener()
        activeIMSClient = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        activeSession?.setConnectionClosedHandler(nil)
        activeSession?.close()
        activeSession = nil
        espTunnel = nil
        imsRegistration = nil
        negotiatedIKESummary = "自动协商 (CBC/GCM-16 + SHA1/256/384 + MODP/ECP)"
        negotiatedESPSummary = "自动协商 (CBC/GCM-16 + SHA1/256/384)"
        let stoppedPLMN = currentPLMN
        currentPhoneNumber = ""
        currentPLMN = ""
        currentIMSI = ""
        needsReconnectAfterSwitch = false
        isEnabled = false
        isRunning = false
        completedStageIndex = -1
        activeStage = nil
        failedStage = nil
        BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self)
        statusSummary = "已停止"
        VoWiFiDiagnosticsTracker.shared.recordManualStop(plmn: stoppedPLMN)
        logs.append("[\(Self.timestamp())] 已手动断开 VoWiFi 会话")
    }

    func formattedLogs() -> String {
        logs.joined(separator: "\n")
    }

    func clearLogs() {
        logs = []
    }

    private func appendLogLine(_ line: String) {
        logs.append(line)
        if logs.count > maxLogEntries {
            logs.removeFirst(logs.count - maxLogEntries)
        }
    }

    private func maskIMSI(_ imsi: String) -> String {
        guard imsi.count >= 6 else { return imsi }
        return "\(imsi.prefix(5))••••\(imsi.suffix(3))"
    }

    private static func extractPhoneNumber(from associatedURI: String?) -> String {
        guard let associatedURI else { return "" }
        for part in associatedURI.split(separator: ",") {
            let s = part.trimmingCharacters(in: .whitespaces)
            guard let l = s.firstIndex(of: "<"), let r = s.firstIndex(of: ">"), l < r else { continue }
            let uri = String(s[s.index(after: l)..<r])
            let lower = uri.lowercased()
            if lower.hasPrefix("tel:") {
                return String(uri.dropFirst(4))
            }
            if lower.hasPrefix("sip:+"), let at = uri.firstIndex(of: "@") {
                return String(uri[uri.index(uri.startIndex, offsetBy: 4)..<at])
            }
        }
        return ""
    }

    private static func timestamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f.string(from: Date())
    }

    /// Minimal UDP/53 DNS A-record query sent inside the live userspace ESP tunnel.
    private static func queryInternalDNS(
        session: IKEv2Session,
        tunnel: UserspaceESPTunnel,
        dnsIP: String,
        host: String
    ) async throws -> [String] {
        var dns = Data([
            UInt8.random(in: 0...255), UInt8.random(in: 0...255), // Transaction ID
            0x01, 0x00, // Standard recursive query
            0x00, 0x01, // QDCOUNT = 1
            0x00, 0x00, // ANCOUNT = 0
            0x00, 0x00, // NSCOUNT = 0
            0x00, 0x00  // ARCOUNT = 0
        ])
        for label in host.split(separator: ".") {
            let bytes = Data(label.utf8)
            dns.append(UInt8(bytes.count))
            dns.append(bytes)
        }
        dns.append(contentsOf: [0x00, 0x00, 0x01, 0x00, 0x01]) // End, QTYPE=A, QCLASS=IN

        guard let ipPkt = IPv4UDPPacket.build(
            srcIP: tunnel.innerIPv4,
            srcPort: UInt16.random(in: 40000...55000),
            dstIP: dnsIP,
            dstPort: 53,
            payload: dns
        ) else { return [] }

        let respIP = try await session.exchangeESP(tunnel: tunnel, ipPacket: ipPkt, nextHeader: 4, label: "DNS \(host)", timeout: 3.0)
        guard let udp = IPv4UDPPacket.parse(respIP) else { return [] }
        return parseDNSRecords(from: Data(udp.payload), recordType: 1)
    }

    /// Minimal UDP/53 DNS AAAA-record query over IPv6 sent inside the live userspace ESP tunnel (for IPv6-only ePDGs).
    private static func queryInternalDNSv6(
        session: IKEv2Session,
        tunnel: UserspaceESPTunnel,
        dnsIPv6: String,
        host: String
    ) async throws -> [String] {
        var dns = Data([
            UInt8.random(in: 0...255), UInt8.random(in: 0...255),
            0x01, 0x00,
            0x00, 0x01,
            0x00, 0x00,
            0x00, 0x00,
            0x00, 0x00
        ])
        for label in host.split(separator: ".") {
            let bytes = Data(label.utf8)
            dns.append(UInt8(bytes.count))
            dns.append(bytes)
        }
        dns.append(contentsOf: [0x00, 0x00, 0x1C, 0x00, 0x01]) // End, QTYPE=AAAA (28), QCLASS=IN

        guard let udp = IPv6UDPPacket.buildUDP(
            srcIP: tunnel.innerIPv6,
            srcPort: UInt16.random(in: 40000...55000),
            dstIP: dnsIPv6,
            dstPort: 53,
            payload: dns
        ),
        let ipPkt = IPv6UDPPacket.buildPacket(
            srcIP: tunnel.innerIPv6,
            dstIP: dnsIPv6,
            nextHeader: 17,
            payload: udp
        ) else { return [] }

        let respIP = try await session.exchangeESP(tunnel: tunnel, ipPacket: ipPkt, nextHeader: 41, label: "DNS6 \(host)", timeout: 3.0)
        guard let parsed6 = IPv6UDPPacket.parsePacket(respIP),
              parsed6.nextHeader == 17,
              parsed6.payload.count > 8 else { return [] }
        let dnsPayload = Data(parsed6.payload.dropFirst(8))
        return parseDNSRecords(from: dnsPayload, recordType: 28)
    }

    private static func skipDNSName(in msg: Data, from start: Int) -> Int {
        var idx = start
        while idx < msg.count {
            let b = msg[idx]
            if b == 0 {
                return idx + 1
            }
            if (b & 0xC0) == 0xC0 {
                return min(idx + 2, msg.count)
            }
            idx += Int(b) + 1
        }
        return msg.count
    }

    static func parseDNSRecords(from msg: Data, recordType: Int) -> [String] {
        guard msg.count >= 12 else { return [] }
        let qdCount = (Int(msg[4]) << 8) | Int(msg[5])
        let anCount = (Int(msg[6]) << 8) | Int(msg[7])
        guard anCount > 0 else { return [] }

        // Skip header + all question entries (RFC 1035)
        var idx = 12
        for _ in 0..<qdCount {
            idx = skipDNSName(in: msg, from: idx)
            idx += 4 // QTYPE + QCLASS
            guard idx <= msg.count else { return [] }
        }

        var ips: [String] = []
        for _ in 0..<anCount {
            guard idx < msg.count else { break }
            idx = skipDNSName(in: msg, from: idx)
            guard idx + 10 <= msg.count else { break }
            let rType = (Int(msg[idx]) << 8) | Int(msg[idx + 1])
            let rdLen = (Int(msg[idx + 8]) << 8) | Int(msg[idx + 9])
            idx += 10
            guard idx + rdLen <= msg.count else { break }
            if rType == recordType {
                if recordType == 1 && rdLen == 4 {
                    let ip = msg.subdata(in: idx..<(idx + 4)).map { String($0) }.joined(separator: ".")
                    ips.append(ip)
                } else if recordType == 28 && rdLen == 16 {
                    let ip6 = IPv6UDPPacket.formatIPv6(msg.subdata(in: idx..<(idx + 16)))
                    if !ip6.isEmpty { ips.append(ip6) }
                }
            }
            idx += rdLen
        }
        return ips
    }
}
