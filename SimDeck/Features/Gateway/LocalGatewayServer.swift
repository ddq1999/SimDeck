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
                    case .failed(let err):
                        self.isStarting = false
                        self.isRunning = false
                        self.statusText = "监听失败：\(err.localizedDescription)"
                        self.listener?.cancel()
                        self.listener = nil
                    case .cancelled:
                        self.isStarting = false
                        self.isRunning = false
                        self.statusText = "已关闭（零开放端口）"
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
            sendResponse(on: connection, status: "200 OK", contentType: "text/html; charset=utf-8", body: Data(Self.webConsoleHTML.utf8))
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
        case ("GET", "/api/status"):
            UIDevice.current.isBatteryMonitoringEnabled = true
            let battery = UIDevice.current.batteryLevel >= 0 ? Int(UIDevice.current.batteryLevel * 100) : -1
            let activeProfile = usbReader?.profiles.first(where: \.isEnabled)
            let payload: [String: Any] = [
                "reader_connected": usbReader?.connectedSlotName != nil,
                "slot_name": usbReader?.connectedSlotName ?? "",
                "active_profile": activeProfile.map { ProfileMetadataStore.shared.displayTitle(for: $0) } ?? "",
                "active_iccid": activeProfile?.iccid ?? "",
                "vowifi_online": voWiFiManager?.imsRegistration != nil,
                "vowifi_status": voWiFiManager?.statusSummary ?? "未启动",
                "phone_number": voWiFiManager?.currentPhoneNumber ?? "",
                "allow_write": allowWriteActions,
                "patrolling": ProfilePatrolScheduler.shared.isPatrolling,
                "battery_percent": battery,
                "unread_sms": voWiFiManager?.smsStore.unreadCount ?? 0
            ]
            sendJSON(on: connection, status: "200 OK", object: payload)

        case ("GET", "/api/profiles"):
            let list: [[String: Any]] = (usbReader?.profiles ?? []).enumerated().map { idx, p in
                [
                    "index": idx + 1,
                    "iccid": p.iccid,
                    "title": ProfileMetadataStore.shared.displayTitle(for: p),
                    "provider": p.serviceProviderName,
                    "enabled": p.isEnabled
                ]
            }
            sendJSON(on: connection, status: "200 OK", object: ["profiles": list])

        case ("GET", "/api/sms"):
            let items: [[String: Any]] = (voWiFiManager?.smsStore.messages.suffix(50).reversed() ?? []).map { m in
                [
                    "id": m.id.uuidString,
                    "peer": m.peer,
                    "body": m.body,
                    "direction": m.direction.rawValue,
                    "status": m.status,
                    "plmn": m.plmn,
                    "recipient": m.recipient,
                    "timestamp": ISO8601DateFormatter().string(from: m.timestamp)
                ]
            }
            sendJSON(on: connection, status: "200 OK", object: ["messages": items])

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
            await mgr.sendSMS(to: to, text: text)
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "to": to])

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
            await reader.setProfileEnabled(target, enabled: true)
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "iccid": iccid])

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

        default:
            sendJSON(on: connection, status: "404 Not Found", object: ["error": "not_found"])
        }
    }

    private func sendJSON(on conn: NWConnection, status: String, object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        sendResponse(on: conn, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    nonisolated private func sendResponse(on conn: NWConnection, status: String, contentType: String, body: Data) {
        let headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Connection: close",
            "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff",
            "X-Frame-Options: DENY",
            "",
            ""
        ].joined(separator: "\r\n")
        var resp = Data(headers.utf8)
        resp.append(body)
        conn.send(content: resp, completion: .contentProcessed { _ in
            conn.cancel()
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

    private static let webConsoleHTML = """
    <!doctype html>
    <html lang="zh-CN">
    <head>
    <meta charset="utf-8" />
    <meta name="viewport" content="width=device-width,initial-scale=1" />
    <title>SimDeck 局域网安全控制台</title>
    <style>
      body{font-family:-apple-system,system-ui,sans-serif;background:#0f172a;color:#e2e8f0;margin:0;padding:20px}
      .wrap{max-width:860px;margin:0 auto}
      .card{background:#1e293b;border-radius:14px;padding:16px;margin-bottom:14px;border:1px solid #334155}
      h1{font-size:20px;margin:0 0 12px}
      h2{font-size:15px;margin:0 0 10px;color:#93c5fd}
      input,textarea,button{font:inherit;border-radius:8px;border:1px solid #475569;padding:8px 10px;background:#0f172a;color:#f8fafc}
      button{background:#2563eb;border:none;cursor:pointer;font-weight:600}
      button.sec{background:#334155}
      .row{display:flex;gap:8px;flex-wrap:wrap;align-items:center}
      .item{padding:10px;border-radius:10px;background:#0f172a;margin-bottom:8px;border:1px solid #1e293b}
      .muted{color:#94a3b8;font-size:12px}
    </style>
    </head>
    <body>
    <div class="wrap">
      <h1>SimDeck 局域网安全控制台</h1>
      <div class="card">
        <div class="row">
          <input id="tok" type="password" placeholder="粘贴 SimDeck Bearer Token" style="flex:1;min-width:220px" />
          <button onclick="saveAndLoad()">连接 / 刷新</button>
        </div>
        <div id="err" class="muted" style="color:#f87171;margin-top:6px"></div>
      </div>
      <div class="card"><h2>设备状态</h2><div id="status" class="muted">等待认证…</div></div>
      <div class="card"><h2>eSIM 卡列表</h2><div id="profiles" class="muted">—</div></div>
      <div class="card" id="sendBox" style="display:none">
        <h2>发送短信（需在 iPad 开启写权限）</h2>
        <div class="row" style="margin-bottom:8px">
          <input id="to" placeholder="收件号码（如 +44...）" style="flex:1" />
          <button onclick="sendSMS()">发送</button>
        </div>
        <textarea id="body" rows="2" placeholder="短信内容" style="width:100%;box-sizing:border-box"></textarea>
      </div>
      <div class="card"><h2>最近短信</h2><div id="sms" class="muted">—</div></div>
    </div>
    <script>
    const $=id=>document.getElementById(id);
    const esc=s=>String(s??'').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;').replace(/'/g,'&#39;');
    $('tok').value=sessionStorage.getItem('sd_tok')||'';
    $('profiles').addEventListener('click',e=>{
      const btn=e.target.closest('button[data-iccid]');
      if(btn) sw(btn.dataset.iccid);
    });
    async function api(p,opt={}){
      const t=$('tok').value.trim();
      const r=await fetch(p,{...opt,headers:{'Authorization':'Bearer '+t,'Content-Type':'application/json',...(opt.headers||{})}});
      const j=await r.json().catch(()=>({}));
      if(!r.ok) throw new Error(j.error||('HTTP '+r.status));
      return j;
    }
    async function saveAndLoad(){
      sessionStorage.setItem('sd_tok',$('tok').value.trim());
      $('err').textContent='';
      try{
        const s=await api('/api/status');
        $('status').innerHTML=`读卡器：<b>${esc(s.reader_connected?s.slot_name:'未连接')}</b> · 当前卡：<b>${esc(s.active_profile||'—')}</b> · VoWiFi：<b>${s.vowifi_online?'在线':'离线'}</b> (${esc(s.phone_number||'—')}) · 电量：${esc(s.battery_percent)}% · 模式：${s.allow_write?'读写':'仅只读'}`;
        $('sendBox').style.display=s.allow_write?'block':'none';
        const p=await api('/api/profiles');
        $('profiles').innerHTML=(p.profiles||[]).map(x=>`<div class="item"><b>${esc(x.title)}</b> ${x.enabled?'✅':''} <span class="muted">${esc(x.iccid)}</span>${s.allow_write&&!x.enabled?` <button class="sec" data-iccid="${esc(x.iccid)}">启用</button>`:''}</div>`).join('')||'无';
        const m=await api('/api/sms');
        $('sms').innerHTML=(m.messages||[]).map(x=>`<div class="item"><div><b>${esc(x.peer)}</b> <span class="muted">${esc(x.direction)} · ${esc(x.timestamp)}</span></div><div>${esc(x.body)}</div></div>`).join('')||'暂无短信';
      }catch(e){$('err').textContent='错误：'+e.message;}
    }
    async function sendSMS(){
      try{await api('/api/sms/send',{method:'POST',body:JSON.stringify({to:$('to').value,text:$('body').value})});$('body').value='';saveAndLoad();}catch(e){$('err').textContent=e.message;}
    }
    async function sw(iccid){
      try{await api('/api/profiles/switch',{method:'POST',body:JSON.stringify({iccid})});saveAndLoad();}catch(e){$('err').textContent=e.message;}
    }
    </script>
    </body>
    </html>
    """
}
