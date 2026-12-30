import Foundation
import CryptoKit

enum ACMEClientError: LocalizedError {
    case invalidInput(String)
    case cloudflareError(String)
    case acmeError(String)
    case timeout(String)

    var errorDescription: String? {
        switch self {
        case .invalidInput(let m): return m
        case .cloudflareError(let m): return "Cloudflare API 异常：\(m)"
        case .acmeError(let m): return "Let's Encrypt ACME 异常：\(m)"
        case .timeout(let m): return "等待超时：\(m)"
        }
    }
}

/// Pure-Swift RFC 8555 ACME v2 (Let's Encrypt) + Cloudflare DNS-01 automated certificate issuer.
/// Issues trusted browser green-lock HTTPS certificates for LAN domains without opening any public ports.
@MainActor
final class CloudflareACMEClient: ObservableObject {
    static let shared = CloudflareACMEClient()

    @Published var domain: String {
        didSet { UserDefaults.standard.set(domain, forKey: Keys.domain) }
    }
    @Published var apiToken: String {
        didSet { saveToken(apiToken) }
    }
    @Published var useStaging: Bool {
        didSet { UserDefaults.standard.set(useStaging, forKey: Keys.staging) }
    }
    @Published var autoRenewEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoRenewEnabled, forKey: Keys.autoRenew)
            if autoRenewEnabled {
                startAutoRenewMonitorIfNeeded()
            } else {
                autoRenewTask?.cancel()
                autoRenewTask = nil
                autoRenewTaskID = nil
            }
        }
    }
    @Published private(set) var isWorking = false
    @Published private(set) var logs: [String] = []
    @Published private(set) var lastStatus: String = ""
    @Published private(set) var lastAutoRenewSummary: String = ""

    private let keychain = KeychainStore(service: "com.example.simdeck.cfacme")
    private var autoRenewTask: Task<Void, Never>?
    private var autoRenewTaskID: UUID?

    private enum Keys {
        static let domain = "simdeck.cfacme.domain.v1"
        static let staging = "simdeck.cfacme.staging.v1"
        static let autoRenew = "simdeck.cfacme.auto_renew.v1"
        static let lastAutoRenewAttempt = "simdeck.cfacme.last_auto_attempt.v1"
        static let lastAutoRenewSummary = "simdeck.cfacme.last_auto_summary.v1"
        static let cfToken = "cloudflare.api.token.v1"
        static let acctKeyProd = "acme.account.key.prod.v1"
        static let acctKeyStaging = "acme.account.key.staging.v1"
    }

    private init() {
        domain = UserDefaults.standard.string(forKey: Keys.domain) ?? ""
        useStaging = UserDefaults.standard.bool(forKey: Keys.staging)
        autoRenewEnabled = UserDefaults.standard.bool(forKey: Keys.autoRenew)
        lastAutoRenewSummary = UserDefaults.standard.string(forKey: Keys.lastAutoRenewSummary) ?? ""
        apiToken = keychain.get(for: Keys.cfToken) ?? ""
    }

    /// Starts a lightweight 6-hour background check when `autoRenewEnabled` is turned on.
    func startAutoRenewMonitorIfNeeded() {
        guard autoRenewEnabled, autoRenewTask == nil else { return }
        let taskID = UUID()
        autoRenewTaskID = taskID
        autoRenewTask = Task { [weak self] in
            defer {
                if let self, self.autoRenewTaskID == taskID {
                    self.autoRenewTask = nil
                    self.autoRenewTaskID = nil
                }
            }
            // Short boot delay so network & Keychain settle
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            while !Task.isCancelled {
                guard let self, self.autoRenewEnabled, self.autoRenewTaskID == taskID else { break }
                await self.checkAndAutoRenewIfNeeded()
                try? await Task.sleep(nanoseconds: 6 * 3600 * 1_000_000_000)
            }
        }
    }

    /// Automatically renews the Let's Encrypt certificate when within 25 days of expiry (12h retry cooldown).
    func checkAndAutoRenewIfNeeded() async {
        guard autoRenewEnabled, !isWorking, !useStaging else { return }
        let tls = LocalTLSManager.shared
        guard tls.mode == .cloudflareACME, tls.hasProductionACMECert, tls.acmeNeedsRenewalSoon else { return }
        let targetDomain = (!tls.acmeDomain.isEmpty ? tls.acmeDomain : domain).trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !targetDomain.isEmpty, !cleanToken.isEmpty else { return }

        let now = Date().timeIntervalSince1970
        let lastAttempt = UserDefaults.standard.double(forKey: Keys.lastAutoRenewAttempt)
        guard now - lastAttempt >= 12 * 3600 else { return }
        UserDefaults.standard.set(now, forKey: Keys.lastAutoRenewAttempt)

        let ok = await issueCertificate(domainOverride: targetDomain, forceProduction: true)
        let stamp = Date().formatted(date: .abbreviated, time: .shortened)
        if ok {
            LocalGatewayServer.shared.restartIfRunning()
            lastAutoRenewSummary = "✅ 自动续签成功（\(stamp)）"
        } else {
            lastAutoRenewSummary = "⚠️ 自动续签失败（\(stamp)），12 小时后重试"
        }
        UserDefaults.standard.set(lastAutoRenewSummary, forKey: Keys.lastAutoRenewSummary)
    }

    private func saveToken(_ val: String) {
        let trimmed = val.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            keychain.delete(for: Keys.cfToken)
        } else {
            keychain.set(trimmed, for: Keys.cfToken)
        }
    }

    private func log(_ msg: String) {
        let fmt = DateFormatter()
        fmt.dateFormat = "HH:mm:ss"
        logs.append("[\(fmt.string(from: Date()))] \(msg)")
        lastStatus = msg
    }

    /// Optional helper: upserts a DNS-only (grey cloud) A record pointing `domain` to the iPad's current LAN IPv4.
    func syncARecordToLANIP(_ lanIP: String) async {
        guard !isWorking else {
            lastStatus = "当前正在执行证书/DNS 任务，请稍候"
            return
        }
        let cleanDomain = domain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDomain.isEmpty, cleanDomain.contains("."), !cleanToken.isEmpty else {
            lastStatus = "请先填写完整域名与 Cloudflare API Token"
            return
        }
        guard LocalGatewayServer.isPrivateNetworkIP(lanIP) else {
            lastStatus = "无效的局域网 IP：\(lanIP)"
            return
        }
        isWorking = true
        defer { isWorking = false }
        logs = []
        do {
            log("1/2 正在查询 Cloudflare Zone (\(cleanDomain))…")
            let zoneID = try await findCloudflareZoneID(for: cleanDomain, token: cleanToken)
            log("2/2 正在写入仅 DNS（灰云）A 记录：\(cleanDomain) → \(lanIP)…")
            try await upsertCloudflareARecord(zoneID: zoneID, name: cleanDomain, ip: lanIP, token: cleanToken)
            log("✅ A 记录已同步：\(cleanDomain) → \(lanIP)（仅 DNS 灰云）")
        } catch {
            log("❌ \(error.localizedDescription)")
        }
    }

    /// Runs the full ACME v2 DNS-01 issuance flow and installs the resulting full-chain certificate in Keychain.
    func issueCertificate(domainOverride: String? = nil, forceProduction: Bool = false) async -> Bool {
        guard !isWorking else { return false }
        let effectiveStaging = forceProduction ? false : useStaging
        let cleanDomain = (domainOverride ?? domain).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanToken = apiToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanDomain.isEmpty, cleanDomain.contains("."), !cleanDomain.hasPrefix("*.") else {
            lastStatus = "请填写具体二级域名（例如 sim.example.com，暂不支持泛域名）"
            return false
        }
        guard !cleanToken.isEmpty else {
            lastStatus = "请先填写具备 Zone:DNS:Edit 权限的 Cloudflare API Token"
            return false
        }

        isWorking = true
        defer { isWorking = false }
        logs = []

        var createdZoneID: String?
        var createdRecordID: String?

        do {
            let directoryURL = effectiveStaging
                ? "https://acme-staging-v02.api.letsencrypt.org/directory"
                : "https://acme-v02.api.letsencrypt.org/directory"
            log("1/9 连接 Let's Encrypt \(effectiveStaging ? "测试环境 (Staging)" : "正式环境")…")
            let dir = try await fetchJSON(urlString: directoryURL)
            guard let newNonceURL = dir["newNonce"] as? String,
                  let newAccountURL = dir["newAccount"] as? String,
                  let newOrderURL = dir["newOrder"] as? String else {
                throw ACMEClientError.acmeError("Directory 缺少关键接口地址")
            }

            let acctKey = try loadOrCreateAccountKey(staging: effectiveStaging)
            var nonce = try await fetchNonce(urlString: newNonceURL)

            log("2/9 注册/加载 ACME 账户…")
            let acctResp = try await acmePost(
                urlString: newAccountURL,
                payloadObj: ["termsOfServiceAgreed": true],
                accountKey: acctKey,
                kid: nil,
                nonce: &nonce,
                newNonceURL: newNonceURL
            )
            guard let kid = acctResp.location, !kid.isEmpty else {
                throw ACMEClientError.acmeError("未返回账户 Location (kid)")
            }

            log("3/9 为 \(cleanDomain) 创建证书订单…")
            let orderResp = try await acmePost(
                urlString: newOrderURL,
                payloadObj: [
                    "identifiers": [["type": "dns", "value": cleanDomain]]
                ],
                accountKey: acctKey,
                kid: kid,
                nonce: &nonce,
                newNonceURL: newNonceURL
            )
            guard let orderURL = orderResp.location,
                  let orderJSON = orderResp.json,
                  let authzList = orderJSON["authorizations"] as? [String],
                  let authzURL = authzList.first,
                  let finalizeURL = orderJSON["finalize"] as? String else {
                throw ACMEClientError.acmeError("订单响应缺少 authorizations/finalize")
            }

            log("4/9 拉取 DNS-01 质询参数…")
            let authzResp = try await acmePostAsGet(urlString: authzURL, accountKey: acctKey, kid: kid, nonce: &nonce, newNonceURL: newNonceURL)
            let authzStatus = authzResp.json?["status"] as? String ?? ""

            if authzStatus != "valid" {
                guard let challenges = authzResp.json?["challenges"] as? [[String: Any]],
                      let dns01 = challenges.first(where: { ($0["type"] as? String) == "dns-01" }),
                      let chalURL = dns01["url"] as? String,
                      let chalToken = dns01["token"] as? String else {
                    throw ACMEClientError.acmeError("未找到 dns-01 质询项")
                }

                let thumbprint = Self.jwkThumbprint(for: acctKey)
                let txtValue = Self.dns01TXTValue(token: chalToken, jwkThumbprint: thumbprint)
                let txtName = "_acme-challenge.\(cleanDomain)"

                log("5/9 通过 Cloudflare API 写入临时 TXT 记录 (\(txtName))…")
                let zoneID = try await findCloudflareZoneID(for: cleanDomain, token: cleanToken)
                createdZoneID = zoneID
                let recID = try await createCloudflareTXTRecord(zoneID: zoneID, name: txtName, value: txtValue, token: cleanToken)
                createdRecordID = recID

                log("6/9 等待 15 秒让 Cloudflare 权威 DNS 生效…")
                try await Task.sleep(nanoseconds: 15_000_000_000)

                log("7/9 通知 Let's Encrypt 校验 DNS-01…")
                _ = try await acmePost(
                    urlString: chalURL,
                    payloadObj: [:],
                    accountKey: acctKey,
                    kid: kid,
                    nonce: &nonce,
                    newNonceURL: newNonceURL
                )

                var valid = false
                for poll in 1...20 {
                    try await Task.sleep(nanoseconds: 3_000_000_000)
                    let check = try await acmePostAsGet(urlString: authzURL, accountKey: acctKey, kid: kid, nonce: &nonce, newNonceURL: newNonceURL)
                    let st = check.json?["status"] as? String ?? ""
                    if st == "valid" {
                        valid = true
                        break
                    }
                    if st == "invalid" {
                        let detail = Self.extractACMEProblem(from: check.json) ?? "DNS-01 验证失败"
                        throw ACMEClientError.acmeError(detail)
                    }
                    if poll % 4 == 0 {
                        log("   仍在等待校验结果 (\(poll * 3)s, status=\(st))…")
                    }
                }
                guard valid else {
                    throw ACMEClientError.timeout("Let's Encrypt 授权校验超时")
                }
            } else {
                log("   该域名授权仍在有效缓存期内，跳过重复 TXT 写入")
            }

            log("8/9 生成本机 ECDSA P-256 密钥与 CSR，提交签发…")
            let csrDER = try LocalTLSManager.shared.prepareNewACMELeafKeyAndCSR(domain: cleanDomain)
            let finResp = try await acmePost(
                urlString: finalizeURL,
                payloadObj: ["csr": Self.base64URL(csrDER)],
                accountKey: acctKey,
                kid: kid,
                nonce: &nonce,
                newNonceURL: newNonceURL
            )

            var certURL = finResp.json?["certificate"] as? String
            if certURL == nil {
                for _ in 1...15 {
                    try await Task.sleep(nanoseconds: 2_000_000_000)
                    let ordCheck = try await acmePostAsGet(urlString: orderURL, accountKey: acctKey, kid: kid, nonce: &nonce, newNonceURL: newNonceURL)
                    if let c = ordCheck.json?["certificate"] as? String {
                        certURL = c
                        break
                    }
                    if (ordCheck.json?["status"] as? String) == "invalid" {
                        throw ACMEClientError.acmeError("订单最终签发失败")
                    }
                }
            }
            guard let finalCertURL = certURL else {
                throw ACMEClientError.timeout("等待证书下载地址超时")
            }

            log("9/9 下载完整 PEM 证书链并安装到 Keychain…")
            let certResp = try await acmePostAsGet(urlString: finalCertURL, accountKey: acctKey, kid: kid, nonce: &nonce, newNonceURL: newNonceURL)
            guard let pem = String(data: certResp.rawData, encoding: .utf8),
                  pem.contains("BEGIN CERTIFICATE") else {
                throw ACMEClientError.acmeError("下载的证书链内容无效")
            }

            try LocalTLSManager.shared.installACMECertificateChain(pem: pem, domain: cleanDomain, isStaging: effectiveStaging)
            if let z = createdZoneID, let r = createdRecordID {
                await deleteCloudflareRecordBestEffort(zoneID: z, recordID: r, token: cleanToken)
                createdRecordID = nil
            }
            log("🎉 成功签发并安装 \(cleanDomain) 的 \(effectiveStaging ? "测试" : "正式绿锁") HTTPS 证书！")
            return true
        } catch {
            LocalTLSManager.shared.discardPendingACMEKey()
            if let z = createdZoneID, let r = createdRecordID {
                await deleteCloudflareRecordBestEffort(zoneID: z, recordID: r, token: cleanToken)
            }
            log("❌ \(error.localizedDescription)")
            return false
        }
    }

    // MARK: - Cloudflare API v4

    private func findCloudflareZoneID(for domain: String, token: String) async throws -> String {
        let labels = domain.split(separator: ".").map(String.init)
        guard labels.count >= 2 else {
            throw ACMEClientError.invalidInput("域名格式无效：\(domain)")
        }
        // Try parent zones from most-specific to 2-label root (e.g. a.b.com -> b.com)
        for startIdx in 0...(labels.count - 2) {
            let candidate = labels[startIdx...].joined(separator: ".")
            guard let encoded = candidate.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://api.cloudflare.com/client/v4/zones?name=\(encoded)&status=active") else {
                continue
            }
            var req = URLRequest(url: url, timeoutInterval: 15)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw ACMEClientError.cloudflareError("HTTP \(code) 无效响应")
            }
            if let ok = json["success"] as? Bool, !ok {
                let msg = ((json["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "HTTP \(code)"
                throw ACMEClientError.cloudflareError(msg)
            }
            if let results = json["result"] as? [[String: Any]],
               let first = results.first,
               let zoneID = first["id"] as? String {
                return zoneID
            }
        }
        throw ACMEClientError.cloudflareError("未找到域名 \(domain) 对应的活跃 Zone，请确认 API Token 具备 Zone:Read 与 DNS:Edit 权限")
    }

    private func createCloudflareTXTRecord(zoneID: String, name: String, value: String, token: String) async throws -> String {
        guard let url = URL(string: "https://api.cloudflare.com/client/v4/zones/\(zoneID)/dns_records") else {
            throw ACMEClientError.cloudflareError("无效 Zone URL")
        }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = [
            "type": "TXT",
            "name": name,
            "content": "\"\(value)\"",
            "ttl": 60
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["success"] as? Bool) == true,
              let result = json["result"] as? [String: Any],
              let recID = result["id"] as? String else {
            let msg = (((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "HTTP \(code)"
            throw ACMEClientError.cloudflareError("创建 TXT 记录失败：\(msg)")
        }
        return recID
    }

    private func upsertCloudflareARecord(zoneID: String, name: String, ip: String, token: String) async throws {
        guard let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let listURL = URL(string: "https://api.cloudflare.com/client/v4/zones/\(zoneID)/dns_records?type=A&name=\(encoded)") else {
            throw ACMEClientError.cloudflareError("无效查询 URL")
        }
        var listReq = URLRequest(url: listURL, timeoutInterval: 15)
        listReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (listData, listResp) = try await URLSession.shared.data(for: listReq)
        let listCode = (listResp as? HTTPURLResponse)?.statusCode ?? 0
        guard let listJSON = try? JSONSerialization.jsonObject(with: listData) as? [String: Any],
              (listJSON["success"] as? Bool) == true else {
            let msg = (((try? JSONSerialization.jsonObject(with: listData) as? [String: Any])?["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "HTTP \(listCode)"
            throw ACMEClientError.cloudflareError("查询已有 A 记录失败：\(msg)")
        }
        let existingID = ((listJSON["result"] as? [[String: Any]])?.first?["id"] as? String)

        let targetURLStr = existingID.map {
            "https://api.cloudflare.com/client/v4/zones/\(zoneID)/dns_records/\($0)"
        } ?? "https://api.cloudflare.com/client/v4/zones/\(zoneID)/dns_records"

        guard let targetURL = URL(string: targetURLStr) else {
            throw ACMEClientError.cloudflareError("无效更新 URL")
        }
        var req = URLRequest(url: targetURL, timeoutInterval: 15)
        req.httpMethod = existingID == nil ? "POST" : "PUT"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "type": "A",
            "name": name,
            "content": ip,
            "ttl": 120,
            "proxied": false
        ]
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["success"] as? Bool) == true else {
            let msg = (((try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["errors"] as? [[String: Any]])?.first?["message"] as? String) ?? "HTTP \(code)"
            throw ACMEClientError.cloudflareError("更新 A 记录失败：\(msg)")
        }
    }

    private func deleteCloudflareRecordBestEffort(zoneID: String, recordID: String, token: String) async {
        // Run in a detached task so parent Task cancellation never leaks orphan _acme-challenge TXT records.
        await Task.detached(priority: .utility) {
            guard let url = URL(string: "https://api.cloudflare.com/client/v4/zones/\(zoneID)/dns_records/\(recordID)") else { return }
            var req = URLRequest(url: url, timeoutInterval: 10)
            req.httpMethod = "DELETE"
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            _ = try? await URLSession.shared.data(for: req)
        }.value
    }

    // MARK: - ACME v2 JWS / HTTP Helpers

    private struct ACMEResponse {
        let statusCode: Int
        let location: String?
        let rawData: Data
        let json: [String: Any]?
    }

    private func fetchJSON(urlString: String) async throws -> [String: Any] {
        guard let url = URL(string: urlString) else { throw ACMEClientError.acmeError("无效 URL") }
        let (data, _) = try await URLSession.shared.data(from: url)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ACMEClientError.acmeError("响应不是合法 JSON")
        }
        return json
    }

    private func fetchNonce(urlString: String) async throws -> String {
        guard let url = URL(string: urlString) else { throw ACMEClientError.acmeError("无效 newNonce URL") }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "HEAD"
        let (_, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse,
              let nonce = http.value(forHTTPHeaderField: "Replay-Nonce"), !nonce.isEmpty else {
            throw ACMEClientError.acmeError("未获取到 Replay-Nonce")
        }
        return nonce
    }

    private func acmePost(
        urlString: String,
        payloadObj: [String: Any],
        accountKey: P256.Signing.PrivateKey,
        kid: String?,
        nonce: inout String,
        newNonceURL: String
    ) async throws -> ACMEResponse {
        let payloadData = try JSONSerialization.data(withJSONObject: payloadObj)
        return try await acmeSignedRequest(urlString: urlString, payloadData: payloadData, accountKey: accountKey, kid: kid, nonce: &nonce, newNonceURL: newNonceURL)
    }

    private func acmePostAsGet(
        urlString: String,
        accountKey: P256.Signing.PrivateKey,
        kid: String,
        nonce: inout String,
        newNonceURL: String
    ) async throws -> ACMEResponse {
        try await acmeSignedRequest(urlString: urlString, payloadData: nil, accountKey: accountKey, kid: kid, nonce: &nonce, newNonceURL: newNonceURL)
    }

    private func acmeSignedRequest(
        urlString: String,
        payloadData: Data?,
        accountKey: P256.Signing.PrivateKey,
        kid: String?,
        nonce: inout String,
        newNonceURL: String,
        retryOnBadNonce: Bool = true
    ) async throws -> ACMEResponse {
        guard let url = URL(string: urlString) else {
            throw ACMEClientError.acmeError("无效接口 URL")
        }

        var protectedObj: [String: Any] = [
            "alg": "ES256",
            "nonce": nonce,
            "url": urlString
        ]
        if let kid {
            protectedObj["kid"] = kid
        } else {
            protectedObj["jwk"] = Self.jwkDictionary(for: accountKey)
        }
        let protectedData = try JSONSerialization.data(withJSONObject: protectedObj)
        let protectedB64 = Self.base64URL(protectedData)
        let payloadB64 = payloadData.map { Self.base64URL($0) } ?? ""

        let signingInput = Data("\(protectedB64).\(payloadB64)".utf8)
        let sig = try accountKey.signature(for: signingInput).rawRepresentation
        let sigB64 = Self.base64URL(sig)

        let bodyObj: [String: String] = [
            "protected": protectedB64,
            "payload": payloadB64,
            "signature": sigB64
        ]
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.httpMethod = "POST"
        req.setValue("application/jose+json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw ACMEClientError.acmeError("网络响应异常")
        }
        if let nextNonce = http.value(forHTTPHeaderField: "Replay-Nonce"), !nextNonce.isEmpty {
            nonce = nextNonce
        }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if http.statusCode >= 400 {
            let errType = (json?["type"] as? String) ?? ""
            if retryOnBadNonce && errType.contains("badNonce") {
                nonce = try await fetchNonce(urlString: newNonceURL)
                return try await acmeSignedRequest(
                    urlString: urlString,
                    payloadData: payloadData,
                    accountKey: accountKey,
                    kid: kid,
                    nonce: &nonce,
                    newNonceURL: newNonceURL,
                    retryOnBadNonce: false
                )
            }
            let detail = (json?["detail"] as? String) ?? "HTTP \(http.statusCode)"
            throw ACMEClientError.acmeError(detail)
        }
        return ACMEResponse(
            statusCode: http.statusCode,
            location: http.value(forHTTPHeaderField: "Location"),
            rawData: data,
            json: json
        )
    }

    private func loadOrCreateAccountKey(staging: Bool) throws -> P256.Signing.PrivateKey {
        let acct = staging ? Keys.acctKeyStaging : Keys.acctKeyProd
        if let b64 = keychain.get(for: acct),
           let raw = Data(base64Encoded: b64),
           let existing = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            return existing
        }
        let fresh = P256.Signing.PrivateKey()
        keychain.set(fresh.rawRepresentation.base64EncodedString(), for: acct)
        return fresh
    }

    // MARK: - RFC 7515 / RFC 7638 / RFC 8555 Pure Crypto Helpers

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func jwkDictionary(for key: P256.Signing.PrivateKey) -> [String: String] {
        let raw = key.publicKey.rawRepresentation // 64 bytes: X(32) || Y(32)
        let x = base64URL(raw.prefix(32))
        let y = base64URL(raw.suffix(32))
        return ["crv": "P-256", "kty": "EC", "x": x, "y": y]
    }

    static func jwkThumbprint(for key: P256.Signing.PrivateKey) -> String {
        let jwk = jwkDictionary(for: key)
        // RFC 7638 canonical JSON (lexicographical key order, no whitespace)
        let canonical = "{\"crv\":\"\(jwk["crv"]!)\",\"kty\":\"\(jwk["kty"]!)\",\"x\":\"\(jwk["x"]!)\",\"y\":\"\(jwk["y"]!)\"}"
        return base64URL(Data(SHA256.hash(data: Data(canonical.utf8))))
    }

    static func dns01TXTValue(token: String, jwkThumbprint: String) -> String {
        let keyAuth = "\(token).\(jwkThumbprint)"
        return base64URL(Data(SHA256.hash(data: Data(keyAuth.utf8))))
    }

    private static func extractACMEProblem(from json: [String: Any]?) -> String? {
        guard let json else { return nil }
        if let challenges = json["challenges"] as? [[String: Any]] {
            for c in challenges {
                if let err = c["error"] as? [String: Any], let d = err["detail"] as? String {
                    return d
                }
            }
        }
        return json["detail"] as? String
    }
}
