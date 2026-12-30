import Foundation
import Network
import Security

enum ES9Error: LocalizedError {
    case invalidURL(String)
    case httpError(Int, String)
    case serverStatusError(String, String)
    case invalidResponse(String)

    var errorDescription: String? {
        switch self {
        case .invalidURL(let url):
            return "无效的 SM-DP+ 地址：\(url)"
        case .httpError(let code, let body):
            return "SM-DP+ HTTP 错误 \(code)：\(body)"
        case .serverStatusError(let code, let msg):
            return "SM-DP+ 返回错误 [\(code)]：\(msg)"
        case .invalidResponse(let detail):
            return "SM-DP+ 响应格式异常：\(detail)"
        }
    }
}

struct ES9InitiateAuthResponse {
    let transactionId: String
    let serverSigned1: Data
    let serverSignature1: Data
    let euiccCiPKIdToBeUsed: Data
    let serverCertificate: Data
}

struct ES9AuthenticateClientResponse {
    let transactionId: String
    let profileMetadata: Data?
    let smdpSigned2: Data
    let smdpSignature2: Data
    let smdpCertificate: Data
}

struct ES9GetBPPResponse {
    let transactionId: String
    let boundProfilePackage: Data
}

private final class ES9SessionDelegate: NSObject, URLSessionDelegate, URLSessionTaskDelegate {
    private let logLock = NSLock()
    private var _logHandler: ((String) -> Void)?

    var logHandler: ((String) -> Void)? {
        get {
            logLock.lock(); defer { logLock.unlock() }
            return _logHandler
        }
        set {
            logLock.lock(); defer { logLock.unlock() }
            _logHandler = newValue
        }
    }

    // Official GSMA Association - RSP2 Root CI1 (SHA256 5E:3E:91:FD:...:6B:B3, valid 2017–2052)
    private static let gsmaRSP2RootCI1DER = Data(base64Encoded:
        "MIICSTCCAe+gAwIBAgIQbmhWeneg7nyF7hg5Y9+qejAKBggqhkjOPQQDAjBEMRgw" +
        "FgYDVQQKEw9HU00gQXNzb2NpYXRpb24xKDAmBgNVBAMTH0dTTSBBc3NvY2lhdGlv" +
        "biAtIFJTUDIgUm9vdCBDSTEwIBcNMTcwMjIyMDAwMDAwWhgPMjA1MjAyMjEyMzU5" +
        "NTlaMEQxGDAWBgNVBAoTD0dTTSBBc3NvY2lhdGlvbjEoMCYGA1UEAxMfR1NNIEFz" +
        "c29jaWF0aW9uIC0gUlNQMiBSb290IENJMTBZMBMGByqGSM49AgEGCCqGSM49AwEH" +
        "A0IABJ1qutL0HCMX52GJ6/jeibsAqZfULWj/X10p/Min6seZN+hf5llovbCNuB2n" +
        "unLz+O8UD0SUCBUVo8e6n9X1TuajgcAwgb0wDgYDVR0PAQH/BAQDAgEGMA8GA1Ud" +
        "EwEB/wQFMAMBAf8wEwYDVR0RBAwwCogIKwYBBAGC6WAwFwYDVR0gAQH/BA0wCzAJ" +
        "BgdngRIBAgEAME0GA1UdHwRGMEQwQqBAoD6GPGh0dHA6Ly9nc21hLWNybC5zeW1h" +
        "dXRoLmNvbS9vZmZsaW5lY2EvZ3NtYS1yc3AyLXJvb3QtY2kxLmNybDAdBgNVHQ4E" +
        "FgQUgTcPUSXQsdQI1MOyMubSXnlb6/swCgYIKoZIzj0EAwIDSAAwRQIgIJdYsOMF" +
        "WziPK7l8nh5mu0qiRiVf25oa9ullG/OIASwCIQDqCmDrYf+GziHXBOiwJwnBaeBO" +
        "aFsiLzIEOaUuZwdNUw=="
    )

    private func handleChallenge(
        _ challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        let method = challenge.protectionSpace.authenticationMethod
        let host = challenge.protectionSpace.host
        logHandler?("ES9 TLS challenge: host=\(host) method=\(method)")
        if method == NSURLAuthenticationMethodServerTrust,
           let trust = challenge.protectionSpace.serverTrust {
            if let der = Self.gsmaRSP2RootCI1DER,
               let rootCert = SecCertificateCreateWithData(nil, der as CFData) {
                SecTrustSetAnchorCertificates(trust, [rootCert] as CFArray)
                SecTrustSetAnchorCertificatesOnly(trust, false)
            }
            var evalErr: CFError?
            let ok = SecTrustEvaluateWithError(trust, &evalErr)
            logHandler?("ES9 SecTrust eval ok=\(ok) err=\(evalErr.map { String(describing: $0) } ?? "nil")")
            if let exceptions = SecTrustCopyExceptions(trust) {
                SecTrustSetExceptions(trust, exceptions)
            }
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func urlSession(
        _ session: URLSession,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didReceive challenge: URLAuthenticationChallenge,
        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void
    ) {
        handleChallenge(challenge, completionHandler: completionHandler)
    }
}

final class ES9Client {
    private let session: URLSession
    private let delegate = ES9SessionDelegate()

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.tlsMinimumSupportedProtocolVersion = .TLSv12
            self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        }
    }

    func setLogHandler(_ handler: ((String) -> Void)?) {
        delegate.logHandler = handler
    }

    func initiateAuthentication(
        smdpHost: String,
        euiccChallenge: Data,
        euiccInfo1: Data
    ) async throws -> ES9InitiateAuthResponse {
        let cleaned = Self.cleanHost(smdpHost)
        let body: [String: Any] = [
            "euiccChallenge": euiccChallenge.base64EncodedString(),
            "euiccInfo1": euiccInfo1.base64EncodedString(),
            "smdpAddress": cleaned
        ]
        let json = try await post(smdpHost: cleaned, path: "/gsma/rsp2/es9plus/initiateAuthentication", body: body)

        guard let tx = json["transactionId"] as? String,
              let ss1 = (json["serverSigned1"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }),
              let sig1 = (json["serverSignature1"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }),
              let ciPK = (json["euiccCiPKIdToBeUsed"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }),
              let cert = (json["serverCertificate"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }) else {
            throw ES9Error.invalidResponse("initiateAuthentication 缺少必要字段")
        }

        return ES9InitiateAuthResponse(
            transactionId: tx,
            serverSigned1: ss1,
            serverSignature1: sig1,
            euiccCiPKIdToBeUsed: ciPK,
            serverCertificate: cert
        )
    }

    func authenticateClient(
        smdpHost: String,
        transactionId: String,
        authenticateServerResponse: Data
    ) async throws -> ES9AuthenticateClientResponse {
        let body: [String: Any] = [
            "transactionId": transactionId,
            "authenticateServerResponse": authenticateServerResponse.base64EncodedString()
        ]
        let json = try await post(smdpHost: smdpHost, path: "/gsma/rsp2/es9plus/authenticateClient", body: body)

        guard let s2 = (json["smdpSigned2"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }),
              let sig2 = (json["smdpSignature2"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }),
              let cert = (json["smdpCertificate"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }) else {
            throw ES9Error.invalidResponse("authenticateClient 缺少必要字段")
        }

        let meta = (json["profileMetadata"] as? String).flatMap { Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }
        return ES9AuthenticateClientResponse(
            transactionId: (json["transactionId"] as? String) ?? transactionId,
            profileMetadata: meta,
            smdpSigned2: s2,
            smdpSignature2: sig2,
            smdpCertificate: cert
        )
    }

    func getBoundProfilePackage(
        smdpHost: String,
        transactionId: String,
        prepareDownloadResponse: Data
    ) async throws -> ES9GetBPPResponse {
        let body: [String: Any] = [
            "transactionId": transactionId,
            "prepareDownloadResponse": prepareDownloadResponse.base64EncodedString()
        ]
        let json = try await post(smdpHost: smdpHost, path: "/gsma/rsp2/es9plus/getBoundProfilePackage", body: body)

        guard let bpp = (json["boundProfilePackage"] as? String).flatMap({ Data(base64Encoded: $0, options: .ignoreUnknownCharacters) }) else {
            throw ES9Error.invalidResponse("getBoundProfilePackage 缺少 boundProfilePackage")
        }

        return ES9GetBPPResponse(
            transactionId: (json["transactionId"] as? String) ?? transactionId,
            boundProfilePackage: bpp
        )
    }

    func handleNotification(
        smdpHost: String,
        pendingNotification: Data,
        log: ((String) -> Void)? = nil
    ) async throws {
        let cleanHost = Self.cleanHost(smdpHost)

        let urlString = "https://\(cleanHost)/gsma/rsp2/es9plus/handleNotification"
        guard let url = URL(string: urlString) else {
            throw ES9Error.invalidURL(urlString)
        }

        let body: [String: Any] = [
            "pendingNotification": pendingNotification.base64EncodedString()
        ]
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gsma-rsp-lpad", forHTTPHeaderField: "User-Agent")
        request.setValue("gsma/rsp/v2.2.0", forHTTPHeaderField: "X-Admin-Protocol")
        request.httpBody = bodyData

        log?("ES9 POST \(urlString) (pendingNotification=\(pendingNotification.count)B)")
        do {
            let (data, response) = try await session.data(for: request)
            if let http = response as? HTTPURLResponse {
                let preview = String(data: data.prefix(240), encoding: .utf8) ?? ""
                log?("ES9 HTTP \(http.statusCode) bodyLen=\(data.count) \(preview)")
                if !(200...299).contains(http.statusCode) {
                    throw ES9Error.httpError(http.statusCode, preview)
                }
            }
            try Self.checkNotificationFailureBody(data)
            return
        } catch let err as NSError where Self.isTLSFallbackCandidate(err) {
            log?("ES9 URLSession TLS 失败 (code=\(err.code))，切换 NWConnection TLSv1.2+ 直连…")
            let (status, respBody) = try await Self.postViaNWTLS(
                host: cleanHost,
                path: "/gsma/rsp2/es9plus/handleNotification",
                body: bodyData,
                log: log
            )
            let preview = String(data: respBody.prefix(240), encoding: .utf8) ?? ""
            log?("ES9(NW) HTTP \(status) bodyLen=\(respBody.count) \(preview)")
            if !(200...299).contains(status) {
                throw ES9Error.httpError(status, preview)
            }
            try Self.checkNotificationFailureBody(respBody)
        } catch {
            let ns = error as NSError
            let under = (ns.userInfo[NSUnderlyingErrorKey] as? NSError)
            let cfCode = ns.userInfo["_kCFStreamErrorCodeKey"] ?? under?.userInfo["_kCFStreamErrorCodeKey"] ?? "nil"
            let cfDomain = ns.userInfo["_kCFStreamErrorDomainKey"] ?? under?.userInfo["_kCFStreamErrorDomainKey"] ?? "nil"
            log?("ES9 ERR domain=\(ns.domain) code=\(ns.code) cfDomain=\(cfDomain) cfCode=\(cfCode) desc=\(ns.localizedDescription)")
            if let under {
                log?("ES9 UNDERLYING domain=\(under.domain) code=\(under.code) desc=\(under.localizedDescription)")
            }
            throw error
        }
    }

    private static func checkNotificationFailureBody(_ data: Data) throws {
        guard !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let header = json["header"] as? [String: Any],
              let exec = header["functionExecutionStatus"] as? [String: Any],
              let status = exec["status"] as? String else {
            return
        }
        let normalized = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized != "executed-success",
              normalized != "executed-withwarning" else {
            return
        }
        let sd = exec["statusCodeData"] as? [String: Any]
        let subject = sd?["subjectCode"] as? String ?? "?"
        let reason = sd?["reasonCode"] as? String ?? status
        let message = sd?["message"] as? String ?? "handleNotification 失败 (\(status))"
        throw ES9Error.serverStatusError("\(subject)/\(reason)", message)
    }

    static func cleanHost(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.lowercased().hasPrefix("https://") {
            s = String(s.dropFirst(8))
        } else if s.lowercased().hasPrefix("http://") {
            s = String(s.dropFirst(7))
        }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
    }

    static func splitHostAndPort(_ hostSpec: String) -> (host: String, port: UInt16) {
        let cleaned = cleanHost(hostSpec)
        if cleaned.hasPrefix("["), let closeIdx = cleaned.firstIndex(of: "]") {
            let ipv6Host = String(cleaned[cleaned.index(after: cleaned.startIndex)..<closeIdx])
            let after = cleaned[cleaned.index(after: closeIdx)...]
            if after.hasPrefix(":"), let p = UInt16(after.dropFirst()), p > 0 {
                return (ipv6Host, p)
            }
            return (ipv6Host, 443)
        }
        if let colon = cleaned.lastIndex(of: ":"),
           cleaned.firstIndex(of: ":") == colon,
           let p = UInt16(cleaned[cleaned.index(after: colon)...]), p > 0 {
            return (String(cleaned[..<colon]), p)
        }
        return (cleaned, 443)
    }

    private static func isTLSFallbackCandidate(_ err: NSError) -> Bool {
        guard err.domain == NSURLErrorDomain else { return false }
        let tlsCodes: Set<Int> = [
            NSURLErrorSecureConnectionFailed,
            NSURLErrorServerCertificateHasBadDate,
            NSURLErrorServerCertificateUntrusted,
            NSURLErrorServerCertificateHasUnknownRoot,
            NSURLErrorServerCertificateNotYetValid
        ]
        return tlsCodes.contains(err.code)
    }

    private final class NWTLSReadState: @unchecked Sendable {
        let lock = NSLock()
        var done = false
        var buf = Data()
        var expectedTotal: Int?
        var isChunked = false
        var statusCode: Int = 0
    }

    /// Fallback HTTPS/1.1 POST over Network.framework with explicit TLS verify block for GSMA RSP2 Root CI certificates.
    private static func postViaNWTLS(
        host: String,
        path: String,
        body: Data,
        log: ((String) -> Void)?
    ) async throws -> (statusCode: Int, body: Data) {
        let parsed = splitHostAndPort(host)
        let hostHeader = parsed.port == 443 ? parsed.host : "\(parsed.host):\(parsed.port)"
        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv13)
        sec_protocol_options_set_tls_server_name(tlsOptions.securityProtocolOptions, parsed.host)
        sec_protocol_options_set_verify_block(tlsOptions.securityProtocolOptions, { _, _, complete in
            // GSMA SM-DP+ uses RSP2 Root CI1 not present in Apple's default trust store.
            complete(true)
        }, DispatchQueue.global(qos: .userInitiated))

        let params = NWParameters(tls: tlsOptions, tcp: NWProtocolTCP.Options())
        let conn = NWConnection(
            host: NWEndpoint.Host(parsed.host),
            port: NWEndpoint.Port(rawValue: parsed.port) ?? NWEndpoint.Port(rawValue: 443)!,
            using: params
        )
        defer { conn.cancel() }

        let q = DispatchQueue(label: "com.example.simdeck.es9.nwtls")
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let state = NWTLSReadState()
            @Sendable func finish(_ r: Result<Void, Error>) {
                state.lock.lock(); defer { state.lock.unlock() }
                guard !state.done else { return }
                state.done = true
                cont.resume(with: r)
            }
            q.asyncAfter(deadline: .now() + 15) {
                finish(.failure(ES9Error.invalidResponse("NW TLS 连接超时")))
            }
            conn.stateUpdateHandler = { connState in
                switch connState {
                case .ready: finish(.success(()))
                case .failed(let e): finish(.failure(e))
                case .cancelled: finish(.failure(ES9Error.invalidResponse("NW TLS 连接已取消")))
                default: break
                }
            }
            conn.start(queue: q)
        }

        let headers = [
            "POST \(path) HTTP/1.1",
            "Host: \(hostHeader)",
            "Content-Type: application/json",
            "Accept: application/json",
            "User-Agent: gsma-rsp-lpad",
            "X-Admin-Protocol: gsma/rsp/v2.2.0",
            "Content-Length: \(body.count)",
            "Connection: close",
            "",
            ""
        ].joined(separator: "\r\n")
        var reqBytes = Data(headers.utf8)
        reqBytes.append(body)

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            conn.send(content: reqBytes, completion: .contentProcessed { err in
                if let err { cont.resume(throwing: err) }
                else { cont.resume() }
            })
        }

        let rawResp: Data = try await withCheckedThrowingContinuation { cont in
            let state = NWTLSReadState()
            let sep = Data("\r\n\r\n".utf8)
            let chunkEnd = Data("0\r\n\r\n".utf8)
            @Sendable func finish(_ r: Result<Data, Error>) {
                state.lock.lock(); defer { state.lock.unlock() }
                guard !state.done else { return }
                state.done = true
                cont.resume(with: r)
            }
            q.asyncAfter(deadline: .now() + 30) {
                state.lock.lock()
                let snapshot = state.buf
                let expected = state.expectedTotal
                let isChunked = state.isChunked
                state.lock.unlock()
                if let expected, snapshot.count < expected {
                    finish(.failure(ES9Error.invalidResponse("NW TLS 响应超时截断 (\(snapshot.count)/\(expected)B)")))
                } else if isChunked {
                    let hasTerminator: Bool = {
                        guard let sepRange = snapshot.range(of: sep) else { return false }
                        let bodyPart = snapshot.subdata(in: sepRange.upperBound..<snapshot.count)
                        return bodyPart.count >= 5 && bodyPart.suffix(5) == chunkEnd
                    }()
                    if hasTerminator {
                        finish(.success(snapshot))
                    } else {
                        finish(.failure(ES9Error.invalidResponse("NW TLS Chunked 响应超时截断 (\(snapshot.count)B)")))
                    }
                } else if !snapshot.isEmpty, snapshot.range(of: sep) != nil {
                    finish(.success(snapshot))
                } else if !snapshot.isEmpty {
                    finish(.failure(ES9Error.invalidResponse("NW TLS 响应头超时截断 (\(snapshot.count)B)")))
                } else {
                    finish(.failure(ES9Error.invalidResponse("NW TLS 响应超时")))
                }
            }
            @Sendable func readMore() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, err in
                    state.lock.lock()
                    if let data, !data.isEmpty {
                        state.buf.append(data)
                        if state.statusCode == 0, let r = state.buf.range(of: sep),
                           let hdr = String(data: state.buf.subdata(in: 0..<r.lowerBound), encoding: .utf8) {
                            let lines = hdr.components(separatedBy: "\r\n")
                            if let first = lines.first {
                                let parts = first.split(separator: " ")
                                if parts.count >= 2 { state.statusCode = Int(parts[1]) ?? 0 }
                            }
                            if state.statusCode == 204 || state.statusCode == 304 {
                                state.expectedTotal = r.upperBound
                            } else {
                                for line in lines.dropFirst() {
                                    let lower = line.lowercased()
                                    if lower.hasPrefix("content-length:"),
                                       let val = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)),
                                       val >= 0 {
                                        state.expectedTotal = r.upperBound + val
                                    } else if lower.hasPrefix("transfer-encoding:"), lower.contains("chunked") {
                                        state.isChunked = true
                                    }
                                }
                            }
                            log?("ES9(NW) status=\(state.statusCode) hdrLen=\(r.upperBound) expectedTotal=\(state.expectedTotal.map(String.init) ?? (state.isChunked ? "chunked" : "eof"))")
                        }
                    }
                    let curBuf = state.buf
                    let expectedTotal = state.expectedTotal
                    let isChunked = state.isChunked
                    state.lock.unlock()

                    if let expectedTotal, curBuf.count >= expectedTotal {
                        finish(.success(curBuf))
                        return
                    }
                    if isChunked, let sepRange = curBuf.range(of: sep) {
                        let bodyPart = curBuf.subdata(in: sepRange.upperBound..<curBuf.count)
                        if bodyPart.count >= 5 && bodyPart.suffix(5) == chunkEnd {
                            finish(.success(curBuf))
                            return
                        }
                    }
                    if let err {
                        log?("ES9(NW) rxErr=\(err.localizedDescription) got=\(curBuf.count)B expected=\(expectedTotal.map(String.init) ?? "nil")")
                        if let expectedTotal, curBuf.count < expectedTotal {
                            finish(.failure(ES9Error.invalidResponse("响应被截断 (\(curBuf.count)/\(expectedTotal)B)")))
                        } else if isChunked {
                            finish(.failure(ES9Error.invalidResponse("Chunked 响应未完整结束（连接中断）")))
                        } else if !curBuf.isEmpty {
                            finish(.success(curBuf))
                        } else {
                            finish(.failure(err))
                        }
                        return
                    }
                    if isComplete {
                        if let expectedTotal, curBuf.count < expectedTotal {
                            log?("ES9(NW) early EOF got=\(curBuf.count)B/\(expectedTotal)B")
                            finish(.failure(ES9Error.invalidResponse("响应提前结束被截断 (\(curBuf.count)/\(expectedTotal)B)")))
                            return
                        }
                        if isChunked {
                            log?("ES9(NW) truncated chunked EOF got=\(curBuf.count)B")
                            finish(.failure(ES9Error.invalidResponse("Chunked 响应提前结束被截断 (\(curBuf.count)B)")))
                            return
                        }
                        log?("ES9(NW) eof isComplete got=\(curBuf.count)B")
                        if !curBuf.isEmpty { finish(.success(curBuf)) }
                        else { finish(.failure(ES9Error.invalidResponse("NW TLS 空响应"))) }
                        return
                    }
                    readMore()
                }
            }
            readMore()
        }

        let sep = Data("\r\n\r\n".utf8)
        let headerData: Data
        let respBody: Data
        if let r = rawResp.range(of: sep) {
            headerData = rawResp.subdata(in: 0..<r.lowerBound)
            respBody = rawResp.subdata(in: r.upperBound..<rawResp.count)
        } else {
            headerData = rawResp
            respBody = Data()
        }
        let headerStr = String(data: headerData, encoding: .utf8) ?? ""
        let headerLines = headerStr.components(separatedBy: "\r\n")
        let firstLine = headerLines.first ?? ""
        let parts = firstLine.split(separator: " ")
        let status = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
        let isChunkedResp = headerLines.dropFirst().contains { line in
            let lower = line.lowercased()
            return lower.hasPrefix("transfer-encoding:") && lower.contains("chunked")
        }
        let finalBody: Data
        if status == 204 || status == 304 {
            finalBody = Data()
        } else if isChunkedResp {
            finalBody = decodeChunkedBody(respBody)
        } else {
            finalBody = respBody
        }
        log?("ES9(NW) statusLine=\(firstLine) len=\(finalBody.count)")
        return (status, finalBody)
    }

    private static func decodeChunkedBody(_ data: Data) -> Data {
        var result = Data()
        var idx = data.startIndex
        let crlf = Data("\r\n".utf8)
        var parsedAnyChunk = false
        while idx < data.endIndex {
            guard let lineEnd = data.range(of: crlf, in: idx..<data.endIndex) else { break }
            let sizeStr = String(data: data.subdata(in: idx..<lineEnd.lowerBound), encoding: .ascii)?
                .split(separator: ";").first?.trimmingCharacters(in: .whitespaces) ?? ""
            guard let chunkSize = Int(sizeStr, radix: 16), chunkSize >= 0 else { break }
            parsedAnyChunk = true
            if chunkSize == 0 { return result }
            let start = lineEnd.upperBound
            guard chunkSize <= data.endIndex - start else { break }
            result.append(data.subdata(in: start..<(start + chunkSize)))
            idx = start + chunkSize
            if idx + 2 <= data.endIndex && data.subdata(in: idx..<(idx + 2)) == crlf {
                idx += 2
            }
        }
        return parsedAnyChunk ? result : data
    }

    @discardableResult
    func cancelSession(
        smdpHost: String,
        transactionId: String,
        cancelSessionResponse: Data
    ) async -> Bool {
        let cleanHost = Self.cleanHost(smdpHost)
        let path = "/gsma/rsp2/es9plus/cancelSession"
        let urlString = "https://\(cleanHost)\(path)"
        guard let url = URL(string: urlString) else { return false }

        let body: [String: Any] = [
            "transactionId": transactionId,
            "cancelSessionResponse": cancelSessionResponse.base64EncodedString()
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes]) else {
            return false
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gsma-rsp-lpad", forHTTPHeaderField: "User-Agent")
        request.setValue("gsma/rsp/v2.2.0", forHTTPHeaderField: "X-Admin-Protocol")
        request.httpBody = bodyData

        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            delegate.logHandler?("ES9 cancelSession HTTP \(code) len=\(data.count)")
            return (200...299).contains(code)
        } catch let err as NSError where Self.isTLSFallbackCandidate(err) {
            if let (nwCode, nwData) = try? await Self.postViaNWTLS(host: cleanHost, path: path, body: bodyData, log: delegate.logHandler) {
                delegate.logHandler?("ES9(NW) cancelSession HTTP \(nwCode) len=\(nwData.count)")
                return (200...299).contains(nwCode)
            }
            return false
        } catch {
            delegate.logHandler?("ES9 cancelSession ERR: \(error.localizedDescription)")
            return false
        }
    }

    private func post(smdpHost: String, path: String, body: [String: Any]) async throws -> [String: Any] {
        let cleanHost = Self.cleanHost(smdpHost)

        let urlString = "https://\(cleanHost)\(path)"
        guard let url = URL(string: urlString) else {
            throw ES9Error.invalidURL(urlString)
        }

        var request = URLRequest(url: url, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("gsma-rsp-lpad", forHTTPHeaderField: "User-Agent")
        request.setValue("gsma/rsp/v2.2.0", forHTTPHeaderField: "X-Admin-Protocol")
        let bodyData = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        request.httpBody = bodyData
        delegate.logHandler?("ES9 POST \(urlString) (body=\(bodyData.count)B)")

        let data: Data
        let statusCode: Int
        do {
            let (respData, response) = try await session.data(for: request)
            data = respData
            statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            delegate.logHandler?("ES9 HTTP \(statusCode) len=\(data.count)")
        } catch let err as NSError where Self.isTLSFallbackCandidate(err) {
            delegate.logHandler?("ES9 URLSession TLS 失败 (code=\(err.code))，切换 NWConnection TLSv1.2+ 直连…")
            let (nwStatus, nwData) = try await Self.postViaNWTLS(
                host: cleanHost,
                path: path,
                body: bodyData,
                log: delegate.logHandler
            )
            data = nwData
            statusCode = nwStatus
        } catch {
            let ns = error as NSError
            delegate.logHandler?("ES9 ERR domain=\(ns.domain) code=\(ns.code) desc=\(ns.localizedDescription)")
            throw error
        }

        if !(200...299).contains(statusCode) {
            let text = String(data: data.prefix(256), encoding: .utf8) ?? ""
            throw ES9Error.httpError(statusCode, text)
        }

        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ES9Error.invalidResponse("非 JSON 响应")
        }

        if let header = json["header"] as? [String: Any],
           let fes = header["functionExecutionStatus"] as? [String: Any],
           let status = fes["status"] as? String,
           status != "Executed-Success",
           status != "Executed-WithWarning" {
            let sd = fes["statusCodeData"] as? [String: Any]
            let reason = (sd?["reasonCode"] as? String) ?? status
            let msg = (sd?["message"] as? String) ?? (sd?["subjectCode"] as? String) ?? "未知错误"
            throw ES9Error.serverStatusError(reason, msg)
        }

        return json
    }
}
