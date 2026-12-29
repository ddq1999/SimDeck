import Foundation
import Network
import Darwin

struct SOCKS5ProxyConfig: Equatable, Sendable {
    let host: String
    let port: UInt16
    let username: String
    let password: String

    var trimmedHost: String {
        host.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var isValid: Bool {
        !trimmedHost.isEmpty && port > 0
    }
}

enum SOCKS5Error: LocalizedError {
    case invalidProxyConfig
    case timeout(String)
    case protocolError(String)
    case authFailed
    case commandRejected(UInt8)
    case unsupportedAddress(String)
    case closed

    var errorDescription: String? {
        switch self {
        case .invalidProxyConfig:
            return "SOCKS5 代理地址或端口无效"
        case .timeout(let stage):
            return "SOCKS5 代理超时：\(stage)"
        case .protocolError(let msg):
            return "SOCKS5 协议异常：\(msg)"
        case .authFailed:
            return "SOCKS5 用户名或密码认证失败"
        case .commandRejected(let code):
            switch code {
            case 0x01: return "SOCKS5 服务器内部错误 (0x01)"
            case 0x02: return "SOCKS5 规则集拒绝连接 (0x02)"
            case 0x03: return "SOCKS5 目标网络不可达 (0x03)"
            case 0x04: return "SOCKS5 目标主机不可达 (0x04)"
            case 0x05: return "SOCKS5 连接被拒绝 (0x05)"
            case 0x07: return "SOCKS5 代理未开启 UDP Associate (0x07)"
            case 0x08: return "SOCKS5 不支持的地址类型 (0x08)"
            default: return String(format: "SOCKS5 UDP Associate 被拒绝 (0x%02X)", code)
            }
        case .unsupportedAddress(let host):
            return "SOCKS5 不支持的目标地址：\(host)"
        case .closed:
            return "SOCKS5 UDP 代理通道已关闭"
        }
    }
}

/// RFC 1928 + RFC 1929 SOCKS5 UDP Associate client for routing IKEv2 / ESP datagrams per SIM card.
/// Keeps the TCP control channel alive for the lifetime of the UDP relay as required by RFC 1928 §6.
final class SOCKS5UDPClient: @unchecked Sendable {
    private let lock = NSLock()
    private var tcpControl: NWConnection?
    private var udpRelay: NWConnection?
    private var targetHost: String = ""
    private var targetPort: UInt16 = 4500
    private var isClosed = false
    private var onControlClosed: (@Sendable (String) -> Void)?

    func setControlClosedHandler(_ handler: (@Sendable (String) -> Void)?) {
        lock.lock()
        onControlClosed = handler
        lock.unlock()
    }

    func updateTarget(host: String, port: UInt16) {
        lock.lock()
        targetHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        targetPort = port
        lock.unlock()
    }

    func connect(
        proxy: SOCKS5ProxyConfig,
        targetHost: String,
        targetPort: UInt16,
        queue: DispatchQueue,
        timeout: Double = 8.0
    ) async throws -> (relayHost: String, relayPort: UInt16) {
        guard proxy.isValid, let nwProxyPort = NWEndpoint.Port(rawValue: proxy.port) else {
            throw SOCKS5Error.invalidProxyConfig
        }
        updateTarget(host: targetHost, port: targetPort)

        return try await withTaskCancellationHandler {
            do {
                let tcp = NWConnection(host: NWEndpoint.Host(proxy.trimmedHost), port: nwProxyPort, using: .tcp)
                lock.lock()
                self.tcpControl = tcp
                self.isClosed = false
                lock.unlock()

                try await Self.waitReady(conn: tcp, queue: queue, timeout: timeout, stage: "TCP 连接代理 \(proxy.trimmedHost):\(proxy.port)")

                // 1. RFC 1928 Greeting
                let hasAuth = !proxy.username.isEmpty || !proxy.password.isEmpty
                let greeting: Data = hasAuth ? Data([0x05, 0x02, 0x00, 0x02]) : Data([0x05, 0x01, 0x00])
                try await Self.tcpSend(conn: tcp, data: greeting, queue: queue, timeout: timeout, stage: "发送握手")
                let methodResp = try await Self.tcpReadExact(conn: tcp, count: 2, queue: queue, timeout: timeout, stage: "读取认证方式")
                guard methodResp[0] == 0x05 else {
                    throw SOCKS5Error.protocolError("服务端非 SOCKS5 (VER=\(methodResp[0]))")
                }
                let chosenMethod = methodResp[1]
                if chosenMethod == 0xFF {
                    throw SOCKS5Error.authFailed
                }

                // 2. Optional RFC 1929 Username / Password Subnegotiation
                if chosenMethod == 0x02 {
                    let uBytes = Data(proxy.username.utf8)
                    let pBytes = Data(proxy.password.utf8)
                    guard uBytes.count <= 255, pBytes.count <= 255 else {
                        throw SOCKS5Error.protocolError("用户名或密码超过 255 字节")
                    }
                    var authReq = Data([0x01, UInt8(uBytes.count)])
                    authReq.append(uBytes)
                    authReq.append(UInt8(pBytes.count))
                    authReq.append(pBytes)
                    try await Self.tcpSend(conn: tcp, data: authReq, queue: queue, timeout: timeout, stage: "发送账号认证")
                    let authResp = try await Self.tcpReadExact(conn: tcp, count: 2, queue: queue, timeout: timeout, stage: "读取认证结果")
                    guard authResp[0] == 0x01, authResp[1] == 0x00 else {
                        throw SOCKS5Error.authFailed
                    }
                } else if chosenMethod != 0x00 {
                    throw SOCKS5Error.protocolError("不支持的认证方法 \(chosenMethod)")
                }

                // 3. RFC 1928 CMD = 0x03 (UDP ASSOCIATE) with 0.0.0.0:0
                let assocReq = Data([0x05, 0x03, 0x00, 0x01, 0, 0, 0, 0, 0, 0])
                try await Self.tcpSend(conn: tcp, data: assocReq, queue: queue, timeout: timeout, stage: "发送 UDP ASSOCIATE")

                let replyHead = try await Self.tcpReadExact(conn: tcp, count: 4, queue: queue, timeout: timeout, stage: "读取 UDP ASSOCIATE 响应头")
                guard replyHead[0] == 0x05 else {
                    throw SOCKS5Error.protocolError("UDP ASSOCIATE 响应版本错误")
                }
                guard replyHead[1] == 0x00 else {
                    throw SOCKS5Error.commandRejected(replyHead[1])
                }

                let atyp = replyHead[3]
                var boundHost: String
                switch atyp {
                case 0x01:
                    let addr = try await Self.tcpReadExact(conn: tcp, count: 4, queue: queue, timeout: timeout, stage: "读取 IPv4 中继地址")
                    boundHost = addr.map { String($0) }.joined(separator: ".")
                case 0x03:
                    let lenByte = try await Self.tcpReadExact(conn: tcp, count: 1, queue: queue, timeout: timeout, stage: "读取域名长度")[0]
                    if lenByte > 0 {
                        let dom = try await Self.tcpReadExact(conn: tcp, count: Int(lenByte), queue: queue, timeout: timeout, stage: "读取域名")
                        boundHost = String(data: dom, encoding: .utf8) ?? proxy.trimmedHost
                    } else {
                        boundHost = proxy.trimmedHost
                    }
                case 0x04:
                    let addr = try await Self.tcpReadExact(conn: tcp, count: 16, queue: queue, timeout: timeout, stage: "读取 IPv6 中继地址")
                    boundHost = Self.formatIPv6(addr)
                default:
                    throw SOCKS5Error.protocolError("未知 BND.ATYP \(atyp)")
                }

                let portBytes = try await Self.tcpReadExact(conn: tcp, count: 2, queue: queue, timeout: timeout, stage: "读取中继端口")
                let relayPort = (UInt16(portBytes[0]) << 8) | UInt16(portBytes[1])
                guard relayPort > 0, let nwRelayPort = NWEndpoint.Port(rawValue: relayPort) else {
                    throw SOCKS5Error.protocolError("代理返回无效 UDP 中继端口 \(relayPort)")
                }

                // Standard RFC 1928 practice: if proxy binds wildcard 0.0.0.0 or ::, send UDP packets to proxy's host address
                if boundHost == "0.0.0.0" || boundHost == "::" || boundHost.isEmpty {
                    boundHost = proxy.trimmedHost
                }

                // 4. Open UDP connection to relay endpoint
                let udp = NWConnection(host: NWEndpoint.Host(boundHost), port: nwRelayPort, using: .udp)
                lock.lock()
                self.udpRelay = udp
                lock.unlock()

                try await Self.waitReady(conn: udp, queue: queue, timeout: timeout, stage: "UDP 中继连接 \(boundHost):\(relayPort)")

                // 5. Watch TCP control socket: per RFC 1928, UDP association terminates when TCP closes
                watchTCPControl(conn: tcp)
                return (boundHost, relayPort)
            } catch {
                self.close()
                throw error
            }
        } onCancel: {
            self.close()
        }
    }

    private func watchTCPControl(conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { [weak self] _, _, isComplete, error in
            guard let self else { return }
            self.lock.lock()
            let closedAlready = self.isClosed
            let cb = self.onControlClosed
            if isComplete || error != nil {
                self.onControlClosed = nil
            }
            self.lock.unlock()
            if closedAlready { return }
            if isComplete || error != nil {
                let reason = error?.localizedDescription ?? "SOCKS5 TCP 控制连接已断开"
                // Immediately tear down UDP relay so in-flight IKE/IMS waits abort cleanly
                self.close()
                cb?(reason)
            } else {
                self.watchTCPControl(conn: conn)
            }
        }
    }

    func send(_ payload: Data, completion: @escaping @Sendable (Error?) -> Void) {
        lock.lock()
        let udp = udpRelay
        let dstHost = targetHost
        let dstPort = targetPort
        let closed = isClosed
        lock.unlock()
        guard !closed, let udp else {
            completion(SOCKS5Error.closed)
            return
        }
        do {
            let framed = try Self.wrapUDPDatagram(dstHost: dstHost, dstPort: dstPort, payload: payload)
            udp.send(content: framed, completion: .contentProcessed { err in
                completion(err)
            })
        } catch {
            completion(error)
        }
    }

    func receiveMessage(completion: @escaping @Sendable (Data?, Error?) -> Void) {
        lock.lock()
        let udp = udpRelay
        let closed = isClosed
        lock.unlock()
        guard !closed, let udp else {
            completion(nil, SOCKS5Error.closed)
            return
        }
        udp.receiveMessage { data, _, isComplete, err in
            if let err {
                completion(nil, err)
                return
            }
            guard let data else {
                completion(nil, isComplete ? SOCKS5Error.closed : nil)
                return
            }
            if let unwrapped = Self.unwrapUDPDatagram(data) {
                completion(unwrapped.payload, nil)
            } else {
                // Ignore malformed / fragmented SOCKS5 UDP frames gracefully
                completion(Data(), nil)
            }
        }
    }

    func close() {
        lock.lock()
        isClosed = true
        onControlClosed = nil
        let tcp = tcpControl
        let udp = udpRelay
        tcpControl = nil
        udpRelay = nil
        lock.unlock()
        udp?.cancel()
        tcp?.cancel()
    }

    // MARK: - Connectivity Self-Test

    static func testUDPAssociate(proxy: SOCKS5ProxyConfig, timeout: Double = 6.0) async -> (ok: Bool, summary: String) {
        guard proxy.isValid else {
            return (false, "请先填写有效的 SOCKS5 代理地址与端口")
        }
        let client = SOCKS5UDPClient()
        let q = DispatchQueue(label: "com.example.simdeck.socks5test")
        let start = Date()
        defer { client.close() }
        do {
            let relay = try await client.connect(
                proxy: proxy,
                targetHost: "1.1.1.1",
                targetPort: 4500,
                queue: q,
                timeout: timeout
            )
            let ms = max(1, Int((Date().timeIntervalSince(start) * 1000).rounded()))
            return (true, "✅ SOCKS5 UDP Associate 成功（Relay \(relay.relayHost):\(relay.relayPort)，耗时 \(ms) ms）")
        } catch {
            return (false, "❌ \(error.localizedDescription)")
        }
    }

    // MARK: - Pure RFC 1928 §7 UDP Framing

    static func wrapUDPDatagram(dstHost: String, dstPort: UInt16, payload: Data) throws -> Data {
        let host = dstHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw SOCKS5Error.unsupportedAddress(dstHost)
        }
        var out = Data([0x00, 0x00, 0x00]) // RSV(2) + FRAG(0)

        var addr4 = in_addr()
        var addr6 = in6_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            out.append(0x01)
            withUnsafeBytes(of: &addr4) { out.append(contentsOf: $0) }
        } else if inet_pton(AF_INET6, host, &addr6) == 1 {
            out.append(0x04)
            withUnsafeBytes(of: &addr6) { out.append(contentsOf: $0) }
        } else {
            let dom = Data(host.utf8)
            guard !dom.isEmpty && dom.count <= 255 else {
                throw SOCKS5Error.unsupportedAddress(dstHost)
            }
            out.append(0x03)
            out.append(UInt8(dom.count))
            out.append(dom)
        }

        out.append(UInt8((dstPort >> 8) & 0xFF))
        out.append(UInt8(dstPort & 0xFF))
        out.append(payload)
        return out
    }

    static func unwrapUDPDatagram(_ packet: Data) -> (srcHost: String, srcPort: UInt16, payload: Data)? {
        guard packet.count >= 10 else { return nil }
        guard packet[0] == 0x00, packet[1] == 0x00, packet[2] == 0x00 else { return nil }
        let atyp = packet[3]
        var idx = 4
        let host: String
        switch atyp {
        case 0x01:
            guard packet.count >= idx + 4 + 2 else { return nil }
            host = packet.subdata(in: idx..<(idx + 4)).map { String($0) }.joined(separator: ".")
            idx += 4
        case 0x04:
            guard packet.count >= idx + 16 + 2 else { return nil }
            host = formatIPv6(packet.subdata(in: idx..<(idx + 16)))
            idx += 16
        case 0x03:
            guard packet.count >= idx + 1 else { return nil }
            let len = Int(packet[idx])
            idx += 1
            guard packet.count >= idx + len + 2 else { return nil }
            host = String(data: packet.subdata(in: idx..<(idx + len)), encoding: .utf8) ?? ""
            idx += len
        default:
            return nil
        }
        let port = (UInt16(packet[idx]) << 8) | UInt16(packet[idx + 1])
        idx += 2
        let payload = idx < packet.count ? packet.subdata(in: idx..<packet.count) : Data()
        return (host, port, payload)
    }

    private static func formatIPv6(_ bytes: Data) -> String {
        guard bytes.count == 16 else { return "" }
        var addr = in6_addr()
        _ = withUnsafeMutableBytes(of: &addr) { dst in
            bytes.copyBytes(to: dst)
        }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        if inet_ntop(AF_INET6, &addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
            return String(cString: buf)
        }
        return ""
    }

    // MARK: - Async NWConnection Helpers

    private static func waitReady(conn: NWConnection, queue: DispatchQueue, timeout: Double, stage: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var done = false
            @Sendable func finish(_ res: Result<Void, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                conn.stateUpdateHandler = nil
                cont.resume(with: res)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(SOCKS5Error.timeout(stage)))
            }
            conn.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(e))
                // Do NOT abort on .waiting: iOS pauses LAN connections in .waiting during Local Network permission prompt
                case .waiting: break
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            conn.start(queue: queue)
        }
    }

    private static func tcpSend(conn: NWConnection, data: Data, queue: DispatchQueue, timeout: Double, stage: String) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var done = false
            @Sendable func finish(_ res: Result<Void, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: res)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(SOCKS5Error.timeout(stage)))
            }
            conn.send(content: data, completion: .contentProcessed { err in
                if let err { finish(.failure(err)) }
                else { finish(.success(())) }
            })
        }
    }

    private static func tcpReadExact(conn: NWConnection, count: Int, queue: DispatchQueue, timeout: Double, stage: String) async throws -> Data {
        guard count > 0 else { return Data() }
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
            let lock = NSLock()
            var done = false
            var accumulated = Data()
            @Sendable func finish(_ res: Result<Data, Error>) {
                lock.lock(); defer { lock.unlock() }
                guard !done else { return }
                done = true
                cont.resume(with: res)
            }
            queue.asyncAfter(deadline: .now() + timeout) {
                finish(.failure(SOCKS5Error.timeout(stage)))
            }
            @Sendable func readMore() {
                lock.lock()
                if done { lock.unlock(); return }
                let remaining = count - accumulated.count
                lock.unlock()
                if remaining <= 0 {
                    lock.lock(); let out = accumulated; lock.unlock()
                    finish(.success(out))
                    return
                }
                conn.receive(minimumIncompleteLength: 1, maximumLength: remaining) { data, _, isComplete, err in
                    if let err { finish(.failure(err)); return }
                    lock.lock()
                    if let data { accumulated.append(data) }
                    let currentLen = accumulated.count
                    let snapshot = accumulated
                    lock.unlock()
                    if currentLen >= count {
                        finish(.success(snapshot.prefix(count)))
                    } else if isComplete {
                        finish(.failure(SOCKS5Error.protocolError("\(stage) 字节不足 (\(currentLen)/\(count))")))
                    } else {
                        readMore()
                    }
                }
            }
            readMore()
        }
    }
}
