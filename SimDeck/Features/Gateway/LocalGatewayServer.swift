import Foundation
import Network
import Security
import SwiftUI
import UIKit
import Darwin

/// Embedded LAN HTTP REST API & single-page Web Console with strict defense-in-depth defaults:
/// 1. Disabled by default + optional auto-stop timer
/// 2. 256-bit Keychain-stored Bearer token with constant-time validation & rotation
/// 3. Per-IP brute-force lockout (5 failed auth attempts -> 10 min ban)
/// 4. Read-only by default (write endpoints require explicit opt-in)
/// 5. Private-network IP allowlist only, no wildcard CORS, 64KB request body cap
@MainActor
final class LocalGatewayServer: ObservableObject {
    static let shared = LocalGatewayServer()

    enum AutoStopDuration: Int, CaseIterable, Identifiable {
        case minutes30 = 30
        case hours2 = 120
        case never = 0

        var id: Int { rawValue }
        var label: String {
            switch self {
            case .minutes30: return "30 分钟后自动关闭"
            case .hours2: return "2 小时后自动关闭"
            case .never: return "不自动关闭（手动停服）"
            }
        }
    }

    @Published private(set) var isRunning = false
    @Published private(set) var isStarting = false
    var isToggleOn: Bool { isRunning || isStarting }
    @Published var port: UInt16 = 8765 {
        didSet { UserDefaults.standard.set(Int(port), forKey: Keys.port) }
    }
    @Published var allowWriteActions: Bool = false {
        didSet { UserDefaults.standard.set(allowWriteActions, forKey: Keys.allowWrite) }
    }
    @Published var autoStopDuration: AutoStopDuration = .minutes30 {
        didSet { UserDefaults.standard.set(autoStopDuration.rawValue, forKey: Keys.autoStop) }
    }
    @Published private(set) var statusText = "已关闭（零开放端口）"
    @Published private(set) var autoStopAt: Date?
    @Published private(set) var requestCount = 0
    @Published private(set) var blockedAuthCount = 0
    @Published private(set) var localAddresses: [String] = []
    @Published private(set) var accessToken: String = ""

    private let keychain = KeychainStore(service: "com.example.simdeck.localgateway")
    private var listener: NWListener?
    private var restartTask: Task<Void, Never>?
    private var serverGeneration: UInt64 = 0
    private let netQueue = DispatchQueue(label: "com.example.simdeck.localgateway.net", qos: .userInitiated)
    private var autoStopTask: Task<Void, Never>?
    private weak var usbReader: USBSmartCardReaderManager?
    private weak var voWiFiManager: VoWiFiManager?

    private struct AuthFailureRecord {
        var count: Int
        var lockedUntil: Date?
    }
    private var failureByIP: [String: AuthFailureRecord] = [:]

    private enum Keys {
        static let tokenAccount = "lan.bearer.token.v1"
        static let port = "simdeck.langw.port.v1"
        static let allowWrite = "simdeck.langw.allow_write.v1"
        static let autoStop = "simdeck.langw.auto_stop.v1"
    }

    private init() {
        let savedPort = UserDefaults.standard.integer(forKey: Keys.port)
        if (1024...65535).contains(savedPort) {
            port = UInt16(savedPort)
        }
        allowWriteActions = UserDefaults.standard.bool(forKey: Keys.allowWrite)
        if let rawStop = UserDefaults.standard.object(forKey: Keys.autoStop) as? Int,
           let dur = AutoStopDuration(rawValue: rawStop) {
            autoStopDuration = dur
        }
        if let existing = keychain.get(for: Keys.tokenAccount), existing.count >= 32 {
            accessToken = existing
        } else {
            let fresh = Self.generateHighEntropyToken()
            keychain.set(fresh, for: Keys.tokenAccount)
            accessToken = fresh
        }
        refreshLocalAddresses()
    }

    func attach(usbReader: USBSmartCardReaderManager, voWiFiManager: VoWiFiManager) {
        self.usbReader = usbReader
        self.voWiFiManager = voWiFiManager
    }

    func rotateToken() {
        let fresh = Self.generateHighEntropyToken()
        keychain.set(fresh, for: Keys.tokenAccount)
        accessToken = fresh
        failureByIP.removeAll()
    }

    func refreshLocalAddresses() {
        localAddresses = Self.discoverPrivateIPv4Addresses()
    }

    var primaryURLString: String {
        let tls = LocalTLSManager.shared
        let scheme = tls.mode == .off ? "http" : "https"
        if tls.mode == .cloudflareACME, !tls.acmeDomain.isEmpty {
            return "\(scheme)://\(tls.acmeDomain):\(port)"
        }
        let ip = localAddresses.first ?? "127.0.0.1"
        return "\(scheme)://\(ip):\(port)"
    }

    func start() {
        guard !isRunning && !isStarting else { return }
        restartTask?.cancel()
        restartTask = nil
        refreshLocalAddresses()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            statusText = "无效端口 \(port)"
            return
        }
        serverGeneration &+= 1
        let gen = serverGeneration
        isStarting = true
        statusText = "正在启动服务…"

        do {
            let tls = LocalTLSManager.shared
            let params = try tls.makeNWParameters(lanIPs: localAddresses)
            let l = try NWListener(using: params, on: nwPort)
            let protoTag = tls.mode.shortBadge
            l.stateUpdateHandler = { [weak self, weak l] state in
                Task { @MainActor [weak self, weak l] in
                    guard let self, let l, self.serverGeneration == gen, self.listener === l else { return }
                    switch state {
                    case .ready:
                        self.isStarting = false
                        self.isRunning = true
                        self.statusText = "运行中（\(protoTag) · \(self.allowWriteActions ? "读写模式" : "仅只读模式")）"
                        BackgroundKeepAlive.shared.start()
                    case .failed(let err):
                        self.isStarting = false
                        self.isRunning = false
                        self.statusText = "监听失败：\(err.localizedDescription)"
                        self.listener?.cancel()
                        self.listener = nil
                        self.stopKeepAliveIfIdle()
                    case .cancelled:
                        self.isStarting = false
                        self.isRunning = false
                        self.statusText = "已关闭（零开放端口）"
                        self.stopKeepAliveIfIdle()
                    default:
                        break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                self?.accept(connection: conn)
            }
            self.listener = l
            l.start(queue: netQueue)
            scheduleAutoStopIfNeeded()
        } catch {
            isStarting = false
            isRunning = false
            listener = nil
            statusText = "启动失败：\(error.localizedDescription)"
        }
    }

    func restartIfRunning() {
        guard isRunning || isStarting else { return }
        stop()
        let gen = serverGeneration
        isStarting = true
        statusText = "正在平滑重启以应用新证书…"
        restartTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled, let self, self.serverGeneration == gen else { return }
            self.isStarting = false
            self.start()
        }
    }

    func stop() {
        serverGeneration &+= 1
        restartTask?.cancel()
        restartTask = nil
        autoStopTask?.cancel()
        autoStopTask = nil
        autoStopAt = nil
        let old = listener
        listener = nil
        old?.cancel()
        isStarting = false
        isRunning = false
        statusText = "已关闭（零开放端口）"
        stopKeepAliveIfIdle()
    }

    private func stopKeepAliveIfIdle() {
        let voActive = (voWiFiManager?.imsRegistration != nil) || (voWiFiManager?.isRunning == true) || (voWiFiManager?.isAutoReconnecting == true)
        if !voActive && !TelegramBotController.shared.isRemoteControlEnabled && !ProfilePatrolScheduler.shared.isPatrolling {
            BackgroundKeepAlive.shared.stop()
        }
    }

    private func scheduleAutoStopIfNeeded() {
        autoStopTask?.cancel()
        autoStopTask = nil
        autoStopAt = nil
        guard autoStopDuration.rawValue > 0 else { return }
        let seconds = UInt64(autoStopDuration.rawValue) * 60
        autoStopAt = Date().addingTimeInterval(Double(seconds))
        autoStopTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            self?.stop()
        }
    }

    nonisolated private func accept(connection: NWConnection) {
        let remoteIP = Self.extractRemoteIP(connection.endpoint)
        guard Self.isPrivateNetworkIP(remoteIP) else {
            connection.cancel()
            return
        }
        connection.start(queue: netQueue)
        receiveHTTPRequest(on: connection, remoteIP: remoteIP, accumulated: Data())
    }

    nonisolated private func receiveHTTPRequest(on conn: NWConnection, remoteIP: String, accumulated: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { conn.cancel(); return }
            if error != nil {
                conn.cancel()
                return
            }
            var buf = accumulated
            if let data { buf.append(data) }
            if buf.count > 65_536 {
                self.sendResponse(on: conn, status: "413 Payload Too Large", contentType: "application/json", body: Data("{\"error\":\"payload_too_large\"}".utf8))
                return
            }
            let sep = Data("\r\n\r\n".utf8)
            if let range = buf.range(of: sep) {
                let headerBytes = buf.subdata(in: 0..<range.lowerBound)
                let bodyBytes = buf.subdata(in: range.upperBound..<buf.count)
                let headerStr = String(data: headerBytes, encoding: .utf8) ?? ""
                let contentLen = Self.parseContentLength(from: headerStr)
                if bodyBytes.count >= contentLen || isComplete {
                    let finalBody = contentLen > 0 ? bodyBytes.prefix(contentLen) : Data()
                    Task { @MainActor in
                        await self.handleRequest(
                            headerText: headerStr,
                            body: Data(finalBody),
                            remoteIP: remoteIP,
                            connection: conn
                        )
                    }
                    return
                }
            }
            if isComplete {
                conn.cancel()
            } else {
                self.receiveHTTPRequest(on: conn, remoteIP: remoteIP, accumulated: buf)
            }
        }
    }

    private func handleRequest(headerText: String, body: Data, remoteIP: String, connection: NWConnection) async {
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendResponse(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"bad_request\"}".utf8))
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendResponse(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"bad_request\"}".utf8))
            return
        }
        let method = String(parts[0]).uppercased()
        let rawPath = String(parts[1])
        let path = rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        // Serve static HTML web console shell without sensitive data (browser prompts user for Bearer token)
        if method == "GET" && (path == "/" || path == "/index.html") {
            sendResponse(
                on: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: Data(LocalGatewayWebConsole.html.utf8),
                extraHeaders: ["Content-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:; connect-src 'self'"]
            )
            return
        }

        // Brute-force lockout check
        let now = Date()
        if let rec = failureByIP[remoteIP], let lockedUntil = rec.lockedUntil, lockedUntil > now {
            let left = Int(lockedUntil.timeIntervalSince(now))
            sendJSON(on: connection, status: "429 Too Many Requests", object: ["error": "locked", "retry_after_seconds": left])
            return
        }

        // Strict Bearer token verification (constant-time)
        let auth = headers["authorization"] ?? ""
        let providedToken: String
        if auth.lowercased().hasPrefix("bearer ") {
            providedToken = String(auth.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            providedToken = ""
        }
        let okToken = !accessToken.isEmpty && UserspaceESPTunnel.constantTimeEqual(Data(providedToken.utf8), Data(accessToken.utf8))
        guard okToken else {
            blockedAuthCount += 1
            var rec = failureByIP[remoteIP] ?? AuthFailureRecord(count: 0, lockedUntil: nil)
            rec.count += 1
            if rec.count >= 5 {
                rec.lockedUntil = now.addingTimeInterval(600)
                rec.count = 0
            }
            failureByIP[remoteIP] = rec
            sendJSON(on: connection, status: "401 Unauthorized", object: ["error": "unauthorized"])
            return
        }
        failureByIP.removeValue(forKey: remoteIP)
        requestCount += 1

        switch (method, path) {
        case ("GET", "/api/snapshot"):
            let prof = buildProfilesPayload()
            let payload: [String: Any] = [
                "status": buildStatusPayload(),
                "profiles": prof["profiles"] ?? [],
                "slots": prof["slots"] ?? [],
                "messages": buildSMSPayload()["messages"] ?? [],
                "calls": buildCallsPayload()["calls"] ?? [],
                "logs": buildLogsPayload()
            ]
            sendJSON(on: connection, status: "200 OK", object: payload)

        case ("GET", "/api/status"):
            sendJSON(on: connection, status: "200 OK", object: buildStatusPayload())

        case ("GET", "/api/profiles"):
            sendJSON(on: connection, status: "200 OK", object: buildProfilesPayload())

        case ("GET", "/api/sms"):
            sendJSON(on: connection, status: "200 OK", object: buildSMSPayload())

        case ("GET", "/api/calls"):
            sendJSON(on: connection, status: "200 OK", object: buildCallsPayload())

        case ("GET", "/api/logs"):
            sendJSON(on: connection, status: "200 OK", object: buildLogsPayload())

        case ("POST", "/api/sms/mark-read"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            voWiFiManager?.smsStore.markAllRead()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true])

        case ("POST", "/api/sms/send"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let to = (json["to"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let text = (json["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !to.isEmpty, !text.isEmpty else {
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "missing_to_or_text"])
                return
            }
            guard let mgr = voWiFiManager, mgr.imsRegistration != nil else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "vowifi_not_connected"])
                return
            }
            let ok = await mgr.sendSMS(to: to, text: text)
            sendJSON(on: connection, status: ok ? "200 OK" : "502 Bad Gateway", object: ["ok": ok, "to": to])

        case ("POST", "/api/profiles/switch"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let iccid = (json["iccid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let reader = usbReader,
                  let target = reader.profiles.first(where: { $0.iccid == iccid }) else {
                sendJSON(on: connection, status: "404 Not Found", object: ["error": "profile_not_found"])
                return
            }
            let autoVo = (json["auto_vowifi"] as? Bool) ?? false
            if autoVo, let mgr = voWiFiManager, mgr.isToggleOn {
                mgr.stop()
            }
            await reader.setProfileEnabled(target, enabled: true)
            if let err = reader.lastError {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": err])
                return
            }
            if autoVo, let mgr = voWiFiManager, let id = reader.usimIdentity {
                mgr.toggle(enabled: true, identity: id) { rand, autn in
                    try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
                }
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "iccid": iccid, "auto_vowifi": autoVo])

        case ("POST", "/api/slots/switch"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let slotName = (json["slot_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let reader = usbReader,
                  reader.slots.contains(where: { $0.name == slotName }) else {
                sendJSON(on: connection, status: "404 Not Found", object: ["error": "slot_not_found"])
                return
            }
            if let mgr = voWiFiManager, mgr.isToggleOn {
                mgr.stop()
            }
            await reader.switchToSlot(slotName)
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "slot_name": slotName])

        case ("POST", "/api/vowifi/start"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let reader = usbReader, let mgr = voWiFiManager, let id = reader.usimIdentity else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "no_usim_identity"])
                return
            }
            mgr.toggle(enabled: true, identity: id) { rand, autn in
                try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "message": "handshake_started"])

        case ("POST", "/api/vowifi/stop"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            voWiFiManager?.stop()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true])

        case ("POST", "/api/patrol/start"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            let msg = ProfilePatrolScheduler.shared.startPatrol(trigger: "局域网 Web 控制台")
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "message": msg])

        case ("POST", "/api/patrol/stop"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            ProfilePatrolScheduler.shared.stopPatrol()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true])

        default:
            sendJSON(on: connection, status: "404 Not Found", object: ["error": "not_found"])
        }
    }

    private func buildStatusPayload() -> [String: Any] {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let battery = UIDevice.current.batteryLevel >= 0 ? Int(UIDevice.current.batteryLevel * 100) : -1
        let activeProfile = usbReader?.profiles.first(where: \.isEnabled)
        let slotName = usbReader?.connectedSlotName ?? ""
        let slotDisplay = slotName.isEmpty ? "" : (usbReader?.displaySlotName(slotName) ?? slotName)
        let tunnel = voWiFiManager?.espTunnel
        let tunnelIP = tunnel.map { $0.innerIPv4.isEmpty ? $0.innerIPv6 : $0.innerIPv4 } ?? ""
        let tunnelSuite = tunnel?.espSuiteSummary ?? ""
        let patrol = ProfilePatrolScheduler.shared
        let autoStopLeft = autoStopAt.map { max(0, Int($0.timeIntervalSinceNow)) } ?? 0
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        return [
            "reader_connected": usbReader?.connectedSlotName != nil,
            "slot_name": slotName,
            "slot_display_name": slotDisplay,
            "slots_count": usbReader?.slots.count ?? 0,
            "plmn": usbReader?.usimIdentity?.plmn ?? "",
            "active_profile": activeProfile.map { ProfileMetadataStore.shared.displayTitle(for: $0) } ?? "",
            "active_iccid": activeProfile?.iccid ?? "",
            "vowifi_online": voWiFiManager?.imsRegistration != nil,
            "vowifi_running": voWiFiManager?.isRunning ?? false,
            "vowifi_reconnecting": voWiFiManager?.isAutoReconnecting ?? false,
            "vowifi_status": voWiFiManager?.statusSummary ?? "未启动",
            "tunnel_ip": tunnelIP,
            "tunnel_suite": tunnelSuite,
            "phone_number": voWiFiManager?.currentPhoneNumber ?? "",
            "allow_write": allowWriteActions,
            "patrolling": patrol.isPatrolling,
            "patrol_progress": patrol.isPatrolling ? "\(patrol.currentIndex)/\(patrol.totalCount)" : "",
            "battery_percent": battery,
            "unread_sms": voWiFiManager?.smsStore.unreadCount ?? 0,
            "total_sms": voWiFiManager?.smsStore.messages.count ?? 0,
            "total_calls": voWiFiManager?.callHistory.count ?? 0,
            "auto_stop_in_seconds": autoStopLeft,
            "app_version": appVer,
            "tls_mode": LocalTLSManager.shared.mode.shortBadge
        ]
    }

    private func buildProfilesPayload() -> [String: Any] {
        let metaStore = ProfileMetadataStore.shared
        let list: [[String: Any]] = (usbReader?.profiles ?? []).enumerated().map { idx, p in
            let meta = metaStore.metadata(for: p.iccid)
            return [
                "index": idx + 1,
                "iccid": p.iccid,
                "title": metaStore.displayTitle(for: p),
                "provider": p.serviceProviderName,
                "flag": metaStore.displayFlag(for: p),
                "phone": meta?.phoneNumber ?? "",
                "note": meta?.planNote ?? "",
                "country": CountryLookup.countryName(forICCID: p.iccid),
                "enabled": p.isEnabled
            ]
        }
        let slotItems: [[String: Any]] = (usbReader?.slots ?? []).map { sl in
            let sum = usbReader?.slotSummaries[sl.name]
            return [
                "name": sl.name,
                "display_name": usbReader?.displaySlotName(sl.name) ?? sl.name,
                "connected": usbReader?.connectedSlotName == sl.name,
                "active_title": sum?.activeProfileTitle ?? ""
            ]
        }
        return ["profiles": list, "slots": slotItems]
    }

    private func buildSMSPayload() -> [String: Any] {
        let fmt = ISO8601DateFormatter()
        let unreadSet = voWiFiManager?.smsStore.unreadIDs ?? []
        let contacts = ContactLookupStore.shared
        let recentSMS = Array((voWiFiManager?.smsStore.messages ?? []).suffix(100).reversed())
        let items: [[String: Any]] = recentSMS.map { m in
            [
                "id": m.id.uuidString,
                "peer": m.peer,
                "contact_name": contacts.displayName(forPhoneNumber: m.peer) ?? "",
                "body": m.body,
                "direction": m.direction.rawValue,
                "status": m.status,
                "plmn": m.plmn,
                "recipient": m.recipient,
                "recipient_display": m.recipientDisplay,
                "unread": unreadSet.contains(m.id),
                "timestamp": fmt.string(from: m.timestamp)
            ]
        }
        return ["messages": items]
    }

    private func buildCallsPayload() -> [String: Any] {
        let fmt = ISO8601DateFormatter()
        let contacts = ContactLookupStore.shared
        let recentCalls = Array((voWiFiManager?.callHistory ?? []).prefix(50))
        let items: [[String: Any]] = recentCalls.map { c in
            [
                "id": c.id.uuidString,
                "number": c.number,
                "contact_name": contacts.displayName(forPhoneNumber: c.number) ?? "",
                "direction": c.direction.rawValue,
                "duration_seconds": c.durationSeconds,
                "local_line": c.localLine,
                "timestamp": fmt.string(from: c.timestamp)
            ]
        }
        return ["calls": items]
    }

    private func buildLogsPayload() -> [String: Any] {
        let voLogs = Array((voWiFiManager?.logs ?? []).suffix(120))
        let readerLogs = Array((usbReader?.debugLogs ?? []).suffix(80))
        return ["vowifi": voLogs, "reader": readerLogs]
    }

    private func sendJSON(on conn: NWConnection, status: String, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        sendResponse(on: conn, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    nonisolated private func sendResponse(
        on conn: NWConnection,
        status: String,
        contentType: String,
        body: Data,
        extraHeaders: [String] = []
    ) {
        var headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Connection: close",
            "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff",
            "X-Frame-Options: DENY"
        ]
        headers.append(contentsOf: extraHeaders)
        headers.append("")
        headers.append("")
        var resp = Data(headers.joined(separator: "\r\n").utf8)
        resp.append(body)
        // Send graceful TLS close_notify + TCP FIN instead of abrupt conn.cancel() TCP RST
        // (critical for high-latency 5G / Tailscale / DERP connections).
        let q = netQueue
        conn.send(content: resp, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            q.asyncAfter(deadline: .now() + 0.35) {
                conn.cancel()
            }
        })
    }

    nonisolated static func parseContentLength(from headerText: String) -> Int {
        for line in headerText.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                let raw = line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)
                return max(0, Int(raw) ?? 0)
            }
        }
        return 0
    }

    nonisolated static func extractRemoteIP(_ endpoint: NWEndpoint) -> String {
        switch endpoint {
        case .hostPort(let host, _):
            let raw = "\(host)"
            if let pct = raw.firstIndex(of: "%") {
                return String(raw[..<pct])
            }
            return raw
        default:
            return ""
        }
    }

    nonisolated static func isPrivateNetworkIP(_ rawIP: String) -> Bool {
        let ip = rawIP.lowercased().replacingOccurrences(of: "::ffff:", with: "")
        if ip == "127.0.0.1" || ip == "::1" || ip == "localhost" { return true }
        if ip.hasPrefix("10.") || ip.hasPrefix("192.168.") { return true }
        if ip.hasPrefix("172.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (16...31).contains(second) {
                return true
            }
        }
        // RFC 6598 CGNAT / Tailscale (100.64.0.0/10)
        if ip.hasPrefix("100.") {
            let parts = ip.split(separator: ".")
            if parts.count == 4, let second = Int(parts[1]), (64...127).contains(second) {
                return true
            }
        }
        // IPv6 ULA (fc00::/7) or link-local (fe80::/10)
        if ip.hasPrefix("fc") || ip.hasPrefix("fd") || ip.hasPrefix("fe80:") {
            return true
        }
        return false
    }

    static func generateHighEntropyToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func discoverPrivateIPv4Addresses() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("utun") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                if isPrivateNetworkIP(ip) && !result.contains(ip) {
                    result.append(ip)
                }
            }
        }
        return result
    }
}
