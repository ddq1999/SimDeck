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
    private var smsRequests = SMSRequestCache()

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

    @Published private(set) var desiredRunning = false
    @Published private(set) var isRunning = false
    @Published private(set) var isStarting = false
    @Published private(set) var activeTLSMode: LocalTLSMode = .off
    var isToggleOn: Bool { desiredRunning || isRunning || isStarting }
    var effectiveDisplayTLSMode: LocalTLSMode {
        isRunning ? activeTLSMode : LocalTLSManager.shared.mode
    }
    @Published var port: UInt16 = 8765 {
        didSet { UserDefaults.standard.set(Int(port), forKey: Keys.port) }
    }
    @Published var allowWriteActions: Bool = false {
        didSet {
            UserDefaults.standard.set(allowWriteActions, forKey: Keys.allowWrite)
            if isRunning {
                let protoTag = LocalTLSManager.shared.badgeText(for: activeTLSMode)
                statusText = "运行中（\(protoTag) · \(allowWriteActions ? "读写模式" : "仅只读模式")）"
            }
        }
    }
    @Published var autoStopDuration: AutoStopDuration = .minutes30 {
        didSet { UserDefaults.standard.set(autoStopDuration.rawValue, forKey: Keys.autoStop) }
    }
    @Published private(set) var statusText = "已关闭（零开放端口）"
    @Published private(set) var autoStopAt: Date?
    @Published private(set) var requestCount = 0
    @Published private(set) var blockedAuthCount = 0
    @Published private(set) var lockedIPCount = 0
    @Published private(set) var lastConnectionNote = ""
    @Published private(set) var localAddresses: [String] = []
    @Published private(set) var accessToken: String = ""

    private final class ConnectionRegistry: @unchecked Sendable {
        private let lock = NSLock()
        private let maxConnections = 64
        private var nextSeq: UInt64 = 0
        private var items: [ObjectIdentifier: (conn: NWConnection, seq: UInt64)] = [:]

        func insert(_ conn: NWConnection) {
            var evicted: NWConnection?
            lock.lock()
            let key = ObjectIdentifier(conn)
            if items[key] == nil, items.count >= maxConnections {
                if let oldest = items.min(by: { $0.value.seq < $1.value.seq }) {
                    evicted = oldest.value.conn
                    items.removeValue(forKey: oldest.key)
                }
            }
            nextSeq &+= 1
            items[key] = (conn, nextSeq)
            lock.unlock()
            evicted?.cancel()
        }

        func remove(_ conn: NWConnection) {
            lock.lock()
            items.removeValue(forKey: ObjectIdentifier(conn))
            lock.unlock()
        }

        func cancelAll() {
            lock.lock()
            let all = items.values.map(\.conn)
            items.removeAll()
            lock.unlock()
            for c in all { c.cancel() }
        }
    }

    private final class WorkItemBox: @unchecked Sendable {
        private let lock = NSLock()
        private var item: DispatchWorkItem?

        func replace(with newItem: DispatchWorkItem?) {
            lock.lock()
            let old = item
            item = newItem
            lock.unlock()
            old?.cancel()
        }

        func setIfNil(_ newItem: DispatchWorkItem) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard item == nil else { return false }
            item = newItem
            return true
        }

        func cancel() {
            replace(with: nil)
        }
    }

    private static let recoveryBackoffDelaysSeconds: [UInt64] = [1, 2, 5, 10, 15]

    private let keychain = KeychainStore(service: "com.example.simdeck.localgateway")
    private var listener: NWListener?
    private var restartTask: Task<Void, Never>?
    private var recoveryTask: Task<Void, Never>?
    private var waitingWatchdogTask: Task<Void, Never>?
    private var healthCheckTask: Task<Void, Never>?
    private var pathRecycleDebounceTask: Task<Void, Never>?
    private var pathMonitor: NWPathMonitor?
    private var lastPathStatus: NWPath.Status?
    private var lastAddressFingerprint: [String] = []
    private var restartBackoffAttempt = 0
    private var serverGeneration: UInt64 = 0
    private let netQueue = DispatchQueue(label: "com.example.simdeck.localgateway.net", qos: .userInitiated)
    private let connections = ConnectionRegistry()
    private var autoStopTask: Task<Void, Never>?
    private var lockoutExpiryTask: Task<Void, Never>?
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
        lockoutExpiryTask?.cancel()
        lockoutExpiryTask = nil
        failureByIP.removeAll()
        lockedIPCount = 0
    }

    func refreshLockoutCount() {
        pruneExpiredLockouts()
    }

    func refreshLocalAddresses() {
        localAddresses = Self.discoverPrivateIPv4Addresses()
    }

    var primaryURLString: String {
        let tls = LocalTLSManager.shared
        let effectiveMode = effectiveDisplayTLSMode
        let scheme = effectiveMode == .off ? "http" : "https"
        if effectiveMode == .cloudflareACME, !tls.acmeDomain.isEmpty {
            return "\(scheme)://\(tls.acmeDomain):\(port)"
        }
        let ip = localAddresses.first ?? "127.0.0.1"
        return "\(scheme)://\(ip):\(port)"
    }

    func start() {
        guard !isRunning && !isStarting else { return }
        guard NWEndpoint.Port(rawValue: port) != nil else {
            desiredRunning = false
            activeTLSMode = .off
            statusText = "无效端口 \(port)"
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: voWiFiManager)
            return
        }
        desiredRunning = true
        restartBackoffAttempt = 0
        lastConnectionNote = ""
        restartTask?.cancel()
        restartTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        waitingWatchdogTask?.cancel()
        waitingWatchdogTask = nil
        clearAuthLockouts()
        refreshLocalAddresses()
        usbReader?.startMonitoring()
        syncActiveCardPolicy()
        BackgroundKeepAlive.shared.start()
        startPathMonitorIfNeeded()
        startHealthCheckLoopIfNeeded()
        scheduleAutoStopIfNeeded()
        startListener(statusMessage: "正在启动服务…")
    }

    private func startListener(statusMessage: String) {
        guard desiredRunning else { return }
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            desiredRunning = false
            activeTLSMode = .off
            statusText = "无效端口 \(port)"
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: voWiFiManager)
            return
        }
        waitingWatchdogTask?.cancel()
        waitingWatchdogTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        serverGeneration &+= 1
        let gen = serverGeneration
        if let stale = listener {
            listener = nil
            stale.cancel()
        }
        isStarting = true
        statusText = statusMessage

        do {
            let tls = LocalTLSManager.shared
            let boundTLSMode = tls.mode
            let params = try tls.makeNWParameters(lanIPs: localAddresses)
            let l = try NWListener(using: params, on: nwPort)
            let protoTag = tls.badgeText(for: boundTLSMode)
            self.activeTLSMode = boundTLSMode
            l.stateUpdateHandler = { [weak self, weak l] state in
                Task { @MainActor [weak self, weak l] in
                    guard let self, let l, self.serverGeneration == gen, self.listener === l else { return }
                    switch state {
                    case .ready:
                        self.restartBackoffAttempt = 0
                        self.waitingWatchdogTask?.cancel()
                        self.waitingWatchdogTask = nil
                        self.recoveryTask?.cancel()
                        self.recoveryTask = nil
                        self.isStarting = false
                        self.isRunning = true
                        self.activeTLSMode = boundTLSMode
                        self.statusText = "运行中（\(protoTag) · \(self.allowWriteActions ? "读写模式" : "仅只读模式")）"
                        BackgroundKeepAlive.shared.start()
                    case .waiting(let err):
                        self.statusText = "等待网络就绪：\(err.localizedDescription)"
                        self.scheduleWaitingWatchdog(generation: gen, reason: err.localizedDescription)
                    case .failed(let err):
                        self.waitingWatchdogTask?.cancel()
                        self.waitingWatchdogTask = nil
                        self.isStarting = false
                        self.isRunning = false
                        self.activeTLSMode = .off
                        self.listener?.cancel()
                        self.listener = nil
                        self.connections.cancelAll()
                        if self.desiredRunning {
                            self.scheduleAutoRecovery(reason: err.localizedDescription)
                        } else {
                            self.autoStopTask?.cancel()
                            self.autoStopTask = nil
                            self.autoStopAt = nil
                            self.statusText = "监听失败：\(err.localizedDescription)"
                            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self.voWiFiManager)
                        }
                    case .cancelled:
                        self.waitingWatchdogTask?.cancel()
                        self.waitingWatchdogTask = nil
                        self.isStarting = false
                        self.isRunning = false
                        self.activeTLSMode = .off
                        self.listener = nil
                        self.connections.cancelAll()
                        if self.desiredRunning {
                            self.scheduleAutoRecovery(reason: "监听被系统取消")
                        } else {
                            self.autoStopTask?.cancel()
                            self.autoStopTask = nil
                            self.autoStopAt = nil
                            self.statusText = "已关闭（零开放端口）"
                            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: self.voWiFiManager)
                        }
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
        } catch {
            isStarting = false
            isRunning = false
            activeTLSMode = .off
            listener = nil
            if desiredRunning {
                scheduleAutoRecovery(reason: error.localizedDescription)
            } else {
                statusText = "启动失败：\(error.localizedDescription)"
                BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: voWiFiManager)
            }
        }
    }

    private func scheduleWaitingWatchdog(generation: UInt64, reason: String) {
        waitingWatchdogTask?.cancel()
        waitingWatchdogTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.desiredRunning, self.serverGeneration == generation, !self.isRunning else { return }
            self.recycleListenerPreservingSession(reason: "等待就绪超时：\(reason)")
        }
    }

    private func scheduleAutoRecovery(reason: String) {
        guard desiredRunning else { return }
        if checkAutoStopExpired() { return }
        recoveryTask?.cancel()
        let idx = min(restartBackoffAttempt, Self.recoveryBackoffDelaysSeconds.count - 1)
        let delaySec = Self.recoveryBackoffDelaysSeconds[idx]
        restartBackoffAttempt += 1
        statusText = "监听中断，\(delaySec) 秒后自动恢复（\(reason)）"
        BackgroundKeepAlive.shared.start()
        let gen = serverGeneration
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delaySec * 1_000_000_000)
            guard !Task.isCancelled, let self else { return }
            guard self.desiredRunning, self.serverGeneration == gen else { return }
            if self.checkAutoStopExpired() { return }
            self.refreshLocalAddresses()
            self.lastAddressFingerprint = self.localAddresses.sorted()
            BackgroundKeepAlive.shared.start()
            self.startListener(statusMessage: "正在自动恢复服务…")
        }
    }

    private func recycleListenerPreservingSession(reason: String, delayNanoseconds: UInt64 = 250_000_000) {
        guard desiredRunning else { return }
        if checkAutoStopExpired() { return }
        serverGeneration &+= 1
        let gen = serverGeneration
        waitingWatchdogTask?.cancel()
        waitingWatchdogTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        restartTask?.cancel()
        restartTask = nil
        let old = listener
        listener = nil
        old?.cancel()
        connections.cancelAll()
        isRunning = false
        isStarting = true
        statusText = "正在平滑重建监听（\(reason)）…"
        BackgroundKeepAlive.shared.start()
        restartTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard !Task.isCancelled, let self, self.desiredRunning, self.serverGeneration == gen else { return }
            if self.checkAutoStopExpired() { return }
            self.refreshLocalAddresses()
            self.lastAddressFingerprint = self.localAddresses.sorted()
            self.startListener(statusMessage: "正在重启服务（\(reason)）…")
        }
    }

    private func startPathMonitorIfNeeded() {
        guard pathMonitor == nil else { return }
        lastPathStatus = nil
        lastAddressFingerprint = localAddresses.sorted()
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status
            Task { @MainActor [weak self] in
                self?.handleNetworkPathUpdate(status: status)
            }
        }
        pathMonitor = monitor
        monitor.start(queue: netQueue)
    }

    private func handleNetworkPathUpdate(status: NWPath.Status) {
        guard desiredRunning else { return }
        let freshAddresses = Self.discoverPrivateIPv4Addresses()
        let sortedFresh = freshAddresses.sorted()
        localAddresses = freshAddresses

        guard let prevStatus = lastPathStatus else {
            lastPathStatus = status
            lastAddressFingerprint = sortedFresh
            return
        }

        let becameSatisfied = (prevStatus != .satisfied && status == .satisfied)
        let prevSet = Set(lastAddressFingerprint)
        let freshSet = Set(sortedFresh)
        let lostExistingIP = !prevSet.isSubset(of: freshSet)
        lastPathStatus = status
        lastAddressFingerprint = sortedFresh

        if becameSatisfied || lostExistingIP {
            pathRecycleDebounceTask?.cancel()
            let reason = becameSatisfied ? "网络恢复" : "监听网卡变更"
            pathRecycleDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard !Task.isCancelled, let self, self.desiredRunning else { return }
                self.refreshLocalAddresses()
                self.lastAddressFingerprint = self.localAddresses.sorted()
                guard self.lastPathStatus == .satisfied || !self.localAddresses.isEmpty else { return }
                self.recycleListenerPreservingSession(reason: reason)
            }
        }
    }

    private func startHealthCheckLoopIfNeeded() {
        guard healthCheckTask == nil else { return }
        healthCheckTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 45_000_000_000)
                guard !Task.isCancelled, let self, self.desiredRunning else { break }
                if self.checkAutoStopExpired() { break }
                BackgroundKeepAlive.shared.start()
                if self.listener == nil && !self.isStarting && self.recoveryTask == nil && self.restartTask == nil {
                    self.startListener(statusMessage: "定期健康检查恢复服务…")
                }
            }
        }
    }

    func ensureHealthyOnForeground() {
        let prevAddrs = localAddresses.sorted()
        refreshLocalAddresses()
        let currentAddrs = localAddresses.sorted()
        guard desiredRunning else { return }
        if checkAutoStopExpired() { return }
        BackgroundKeepAlive.shared.start()
        startPathMonitorIfNeeded()
        startHealthCheckLoopIfNeeded()

        if listener == nil || (!isRunning && !isStarting) {
            restartBackoffAttempt = 0
            startListener(statusMessage: "回到前台，正在恢复网关服务…")
            return
        }
        if isStarting {
            return
        }
        if !prevAddrs.isEmpty && !Set(prevAddrs).isSubset(of: Set(currentAddrs)) {
            lastAddressFingerprint = currentAddrs
            recycleListenerPreservingSession(reason: "前台检测到网卡变更")
            return
        }

        let expectedGen = serverGeneration
        let targetPort = port
        probeLoopbackHealth(port: targetPort, timeoutSeconds: 2.0) { [weak self] healthy in
            Task { @MainActor [weak self] in
                guard let self, self.desiredRunning, self.serverGeneration == expectedGen else { return }
                if !healthy {
                    self.recycleListenerPreservingSession(reason: "前台探活超时")
                }
            }
        }
    }

    nonisolated private func probeLoopbackHealth(
        port: UInt16,
        timeoutSeconds: TimeInterval,
        completion: @escaping @Sendable (Bool) -> Void
    ) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(false)
            return
        }
        let probe = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
        final class ProbeState: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func finishOnce() -> Bool {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return false }
                done = true
                return true
            }
        }
        let state = ProbeState()
        let timeoutWork = DispatchWorkItem { [weak probe] in
            guard state.finishOnce() else { return }
            probe?.cancel()
            completion(false)
        }
        netQueue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutWork)
        probe.stateUpdateHandler = { [weak probe] connState in
            switch connState {
            case .ready:
                guard state.finishOnce() else { return }
                timeoutWork.cancel()
                probe?.cancel()
                completion(true)
            case .failed, .cancelled:
                guard state.finishOnce() else { return }
                timeoutWork.cancel()
                probe?.cancel()
                completion(false)
            default:
                break
            }
        }
        probe.start(queue: netQueue)
    }

    @discardableResult
    private func checkAutoStopExpired() -> Bool {
        if let stopAt = autoStopAt, stopAt <= Date() {
            stop()
            return true
        }
        return false
    }

    func restartIfRunning() {
        guard desiredRunning || isRunning || isStarting else { return }
        recycleListenerPreservingSession(reason: "应用新证书", delayNanoseconds: 250_000_000)
    }

    func stop(preserveKeepAlive: Bool = false) {
        desiredRunning = false
        serverGeneration &+= 1
        restartBackoffAttempt = 0
        restartTask?.cancel()
        restartTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        waitingWatchdogTask?.cancel()
        waitingWatchdogTask = nil
        healthCheckTask?.cancel()
        healthCheckTask = nil
        pathRecycleDebounceTask?.cancel()
        pathRecycleDebounceTask = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        lastPathStatus = nil
        lastAddressFingerprint = []
        autoStopTask?.cancel()
        autoStopTask = nil
        autoStopAt = nil
        lockoutExpiryTask?.cancel()
        lockoutExpiryTask = nil
        let old = listener
        listener = nil
        old?.cancel()
        connections.cancelAll()
        isStarting = false
        isRunning = false
        activeTLSMode = .off
        statusText = "已关闭（零开放端口）"
        if !preserveKeepAlive {
            BackgroundKeepAlive.syncWithSubsystems(voWiFiManager: voWiFiManager)
        }
    }

    private func syncActiveCardPolicy() {
        guard let mgr = voWiFiManager else { return }
        let iccid = usbReader?.profiles.first(where: \.isEnabled)?.iccid ?? usbReader?.fallbackICCID
        mgr.loadPolicy(iccid: iccid, identity: usbReader?.usimIdentity)
        if let id = usbReader?.usimIdentity {
            mgr.loadCachedRealEPDGIP(for: id)
        }
    }

    private func cardOperationBlockedReason(for reader: USBSmartCardReaderManager) -> String? {
        if ProfilePatrolScheduler.shared.isPatrolling {
            return "正在执行多卡自动巡检，请等待巡检完成或先停止巡检"
        }
        if reader.hasActiveCardOperation {
            return "读卡器正忙，请稍后再试"
        }
        return nil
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
            Task { @MainActor [weak self] in
                self?.lastConnectionNote = "已拦截非私网来源：\(remoteIP.isEmpty ? "未知" : remoteIP)"
            }
            connection.cancel()
            return
        }
        connections.insert(connection)
        let waitingGrace = WorkItemBox()
        let q = netQueue
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .ready:
                waitingGrace.cancel()
            case .waiting(let err):
                let timeout = DispatchWorkItem { [weak self, weak connection] in
                    guard let conn = connection else { return }
                    Task { @MainActor [weak self] in
                        self?.lastConnectionNote = "连接等待超时（\(remoteIP)）：\(err.localizedDescription)"
                    }
                    self?.connections.remove(conn)
                    conn.cancel()
                }
                if waitingGrace.setIfNil(timeout) {
                    q.asyncAfter(deadline: .now() + 10.0, execute: timeout)
                }
            case .cancelled:
                waitingGrace.cancel()
                if let conn = connection {
                    self?.connections.remove(conn)
                }
            case .failed(let err):
                waitingGrace.cancel()
                Task { @MainActor [weak self] in
                    self?.lastConnectionNote = "连接/TLS 异常（\(remoteIP)）：\(err.localizedDescription)"
                }
                if let conn = connection {
                    self?.connections.remove(conn)
                    conn.cancel()
                }
            default:
                break
            }
        }
        connection.start(queue: netQueue)
        // 15s idle read deadline prevents leaked speculative browser preconnect sockets
        let idleTimeout = DispatchWorkItem { [weak self, weak connection] in
            guard let conn = connection else { return }
            self?.connections.remove(conn)
            conn.cancel()
        }
        netQueue.asyncAfter(deadline: .now() + 15.0, execute: idleTimeout)
        receiveHTTPRequest(on: connection, remoteIP: remoteIP, accumulated: Data(), readTimeout: idleTimeout)
    }

    nonisolated private func receiveHTTPRequest(
        on conn: NWConnection,
        remoteIP: String,
        accumulated: Data,
        readTimeout: DispatchWorkItem
    ) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { readTimeout.cancel(); conn.cancel(); return }
            if error != nil {
                readTimeout.cancel()
                self.connections.remove(conn)
                conn.cancel()
                return
            }
            var buf = accumulated
            if let data { buf.append(data) }
            if buf.count > 65_536 {
                readTimeout.cancel()
                self.sendResponse(on: conn, status: "413 Payload Too Large", contentType: "application/json", body: Data("{\"error\":\"payload_too_large\"}".utf8))
                return
            }
            let sep = Data("\r\n\r\n".utf8)
            if let range = buf.range(of: sep) {
                let headerBytes = buf.subdata(in: 0..<range.lowerBound)
                let bodyBytes = buf.subdata(in: range.upperBound..<buf.count)
                let headerStr = String(data: headerBytes, encoding: .utf8) ?? String(data: headerBytes, encoding: .isoLatin1) ?? ""
                if Self.isChunkedTransferEncoding(headerStr) {
                    readTimeout.cancel()
                    self.sendResponse(on: conn, status: "501 Not Implemented", contentType: "application/json", body: Data("{\"error\":\"chunked_encoding_not_supported\"}".utf8))
                    return
                }
                guard let contentLen = Self.parseContentLengthStrict(from: headerStr) else {
                    readTimeout.cancel()
                    self.sendResponse(on: conn, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"invalid_content_length\"}".utf8))
                    return
                }
                if contentLen > 65_536 {
                    readTimeout.cancel()
                    self.sendResponse(on: conn, status: "413 Payload Too Large", contentType: "application/json", body: Data("{\"error\":\"payload_too_large\"}".utf8))
                    return
                }
                if bodyBytes.count >= contentLen {
                    readTimeout.cancel()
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
                if isComplete {
                    readTimeout.cancel()
                    self.sendResponse(on: conn, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"truncated_request_body\"}".utf8))
                    return
                }
            }
            if isComplete {
                readTimeout.cancel()
                self.connections.remove(conn)
                conn.cancel()
            } else {
                self.receiveHTTPRequest(on: conn, remoteIP: remoteIP, accumulated: buf, readTimeout: readTimeout)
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
        guard rawPath.hasPrefix("/") else {
            sendResponse(on: connection, status: "400 Bad Request", contentType: "application/json", body: Data("{\"error\":\"invalid_request_target\"}".utf8))
            return
        }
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
            let fullHTML = Data(LocalGatewayWebConsole.html.utf8)
            sendResponse(
                on: connection,
                status: "200 OK",
                contentType: "text/html; charset=utf-8",
                body: method == "HEAD" ? Data() : fullHTML,
                overrideContentLength: method == "HEAD" ? fullHTML.count : nil,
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
        pruneExpiredLockouts(now: now)
        if let rec = failureByIP[remoteIP], let lockedUntil = rec.lockedUntil, lockedUntil > now {
            let left = max(1, Int(ceil(lockedUntil.timeIntervalSince(now))))
            sendJSON(on: connection, status: "429 Too Many Requests", object: ["error": "locked", "retry_after_seconds": left])
            return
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
        if !lastConnectionNote.isEmpty { lastConnectionNote = "" }

        switch (method, path) {
        case ("GET", "/api/snapshot"):
            syncActiveCardPolicy()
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
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let fileSize = (attrs[.size] as? NSNumber)?.intValue,
                  fileSize > 0 else {
                sendJSON(on: connection, status: "404 Not Found", object: ["error": "recording_file_missing"])
                return
            }
            let safeName = item.fileName.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == ".") }
            var extra: [String] = []
            if queryParams["download"] == "1" {
                extra.append("Content-Disposition: attachment; filename=\"\(safeName.isEmpty ? "recording.wav" : safeName)\"")
            }
            streamFileResponse(on: connection, fileURL: fileURL, fileSize: fileSize, contentType: "audio/wav", extraHeaders: extra)

        case ("GET", "/api/notifications"):
            sendJSON(on: connection, status: "200 OK", object: ["notifications": buildNotificationsPayload()])

        case ("GET", "/api/config"):
            syncActiveCardPolicy()
            sendJSON(on: connection, status: "200 OK", object: buildConfigPayload())

        case ("GET", "/api/logs"):
            sendJSON(on: connection, status: "200 OK", object: buildLogsPayload())

        case ("POST", "/api/reader/refresh"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let reader = usbReader else {
                sendJSON(on: connection, status: "503 Service Unavailable", object: ["error": "reader_unavailable"])
                return
            }
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            reader.refresh()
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
                  let text = json["text"] as? String,
                  !to.isEmpty, !text.isEmpty else {
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "missing_to_or_text"])
                return
            }
            guard let mgr = voWiFiManager, mgr.imsRegistration != nil else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "vowifi_not_connected"])
                return
            }
            let expectedLine = json["expected_line_id"] as? String
            guard expectedLine == nil || expectedLine == mgr.currentSMSLineID else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "发信线路已变化，请刷新后重新确认"])
                return
            }
            let requestID = (json["request_id"] as? String).flatMap(UUID.init(uuidString:))
            guard (json["request_id"] == nil || requestID != nil), SMSPDU.canSubmit(to: to, text: text) else {
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "请检查请求编号、收件号码和正文（最多 8 段）"])
                return
            }
            let result: SMSSubmission
            if let requestID {
                switch smsRequests.begin(requestID, line: expectedLine, to: to, text: text) {
                case .busy, .conflict:
                    sendJSON(on: connection, status: "409 Conflict", object: ["error": "请求正在处理中或编号已被使用，请检查发件记录"])
                    return
                case .replay(let previous): result = previous
                case .start:
                    result = await mgr.sendSMS(to: to, text: text, expectedLineID: expectedLine)
                    smsRequests.finish(requestID, result: result)
                }
            } else {
                result = await mgr.sendSMS(to: to, text: text, expectedLineID: expectedLine)
            }
            if result.accepted {
                sendJSON(on: connection, status: "200 OK", object: ["ok": true, "to": to,
                         "conversation_id": result.conversationID ?? "", "status": result.status])
            } else {
                sendJSON(on: connection, status: "502 Bad Gateway", object: ["ok": false, "to": to, "error": result.status])
            }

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
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            let autoVo = (json["auto_vowifi"] as? Bool) ?? false
            // Always tear down previous card's VoWiFi tunnel before switching active SIM profile
            if let mgr = voWiFiManager, mgr.isToggleOn {
                mgr.stop()
            }
            let opOK = await reader.setProfileEnabled(target, enabled: true)
            let switchedOK = opOK && reader.profiles.first(where: \.isEnabled)?.iccid == iccid
            if !switchedOK {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": reader.lastError ?? "切卡失败"])
                return
            }
            syncActiveCardPolicy()
            if autoVo, let mgr = voWiFiManager, let id = reader.usimIdentity {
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
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            if let mgr = voWiFiManager, mgr.isToggleOn {
                mgr.stop()
            }
            let opOK = await reader.setProfileEnabled(target, enabled: false)
            if !opOK || reader.profiles.first(where: { $0.iccid == iccid })?.isEnabled == true {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": reader.lastError ?? "停用失败"])
                return
            }
            syncActiveCardPolicy()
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
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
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
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            guard !target.isEnabled else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "cannot_delete_enabled_profile"])
                return
            }
            let opOK = await reader.deleteProfile(target)
            if !opOK || reader.profiles.contains(where: { $0.iccid == iccid }) {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": reader.lastError ?? "删除失败"])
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
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            guard let target = reader.downloadTarget,
                  json["slot_name"] as? String == target.slot,
                  json["eid"] as? String == target.eid else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "请刷新并确认目标卡槽和 EID"])
                return
            }
            let cc = (json["confirmation_code"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { @MainActor in
                await reader.downloadProfile(lpa: parsed, confirmationCode: (cc?.isEmpty == false) ? cc : nil, target: target)
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "started": true, "smdp": parsed.smdpAddress])

        case ("POST", "/api/notifications/refresh"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let reader = usbReader else {
                sendJSON(on: connection, status: "503 Service Unavailable", object: ["error": "reader_unavailable"])
                return
            }
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            await reader.refreshNotifications()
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
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            let removeAfterSend = (json["remove_after_send"] as? Bool) ?? false
            await reader.sendNotification(rec, removeAfterSend: removeAfterSend)
            let updated = reader.notifications.first(where: { $0.id == id })
            if let err = updated?.lastError, !err.isEmpty {
                sendJSON(on: connection, status: "502 Bad Gateway", object: [
                    "ok": false,
                    "error": err,
                    "sent": updated?.status == .sent,
                    "removed": false
                ])
            } else if let err = reader.lastError, !err.isEmpty, updated != nil {
                sendJSON(on: connection, status: "502 Bad Gateway", object: [
                    "ok": false,
                    "error": err,
                    "sent": updated?.status == .sent,
                    "removed": false
                ])
            } else {
                sendJSON(on: connection, status: "200 OK", object: [
                    "ok": true,
                    "sent": true,
                    "removed": updated == nil
                ])
            }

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
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            let forceLocal = (json["force_local"] as? Bool) ?? false
            let result = await reader.removeNotification(rec, forceLocalOnly: forceLocal)
            if result.removed {
                sendJSON(on: connection, status: "200 OK", object: ["ok": true, "removed": true])
            } else {
                sendJSON(on: connection, status: "502 Bad Gateway", object: [
                    "ok": false,
                    "removed": false,
                    "can_force_local": true,
                    "error": result.error ?? "卡内删除通知失败"
                ])
            }

        case ("POST", "/api/notifications/remove-batch"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let reader = usbReader else {
                sendJSON(on: connection, status: "503 Service Unavailable", object: ["error": "reader_unavailable"])
                return
            }
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let scope = (json["scope"] as? String) ?? "sent"
            let forceLocal = (json["force_local"] as? Bool) ?? false
            let targets: [EUICCNotificationRecord]
            switch scope {
            case "all":
                targets = reader.notifications
            case "sent":
                targets = reader.notifications.filter { $0.status == .sent }
            case "toggle":
                targets = reader.notifications.filter { !$0.isImportantLifecycle }
            case "important":
                targets = reader.notifications.filter { $0.isImportantLifecycle }
            default:
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "invalid_scope"])
                return
            }
            let res = await reader.removeNotifications(targets, forceLocalOnly: forceLocal)
            sendJSON(on: connection, status: "200 OK", object: [
                "ok": res.failedCount == 0,
                "removed": res.removedCount,
                "failed": res.failedCount,
                "error": res.error ?? "",
                "notifications": buildNotificationsPayload()
            ])

        case ("POST", "/api/notifications/send-batch"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            guard let reader = usbReader else {
                sendJSON(on: connection, status: "503 Service Unavailable", object: ["error": "reader_unavailable"])
                return
            }
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let scope = (json["scope"] as? String) ?? "important"
            let removeAfterSend = (json["remove_after_send"] as? Bool) ?? true
            let targets: [EUICCNotificationRecord]
            switch scope {
            case "important":
                targets = reader.notifications.filter { $0.isImportantLifecycle }
            case "all":
                targets = reader.notifications
            default:
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "invalid_scope"])
                return
            }
            let res = await reader.sendNotificationsBatch(targets, removeAfterSend: removeAfterSend)
            sendJSON(on: connection, status: "200 OK", object: [
                "ok": res.failed == 0,
                "succeeded": res.succeeded,
                "failed": res.failed,
                "error": res.error ?? "",
                "notifications": buildNotificationsPayload()
            ])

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
            syncActiveCardPolicy()
            if let expectedKey = json["expected_policy_key"] as? String,
               !expectedKey.isEmpty,
               expectedKey != mgr.activePolicyKey {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "当前激活卡片已切换（策略作用域已变），请刷新后再保存"])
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
            if !mgr.activePolicyKey.isEmpty {
                if (json["clear_socks5_password"] as? Bool) == true {
                    VoWiFiCardPolicyStore.shared.setSocks5Password("", forKey: mgr.activePolicyKey)
                } else if let pwd = json["socks5_password"] as? String, !pwd.isEmpty {
                    VoWiFiCardPolicyStore.shared.setSocks5Password(pwd, forKey: mgr.activePolicyKey)
                }
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "config": buildConfigPayload()])

        case ("POST", "/api/config/test-socks5"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            syncActiveCardPolicy()
            let json = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
            let host = (json["socks5_host"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (voWiFiManager?.socks5ProxyHost ?? "")
            let portVal = (json["socks5_port"] as? Int) ?? (voWiFiManager?.socks5ProxyPort ?? 1080)
            let user = (json["socks5_username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? (voWiFiManager?.socks5ProxyUsername ?? "")
            let pwdInput = (json["socks5_password"] as? String) ?? ""
            let clearPwd = (json["clear_socks5_password"] as? Bool) == true
            let savedPwd = (!clearPwd && voWiFiManager?.activePolicyKey.isEmpty == false)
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
                  let rawNum = (json["number"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let mgr = voWiFiManager, mgr.isReady else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "VoWiFi 未就绪或号码为空"])
                return
            }
            guard !mgr.callState.isActive else {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": "当前已有进行中的通话，请先挂断"])
                return
            }
            guard let dialable = DialAddress.normalize(rawNum) else {
                sendJSON(on: connection, status: "400 Bad Request", object: ["error": "号码格式无效"])
                return
            }
            if let failure = await mgr.makeCall(to: dialable) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": failure])
                return
            }
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "number": dialable])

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
            if slotName == reader.connectedSlotName {
                sendJSON(on: connection, status: "200 OK", object: ["ok": true, "slot_name": slotName, "unchanged": true])
                return
            }
            if let busyErr = cardOperationBlockedReason(for: reader) {
                sendJSON(on: connection, status: "409 Conflict", object: ["error": busyErr])
                return
            }
            if let mgr = voWiFiManager, mgr.isToggleOn {
                mgr.stop()
            }
            await reader.switchToSlot(slotName)
            if let err = reader.lastError {
                sendJSON(on: connection, status: "500 Internal Server Error", object: ["error": err])
                return
            }
            syncActiveCardPolicy()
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
            syncActiveCardPolicy()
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
            let scheduler = ProfilePatrolScheduler.shared
            let msg = scheduler.startPatrol(trigger: "局域网 Web 控制台")
            if scheduler.isPatrolling {
                sendJSON(on: connection, status: "200 OK", object: ["ok": true, "message": msg])
            } else {
                sendJSON(on: connection, status: "409 Conflict", object: ["ok": false, "error": msg])
            }

        case ("POST", "/api/patrol/stop"):
            guard allowWriteActions else {
                sendJSON(on: connection, status: "403 Forbidden", object: ["error": "read_only_mode"])
                return
            }
            let message = ProfilePatrolScheduler.shared.stopPatrol()
            sendJSON(on: connection, status: "200 OK", object: ["ok": true, "message": message])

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
            "reader_busy": usbReader?.hasActiveCardOperation ?? false,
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
            "sms_line_id": voWiFiManager?.currentSMSLineID ?? "",
            "sms_line_label": voWiFiManager?.smsStore.lineLabel(voWiFiManager?.currentSMSLineID) ?? "",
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
            "total_notifications": usbReader?.notifications.count ?? 0,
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
            "tls_mode": LocalTLSManager.shared.badgeText(for: activeTLSMode)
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
            "refresh_error": usbReader?.downloadRefreshError ?? "",
            "logs": Array((usbReader?.downloadLogs ?? []).suffix(40))
        ]
    }

    private func buildNotificationsPayload() -> [[String: Any]] {
        let fmt = ISO8601DateFormatter()
        let curEID = usbReader?.euiccInfo.eid ?? ""
        let activePhone = voWiFiManager?.currentPhoneNumber ?? ""
        return (usbReader?.notifications ?? []).prefix(200).map { n in
            let info = usbReader?.notificationIdentity(for: n.iccid, activeVoWiFiPhone: activePhone)
            return [
                "id": n.id,
                "seq_number": n.seqNumber,
                "operation": n.operation.rawValue,
                "group": n.isImportantLifecycle ? "important" : "toggle",
                "is_important": n.isImportantLifecycle,
                "status": n.status.rawValue,
                "address": n.address,
                "iccid": n.iccid,
                "flag": info?.flag ?? n.flagEmoji,
                "profile_title": info?.title ?? "",
                "phone_number": info?.phoneNumber ?? "",
                "carrier": info?.carrier ?? "",
                "display_label": info?.displayLabel ?? "",
                "profile_present": info?.profilePresent ?? false,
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
            "acme_is_staging": tls.acmeIsStaging,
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
                "conversation_id": m.conversationID,
                "line_id": m.localLineID ?? "",
                "contact_name": contacts.displayName(forPhoneNumber: m.peer) ?? "",
                "body": m.body,
                "direction": m.direction.rawValue,
                "status": m.status,
                "plmn": m.plmn,
                "recipient": m.recipient,
                "recipient_display": voWiFiManager?.smsStore.lineLabel(m.localLineID) ?? m.recipientDisplay,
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

    private func pruneExpiredLockouts(now: Date = Date()) {
        failureByIP = failureByIP.filter { _, rec in
            if let lockedUntil = rec.lockedUntil {
                return lockedUntil > now
            }
            return rec.count > 0
        }
        lockedIPCount = failureByIP.values.filter { ($0.lockedUntil ?? .distantPast) > now }.count
        scheduleNextLockoutExpiryRefresh(now: now)
    }

    private func scheduleNextLockoutExpiryRefresh(now: Date = Date()) {
        lockoutExpiryTask?.cancel()
        lockoutExpiryTask = nil
        guard let earliest = failureByIP.values.compactMap(\.lockedUntil).filter({ $0 > now }).min() else {
            return
        }
        let delay = max(0.5, earliest.timeIntervalSince(now) + 0.5)
        lockoutExpiryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.refreshLockoutCount()
        }
    }

    private func refreshLockedIPCount(now: Date = Date()) {
        pruneExpiredLockouts(now: now)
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
        overrideContentLength: Int? = nil,
        extraHeaders: [String] = []
    ) {
        let contentLength = overrideContentLength ?? body.count
        var headers = [
            "HTTP/1.1 \(status)",
            "Content-Type: \(contentType)",
            "Content-Length: \(contentLength)",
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
        let totalBytes = resp.count
        let writeTimeout = DispatchWorkItem { [weak self, weak conn] in
            guard let conn else { return }
            self?.connections.remove(conn)
            conn.cancel()
        }
        netQueue.asyncAfter(deadline: .now() + 25.0, execute: writeTimeout)
        conn.send(content: resp, contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [weak self] sendErr in
            writeTimeout.cancel()
            guard let self else { conn.cancel(); return }
            if sendErr != nil {
                self.connections.remove(conn)
                conn.cancel()
                return
            }
            self.finishGracefulClose(on: conn, totalBytes: totalBytes)
        })
    }

    /// Streams a WAV/binary file off `@MainActor` in 64KB chunks to avoid large memory spikes.
    nonisolated private func streamFileResponse(
        on conn: NWConnection,
        fileURL: URL,
        fileSize: Int,
        contentType: String,
        extraHeaders: [String] = []
    ) {
        var headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: \(contentType)",
            "Content-Length: \(fileSize)",
            "Connection: close",
            "Cache-Control: no-store",
            "X-Content-Type-Options: nosniff",
            "X-Frame-Options: DENY"
        ]
        headers.append(contentsOf: extraHeaders)
        headers.append("")
        headers.append("")
        let headerData = Data(headers.joined(separator: "\r\n").utf8)

        netQueue.async { [weak self] in
            guard let self else { conn.cancel(); return }
            guard let fh = try? FileHandle(forReadingFrom: fileURL) else {
                self.sendResponse(on: conn, status: "404 Not Found", contentType: "application/json", body: Data("{\"error\":\"recording_file_missing\"}".utf8))
                return
            }
            final class FileHandleBox: @unchecked Sendable {
                private let lock = NSLock()
                private var closed = false
                let handle: FileHandle
                init(_ handle: FileHandle) { self.handle = handle }
                func closeOnce() {
                    lock.lock()
                    let shouldClose = !closed
                    closed = true
                    lock.unlock()
                    if shouldClose {
                        try? handle.close()
                    }
                }
            }
            let box = FileHandleBox(fh)

            @Sendable func sendNextChunk() {
                let chunk: Data
                do {
                    chunk = try box.handle.read(upToCount: 65_536) ?? Data()
                } catch {
                    box.closeOnce()
                    self.connections.remove(conn)
                    conn.cancel()
                    return
                }
                if chunk.isEmpty {
                    box.closeOnce()
                    self.finishGracefulClose(on: conn, totalBytes: fileSize)
                    return
                }
                let chunkTimeout = DispatchWorkItem { [weak self, weak conn] in
                    box.closeOnce()
                    guard let conn else { return }
                    self?.connections.remove(conn)
                    conn.cancel()
                }
                self.netQueue.asyncAfter(deadline: .now() + 20.0, execute: chunkTimeout)
                conn.send(content: chunk, contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [weak self] err in
                    chunkTimeout.cancel()
                    guard let self else { box.closeOnce(); conn.cancel(); return }
                    if err != nil {
                        box.closeOnce()
                        self.connections.remove(conn)
                        conn.cancel()
                        return
                    }
                    sendNextChunk()
                })
            }

            let headerTimeout = DispatchWorkItem { [weak self] in
                box.closeOnce()
                self?.connections.remove(conn)
                conn.cancel()
            }
            self.netQueue.asyncAfter(deadline: .now() + 20.0, execute: headerTimeout)
            conn.send(content: headerData, contentContext: .defaultMessage, isComplete: false, completion: .contentProcessed { [weak self] err in
                headerTimeout.cancel()
                guard let self else { box.closeOnce(); conn.cancel(); return }
                if err != nil {
                    box.closeOnce()
                    self.connections.remove(conn)
                    conn.cancel()
                    return
                }
                sendNextChunk()
            })
        }
    }

    nonisolated private func finishGracefulClose(on conn: NWConnection, totalBytes: Int) {
        let q = netQueue
        // Give remote Tailscale/DERP/5G clients ample time to receive and ACK the full buffered
        // response + TLS close_notify before falling back to conn.cancel() (which sends TCP RST).
        // Fast clients finish in ~1ms as soon as drainUntilEOF observes EOF.
        let drainGraceSec = min(20.0, max(6.0, Double(totalBytes) / 32_768.0))
        let hardDeadlineSec = drainGraceSec + 10.0
        let hardCancelWork = DispatchWorkItem { [weak self, weak conn] in
            guard let conn else { return }
            self?.connections.remove(conn)
            conn.cancel()
        }
        q.asyncAfter(deadline: .now() + hardDeadlineSec, execute: hardCancelWork)

        conn.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            hardCancelWork.cancel()
            guard let self else { conn.cancel(); return }
            let cancelWork = DispatchWorkItem { [weak self, weak conn] in
                guard let conn else { return }
                self?.connections.remove(conn)
                conn.cancel()
            }
            q.asyncAfter(deadline: .now() + drainGraceSec, execute: cancelWork)

            @Sendable func drainUntilEOF() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 256) { [weak self] _, _, isComplete, err in
                    if isComplete || err != nil {
                        cancelWork.cancel()
                        self?.connections.remove(conn)
                        conn.cancel()
                    } else {
                        drainUntilEOF()
                    }
                }
            }
            drainUntilEOF()
        })
    }

    nonisolated static func isChunkedTransferEncoding(_ headerText: String) -> Bool {
        for line in headerText.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("transfer-encoding:") && lower.contains("chunked") {
                return true
            }
        }
        return false
    }

    nonisolated static func parseContentLengthStrict(from headerText: String) -> Int? {
        var parsedValue: Int?
        for line in headerText.components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            guard name == "content-length" else { continue }
            let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }), let val = Int(raw), val >= 0 else {
                return nil
            }
            if let existing = parsedValue, existing != val {
                return nil
            }
            parsedValue = val
        }
        return parsedValue ?? 0
    }

    nonisolated static func parseContentLength(from headerText: String) -> Int {
        parseContentLengthStrict(from: headerText) ?? 0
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
        let trimmed = rawIP.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed == "localhost" { return true }
        var addr4 = in_addr()
        if inet_pton(AF_INET, trimmed, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            return isPrivateIPv4(ip)
        }
        var addr6 = in6_addr()
        if inet_pton(AF_INET6, trimmed, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            guard bytes.count == 16 else { return false }
            // Loopback ::1
            if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
            // IPv4-mapped IPv6 ::ffff:0:0/96
            if bytes[0..<10].allSatisfy({ $0 == 0 }) && bytes[10] == 0xFF && bytes[11] == 0xFF {
                let v4 = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                return isPrivateIPv4(v4)
            }
            // Unique Local Address fc00::/7
            if (bytes[0] & 0xFE) == 0xFC { return true }
            // Link-local fe80::/10
            if bytes[0] == 0xFE && (bytes[1] & 0xC0) == 0x80 { return true }
        }
        return false
    }

    nonisolated private static func isPrivateIPv4(_ ip: UInt32) -> Bool {
        let a = (ip >> 24) & 0xFF
        let b = (ip >> 16) & 0xFF
        if a == 127 { return true }                       // 127.0.0.0/8 loopback
        if a == 10 { return true }                        // 10.0.0.0/8 RFC 1918
        if a == 192 && b == 168 { return true }           // 192.168.0.0/16 RFC 1918
        if a == 172 && (16...31).contains(b) { return true } // 172.16.0.0/12 RFC 1918
        if a == 100 && (64...127).contains(b) { return true } // 100.64.0.0/10 Tailscale / CGNAT
        if a == 198 && (b == 18 || b == 19) { return true }   // 198.18.0.0/15 Shadowrocket/Clash TUN
        if a == 169 && b == 254 { return true }           // 169.254.0.0/16 link-local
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
        var lanIPs: [String] = []
        var tailscaleIPs: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_RUNNING) != 0 else { continue }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let name = String(cString: current.pointee.ifa_name)
            guard name.hasPrefix("en") || name.hasPrefix("utun") else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                let ip = String(cString: host)
                // Exclude loopback (127.x), APIPA (169.254.x), and local proxy TUN Fake-IP (198.18/19.x) from advertised LAN addresses
                var a4 = in_addr()
                guard inet_pton(AF_INET, ip, &a4) == 1 else { continue }
                let v4 = UInt32(bigEndian: a4.s_addr)
                let a = (v4 >> 24) & 0xFF
                let b = (v4 >> 16) & 0xFF
                let isRFC1918 = (a == 10) || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b))
                let isTailscale = (a == 100 && (64...127).contains(b))
                if isRFC1918 && !lanIPs.contains(ip) {
                    lanIPs.append(ip)
                } else if isTailscale && !tailscaleIPs.contains(ip) {
                    tailscaleIPs.append(ip)
                }
            }
        }
        return lanIPs + tailscaleIPs
    }
}
