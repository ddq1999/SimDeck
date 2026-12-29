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
    @Published private(set) var lockedIPCount = 0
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
        clearAuthLockouts()
    }

    func clearAuthLockouts() {
        failureByIP.removeAll()
        lockedIPCount = 0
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
        clearAuthLockouts()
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
        let comps = URLComponents(string: "http://local" + rawPath)
        let path = comps?.path ?? (rawPath.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawPath)
        var queryParams: [String: String] = [:]
        for item in comps?.queryItems ?? [] {
            queryParams[item.name] = item.value ?? ""
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        // Serve static HTML web console shell without sensitive data (browser prompts user for Bearer token)
        if (method == "GET" || method == "HEAD") && (path == "/" || path == "/index.html") {
            let htmlBody = method == "HEAD" ? Data() : Data(LocalGatewayWebConsole.html.utf8)
            sendResponse(
                on: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: htmlBody,
                extraHeaders: ["Content-Security-Policy: default-src 'self'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; img-src 'self' data:; media-src 'self' blob:; connect-src 'self'"]
            )
            return
        }

        // Never count browser icon/metadata probes or non-API paths toward auth failures / IP lockout!
        if !path.hasPrefix("/api/") {
            let lowerPath = path.lowercased()
            if lowerPath == "/favicon.ico" || lowerPath == "/favicon.svg"
                || lowerPath.hasPrefix("/apple-touch-icon")
                || lowerPath == "/robots.txt"
                || lowerPath == "/manifest.json" {
                sendResponse(on: connection, status: "204 No Content", contentType: "text/plain", body: Data())
            } else {
                sendResponse(on: connection, status: "404 Not Found", contentType: "text/plain", body: Data("not_found".utf8))
            }
            return
        }

        // Brute-force lockout check (API endpoints only)
        let now = Date()
        if let rec = failureByIP[remoteIP], let lockedUntil = rec.lockedUntil {
            if lockedUntil > now {
                let left = Int(lockedUntil.timeIntervalSince(now))
                sendJSON(on: connection, status: "429 Too Many Requests", object: ["error": "locked", "retry_after_seconds": left])
                return
            } else {
                failureByIP.removeValue(forKey: remoteIP)
                refreshLockedIPCount(now: now)
            }
        }

        // Strict Bearer token verification (constant-time, stateless: supports unlimited concurrent devices)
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
            // Only count brute-force attempts when a non-empty wrong token was actually submitted
            if !providedToken.isEmpty {
                var rec = failureByIP[remoteIP] ?? AuthFailureRecord(count: 0, lockedUntil: nil)
                rec.count += 1
                if rec.count >= 8 {
                    rec.lockedUntil = now.addingTimeInterval(120)
                    rec.count = 0
                }
                failureByIP[remoteIP] = rec
                refreshLockedIPCount(now: now)
            }
            sendJSON(on: connection, status: "401 Unauthorized", object: ["error": "unauthorized"])
            return
        }
        if failureByIP.removeValue(forKey: remoteIP) != nil {
            refreshLockedIPCount(now: now)
        }
        requestCount += 1

        switch (method, path) {
        case ("GET", "/api/snapshot"):
            let prof = buildProfilesPayload()
            let payload: [String: Any] = [
                "status": buildStatusPayload(),
                "diagnostics": VoWiFiDiagnosticsTracker.shared.snapshotDict(),
                "config": buildConfigPayload(),
                "profiles": prof["profiles"] ?? [],
                "slots": prof["slots"] ?? [],
                "download": buildDownloadStatePayload(),
                "notifications": buildNotificationsPayload(),
                "messages": buildSMSPayload()["messages"] ?? [],
                "calls": buildCallsPayload()["calls"] ?? [],
                "recordings": buildRecordingsPayload(),
                "automation": buildAutomationPayload(),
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

        case ("GET", "/api/recordings"):
            sendJSON(on: connection, status: "200 OK", object: ["recordings": buildRecordingsPayload()])

        case ("GET", "/api/recordings/audio"):
            guard let idStr = queryParams["id"], let uuid = UUID(uuidString: idStr),
                  let item = CallRecorder.shared.recordings.first(where: { $0.id == uuid }) else {
                sendJSON(on: connection, status: "404 Not Found", object: ["error": "recording_not_found"])
                return
            }
            let fileURL = CallRecorder.shared.fileURL(for: item)
            guard let wavData = try? Data(contentsOf: fileURL) else {
                sendJSON(on: connection, status: "404 Not Found", object: ["error": "recording_file_missing"])
                return
            }
            let safeName = item.fileName.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }
            var extra: [String] = []
            if queryParams["download"] == "1" {
                extra.append("Content-Disposition: attachment; filename=\"\(safeName.isEmpty ? "recording.wav" : safeName)\"")
            }
            sendResponse(on: connection, status: "200 OK", contentType: "audio/wav", body: wavData, extraHeaders: extra)

        case ("GET", "/api/notifications"):
            sendJSON(on: connection, status: "200 OK", object: ["notifications": buildNotificationsPayload()])

        case ("GET", "/api/config"):
            sendJSON(on: connection, status: "200 OK", object: buildConfigPayload())

        case ("GET", "/api/logs"):
            sendJSON(on: connection, status: "200 OK", object: buildLogsPayload())

        case ("POST", "/api/reader/refresh"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            usbReader?.refresh()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true])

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
                mgr.loadPolicy(iccid: iccid, identity: id)
                mgr.toggle(enabled: true, identity: id) { rand, autn in
                    try await reader.performUSIMAuthenticate(rand: rand, autn: autn)
                }
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "iccid": iccid, "auto_vowifi": autoVo])

        case ("POST", "/api/profiles/disable"):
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
            if let mgr = voWiFiManager, mgr.isToggleOn {
                mgr.stop()
            }
            await reader.setProfileEnabled(target, enabled: false)
            if let err = reader.lastError {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": err])
                return
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "iccid": iccid])

        case ("POST", "/api/profiles/rename"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let iccid = (json["iccid"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let nickname = (json["nickname"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let reader = usbReader,
                  let target = reader.profiles.first(where: { $0.iccid == iccid }) else {
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "invalid_rename_params"])
                return
            }
            await reader.setNickname(nickname, for: target)
            if let err = reader.lastError {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": err])
                return
            }
            var meta = ProfileMetadataStore.shared.metadata(for: iccid) ?? ProfileMetadata()
            meta.nickname = nickname
            ProfileMetadataStore.shared.setMetadata(meta, for: iccid)
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "iccid": iccid, "nickname": nickname])

        case ("POST", "/api/profiles/delete"):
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
            guard !target.isEnabled else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "cannot_delete_enabled_profile"])
                return
            }
            await reader.deleteProfile(target)
            if let err = reader.lastError {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": err])
                return
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "iccid": iccid])

        case ("POST", "/api/profiles/download"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let rawLPA = (json["lpa"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let parsed = LPAActivationCode.parse(rawLPA),
                  let reader = usbReader else {
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "invalid_lpa_string"])
                return
            }
            guard !reader.isBusy, !reader.isDownloading else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "reader_busy"])
                return
            }
            let cc = (json["confirmation_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in
                await reader.downloadProfile(lpa: parsed, confirmationCode: (cc?.isEmpty == false) ? cc : nil)
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "started": true, "smdp": parsed.smdpAddress])

        case ("POST", "/api/notifications/refresh"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            await usbReader?.refreshNotifications()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "notifications": buildNotificationsPayload()])

        case ("POST", "/api/notifications/send"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = json["id"] as? String,
                  let reader = usbReader,
                  let rec = reader.notifications.first(where: { $0.id == id }) else {
                sendJSON(on: connection, status: "404 Not Found", object: ["error": "notification_not_found"])
                return
            }
            await reader.sendNotification(rec)
            sendJSON(on: connection, status: "200 OK", object: ["ok": reader.lastError == nil, "error": reader.lastError ?? ""])

        case ("POST", "/api/notifications/remove"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let id = json["id"] as? String,
                  let reader = usbReader,
                  let rec = reader.notifications.first(where: { $0.id == id }) else {
                sendJSON(on: connection, status: "404 Not Found", object: ["error": "notification_not_found"])
                return
            }
            await reader.removeNotification(rec)
            sendJSON(on: connection, status: "200 OK", object: ["ok": true])

        case ("POST", "/api/config"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let mgr = voWiFiManager else {
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "invalid_config_payload"])
                return
            }
            if let presetRaw = json["device_model_preset"] as? String,
               let preset = VoWiFiDeviceModelPreset(rawValue: presetRaw) {
                mgr.deviceModelPreset = preset
            }
            if let v = json["custom_imei"] as? String { mgr.customIMEI = v }
            if let v = json["custom_epdg"] as? String { mgr.customEPDGOverride = v }
            if let v = json["custom_ims_domain"] as? String { mgr.customIMSDomain = v }
            if let v = json["custom_pcscf"] as? String { mgr.customPCSCFOverride = v }
            if let v = json["custom_apn"] as? String { mgr.customAPN = v.isEmpty ? "ims" : v }
            if let v = json["custom_smsc"] as? String { mgr.customSMSC = v }
            if let v = json["use_doh_bypass"] as? Bool { mgr.useDoHBypassFakeIP = v }
            if let v = json["keepalive_seconds"] as? Int, (10...60).contains(v) { mgr.keepaliveSeconds = v }
            if let v = json["auto_reconnect_enabled"] as? Bool { mgr.autoReconnectEnabled = v }
            if let v = json["auto_reconnect_max"] as? Int, (1...5).contains(v) { mgr.autoReconnectMaxAttempts = v }
            if let v = json["socks5_enabled"] as? Bool { mgr.socks5ProxyEnabled = v }
            if let v = json["socks5_host"] as? String { mgr.socks5ProxyHost = v }
            if let v = json["socks5_port"] as? Int, (1...65535).contains(v) { mgr.socks5ProxyPort = v }
            if let v = json["socks5_username"] as? String { mgr.socks5ProxyUsername = v }
            if let pwd = json["socks5_password"] as? String, !mgr.activePolicyKey.isEmpty {
                VoWiFiCardPolicyStore.shared.setSocks5Password(pwd, forKey: mgr.activePolicyKey)
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "config": buildConfigPayload()])

        case ("POST", "/api/config/test-socks5"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let host = (json["socks5_host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (voWiFiManager?.socks5ProxyHost ?? "")
            let portVal = (json["socks5_port"] as? Int) ?? (voWiFiManager?.socks5ProxyPort ?? 1080)
            let user = (json["socks5_username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (voWiFiManager?.socks5ProxyUsername ?? "")
            let pwdInput = (json["socks5_password"] as? String) ?? ""
            let savedPwd = (voWiFiManager?.activePolicyKey.isEmpty == false)
                ? VoWiFiCardPolicyStore.shared.socks5Password(forKey: voWiFiManager!.activePolicyKey)
                : ""
            let cfg = SOCKS5ProxyConfig(
                host: host,
                port: UInt16(clamping: max(1, min(65535, portVal))),
                username: user,
                password: pwdInput.isEmpty ? savedPwd : pwdInput
            )
            let res = await SOCKS5UDPClient.testUDPAssociate(proxy: cfg)
            sendJSON(on: connection, status: "200 OK", object: ["ok": res.ok, "summary": res.summary])

        case ("POST", "/api/diagnostics/reset"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            VoWiFiDiagnosticsTracker.shared.resetStats()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true])

        case ("POST", "/api/calls/dial"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
                  let num = (json["number"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !num.isEmpty,
                  let mgr = voWiFiManager, mgr.isReady else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "vowifi_not_ready_or_empty_number"])
                return
            }
            Task { @MainActor in
                await mgr.makeCall(to: num)
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "number": num])

        case ("POST", "/api/calls/hangup"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            await voWiFiManager?.hangupCall()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true])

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
            mgr.loadPolicy(iccid: reader.profiles.first(where: \.isEnabled)?.iccid ?? reader.fallbackICCID, identity: id)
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
        let freeNVKB = usbReader?.euiccInfo.freeNonVolatileBytes.map { Int($0 / 1024) } ?? -1
        let freeRAMKB = usbReader?.euiccInfo.freeVolatileBytes.map { Int($0 / 1024) } ?? -1
        let callState = voWiFiManager?.callState ?? .idle
        let activeCallDict: [String: Any] = [
            "is_active": callState.isActive,
            "label": callState.statusLabel,
            "remote_number": callState.remoteNumber
        ]
        return [
            "reader_connected": usbReader?.connectedSlotName != nil,
            "reader_busy": (usbReader?.isBusy == true) || (usbReader?.isDownloading == true),
            "slot_name": slotName,
            "slot_display_name": slotDisplay,
            "slots_count": usbReader?.slots.count ?? 0,
            "eid": usbReader?.euiccInfo.eid ?? "",
            "free_nv_kb": freeNVKB,
            "free_ram_kb": freeRAMKB,
            "plmn": usbReader?.usimIdentity?.plmn ?? "",
            "active_profile": activeProfile.map { ProfileMetadataStore.shared.displayTitle(for: $0) } ?? "",
            "active_flag": activeProfile.map { ProfileMetadataStore.shared.displayFlag(for: $0) } ?? "",
            "active_iccid": activeProfile?.iccid ?? "",
            "vowifi_online": voWiFiManager?.imsRegistration != nil,
            "vowifi_running": voWiFiManager?.isRunning ?? false,
            "vowifi_reconnecting": voWiFiManager?.isAutoReconnecting ?? false,
            "vowifi_status": voWiFiManager?.statusSummary ?? "未启动",
            "completed_stage": voWiFiManager?.completedStageIndex ?? -1,
            "active_stage": voWiFiManager?.activeStage?.rawValue ?? -1,
            "failed_stage": voWiFiManager?.failedStage?.rawValue ?? -1,
            "tunnel_ip": tunnelIP,
            "tunnel_suite": tunnelSuite,
            "phone_number": voWiFiManager?.currentPhoneNumber ?? "",
            "policy_label": voWiFiManager?.activePolicyLabel ?? "全局默认",
            "pending_notifications": usbReader?.pendingNotificationCount ?? 0,
            "active_call": activeCallDict,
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

    private func buildConfigPayload() -> [String: Any] {
        let mgr = voWiFiManager
        let key = mgr?.activePolicyKey ?? ""
        let effIMEI = mgr?.effectiveIMEI(for: usbReader?.usimIdentity) ?? ""
        let maskedIMEI = effIMEI.count >= 12 ? "\(effIMEI.prefix(8))•••\(effIMEI.suffix(4))" : effIMEI
        let models: [[String: String]] = VoWiFiDeviceModelPreset.allCases.map {
            ["id": $0.rawValue, "name": $0.displayName]
        }
        return [
            "policy_key": key,
            "policy_label": mgr?.activePolicyLabel ?? "全局默认",
            "device_model_preset": mgr?.deviceModelPreset.rawValue ?? "custom",
            "effective_imei_masked": maskedIMEI,
            "custom_imei": mgr?.customIMEI ?? "",
            "custom_epdg": mgr?.customEPDGOverride ?? "",
            "default_epdg": usbReader?.usimIdentity?.defaultEPDGHost ?? "",
            "custom_ims_domain": mgr?.customIMSDomain ?? "",
            "default_ims_domain": usbReader?.usimIdentity?.defaultIMSDomain ?? "",
            "custom_pcscf": mgr?.customPCSCFOverride ?? "",
            "custom_apn": mgr?.customAPN ?? "ims",
            "custom_smsc": mgr?.customSMSC ?? "",
            "use_doh_bypass": mgr?.useDoHBypassFakeIP ?? false,
            "keepalive_seconds": mgr?.keepaliveSeconds ?? 20,
            "auto_reconnect_enabled": mgr?.autoReconnectEnabled ?? false,
            "auto_reconnect_max": mgr?.autoReconnectMaxAttempts ?? 3,
            "socks5_enabled": mgr?.socks5ProxyEnabled ?? false,
            "socks5_host": mgr?.socks5ProxyHost ?? "",
            "socks5_port": mgr?.socks5ProxyPort ?? 1080,
            "socks5_username": mgr?.socks5ProxyUsername ?? "",
            "has_socks5_password": !key.isEmpty && !VoWiFiCardPolicyStore.shared.socks5Password(forKey: key).isEmpty,
            "device_models": models
        ]
    }

    private func buildDownloadStatePayload() -> [String: Any] {
        [
            "is_downloading": usbReader?.isDownloading ?? false,
            "success": usbReader?.downloadSuccess ?? false,
            "error": usbReader?.downloadError ?? "",
            "logs": Array((usbReader?.downloadLogs ?? []).suffix(40))
        ]
    }

    private func buildNotificationsPayload() -> [[String: Any]] {
        let fmt = ISO8601DateFormatter()
        let curEID = usbReader?.euiccInfo.eid ?? ""
        return (usbReader?.notifications ?? []).prefix(40).map { n in
            [
                "id": n.id,
                "seq_number": n.seqNumber,
                "operation": n.operation.rawValue,
                "status": n.status.rawValue,
                "address": n.address,
                "iccid": n.iccid,
                "is_on_card": n.isOnCard,
                "is_current_chip": !curEID.isEmpty && n.eid == curEID,
                "last_error": n.lastError ?? "",
                "timestamp": fmt.string(from: n.timestamp)
            ]
        }
    }

    private func buildRecordingsPayload() -> [[String: Any]] {
        let fmt = ISO8601DateFormatter()
        let contacts = ContactLookupStore.shared
        return CallRecorder.shared.recordings.prefix(40).map { r in
            [
                "id": r.id.uuidString,
                "phone_number": r.phoneNumber,
                "contact_name": contacts.displayName(forPhoneNumber: r.phoneNumber) ?? "",
                "duration_seconds": Int(r.durationSeconds.rounded()),
                "formatted_duration": r.formattedDuration,
                "file_name": r.fileName,
                "transcript": r.transcript,
                "translation": r.translation,
                "created_at": fmt.string(from: r.createdAt)
            ]
        }
    }

    private func buildAutomationPayload() -> [String: Any] {
        let patrol = ProfilePatrolScheduler.shared
        let fwd = SMSForwarder.shared
        let bot = TelegramBotController.shared
        let acme = CloudflareACMEClient.shared
        let tls = LocalTLSManager.shared
        let fmt = ISO8601DateFormatter()
        return [
            "patrolling": patrol.isPatrolling,
            "patrol_progress": patrol.isPatrolling ? "\(patrol.currentIndex)/\(patrol.totalCount)" : "",
            "patrol_step": patrol.currentStepText,
            "forward_enabled": fwd.isEnabled,
            "active_channels": fwd.activeChannelCount,
            "tg_polling": bot.isPolling,
            "tg_status": bot.statusText,
            "acme_auto_renew": acme.autoRenewEnabled,
            "acme_domain": tls.acmeDomain,
            "acme_expires_at": tls.acmeExpiresAt.map { fmt.string(from: $0) } ?? "",
            "acme_summary": acme.lastAutoRenewSummary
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

    private func refreshLockedIPCount(now: Date = Date()) {
        lockedIPCount = failureByIP.values.filter { ($0.lockedUntil ?? .distantPast) > now }.count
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
        // Flush body first, then send TLS close_notify + TCP FIN, and wait for client EOF (or 3s cap)
        // so larger HTML/WAV payloads never get truncated with ERR_CONNECTION_CLOSED over TLS / Tailscale.
        let q = netQueue
        conn.send(content: resp, contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { sendErr in
            if sendErr != nil {
                conn.cancel()
                return
            }
            conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                conn.receive(minimumIncompleteLength: 1, maximumLength: 16) { _, _, _, _ in
                    conn.cancel()
                }
                q.asyncAfter(deadline: .now() + 3.0) {
                    conn.cancel()
                }
            })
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
        // RFC 2544 local TUN/VPN virtual interface (198.18.0.0/15, e.g. Shadowrocket/Clash) & RFC 3927 link-local
        if ip.hasPrefix("198.18.") || ip.hasPrefix("198.19.") || ip.hasPrefix("169.254.") {
            return true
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
