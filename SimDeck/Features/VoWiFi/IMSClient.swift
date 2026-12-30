import Foundation
import CryptoKit
import Security

struct IMSRegistrationResult {
    let statusCode: Int
    let reason: String
    let associatedURI: String?
    let pcscfIP: String
    let expiresSeconds: Int
}

enum IMSClientError: LocalizedError {
    case missingConfig(String)
    case rejected(Int, String)
    case invalidChallenge(String)

    var errorDescription: String? {
        switch self {
        case .missingConfig(let msg): return "IMS 配置不足：\(msg)"
        case .rejected(let code, let reason): return "SIP REGISTER 被拒绝：\(code) \(reason)"
        case .invalidChallenge(let msg): return "IMS 鉴权质询解析失败：\(msg)"
        }
    }
}

private struct GmIPsecParams {
    enum AuthAlg: String {
        case hmacSHA1_96 = "hmac-sha-1-96"
        case hmacSHA256_128 = "hmac-sha-256-128"
        case hmacMD5_96 = "hmac-md5-96"

        var icvLength: Int {
            switch self {
            case .hmacSHA1_96, .hmacMD5_96: return 12
            case .hmacSHA256_128: return 16
            }
        }
    }

    let serverSPI: UInt32
    let clientSPI: UInt32
    let serverPortS: UInt16
    let serverPortC: UInt16
    let ealgNull: Bool
    let authAlg: AuthAlg
    let qValue: Double
    let ikKey: Data
    let ckKey: Data
    var seq: UInt32 = 0

    private func computeICV(for data: Data) -> Data {
        switch authAlg {
        case .hmacSHA1_96:
            // RFC 3329 / 3GPP TS 33.203 Annex I: pad 16B IK with 4 zero bytes to 20B for HMAC-SHA1-96
            let macKey = ikKey + Data(repeating: 0, count: max(0, 20 - ikKey.count))
            return IKEv2Keys.computeICV(alg: 2, key: macKey, data: data)
        case .hmacSHA256_128:
            return IKEv2Keys.computeICV(alg: 12, key: ikKey, data: data)
        case .hmacMD5_96:
            let mac = HMAC<Insecure.MD5>.authenticationCode(for: data, using: SymmetricKey(data: ikKey))
            return Data(mac).prefix(12)
        }
    }

    mutating func wrapESP(udpDatagram: Data) throws -> Data {
        seq &+= 1
        var esp = Data([
            UInt8((serverSPI >> 24) & 0xFF),
            UInt8((serverSPI >> 16) & 0xFF),
            UInt8((serverSPI >> 8) & 0xFF),
            UInt8(serverSPI & 0xFF),
            UInt8((seq >> 24) & 0xFF),
            UInt8((seq >> 16) & 0xFF),
            UInt8((seq >> 8) & 0xFF),
            UInt8(seq & 0xFF)
        ])

        if ealgNull {
            // RFC 4303 ESP-NULL: align payload + padLen(1) + nextHeader(1) to 4-byte boundary
            let rawLen = udpDatagram.count + 2
            let padLen = (4 - (rawLen % 4)) % 4
            esp.append(udpDatagram)
            if padLen > 0 {
                for i in 1...padLen { esp.append(UInt8(i)) }
            }
            esp.append(UInt8(padLen))
            esp.append(17) // nextHeader = UDP
        } else {
            var iv = [UInt8](repeating: 0, count: 16)
            _ = SecRandomCopyBytes(kSecRandomDefault, 16, &iv)
            let ivData = Data(iv)
            let rawLen = udpDatagram.count + 2
            let padLen = (16 - (rawLen % 16)) % 16
            var plaintext = udpDatagram
            if padLen > 0 {
                for i in 1...padLen { plaintext.append(UInt8(i)) }
            }
            plaintext.append(UInt8(padLen))
            plaintext.append(17)
            let cipher = try AESCBCHelper.encrypt(data: plaintext, key: ckKey.prefix(16), iv: ivData)
            esp.append(ivData)
            esp.append(cipher)
        }

        esp.append(computeICV(for: esp))
        return esp
    }

    func unwrapESP(espPacket: Data) throws -> Data {
        let icvLen = authAlg.icvLength
        guard espPacket.count >= 8 + 2 + icvLen else {
            throw IKEv2CryptoError.invalidPadding
        }
        let authPart = espPacket.prefix(espPacket.count - icvLen)
        let receivedICV = espPacket.suffix(icvLen)
        let expectedICV = computeICV(for: authPart)
        guard UserspaceESPTunnel.constantTimeEqual(receivedICV, expectedICV) else {
            throw IKEv2CryptoError.icvMismatch
        }
        let body = espPacket.subdata(in: 8..<(espPacket.count - icvLen))
        if ealgNull {
            guard body.count >= 2 else { throw IKEv2CryptoError.invalidPadding }
            let padLen = Int(body[body.count - 2])
            guard padLen + 2 <= body.count else { throw IKEv2CryptoError.invalidPadding }
            return body.prefix(body.count - padLen - 2)
        } else {
            guard body.count >= 32 else { throw IKEv2CryptoError.invalidPadding }
            let iv = body.prefix(16)
            let cipher = body.subdata(in: 16..<body.count)
            let plain = try AESCBCHelper.decrypt(data: cipher, key: ckKey.prefix(16), iv: iv)
            guard plain.count >= 2 else { throw IKEv2CryptoError.invalidPadding }
            let padLen = Int(plain[plain.count - 2])
            guard padLen + 2 <= plain.count else { throw IKEv2CryptoError.invalidPadding }
            return plain.prefix(plain.count - padLen - 2)
        }
    }
}

final class IMSClient: @unchecked Sendable {
    typealias LogHandler = (String) -> Void
    typealias USIMAuthProvider = (_ rand: Data, _ autn: Data) async throws -> USIMAuthResult

    private let session: IKEv2Session
    private let tunnel: UserspaceESPTunnel
    private let identity: USIMIdentity
    private let homeDomainOverride: String?
    private let customIMEI: String?
    private let customSMSC: String?
    private let usimAuth: USIMAuthProvider
    private let log: LogHandler

    private let localPort: UInt16 = 5060
    private let remotePort: UInt16 = 5060
    private let clientPortC: UInt16 = UInt16.random(in: 25000...35000)
    private let clientPortS: UInt16 = UInt16.random(in: 35001...45000)
    private let clientSPIC: UInt32 = UInt32.random(in: 0x10000...0xFFFF_FFFE)
    private let clientSPIS: UInt32 = UInt32.random(in: 0x10000...0xFFFF_FFFE)

    private let iWlanNodeID: String = {
        let b = (0..<5).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
        return "02" + b
    }()
    private var callID = UUID().uuidString.lowercased()
    private var fromTag = String(UUID().uuidString.prefix(8)).lowercased()
    private let gmLock = NSLock()
    private let cseqLock = NSLock()
    private var cseq = 1
    private var subscribeCallID = UUID().uuidString.lowercased()
    private var subscribeCSeq = 0
    private var reRegisterAuthInFlight = false

    // Saved registered session state for SMS over IP / SUBSCRIBE / keepalive
    private var activeGm: GmIPsecParams?
    private var activeLocalIP: String = ""
    private var activePCSCFIP: String = ""
    private var activeUseIPv6: Bool = false
    private var activeHomeDomain: String = ""
    private var activeIMPU: String = ""
    private var activeAssociatedURI: String?
    private var activeServiceRoute: String?
    private var activeSecurityVerify: String?
    private let smsRelay = SMSRelayTracker()
    private var onIncomingSMS: (@Sendable (String, String, SMSPDU.ConcatInfo?) -> Void)?
    private var onCallStateChanged: (@Sendable (VoWiFiCallState, UInt64) -> Void)?
    private let rxStateLock = NSLock()
    private var ipv4FragBuffers: [String: (header: Data, parts: [Int: Data], totalLen: Int?, createdAt: Date)] = [:]
    private var ipv6FragBuffers: [UInt32: (nextHeader: UInt8, parts: [Int: Data], totalLen: Int?, createdAt: Date)] = [:]
    private var recentSMSFingerprints: [String: Date] = [:]

    // Active VoWiFi voice call state (SIP INVITE + SDP + G.711 RTP)
    private let callLock = NSLock()
    private let mediaLifecycleLock = NSLock()
    private var activeCallEnding = false
    private var callEvents: UInt64 = 0
    private var callsStopped = false

    var incomingCallID: String? {
        withCallLock { activeCallIsIncoming && !activeCallConnected && !activeCallEnding ? activeCallID : nil }
    }

    func isCurrentCallEvent(_ event: UInt64) -> Bool { withCallLock { callEvents == event } }

    private func publishCallState(_ state: VoWiFiCallState, callID: String) {
        withCallLock {
            guard activeCallID == callID, !activeCallEnding, !callsStopped else { return }
            callEvents &+= 1
            onCallStateChanged?(state, callEvents)
        }
    }
    private let rtpEngine = G711RTPEngine()
    private var activeCallID: String?
    private var activeCallFromTag: String = ""
    private var activeCallToTag: String?
    private var activeCallFromHeader: String = ""
    private var activeCallToHeader: String = ""
    private var activeCallRemoteTarget: String = ""
    private var activeCallRemoteIP: String = ""
    private var activeCallRemoteRTPPort: UInt16 = 0
    private var activeCallCodec: VoWiFiAudioCodec = .defaultPCMU
    private var activeCallLocalRTPPort: UInt16 = 0
    private var activeCallCSeq: Int = 1
    private var activeCallBranch: String = ""
    private var activeCallNumber: String = ""
    private var activeCallConnected: Bool = false
    private var activeCallIsIncoming: Bool = false
    private var activeCallRecordRoute: String?
    private var activeIncomingInviteHeaders: [String: String]?
    private var activeCallProbeIndex: Int = 0
    private var activeCallAutoProbeEnabled: Bool = false
    private var activeCallDTMFPT: UInt8 = 101
    private var activeCallDTMFRate: Int = 8000
    private var activeCallEarlyMediaStarted: Bool = false
    private var activeCallMediaKey: String = ""
    private var cancelledCallIDs: Set<String> = []
    private var cancelledCallContexts: [String: (remoteTarget: String, fromHdr: String, cseq: Int, route: String?, branch: String)] = [:]
    private var rtpTxCount: Int = 0
    private var rtpRxCount: Int = 0

    private enum SDPProbeProfile: Int, CaseIterable {
        case oa0 = 0
        case oa1Mode = 1
        case avpfOA0 = 2
        case amrNBOA0 = 3
        case savpProbe = 4

        var label: String {
            switch self {
            case .oa0: return "AMR-WB/AMR (oa=0)"
            case .oa1Mode: return "AMR-WB/AMR (oa=1, mcc=2)"
            case .avpfOA0: return "RTP/AVPF (oa=0)"
            case .amrNBOA0: return "AMR-NB only (oa=0)"
            case .savpProbe: return "RTP/SAVP SRTP探测"
            }
        }

        static func ordered(forPLMN plmn: String) -> [SDPProbeProfile] {
            let key = "simdeck.sdp_profile.\(plmn)"
            if let savedRaw = UserDefaults.standard.object(forKey: key) as? Int,
               let preferred = SDPProbeProfile(rawValue: savedRaw) {
                return [preferred] + allCases.filter { $0 != preferred }
            }
            return Array(allCases)
        }

        static func savePreferred(_ profile: SDPProbeProfile, forPLMN plmn: String) {
            guard !plmn.isEmpty, profile != .savpProbe else { return }
            UserDefaults.standard.set(profile.rawValue, forKey: "simdeck.sdp_profile.\(plmn)")
        }
    }

    init(
        session: IKEv2Session,
        tunnel: UserspaceESPTunnel,
        identity: USIMIdentity,
        homeDomainOverride: String? = nil,
        customIMEI: String? = nil,
        customSMSC: String? = nil,
        usimAuth: @escaping USIMAuthProvider,
        log: @escaping LogHandler
    ) {
        self.session = session
        self.tunnel = tunnel
        self.identity = identity
        self.homeDomainOverride = homeDomainOverride
        self.customIMEI = customIMEI
        self.customSMSC = customSMSC
        self.usimAuth = usimAuth
        self.log = log
    }

    private func sipInstanceParam() -> String? {
        guard let raw = customIMEI else { return nil }
        let digits = raw.filter { $0.isNumber }
        guard digits.count >= 14 else { return nil }
        let tac = digits.prefix(8)
        let snr = digits.dropFirst(8).prefix(6)
        return "+sip.instance=\"<urn:gsma:imei:\(tac)-\(snr)-0>\""
    }

    func register() async throws -> IMSRegistrationResult {
        let hasIPv4 = !tunnel.innerIPv4.isEmpty && !tunnel.pcscfAddresses.isEmpty
        let hasIPv6 = !tunnel.innerIPv6.isEmpty && !tunnel.pcscfIPv6Addresses.isEmpty
        guard hasIPv4 || hasIPv6 else {
            throw IMSClientError.missingConfig("未分配可用的内网 IP 或 P-CSCF 地址")
        }

        let trimmedOverride = homeDomainOverride?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let homeDomain = trimmedOverride.isEmpty ? identity.defaultIMSDomain : trimmedOverride
        let impi = "\(identity.imsi)@\(homeDomain)"
        let impu = "sip:\(identity.imsi)@\(homeDomain)"

        func orderedList(_ addrs: [String], cacheKey: String) -> [String] {
            var list = addrs
            if let preferred = UserDefaults.standard.string(forKey: cacheKey),
               let idx = list.firstIndex(of: preferred), idx > 0 {
                list.remove(at: idx)
                list.insert(preferred, at: 0)
            }
            return list
        }

        let familyCacheKey = "simdeck.last_pcscf_family.\(identity.plmn)"
        let v4CacheKey = "simdeck.last_pcscf.\(identity.plmn).v4"
        let v6CacheKey = "simdeck.last_pcscf.\(identity.plmn).v6"

        let v4Attempts: [(localIP: String, pcscfIP: String, useIPv6: Bool)] = hasIPv4
            ? orderedList(tunnel.pcscfAddresses, cacheKey: v4CacheKey).map { (tunnel.innerIPv4, $0, false) }
            : []
        let v6Attempts: [(localIP: String, pcscfIP: String, useIPv6: Bool)] = hasIPv6
            ? orderedList(tunnel.pcscfIPv6Addresses, cacheKey: v6CacheKey).map { (tunnel.innerIPv6, $0, true) }
            : []

        let preferV6First = UserDefaults.standard.string(forKey: familyCacheKey) == "v6"
        let attempts = preferV6First ? (v6Attempts + v4Attempts) : (v4Attempts + v6Attempts)

        if let inst = sipInstanceParam() {
            let suffix = customIMEI.map { String($0.filter(\.isNumber).suffix(4)) } ?? ""
            log("   IMS Contact 附带 +sip.instance (IMEI …\(suffix))")
            _ = inst
        }

        var lastError: Error?
        for attempt in attempts {
            callID = UUID().uuidString.lowercased()
            fromTag = String(UUID().uuidString.prefix(8)).lowercased()
            cseqLock.lock()
            cseq = 1
            subscribeCallID = UUID().uuidString.lowercased()
            subscribeCSeq = 0
            cseqLock.unlock()
            do {
                let res = try await registerWithPCSCF(
                    localIP: attempt.localIP,
                    pcscfIP: attempt.pcscfIP,
                    useIPv6: attempt.useIPv6,
                    homeDomain: homeDomain,
                    impi: impi,
                    impu: impu
                )
                UserDefaults.standard.set(attempt.pcscfIP, forKey: attempt.useIPv6 ? v6CacheKey : v4CacheKey)
                UserDefaults.standard.set(attempt.useIPv6 ? "v6" : "v4", forKey: familyCacheKey)
                return res
            } catch {
                lastError = error
                log("⚠️ P-CSCF \(attempt.pcscfIP) [\(attempt.useIPv6 ? "IPv6" : "IPv4")] 失败：\(error.localizedDescription)")
            }
        }
        throw lastError ?? IMSClientError.missingConfig("所有 P-CSCF 均无法响应")
    }

    private func makeRejectedError(statusCode: Int, reason: String) -> IMSClientError {
        if statusCode == 403 && sipInstanceParam() == nil {
            let hint = "提示：当前未配置设备 IMEI（+sip.instance），部分运营商（如 Lebara UK）会拒签 403，请在 VoWiFi 配置中选择预设机型或填写 IMEI"
            log("⚠️ \(hint)")
            return .rejected(statusCode, "\(reason)（\(hint)）")
        }
        return .rejected(statusCode, reason)
    }

    private func securityClientHeader() -> String {
        let base = "alg=hmac-sha-1-96;prot=esp;mod=trans;spi-c=\(clientSPIC);spi-s=\(clientSPIS);port-c=\(clientPortC);port-s=\(clientPortS)"
        return "ipsec-3gpp;q=0.1;ealg=null;\(base),ipsec-3gpp;q=0.2;ealg=aes-cbc;\(base)"
    }

    private func registerWithPCSCF(localIP: String, pcscfIP: String, useIPv6: Bool, homeDomain: String, impi: String, impu: String) async throws -> IMSRegistrationResult {
        // 1. Initial SIP REGISTER (unprotected, advertising Security-Client: ipsec-3gpp)
        let initSeq = currentCSeq()
        let req1 = buildRegister(
            localIP: localIP,
            useIPv6: useIPv6,
            homeDomain: homeDomain,
            impu: impu,
            viaPort: localPort,
            contactPort: localPort,
            authHeader: "Digest username=\"\(impi)\", realm=\"\(homeDomain)\", nonce=\"\", uri=\"sip:\(homeDomain)\", response=\"\"",
            securityClient: securityClientHeader(),
            securityVerify: nil,
            cseqValue: initSeq
        )
        log("→ ESP 发送 SIP REGISTER #1 (\(req1.utf8.count)B) 至 \(pcscfIP):\(remotePort) [\(useIPv6 ? "IPv6" : "IPv4")]")
        let resp1 = try await sendAndReceiveSIPPlain(
            req1,
            localIP: localIP,
            to: pcscfIP,
            useIPv6: useIPv6,
            expectedCallID: callID,
            expectedCSeq: initSeq,
            label: "SIP REGISTER #1"
        )
        let parsed1 = parseSIPResponse(resp1)
        log("← SIP 响应 #1: \(parsed1.statusCode) \(parsed1.reason)")

        if parsed1.statusCode == 200 {
            let assoc = parsed1.headers["p-associated-uri"]
            let sroute = parsed1.headers["service-route"]
            let exp = Self.parseRegistrationExpires(headers: parsed1.headers)
            saveActiveContext(localIP: localIP, pcscfIP: pcscfIP, useIPv6: useIPv6, homeDomain: homeDomain, impu: impu, associatedURI: assoc, serviceRoute: sroute, securityVerify: nil, gm: nil)
            return IMSRegistrationResult(
                statusCode: 200,
                reason: parsed1.reason,
                associatedURI: assoc,
                pcscfIP: pcscfIP,
                expiresSeconds: exp
            )
        }

        guard parsed1.statusCode == 401,
              parsed1.headers["www-authenticate"] != nil else {
            throw makeRejectedError(statusCode: parsed1.statusCode, reason: parsed1.reason)
        }

        // 2. Parse WWW-Authenticate digest challenge (AKAv1-MD5) with automatic AUTS resync retry
        var challengeResp = parsed1
        for akaAttempt in 0..<2 {
            guard let wwwAuth = challengeResp.headers["www-authenticate"] else {
                throw makeRejectedError(statusCode: challengeResp.statusCode, reason: challengeResp.reason)
            }
            let params = parseDigestParams(wwwAuth)
            var rawNonce = params["nonce"] ?? ""
            rawNonce = rawNonce.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "")
            while rawNonce.count % 4 != 0 { rawNonce.append("=") }
            guard !rawNonce.isEmpty,
                  let nonceBytes = Data(base64Encoded: rawNonce, options: .ignoreUnknownCharacters),
                  nonceBytes.count >= 32 else {
                log("   WWW-Authenticate raw: \(wwwAuth)")
                throw IMSClientError.invalidChallenge("nonce 缺失或不足 32 字节 (raw len=\(rawNonce.count))")
            }
            let nonceB64 = params["nonce"] ?? rawNonce
            let realm = params["realm"] ?? homeDomain
            let qop = params["qop"]
            let opaque = params["opaque"]
            let rand = nonceBytes.subdata(in: 0..<16)
            let autn = nonceBytes.subdata(in: 16..<32)

            log("→ 收到 401 AKAv1-MD5 质询\(akaAttempt > 0 ? "（AUTS 同步后）" : "")，正在调用 USB 卡槽 USIM AUTHENTICATE…")
            let authResult = try await usimAuth(rand, autn)

            switch authResult {
            case .syncFailure(let auts):
                let autsB64 = auts.base64EncodedString()
                let syncSeq = nextCSeq()
                log("ℹ️ IMS USIM SQN 不同步，发送带 auts 的 resync REGISTER (CSeq=\(syncSeq))…")
                let resyncAuth = "Digest username=\"\(impi)\", realm=\"\(realm)\", nonce=\"\(nonceB64)\", uri=\"sip:\(homeDomain)\", response=\"\", auts=\"\(autsB64)\""
                let reqSync = buildRegister(
                    localIP: localIP,
                    useIPv6: useIPv6,
                    homeDomain: homeDomain,
                    impu: impu,
                    viaPort: localPort,
                    contactPort: localPort,
                    authHeader: resyncAuth,
                    securityClient: securityClientHeader(),
                    securityVerify: nil,
                    cseqValue: syncSeq
                )
                let respSync = try await sendAndReceiveSIPPlain(
                    reqSync,
                    localIP: localIP,
                    to: pcscfIP,
                    useIPv6: useIPv6,
                    expectedCallID: callID,
                    expectedCSeq: syncSeq,
                    label: "SIP REGISTER (resync)"
                )
                let parsedSync = parseSIPResponse(respSync)
                log("← SIP resync 响应: \(parsedSync.statusCode) \(parsedSync.reason)")

                if parsedSync.statusCode == 200 {
                    let assoc = parsedSync.headers["p-associated-uri"]
                    let sroute = parsedSync.headers["service-route"]
                    let exp = Self.parseRegistrationExpires(headers: parsedSync.headers)
                    saveActiveContext(localIP: localIP, pcscfIP: pcscfIP, useIPv6: useIPv6, homeDomain: homeDomain, impu: impu, associatedURI: assoc, serviceRoute: sroute, securityVerify: nil, gm: nil)
                    return IMSRegistrationResult(
                        statusCode: 200,
                        reason: parsedSync.reason,
                        associatedURI: assoc,
                        pcscfIP: pcscfIP,
                        expiresSeconds: exp
                    )
                }
                if parsedSync.statusCode == 401, parsedSync.headers["www-authenticate"] != nil, akaAttempt == 0 {
                    log("ℹ️ AUTS 同步后收到新 401 质询，立即在同一隧道内完成二次鉴权…")
                    challengeResp = parsedSync
                    continue
                }
                throw makeRejectedError(statusCode: parsedSync.statusCode, reason: "\(parsedSync.reason) (已完成 AUTS 同步，请重试)")

            case .success(let res, let ck, let ik):
                log("✅ IMS USIM 鉴权成功！RES=\(res.count)B CK=\(ck.count)B IK=\(ik.count)B")
                let digestURI = "sip:\(homeDomain)"
                let nc = "00000001"
                let cnonce = String(UUID().uuidString.prefix(8)).lowercased()
                let responseHex = computeAKAv1MD5Response(
                    username: impi,
                    realm: realm,
                    resBytes: res,
                    method: "REGISTER",
                    uri: digestURI,
                    nonce: nonceB64,
                    qop: qop,
                    nc: nc,
                    cnonce: cnonce
                )

                var authParts = [
                    "username=\"\(impi)\"",
                    "realm=\"\(realm)\"",
                    "nonce=\"\(nonceB64)\"",
                    "uri=\"\(digestURI)\"",
                    "response=\"\(responseHex)\"",
                    "algorithm=AKAv1-MD5"
                ]
                if let qop, qop.contains("auth") {
                    authParts.append("qop=auth")
                    authParts.append("nc=\(nc)")
                    authParts.append("cnonce=\"\(cnonce)\"")
                }
                if let opaque {
                    authParts.append("opaque=\"\(opaque)\"")
                }

                let authHeader = "Digest " + authParts.joined(separator: ", ")
                let secServerHeader = challengeResp.headers["security-server"]
                log("   401 qop=\(qop ?? "none") alg=\(params["algorithm"] ?? "none") opaque=\(opaque != nil ? "yes" : "no") realm=\(realm) secServer=\(secServerHeader ?? "<none>")")
                let authSeq = nextCSeq()

                if let secServerHeader, var gm = parseSecurityServer(secServerHeader, ik: ik, ck: ck) {
                    log("   Gm IPsec 就绪: alg=\(gm.authAlg.rawValue) ealg=\(gm.ealgNull ? "null" : "aes-cbc") q=\(gm.qValue) spi-s=\(gm.serverSPI) port-s=\(gm.serverPortS)")
                    let req2 = buildRegister(
                        localIP: localIP,
                        useIPv6: useIPv6,
                        homeDomain: homeDomain,
                        impu: impu,
                        viaPort: clientPortS,
                        contactPort: clientPortS,
                        authHeader: authHeader,
                        securityClient: securityClientHeader(),
                        securityVerify: secServerHeader,
                        cseqValue: authSeq
                    )
                    let resp2 = try await sendAndReceiveSIPGmIPsec(
                        req2,
                        localIP: localIP,
                        to: pcscfIP,
                        useIPv6: useIPv6,
                        gm: &gm,
                        expectedCallID: callID,
                        expectedCSeq: authSeq,
                        label: "SIP REGISTER #2 [IPsec]"
                    )
                    let parsed2 = parseSIPResponse(resp2)
                    log("← SIP 响应 #2: \(parsed2.statusCode) \(parsed2.reason)")
                    if parsed2.statusCode == 200 {
                        let assoc = parsed2.headers["p-associated-uri"]
                        let sroute = parsed2.headers["service-route"]
                        let exp = Self.parseRegistrationExpires(headers: parsed2.headers)
                        saveActiveContext(localIP: localIP, pcscfIP: pcscfIP, useIPv6: useIPv6, homeDomain: homeDomain, impu: impu, associatedURI: assoc, serviceRoute: sroute, securityVerify: secServerHeader, gm: gm)
                        return IMSRegistrationResult(
                            statusCode: 200,
                            reason: parsed2.reason,
                            associatedURI: assoc,
                            pcscfIP: pcscfIP,
                            expiresSeconds: exp
                        )
                    }
                    log("   SIP #2 详情: \(resp2.replacingOccurrences(of: "\r\n", with: " | ").prefix(360))")
                    log("   REQ #2 auth: \(authHeader)")
                    throw makeRejectedError(statusCode: parsed2.statusCode, reason: parsed2.reason)
                } else {
                    let req2 = buildRegister(
                        localIP: localIP,
                        useIPv6: useIPv6,
                        homeDomain: homeDomain,
                        impu: impu,
                        viaPort: localPort,
                        contactPort: localPort,
                        authHeader: authHeader,
                        securityClient: nil,
                        securityVerify: nil,
                        cseqValue: authSeq
                    )
                    log("→ ESP 发送 SIP REGISTER #2 (AKAv1-MD5)…")
                    let resp2 = try await sendAndReceiveSIPPlain(
                        req2,
                        localIP: localIP,
                        to: pcscfIP,
                        useIPv6: useIPv6,
                        expectedCallID: callID,
                        expectedCSeq: authSeq,
                        label: "SIP REGISTER #2"
                    )
                    let parsed2 = parseSIPResponse(resp2)
                    log("← SIP 响应 #2: \(parsed2.statusCode) \(parsed2.reason)")
                    if parsed2.statusCode == 200 {
                        let assoc = parsed2.headers["p-associated-uri"]
                        let sroute = parsed2.headers["service-route"]
                        let exp = Self.parseRegistrationExpires(headers: parsed2.headers)
                        saveActiveContext(localIP: localIP, pcscfIP: pcscfIP, useIPv6: useIPv6, homeDomain: homeDomain, impu: impu, associatedURI: assoc, serviceRoute: sroute, securityVerify: nil, gm: nil)
                        return IMSRegistrationResult(
                            statusCode: 200,
                            reason: parsed2.reason,
                            associatedURI: assoc,
                            pcscfIP: pcscfIP,
                            expiresSeconds: exp
                        )
                    }
                    log("   SIP #2 详情: \(resp2.replacingOccurrences(of: "\r\n", with: " | ").prefix(360))")
                    log("   REQ #2 auth: \(authHeader)")
                    throw makeRejectedError(statusCode: parsed2.statusCode, reason: parsed2.reason)
                }
            }
        }
        throw makeRejectedError(statusCode: challengeResp.statusCode, reason: challengeResp.reason)
    }

    private func shouldAcceptSIPResponse(_ text: String, expectedCallID: String?, expectedCSeq: Int?, label: String) -> Bool {
        let parsed = parseSIPResponse(text)
        guard parsed.statusCode > 0 else {
            return false
        }
        if (100..<200).contains(parsed.statusCode) {
            log("   [SIP RX] 跳过临时响应 \(parsed.statusCode) \(parsed.reason) (\(label))，继续等待最终响应…")
            return false
        }
        if let expectedCallID,
           let gotCallID = parsed.headers["call-id"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !gotCallID.isEmpty,
           gotCallID != expectedCallID {
            log("   [SIP RX] 忽略不匹配 Call-ID 的残留响应 (\(parsed.statusCode))")
            return false
        }
        if let expectedCSeq,
           let gotCSeq = parsed.headers["cseq"]?
            .split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            .first
            .flatMap({ Int($0) }),
           gotCSeq != expectedCSeq {
            log("   [SIP RX] 忽略旧 CSeq=\(gotCSeq) 的重传响应 \(parsed.statusCode)（期望 CSeq=\(expectedCSeq)）")
            return false
        }
        return true
    }

    /// Receives ESP packets until a complete (reassembled if fragmented) IPv4 or IPv6 datagram arrives.
    private func receiveReassembledIP(useIPv6: Bool, label: String, timeout: Double) async throws -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.05 else {
                throw IKEv2SessionError.timeout("\(label) (等待分片超时)")
            }
            let raw = try await session.receiveESPPacket(tunnel: tunnel, label: label, timeout: remaining)
            if useIPv6 {
                guard let p6 = IPv6UDPPacket.parsePacket(raw) else { continue }
                if p6.nextHeader == 44 {
                    guard let assembled = reassembleIPv6IfNeeded(p6) else { continue }
                    // Rebuild synthetic 40-byte IPv6 header + reassembled payload so existing parsers work transparently
                    var hdr = raw.prefix(40)
                    guard hdr.count == 40 else { continue }
                    let pLen = UInt16(min(65535, assembled.payload.count))
                    hdr[4] = UInt8(pLen >> 8)
                    hdr[5] = UInt8(pLen & 0xFF)
                    hdr[6] = assembled.nextHeader
                    return hdr + assembled.payload
                }
                return raw
            } else {
                guard raw.count >= 20, (raw[0] >> 4) == 4 else { continue }
                if let assembled = reassembleIPv4IfNeeded(raw) {
                    return assembled
                }
            }
        }
    }

    private func sendAndReceiveSIPPlain(
        _ sipText: String,
        localIP: String,
        to pcscfIP: String,
        useIPv6: Bool,
        expectedCallID: String? = nil,
        expectedCSeq: Int? = nil,
        label: String
    ) async throws -> String {
        let sipData = Data(sipText.utf8)
        let frags: [Data]
        let outerNH: UInt8 = useIPv6 ? 41 : 4
        if useIPv6 {
            guard let udp = IPv6UDPPacket.buildUDP(srcIP: localIP, srcPort: localPort, dstIP: pcscfIP, dstPort: remotePort, payload: sipData) else {
                throw IMSClientError.missingConfig("构造 IPv6/UDP 包失败")
            }
            frags = IPv6UDPPacket.buildFragments(srcIP: localIP, dstIP: pcscfIP, nextHeader: 17, payload: udp, maxPacketBytes: 1380)
        } else {
            frags = IPv4UDPPacket.buildFragments(srcIP: localIP, srcPort: localPort, dstIP: pcscfIP, dstPort: remotePort, payload: sipData)
        }
        guard !frags.isEmpty else {
            throw IMSClientError.missingConfig("构造 IP/UDP 包失败")
        }
        try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)

        let deadline = Date().addingTimeInterval(6.0)
        var loggedSkippedNonUDP = false
        while true {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0.05 else {
                throw IKEv2SessionError.timeout("\(label) (未收到有效 SIP 响应)")
            }
            let inboundIP = try await receiveReassembledIP(useIPv6: useIPv6, label: label, timeout: remaining)
            if useIPv6 {
                if let p6 = IPv6UDPPacket.parsePacket(inboundIP), p6.nextHeader == 17, p6.payload.count > 8,
                   let text = String(data: p6.payload.subdata(in: 8..<p6.payload.count), encoding: .utf8) {
                    if shouldAcceptSIPResponse(text, expectedCallID: expectedCallID, expectedCSeq: expectedCSeq, label: label) {
                        return text
                    }
                    continue
                }
                if !loggedSkippedNonUDP {
                    let nh = IPv6UDPPacket.parsePacket(inboundIP).map { "nh=\($0.nextHeader)" } ?? "non-IPv6"
                    log("   [SIP RX] 跳过非 UDP IPv6 报文 (\(nh), \(inboundIP.count)B)")
                    loggedSkippedNonUDP = true
                }
                continue
            }
            if let udp = IPv4UDPPacket.parse(inboundIP),
               let text = String(data: udp.payload, encoding: .utf8) {
                if shouldAcceptSIPResponse(text, expectedCallID: expectedCallID, expectedCSeq: expectedCSeq, label: label) {
                    return text
                }
                continue
            }
            if !loggedSkippedNonUDP {
                let protoDesc = IPv4UDPPacket.parseRawIPv4(inboundIP).map { "proto=\($0.proto)" } ?? "non-IPv4"
                log("   [SIP RX] 跳过非 UDP IPv4 报文 (\(protoDesc), \(inboundIP.count)B)")
                loggedSkippedNonUDP = true
            }
        }
    }

    private func sendAndReceiveSIPGmIPsec(
        _ sipText: String,
        localIP: String,
        to pcscfIP: String,
        useIPv6: Bool,
        gm: inout GmIPsecParams,
        expectedCallID: String? = nil,
        expectedCSeq: Int? = nil,
        label: String
    ) async throws -> String {
        let sipData = Data(sipText.utf8)
        let udp: Data
        if useIPv6 {
            guard let u6 = IPv6UDPPacket.buildUDP(srcIP: localIP, srcPort: clientPortC, dstIP: pcscfIP, dstPort: gm.serverPortS, payload: sipData) else {
                throw IMSClientError.missingConfig("构造 Gm IPv6/UDP 失败")
            }
            udp = u6
        } else {
            let udpLen = UInt16(8 + sipData.count)
            udp = Data([
                UInt8(clientPortC >> 8), UInt8(clientPortC & 0xFF),
                UInt8(gm.serverPortS >> 8), UInt8(gm.serverPortS & 0xFF),
                UInt8(udpLen >> 8), UInt8(udpLen & 0xFF),
                0x00, 0x00
            ]) + sipData
        }
        let gmESP = try gm.wrapESP(udpDatagram: udp)
        let outerNH: UInt8 = useIPv6 ? 41 : 4
        let frags: [Data]
        if useIPv6 {
            frags = IPv6UDPPacket.buildFragments(srcIP: localIP, dstIP: pcscfIP, nextHeader: 50, payload: gmESP, maxPacketBytes: 1380)
        } else {
            guard let rawIP = IPv4UDPPacket.buildRawIPv4(srcIP: localIP, dstIP: pcscfIP, proto: 50, payload: gmESP) else {
                throw IMSClientError.missingConfig("构造 Gm IPsec IPv4 包失败")
            }
            frags = IPv4UDPPacket.fragmentIPv4(rawIP, maxBytesPerFragment: 1276)
        }
        log("→ \(label) \(sipData.count)B :\(clientPortC) → \(pcscfIP):\(gm.serverPortS) (\(frags.count) 片, \(useIPv6 ? "IPv6" : "IPv4"))")
        var lastErr: Error?
        var loggedSkippedNonSIP = false
        for attempt in 1...2 {
            if attempt > 1 {
                log("→ 重传 \(label) (第 \(attempt) 次)…")
            }
            try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)
            let attemptDeadline = Date().addingTimeInterval(3.0)
            while true {
                let remaining = attemptDeadline.timeIntervalSinceNow
                guard remaining > 0.05 else {
                    lastErr = IKEv2SessionError.timeout("\(label) (无回包)")
                    break
                }
                let inboundIP: Data
                do {
                    inboundIP = try await receiveReassembledIP(useIPv6: useIPv6, label: label, timeout: remaining)
                } catch {
                    lastErr = error
                    break
                }
                if useIPv6 {
                    guard let p6 = IPv6UDPPacket.parsePacket(inboundIP) else { continue }
                    if p6.nextHeader == 50 {
                        let innerUDP = try gm.unwrapESP(espPacket: p6.payload)
                        guard innerUDP.count > 8, let text = String(data: innerUDP.subdata(in: 8..<innerUDP.count), encoding: .utf8) else {
                            continue
                        }
                        let srcP = (UInt16(innerUDP[0]) << 8) | UInt16(innerUDP[1])
                        let dstP = (UInt16(innerUDP[2]) << 8) | UInt16(innerUDP[3])
                        log("   [Gm RX] IPv6 ESP(50) :\(srcP) → :\(dstP) (\(innerUDP.count - 8)B)")
                        if shouldAcceptSIPResponse(text, expectedCallID: expectedCallID, expectedCSeq: expectedCSeq, label: label) {
                            return text
                        }
                        continue
                    } else if p6.nextHeader == 17, p6.payload.count > 8,
                              let text = String(data: p6.payload.subdata(in: 8..<p6.payload.count), encoding: .utf8) {
                        let srcP = (UInt16(p6.payload[0]) << 8) | UInt16(p6.payload[1])
                        let dstP = (UInt16(p6.payload[2]) << 8) | UInt16(p6.payload[3])
                        log("   [Gm RX] IPv6 UDP(17,明文) :\(srcP) → :\(dstP) (\(p6.payload.count - 8)B)")
                        if shouldAcceptSIPResponse(text, expectedCallID: expectedCallID, expectedCSeq: expectedCSeq, label: label) {
                            return text
                        }
                        continue
                    }
                    if !loggedSkippedNonSIP {
                        log("   [Gm RX] 跳过非 ESP/UDP IPv6 报文 (nh=\(p6.nextHeader), \(inboundIP.count)B)")
                        loggedSkippedNonSIP = true
                    }
                    continue
                }
                if let raw = IPv4UDPPacket.parseRawIPv4(inboundIP) {
                    if raw.proto == 50 {
                        let innerUDP = try gm.unwrapESP(espPacket: raw.payload)
                        guard innerUDP.count > 8, let text = String(data: innerUDP.subdata(in: 8..<innerUDP.count), encoding: .utf8) else {
                            continue
                        }
                        if shouldAcceptSIPResponse(text, expectedCallID: expectedCallID, expectedCSeq: expectedCSeq, label: label) {
                            return text
                        }
                        continue
                    } else if raw.proto == 17, let udp = IPv4UDPPacket.parse(inboundIP),
                              let text = String(data: udp.payload, encoding: .utf8) {
                        if shouldAcceptSIPResponse(text, expectedCallID: expectedCallID, expectedCSeq: expectedCSeq, label: label) {
                            return text
                        }
                        continue
                    }
                    if !loggedSkippedNonSIP {
                        log("   [Gm RX] 跳过非 ESP/UDP IPv4 报文 (proto=\(raw.proto), \(inboundIP.count)B)")
                        loggedSkippedNonSIP = true
                    }
                }
            }
        }
        throw lastErr ?? IMSClientError.invalidChallenge("\(label) 无回包")
    }

    private func buildRegister(
        localIP: String,
        useIPv6: Bool,
        homeDomain: String,
        impu: String,
        viaPort: UInt16,
        contactPort: UInt16,
        authHeader: String,
        securityClient: String?,
        securityVerify: String?,
        cseqValue: Int? = nil
    ) -> String {
        let resolvedCSeq = cseqValue ?? currentCSeq()
        let hostToken = useIPv6 ? "[\(localIP)]" : localIP
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let contactSuffix: String
        if let inst = sipInstanceParam() {
            contactSuffix = ";\(inst);+g.3gpp.smsip"
        } else {
            contactSuffix = ";+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\";+g.3gpp.smsip"
        }
        var lines = [
            "REGISTER sip:\(homeDomain) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(impu)>;tag=\(fromTag)",
            "To: <\(impu)>",
            "Call-ID: \(callID)",
            "CSeq: \(resolvedCSeq) REGISTER",
            "Contact: <sip:\(identity.imsi)@\(hostToken):\(contactPort)>\(contactSuffix)",
            "Expires: 3600",
            "Supported: \(securityVerify != nil ? "path, gruu, sec-agree" : "sec-agree")",
            "Require: sec-agree",
            "Proxy-Require: sec-agree",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
            "Authorization: \(authHeader)"
        ]
        if let securityClient {
            lines.append("Security-Client: \(securityClient)")
        }
        if let securityVerify {
            lines.append("Security-Verify: \(securityVerify)")
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    private func parseSecurityServer(_ header: String, ik: Data, ck: Data) -> GmIPsecParams? {
        // RFC 3329 §2.3.1: parse ALL comma-separated ipsec-3gpp clauses, filter strictly by supported
        // alg/ealg/prot/mod, and select the highest q-value (preserving server order on ties).
        let clauses = header.split(separator: ",")
        var candidates: [(index: Int, params: GmIPsecParams)] = []

        for (index, clause) in clauses.enumerated() {
            let parts = clause.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            guard parts.first == "ipsec-3gpp" else { continue }
            var map: [String: String] = [:]
            for p in parts.dropFirst() {
                if let eq = p.firstIndex(of: "=") {
                    let k = String(p[..<eq]).trimmingCharacters(in: .whitespaces)
                    var v = String(p[p.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
                    if v.hasPrefix("\"") && v.hasSuffix("\"") && v.count >= 2 {
                        v = String(v.dropFirst().dropLast())
                    }
                    map[k] = v
                }
            }
            guard let spiSStr = map["spi-s"], let spiS = UInt32(spiSStr),
                  let spiCStr = map["spi-c"], let spiC = UInt32(spiCStr),
                  let portSStr = map["port-s"], let portS = UInt16(portSStr),
                  let portCStr = map["port-c"], let portC = UInt16(portCStr) else {
                continue
            }
            if let prot = map["prot"], prot != "esp" { continue }
            if let mod = map["mod"], mod != "trans" { continue }

            let ealg = map["ealg"] ?? "null"
            guard ealg == "null" || ealg == "aes-cbc" else { continue }

            let algStr = map["alg"] ?? "hmac-sha-1-96"
            guard let authAlg = GmIPsecParams.AuthAlg(rawValue: algStr) else { continue }

            let qVal = map["q"].flatMap(Double.init) ?? 0.0
            let params = GmIPsecParams(
                serverSPI: spiS,
                clientSPI: spiC,
                serverPortS: portS,
                serverPortC: portC,
                ealgNull: ealg == "null",
                authAlg: authAlg,
                qValue: qVal,
                ikKey: ik,
                ckKey: ck
            )
            candidates.append((index: index, params: params))
        }

        candidates.sort { lhs, rhs in
            if lhs.params.qValue != rhs.params.qValue {
                return lhs.params.qValue > rhs.params.qValue
            }
            return lhs.index < rhs.index
        }
        return candidates.first?.params
    }

    private func parseSIPResponse(_ text: String) -> (statusCode: Int, reason: String, headers: [String: String]) {
        let lines = text.components(separatedBy: "\r\n")
        var code = 0
        var reason = ""
        if let first = lines.first {
            let parts = first.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            if parts.count >= 2 { code = Int(parts[1]) ?? 0 }
            if parts.count >= 3 { reason = String(parts[2]) }
        }
        var headers: [String: String] = [:]
        var lastKey: String?
        for line in lines.dropFirst() {
            if line.isEmpty { break }
            // RFC 3261 §7.3.1: unfold multi-line SIP headers starting with SP/HTAB
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), let key = lastKey {
                headers[key] = (headers[key] ?? "") + " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                // RFC 3261 §7.3.1: preserve repeated headers (Via, Record-Route, P-Associated-URI, Service-Route, etc.)
                if let existing = headers[k], !existing.isEmpty {
                    headers[k] = existing + ", " + v
                } else {
                    headers[k] = v
                }
                lastKey = k
            }
        }
        return (code, reason, headers)
    }

    private func parseDigestParams(_ header: String) -> [String: String] {
        var result: [String: String] = [:]
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleaned: String
        if trimmed.lowercased().hasPrefix("digest ") {
            cleaned = String(trimmed.dropFirst(7))
        } else {
            cleaned = trimmed
        }
        // Split on commas outside double quotes
        var parts: [String] = []
        var current = ""
        var inQuotes = false
        for ch in cleaned {
            if ch == "\"" { inQuotes.toggle() }
            if ch == "," && !inQuotes {
                parts.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }

        for rawPair in parts {
            let pair = rawPair.trimmingCharacters(in: .whitespaces)
            guard let eq = pair.firstIndex(of: "=") else { continue }
            let key = pair[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            var val = pair[pair.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if val.hasPrefix("\"") && val.hasSuffix("\"") && val.count >= 2 {
                val = String(val.dropFirst().dropLast())
            }
            result[key] = val
        }
        return result
    }

    private func saveActiveContext(
        localIP: String,
        pcscfIP: String,
        useIPv6: Bool,
        homeDomain: String,
        impu: String,
        associatedURI: String?,
        serviceRoute: String?,
        securityVerify: String?,
        gm: GmIPsecParams?
    ) {
        activeLocalIP = localIP
        activePCSCFIP = pcscfIP
        activeUseIPv6 = useIPv6
        activeHomeDomain = homeDomain
        activeIMPU = impu
        activeAssociatedURI = associatedURI
        activeServiceRoute = serviceRoute
        activeSecurityVerify = securityVerify
        gmLock.lock()
        activeGm = gm
        gmLock.unlock()
    }

    private func currentViaPort() -> UInt16 {
        gmLock.lock()
        let port = activeGm != nil ? clientPortS : localPort
        gmLock.unlock()
        return port
    }

    private func snapshotActiveGm() -> GmIPsecParams? {
        gmLock.lock()
        let gm = activeGm
        gmLock.unlock()
        return gm
    }

    private func nextCSeq() -> Int {
        cseqLock.lock()
        defer { cseqLock.unlock() }
        cseq += 1
        return cseq
    }

    private func currentCSeq() -> Int {
        cseqLock.lock()
        defer { cseqLock.unlock() }
        return cseq
    }

    /// Sends a periodic SIP re-REGISTER over the active Gm IPsec/ESP tunnel so IMS registration does not expire overnight.
    func sendReRegister() async {
        guard !activePCSCFIP.isEmpty else { return }
        let seq = nextCSeq()
        gmLock.lock()
        let viaPort = activeGm != nil ? clientPortS : localPort
        gmLock.unlock()
        let impi = "\(identity.imsi)@\(activeHomeDomain)"
        let reAuth = "Digest username=\"\(impi)\", realm=\"\(activeHomeDomain)\", nonce=\"\", uri=\"sip:\(activeHomeDomain)\", response=\"\""
        let req = buildRegister(
            localIP: activeLocalIP,
            useIPv6: activeUseIPv6,
            homeDomain: activeHomeDomain,
            impu: activeIMPU,
            viaPort: viaPort,
            contactPort: viaPort,
            authHeader: reAuth,
            securityClient: activeSecurityVerify != nil ? securityClientHeader() : nil,
            securityVerify: activeSecurityVerify,
            cseqValue: seq
        )
        do {
            try await sendSIPDatagram(Data(req.utf8), label: "SIP re-REGISTER")
            log("↻ 已发送定期 SIP re-REGISTER 续期 (CSeq=\(seq))")
        } catch {
            log("⚠️ SIP re-REGISTER 发送失败：\(error.localizedDescription)")
        }
    }

    private func handleReRegister401(wwwAuth: String) async {
        cseqLock.lock()
        guard !reRegisterAuthInFlight else {
            cseqLock.unlock()
            return
        }
        reRegisterAuthInFlight = true
        cseqLock.unlock()
        defer {
            cseqLock.lock()
            reRegisterAuthInFlight = false
            cseqLock.unlock()
        }

        let params = parseDigestParams(wwwAuth)
        var rawNonce = (params["nonce"] ?? "").replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\t", with: "")
        while rawNonce.count % 4 != 0 { rawNonce.append("=") }
        guard let realm = params["realm"], !realm.isEmpty,
              !rawNonce.isEmpty,
              let nonceBytes = Data(base64Encoded: rawNonce, options: .ignoreUnknownCharacters),
              nonceBytes.count >= 32 else {
            log("⚠️ re-REGISTER 401 缺少有效 nonce/realm")
            return
        }
        let nonceB64 = params["nonce"] ?? rawNonce
        let qop = params["qop"]
        let opaque = params["opaque"]
        let rand = nonceBytes.subdata(in: 0..<16)
        let autn = nonceBytes.subdata(in: 16..<32)

        do {
            let authResult = try await usimAuth(rand, autn)
            let impi = "\(identity.imsi)@\(activeHomeDomain)"
            let digestURI = "sip:\(activeHomeDomain)"
            switch authResult {
            case .syncFailure(let auts):
                let seq = nextCSeq()
                gmLock.lock()
                let viaPort = activeGm != nil ? clientPortS : localPort
                gmLock.unlock()
                let resyncAuth = "Digest username=\"\(impi)\", realm=\"\(realm)\", nonce=\"\(nonceB64)\", uri=\"\(digestURI)\", response=\"\", auts=\"\(auts.base64EncodedString())\""
                let req = buildRegister(
                    localIP: activeLocalIP,
                    useIPv6: activeUseIPv6,
                    homeDomain: activeHomeDomain,
                    impu: activeIMPU,
                    viaPort: viaPort,
                    contactPort: viaPort,
                    authHeader: resyncAuth,
                    securityClient: activeSecurityVerify != nil ? securityClientHeader() : nil,
                    securityVerify: activeSecurityVerify,
                    cseqValue: seq
                )
                try await sendSIPDatagram(Data(req.utf8), label: "SIP re-REGISTER (AUTS)")
                log("↻ re-REGISTER SQN 不同步，已发送 AUTS 同步 (CSeq=\(seq))")

            case .success(let res, _, _):
                let nc = "00000001"
                let cnonce = String(UUID().uuidString.prefix(8)).lowercased()
                let responseHex = computeAKAv1MD5Response(
                    username: impi,
                    realm: realm,
                    resBytes: res,
                    method: "REGISTER",
                    uri: digestURI,
                    nonce: nonceB64,
                    qop: qop,
                    nc: nc,
                    cnonce: cnonce
                )
                var authParts = [
                    "username=\"\(impi)\"",
                    "realm=\"\(realm)\"",
                    "nonce=\"\(nonceB64)\"",
                    "uri=\"\(digestURI)\"",
                    "response=\"\(responseHex)\"",
                    "algorithm=AKAv1-MD5"
                ]
                if let qop, qop.contains("auth") {
                    authParts.append("qop=auth")
                    authParts.append("nc=\(nc)")
                    authParts.append("cnonce=\"\(cnonce)\"")
                }
                if let opaque {
                    authParts.append("opaque=\"\(opaque)\"")
                }
                let seq = nextCSeq()
                gmLock.lock()
                let viaPort = activeGm != nil ? clientPortS : localPort
                gmLock.unlock()
                let req = buildRegister(
                    localIP: activeLocalIP,
                    useIPv6: activeUseIPv6,
                    homeDomain: activeHomeDomain,
                    impu: activeIMPU,
                    viaPort: viaPort,
                    contactPort: viaPort,
                    authHeader: "Digest " + authParts.joined(separator: ", "),
                    securityClient: activeSecurityVerify != nil ? securityClientHeader() : nil,
                    securityVerify: activeSecurityVerify,
                    cseqValue: seq
                )
                try await sendSIPDatagram(Data(req.utf8), label: "SIP re-REGISTER [401 auth]")
                log("✅ 已响应 re-REGISTER 401 质询并重发鉴权注册 (CSeq=\(seq))")
            }
        } catch {
            log("⚠️ re-REGISTER 401 重鉴权失败：\(error.localizedDescription)")
        }
    }

    private static func parseRegistrationExpires(headers: [String: String]) -> Int {
        if let contact = headers["contact"] {
            let parts = contact.split(separator: ";")
            for part in parts {
                let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                if kv.count == 2 && kv[0].lowercased() == "expires",
                   let secs = Int(kv[1].trimmingCharacters(in: .whitespacesAndNewlines)),
                   secs >= 60 {
                    return min(secs, 7200)
                }
            }
        }
        if let raw = headers["expires"],
           let secs = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
           secs >= 60 {
            return min(secs, 7200)
        }
        return 3600
    }

    /// Best-effort SIP SUBSCRIBE (Event: reg) after REGISTER 200 OK so P-CSCF keeps the registration & pushes SMS/NOTIFY.
    func sendSubscribeReg() async {
        guard !activePCSCFIP.isEmpty else { return }
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = currentViaPort()
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let prefURI = preferredIdentityURI()
        cseqLock.lock()
        subscribeCSeq += 1
        let subSeq = subscribeCSeq
        let subCallID = subscribeCallID
        cseqLock.unlock()
        var lines = [
            "SUBSCRIBE \(prefURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(prefURI)>;tag=\(String(UUID().uuidString.prefix(8)).lowercased())",
            "To: <\(prefURI)>",
            "Call-ID: \(subCallID)",
            "CSeq: \(subSeq) SUBSCRIBE",
            "Event: reg",
            "Expires: 3600",
            "Contact: <sip:\(identity.imsi)@\(hostToken):\(viaPort)>",
            "Accept: application/reginfo+xml",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)"
        ]
        if let sr = activeServiceRoute, !sr.isEmpty {
            lines.append("Route: \(sr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            lines.append("Require: sec-agree")
            lines.append("Proxy-Require: sec-agree")
            lines.append("Security-Verify: \(sv)")
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        let sipData = Data(lines.joined(separator: "\r\n").utf8)
        do {
            try await sendSIPDatagram(sipData, label: "SIP SUBSCRIBE reg")
            log("→ 已发送 SIP SUBSCRIBE reg (\(prefURI))")
        } catch {
            log("⚠️ SUBSCRIBE reg 发送失败（忽略）：\(error.localizedDescription)")
        }
    }

    /// Starts listening for unsolicited inbound SIP MESSAGE (SMS) and NOTIFY packets over the ESP tunnel.
    func startIncomingListener(onIncomingSMS: @escaping @Sendable (String, String, SMSPDU.ConcatInfo?) -> Void) {
        rxStateLock.withLock { self.onIncomingSMS = onIncomingSMS }
        session.setIncomingESPHandler { [weak self] espIn in
            guard let self else { return }
            self.handleInboundESPPacket(espIn)
        }
    }

    func stopIncomingListener() {
        smsRelay.stop()
        rxStateLock.withLock { self.onIncomingSMS = nil }
        withCallLock {
            self.onCallStateChanged = nil
            callsStopped = true
        }
        clearCallState()
        withCallLock {
            cancelledCallIDs.removeAll()
            cancelledCallContexts.removeAll()
        }
        session.setIncomingESPHandler(nil)
        rxStateLock.lock()
        ipv4FragBuffers.removeAll()
        ipv6FragBuffers.removeAll()
        recentSMSFingerprints.removeAll()
        rxStateLock.unlock()
    }

    private func withCallLock<T>(_ body: () -> T) -> T {
        callLock.lock()
        defer { callLock.unlock() }
        return body()
    }

    func setCallStateHandler(_ handler: (@Sendable (VoWiFiCallState, UInt64) -> Void)?) {
        withCallLock {
            onCallStateChanged = handler
        }
    }

    func setCallMuted(_ muted: Bool) {
        rtpEngine.setMuted(muted)
    }

    func setCallSpeaker(_ enabled: Bool) {
        rtpEngine.setSpeaker(enabled)
    }

    func sendDTMF(_ digit: Character) {
        let info: (pt: UInt8, rate: Int, connected: Bool) = withCallLock {
            (activeCallDTMFPT, activeCallDTMFRate, activeCallConnected)
        }
        guard info.connected else { return }
        log("🔢 发送 DTMF: \(digit) (PT=\(info.pt), \(info.rate)Hz)")
        rtpEngine.sendDTMF(digit, payloadType: info.pt, clockRate: info.rate)
    }

    /// Initiates an outgoing VoWiFi voice call (SIP INVITE + SDP AMR-WB/AMR/G.711 with 488 auto-probe).
    func makeCall(to destination: String) async throws {
        try await sendInvite(to: destination, probeIndex: 0)
    }

    private func sendInvite(to destination: String, probeIndex: Int, replacing previousID: String? = nil) async throws {
        guard !activePCSCFIP.isEmpty else {
            throw IMSClientError.missingConfig("IMS 尚未注册就绪")
        }
        guard let cleanDest = DialAddress.normalize(destination) else {
            throw IMSClientError.missingConfig("请输入有效的拨号号码")
        }

        let profiles = SDPProbeProfile.ordered(forPLMN: identity.plmn)
        let profile = profiles[min(max(0, probeIndex), profiles.count - 1)]

        let newCallID = UUID().uuidString.lowercased()
        let newFromTag = String(UUID().uuidString.prefix(8)).lowercased()
        let newBranch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let rtpPort = UInt16(Int.random(in: 16384...32760) & ~1)
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = currentViaPort()
        let prefURI = preferredSMSIdentityURI()
        let reqURI = "sip:\(cleanDest)@\(activeHomeDomain);user=phone"
        let fromHeader = "<\(prefURI)>;tag=\(newFromTag)"
        let toHeader = "<\(reqURI)>"

        let sdp = buildSDP(localIP: activeLocalIP, useIPv6: activeUseIPv6, rtpPort: rtpPort, answerCodec: nil, probeProfile: profile)
        let sdpData = Data(sdp.utf8)

        var lines = [
            "INVITE \(reqURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(newBranch);rport",
            "Max-Forwards: 70",
            "From: \(fromHeader)",
            "To: \(toHeader)",
            "Call-ID: \(newCallID)",
            "CSeq: 1 INVITE",
            "Contact: <sip:\(identity.imsi)@\(hostToken):\(viaPort)>;+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\"",
            "P-Preferred-Service: urn:urn-7:3gpp-service.ims.icsi.mmtel",
            "P-Preferred-Identity: <\(prefURI)>",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
            "Content-Type: application/sdp",
            "Content-Length: \(sdpData.count)"
        ]
        if let sr = activeServiceRoute, !sr.isEmpty {
            lines.append("Route: \(sr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            lines.append("Require: sec-agree")
            lines.append("Proxy-Require: sec-agree")
            lines.append("Security-Verify: \(sv)")
        }
        lines.append("")
        lines.append("")
        var packet = Data(lines.joined(separator: "\r\n").utf8)
        packet.append(sdpData)

        let reserved = withCallLock {
            guard !callsStopped, activeCallID == previousID, !activeCallEnding else { return false }
            activeCallID = newCallID
            activeCallFromTag = newFromTag
            activeCallToTag = nil
            activeCallFromHeader = fromHeader
            activeCallToHeader = toHeader
            activeCallRemoteTarget = reqURI
            activeCallRemoteIP = ""
            activeCallRemoteRTPPort = 0
            activeCallCodec = .defaultPCMU
            activeCallDTMFPT = 101
            activeCallDTMFRate = (profile == .avpfOA0) ? 16000 : 8000
            activeCallLocalRTPPort = rtpPort
            activeCallCSeq = 1
            activeCallBranch = newBranch
            activeCallNumber = cleanDest
            activeCallConnected = false
            activeCallIsIncoming = false
            activeCallEarlyMediaStarted = false
            activeCallMediaKey = ""
            activeCallRecordRoute = nil
            activeIncomingInviteHeaders = nil
            activeCallProbeIndex = probeIndex
            activeCallAutoProbeEnabled = true
            return true
        }
        guard reserved else { return }

        log("📞 呼叫 \(cleanDest) [\(probeIndex + 1)/\(profiles.count): \(profile.label)] (INVITE \(packet.count)B, SDP \(sdpData.count)B, RTP :\(rtpPort))")
        if probeIndex == 0 {
            publishCallState(.calling(cleanDest), callID: newCallID)
        }
        do {
            try await sendSIPDatagram(packet, label: "SIP INVITE #\(probeIndex + 1)")
        } catch {
            clearCallState(callID: newCallID, reason: "呼叫发送失败：\(error.localizedDescription)")
        }
    }

    /// Answers a pending incoming SIP INVITE with 200 OK + SDP and starts bidirectional RTP.
    func answerIncomingCall(expectedCallID: String) async {
        guard let snap = withCallLock({ () -> (headers: [String: String], callID: String, localRTP: UInt16, codec: VoWiFiAudioCodec, remoteIP: String, remotePort: UInt16, toTag: String, number: String)? in
            guard let headers = activeIncomingInviteHeaders,
                  let callIDVal = activeCallID,
                  callIDVal == expectedCallID, !activeCallConnected, !activeCallEnding else {
                return nil
            }
            let toTag = activeCallToTag ?? String(UUID().uuidString.prefix(8)).lowercased()
            activeCallToTag = toTag
            activeCallConnected = true
            return (headers, callIDVal, activeCallLocalRTPPort, activeCallCodec, activeCallRemoteIP, activeCallRemoteRTPPort, toTag, activeCallNumber)
        }) else {
            return
        }
        let headers = snap.headers
        let callIDVal = snap.callID
        let localRTP = snap.localRTP
        let codec = snap.codec
        let remoteIP = snap.remoteIP
        let remotePort = snap.remotePort
        let toTag = snap.toTag
        let number = snap.number

        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = currentViaPort()
        let sdp = buildSDP(localIP: activeLocalIP, useIPv6: activeUseIPv6, rtpPort: localRTP, answerCodec: codec)
        let sdpData = Data(sdp.utf8)

        var toHdr = headers["to"] ?? "<\(activeIMPU)>"
        if !toHdr.lowercased().contains("tag=") {
            toHdr += ";tag=\(toTag)"
        }

        var lines = ["SIP/2.0 200 OK"]
        for key in ["via", "record-route", "from"] {
            if let val = headers[key] {
                let title = key.split(separator: "-").map { $0.capitalized }.joined(separator: "-")
                lines.append("\(title): \(val)")
            }
        }
        lines.append("To: \(toHdr)")
        lines.append("Call-ID: \(callIDVal)")
        if let cs = headers["cseq"] {
            lines.append("CSeq: \(cs)")
        }
        lines.append("Contact: <sip:\(identity.imsi)@\(hostToken):\(viaPort)>;+g.3gpp.icsi-ref=\"urn%3Aurn-7%3A3gpp-service.ims.icsi.mmtel\"")
        lines.append("Content-Type: application/sdp")
        lines.append("Content-Length: \(sdpData.count)")
        lines.append("")
        lines.append("")
        var packet = Data(lines.joined(separator: "\r\n").utf8)
        packet.append(sdpData)

        do {
            try await sendSIPDatagram(packet, label: "SIP 200 OK (INVITE)")
        } catch {
            if withCallLock({ activeCallID == callIDVal && !activeCallEnding }) {
                clearCallState(callID: callIDVal, reason: "接听失败：\(error.localizedDescription)")
            }
            return
        }
        guard withCallLock({ activeCallID == callIDVal && !activeCallEnding }) else { return }
        log("✅ 已接听来电 \(number)，启动 \(codec.displayName) RTP (\(remoteIP):\(remotePort))")
        if startRTPMedia(callID: callIDVal, remoteIP: remoteIP, remotePort: remotePort, codec: codec) {
            publishCallState(.connected(number, Date()), callID: callIDVal)
        } else {
            await hangupCall(expectedCallID: callIDVal, reason: "无法启动通话音频，请检查麦克风和音频设备")
        }
    }

    /// Rejects an incoming call, cancels an outgoing call, or terminates a connected call with BYE.
    func hangupCall(expectedCallID: String? = nil, reason: String = "已挂断") async {
        guard let snap = withCallLock({ () -> (callID: String, connected: Bool, isIncoming: Bool, incomingHeaders: [String: String]?, remoteTarget: String, fromHdr: String, toHdr: String, branch: String, origCSeq: Int, nextCSeq: Int, recRoute: String?)? in
            guard let callIDVal = activeCallID, !activeCallEnding,
                  expectedCallID == nil || expectedCallID == callIDVal else { return nil }
            activeCallEnding = true
            callEvents &+= 1
            var toHdr = activeCallToHeader
            if let t = activeCallToTag, !toHdr.lowercased().contains("tag=") {
                toHdr += ";tag=\(t)"
            }
            let origCSeq = activeCallCSeq
            let nextCSeq = origCSeq + 1
            activeCallCSeq = nextCSeq
            return (callIDVal, activeCallConnected, activeCallIsIncoming, activeIncomingInviteHeaders, activeCallRemoteTarget, activeCallFromHeader, toHdr, activeCallBranch, origCSeq, nextCSeq, activeCallRecordRoute)
        }) else {
            return
        }
        let callIDVal = snap.callID
        let connected = snap.connected
        let isIncoming = snap.isIncoming
        let incomingHeaders = snap.incomingHeaders
        let remoteTarget = snap.remoteTarget
        let fromHdr = snap.fromHdr
        let toHdr = snap.toHdr
        let branch = snap.branch
        let origCSeq = snap.origCSeq
        let nextCSeq = snap.nextCSeq
        let recRoute = snap.recRoute

        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = currentViaPort()

        if isIncoming && !connected, let incomingHeaders {
            var lines = ["SIP/2.0 486 Busy Here"]
            for key in ["via", "from", "call-id", "cseq"] {
                if let val = incomingHeaders[key] {
                    let title = key.split(separator: "-").map { $0.capitalized }.joined(separator: "-")
                    lines.append("\(title): \(val)")
                }
            }
            lines.append("To: \(toHdr)")
            lines.append("Content-Length: 0")
            lines.append("")
            lines.append("")
            try? await sendSIPDatagram(Data(lines.joined(separator: "\r\n").utf8), label: "SIP 486 Busy Here")
            log("📵 已拒接来电")
        } else if connected {
            var lines = [
                "BYE \(remoteTarget) SIP/2.0",
                "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=z9hG4bK-\(UUID().uuidString.prefix(8).lowercased());rport",
                "Max-Forwards: 70",
                "From: \(isIncoming ? toHdr : fromHdr)",
                "To: \(isIncoming ? fromHdr : toHdr)",
                "Call-ID: \(callIDVal)",
                "CSeq: \(nextCSeq) BYE"
            ]
            if let rr = recRoute ?? activeServiceRoute, !rr.isEmpty {
                lines.append("Route: \(rr)")
            }
            if let sv = activeSecurityVerify, !sv.isEmpty {
                lines.append("Require: sec-agree")
                lines.append("Proxy-Require: sec-agree")
                lines.append("Security-Verify: \(sv)")
            }
            lines.append("Content-Length: 0")
            lines.append("")
            lines.append("")
            try? await sendSIPDatagram(Data(lines.joined(separator: "\r\n").utf8), label: "SIP BYE")
            log("📞 已发送 BYE 挂断通话")
        } else {
            var lines = [
                "CANCEL \(remoteTarget) SIP/2.0",
                "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
                "Max-Forwards: 70",
                "From: \(fromHdr)",
                "To: \(toHdr)",
                "Call-ID: \(callIDVal)",
                "CSeq: \(origCSeq) CANCEL"
            ]
            if let sr = activeServiceRoute, !sr.isEmpty {
                lines.append("Route: \(sr)")
            }
            if let sv = activeSecurityVerify, !sv.isEmpty {
                lines.append("Require: sec-agree")
                lines.append("Proxy-Require: sec-agree")
                lines.append("Security-Verify: \(sv)")
            }
            lines.append("Content-Length: 0")
            lines.append("")
            lines.append("")
            // Track cancelled Call-ID separately so activeCallID clears immediately (new incoming calls
            // won't be rejected with 486 Busy Here) while 487 Request Terminated is cleanly ACKed.
            withCallLock {
                cancelledCallIDs.insert(callIDVal)
                cancelledCallContexts[callIDVal] = (
                    remoteTarget: remoteTarget,
                    fromHdr: fromHdr,
                    cseq: origCSeq,
                    route: recRoute,
                    branch: branch
                )
            }
            clearCallState(callID: callIDVal, reason: reason)
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 8_000_000_000)
                guard let self else { return }
                self.withCallLock {
                    self.cancelledCallIDs.remove(callIDVal)
                    self.cancelledCallContexts.removeValue(forKey: callIDVal)
                }
            }
            try? await sendSIPDatagram(Data(lines.joined(separator: "\r\n").utf8), label: "SIP CANCEL")
            log("📞 已发送 CANCEL 取消呼叫")
            return
        }

        clearCallState(callID: callIDVal, reason: reason)
    }

    private func clearCallState(callID: String? = nil, reason: String? = nil) {
        mediaLifecycleLock.lock()
        defer { mediaLifecycleLock.unlock() }
        let stats: (tx: Int, rx: Int, hadCall: Bool)? = withCallLock {
            guard callID == nil || activeCallID == callID else { return nil }
            let had = (activeCallID != nil)
            let tx = rtpTxCount
            let rx = rtpRxCount
            rtpTxCount = 0
            rtpRxCount = 0
            activeCallID = nil
            activeCallEnding = false
            callEvents &+= 1
            if let reason { onCallStateChanged?(.ended(reason), callEvents) }
            activeCallFromTag = ""
            activeCallToTag = nil
            activeCallFromHeader = ""
            activeCallToHeader = ""
            activeCallRemoteTarget = ""
            activeCallRecordRoute = nil
            activeCallRemoteIP = ""
            activeCallRemoteRTPPort = 0
            activeCallLocalRTPPort = 0
            activeCallConnected = false
            activeCallIsIncoming = false
            activeCallEarlyMediaStarted = false
            activeCallMediaKey = ""
            activeIncomingInviteHeaders = nil
            activeCallAutoProbeEnabled = false
            return (tx, rx, had)
        }
        guard let stats else { return }
        rtpEngine.stop()
        if stats.hadCall && (stats.tx > 0 || stats.rx > 0) {
            log("   [RTP 统计] 发送=\(stats.tx) 包, 接收=\(stats.rx) 包")
        }
    }

    private func startRTPMedia(callID: String, remoteIP: String, remotePort: UInt16, codec: VoWiFiAudioCodec) -> Bool {
        guard !remoteIP.isEmpty, remotePort > 0 else {
            log("⚠️ SDP 缺少远端 RTP 地址")
            return false
        }
        mediaLifecycleLock.lock()
        defer { mediaLifecycleLock.unlock() }
        guard let params = withCallLock({ () -> (localRTP: UInt16, localIP: String, useIPv6: Bool)? in
            guard activeCallID == callID, !activeCallEnding, !callsStopped else { return nil }
            rtpTxCount = 0
            rtpRxCount = 0
            return (activeCallLocalRTPPort, activeLocalIP, activeUseIPv6)
        }) else { return false }

        rtpEngine.stop(resetControls: false)
        let started = rtpEngine.start(codec: codec) { [weak self] rtpPacket in
            guard let self, self.withCallLock({ self.activeCallID == callID && !self.activeCallEnding }) else { return }
            self.sendRTPPacket(rtpPacket, localIP: params.localIP, localPort: params.localRTP, remoteIP: remoteIP, remotePort: remotePort, useIPv6: params.useIPv6)
        }
        return started && withCallLock { activeCallID == callID && !activeCallEnding }
    }

    private func sendRTPPacket(_ rtpData: Data, localIP: String, localPort: UInt16, remoteIP: String, remotePort: UInt16, useIPv6: Bool) {
        let count = withCallLock { () -> Int in
            rtpTxCount += 1
            return rtpTxCount
        }
        if count == 1 {
            log("   [RTP TX] 首包已发 → \(remoteIP):\(remotePort) (\(rtpData.count)B)")
        }
        if useIPv6 {
            guard let udp = IPv6UDPPacket.buildUDP(srcIP: localIP, srcPort: localPort, dstIP: remoteIP, dstPort: remotePort, payload: rtpData),
                  let pkt = IPv6UDPPacket.buildPacket(srcIP: localIP, dstIP: remoteIP, nextHeader: 17, payload: udp) else {
                return
            }
            session.sendESPDatagramQuiet(tunnel: tunnel, ipPacket: pkt, nextHeader: 41)
        } else {
            guard let pkt = IPv4UDPPacket.build(srcIP: localIP, srcPort: localPort, dstIP: remoteIP, dstPort: remotePort, payload: rtpData) else {
                return
            }
            session.sendESPDatagramQuiet(tunnel: tunnel, ipPacket: pkt, nextHeader: 4)
        }
    }

    private func buildSDP(
        localIP: String,
        useIPv6: Bool,
        rtpPort: UInt16,
        answerCodec: VoWiFiAudioCodec?,
        probeProfile: SDPProbeProfile = .oa0
    ) -> String {
        let addrType = useIPv6 ? "IP6" : "IP4"
        var lines = [
            "v=0",
            "o=- \(UInt32.random(in: 10000...999999)) 1 IN \(addrType) \(localIP)",
            "s=-",
            "c=IN \(addrType) \(localIP)",
            "t=0 0"
        ]
        if let c = answerCodec {
            let rate = Int(c.kind.sampleRate)
            lines.append("m=audio \(rtpPort) RTP/AVP \(c.payloadType) 101")
            lines.append("b=AS:\(c.kind == .amrWB ? 49 : (c.kind == .amrNB ? 37 : 80))")
            lines.append("a=rtpmap:\(c.payloadType) \(c.kind.rawValue)/\(rate)")
            if c.kind == .amrWB || c.kind == .amrNB {
                lines.append("a=fmtp:\(c.payloadType) octet-align=\(c.octetAligned ? 1 : 0)")
            }
            lines.append("a=rtpmap:101 telephone-event/8000")
        } else {
            switch probeProfile {
            case .oa0:
                lines.append("m=audio \(rtpPort) RTP/AVP 104 102 8 101")
                lines.append("b=AS:49")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 octet-align=0")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:8 PCMA/8000")
                lines.append("a=rtpmap:101 telephone-event/8000")
            case .oa1Mode:
                lines.append("m=audio \(rtpPort) RTP/AVP 104 102 101")
                lines.append("b=AS:49")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 mode-change-capability=2;max-red=0;octet-align=1")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 mode-change-capability=2;max-red=0;octet-align=1")
                lines.append("a=rtpmap:101 telephone-event/8000")
            case .avpfOA0:
                lines.append("m=audio \(rtpPort) RTP/AVPF 104 102 101")
                lines.append("b=AS:49")
                lines.append("b=RS:0")
                lines.append("b=RR:0")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 octet-align=0")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:101 telephone-event/16000")
            case .amrNBOA0:
                lines.append("m=audio \(rtpPort) RTP/AVP 102 8 0 101")
                lines.append("b=AS:37")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:8 PCMA/8000")
                lines.append("a=rtpmap:0 PCMU/8000")
                lines.append("a=rtpmap:101 telephone-event/8000")
            case .savpProbe:
                var key = [UInt8](repeating: 0, count: 30)
                _ = SecRandomCopyBytes(kSecRandomDefault, 30, &key)
                let keyB64 = Data(key).base64EncodedString()
                lines.append("m=audio \(rtpPort) RTP/SAVP 104 102 101")
                lines.append("b=AS:49")
                lines.append("a=crypto:1 AES_CM_128_HMAC_SHA1_80 inline:\(keyB64)")
                lines.append("a=rtpmap:104 AMR-WB/16000")
                lines.append("a=fmtp:104 octet-align=0")
                lines.append("a=rtpmap:102 AMR/8000")
                lines.append("a=fmtp:102 octet-align=0")
                lines.append("a=rtpmap:101 telephone-event/8000")
            }
        }
        lines.append("a=ptime:20")
        lines.append("a=sendrecv")
        lines.append("")
        return lines.joined(separator: "\r\n")
    }

    private func parseSDP(_ sdp: String) -> (ip: String, port: UInt16, codec: VoWiFiAudioCodec, dtmfPT: UInt8, dtmfRate: Int)? {
        var sessionIP: String?
        var mediaIP: String?
        var audioPort: UInt16 = 0
        var offeredPTs: [UInt8] = []
        var rtpmap: [UInt8: String] = [:]
        var fmtp: [UInt8: String] = [:]
        var inAudio = false

        for rawLine in sdp.components(separatedBy: CharacterSet.newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("c=IN IP4 ") || line.hasPrefix("c=IN IP6 ") {
                let parts = line.split(separator: " ")
                if parts.count >= 3 {
                    let addr = String(parts[2])
                    if inAudio { mediaIP = addr } else { sessionIP = addr }
                }
            } else if line.hasPrefix("m=") {
                if line.hasPrefix("m=audio ") {
                    inAudio = true
                    let parts = line.split(separator: " ")
                    if parts.count >= 4, let p = UInt16(parts[1]) {
                        audioPort = p
                        offeredPTs = parts[3...].compactMap { UInt8($0) }
                    }
                } else {
                    inAudio = false
                }
            } else if inAudio, line.hasPrefix("a=rtpmap:") {
                let body = line.dropFirst("a=rtpmap:".count)
                let parts = body.split(separator: " ", maxSplits: 1)
                if parts.count == 2, let pt = UInt8(parts[0]) {
                    rtpmap[pt] = String(parts[1]).uppercased()
                }
            } else if inAudio, line.hasPrefix("a=fmtp:") {
                let body = line.dropFirst("a=fmtp:".count)
                let parts = body.split(separator: " ", maxSplits: 1)
                if parts.count == 2, let pt = UInt8(parts[0]) {
                    fmtp[pt] = String(parts[1]).lowercased()
                }
            }
        }
        guard let ip = mediaIP ?? sessionIP, audioPort > 0 else { return nil }

        func makeCodec(pt: UInt8) -> VoWiFiAudioCodec? {
            if let mapping = rtpmap[pt] {
                let aligned = (fmtp[pt] ?? "").contains("octet-align=1")
                if mapping.hasPrefix("AMR-WB/") {
                    return VoWiFiAudioCodec(kind: .amrWB, payloadType: pt, octetAligned: aligned)
                }
                if mapping.hasPrefix("AMR/") {
                    return VoWiFiAudioCodec(kind: .amrNB, payloadType: pt, octetAligned: aligned)
                }
                if mapping.hasPrefix("PCMA/") {
                    return VoWiFiAudioCodec(kind: .pcma, payloadType: pt, octetAligned: true)
                }
                if mapping.hasPrefix("PCMU/") {
                    return VoWiFiAudioCodec(kind: .pcmu, payloadType: pt, octetAligned: true)
                }
            } else if pt == 8 {
                return VoWiFiAudioCodec(kind: .pcma, payloadType: 8, octetAligned: true)
            } else if pt == 0 {
                return VoWiFiAudioCodec(kind: .pcmu, payloadType: 0, octetAligned: true)
            }
            return nil
        }

        let candidates = offeredPTs.compactMap { makeCodec(pt: $0) }
        let priority: [VoWiFiCodecKind] = [.amrWB, .amrNB, .pcma, .pcmu]
        let chosen = priority.compactMap { kind in candidates.first(where: { $0.kind == kind }) }.first ?? .defaultPCMU

        var dtmfPT: UInt8 = 101
        var dtmfRate: Int = 8000
        for pt in offeredPTs {
            if let map = rtpmap[pt], map.hasPrefix("TELEPHONE-EVENT/") {
                dtmfPT = pt
                if let rStr = map.split(separator: "/").last, let r = Int(rStr) {
                    dtmfRate = r
                }
                break
            }
        }
        return (ip, audioPort, chosen, dtmfPT, dtmfRate)
    }

    /// Sends an SMS over IP (3GPP TS 24.011 RP-DATA wrapping TS 23.040 SMS-SUBMIT).
    func sendSMS(to destination: String, text: String, onSubmitted: @MainActor () -> Void) async -> SMSSubmission {
        guard !activePCSCFIP.isEmpty else { return .failed("IMS 尚未注册就绪") }
        guard let cleanDest = SMSPDU.normalizedDestination(destination) else {
            return .failed("请输入有效的电话号码或运营商短码")
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failed("短信内容为空")
        }
        let tpdus = SMSPDU.encodeSubmitParts(destination: cleanDest, text: text, msgRefStart: 0)
        guard !tpdus.isEmpty else { return .failed("短信最多支持 \(SMSPDU.maxSubmitParts) 段，请缩短正文") }
        let callIDs = tpdus.map { _ in UUID().uuidString.lowercased() }
        guard let refs = smsRelay.reserve(callIDs: callIDs) else {
            return .failed("当前连接无法分配短信引用，请稍后再试")
        }
        defer { smsRelay.retire(refs) }

        let overrideSMSC = customSMSC?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let smscSource: String
        let smsc: String
        if !overrideSMSC.isEmpty {
            smsc = overrideSMSC
            smscSource = "手动"
        } else if !identity.smsc.isEmpty {
            smsc = identity.smsc
            smscSource = "卡内EF_SMSP"
        } else {
            smsc = SMSPDU.presetSMSC(for: identity.plmn)
            smscSource = smsc.isEmpty ? "默认" : "预设"
        }

        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = currentViaPort()
        let prefURI = preferredSMSIdentityURI()
        let reqURI = smsc.isEmpty ? "sip:\(activeHomeDomain)" : "sip:\(smsc)@\(activeHomeDomain);user=phone"

        if tpdus.count > 1 {
            log("→ 发送长短信 SMS over IP 至 \(cleanDest) (\(text.count) 字, 共 \(tpdus.count) 段, SMSC=\(smsc.isEmpty ? "默认" : smsc) [\(smscSource)])")
        }

        var submitted = 0
        var failure: String?
        for (idx, encodedTPDU) in tpdus.enumerated() {
            let segRef = refs[idx]
            var tpdu = encodedTPDU
            tpdu[1] = segRef
            guard !Task.isCancelled, smsRelay.beginSending(segRef) else {
                failure = "发送已取消或连接已关闭"
                break
            }
            let rpData = SMSPDU.buildRPDataMS2Net(msgRef: segRef, tpdu: tpdu, smsc: smsc)
            let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"

            var headerLines = [
                "MESSAGE \(reqURI) SIP/2.0",
                "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
                "Max-Forwards: 70",
                "From: <\(prefURI)>;tag=\(String(UUID().uuidString.prefix(8)).lowercased())",
                "To: <\(reqURI)>",
                "Call-ID: \(callIDs[idx])",
                "CSeq: 1 MESSAGE",
                "P-Preferred-Identity: <\(prefURI)>",
                "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
                "Request-Disposition: no-fork",
                "Content-Type: application/vnd.3gpp.sms",
                "Content-Length: \(rpData.count)"
            ]
            if let sr = activeServiceRoute, !sr.isEmpty {
                headerLines.append("Route: \(sr)")
            }
            if let sv = activeSecurityVerify, !sv.isEmpty {
                headerLines.append("Require: sec-agree")
                headerLines.append("Proxy-Require: sec-agree")
                headerLines.append("Security-Verify: \(sv)")
            }
            headerLines.append("")
            headerLines.append("")
            var packet = Data(headerLines.joined(separator: "\r\n").utf8)
            packet.append(rpData)

            if tpdus.count == 1 {
                log("→ 发送 SMS over IP 至 \(cleanDest) (\(text.count) 字, SMSC=\(smsc.isEmpty ? "默认" : smsc) [\(smscSource)], RP-DATA \(rpData.count)B)")
            } else {
                log("   ↳ 第 \(idx + 1)/\(tpdus.count) 段 (ref=\(segRef), RP-DATA \(rpData.count)B)")
            }
            do {
                try await sendSIPDatagram(packet, label: "SIP MESSAGE (SMS \(idx + 1)/\(tpdus.count))")
                submitted += 1
                await onSubmitted()
                if idx + 1 < tpdus.count { try await Task.sleep(for: .milliseconds(250)) }
            } catch {
                failure = error.localizedDescription
                break
            }
        }

        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(20))
        while true {
            let state = smsRelay.snapshot(refs)
            if state.stopped || Task.isCancelled || submitted == 0 ||
                state.replies.prefix(submitted).allSatisfy({ $0 != nil }) || clock.now >= deadline {
                let reason = failure ?? (state.stopped ? "等待期间连接已关闭" : (Task.isCancelled ? "等待已取消" : nil))
                return SMSRelayTracker.outcome(state.replies, submitted: submitted, failure: reason)
            }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// For MO SMS over IP (3GPP TS 24.341), prefer the `tel:` URI from P-Associated-URI
    /// (proven required on Lebara UK & VOXI; falling back to `sip:+...` then `activeIMPU`).
    private func preferredSMSIdentityURI() -> String {
        if let assoc = activeAssociatedURI {
            for part in assoc.split(separator: ",") {
                let s = part.trimmingCharacters(in: .whitespaces)
                if let l = s.firstIndex(of: "<"), let r = s.firstIndex(of: ">"), l < r {
                    let candidate = String(s[s.index(after: l)..<r])
                    if candidate.lowercased().hasPrefix("tel:") {
                        return candidate
                    }
                }
            }
        }
        return preferredIdentityURI()
    }

    private func preferredIdentityURI() -> String {
        if let assoc = activeAssociatedURI {
            let parts = assoc.split(separator: ",")
            var sipCandidate: String?
            var telCandidate: String?
            for part in parts {
                let s = part.trimmingCharacters(in: .whitespaces)
                if let l = s.firstIndex(of: "<"), let r = s.firstIndex(of: ">"), l < r {
                    let candidate = String(s[s.index(after: l)..<r])
                    let lower = candidate.lowercased()
                    if lower.hasPrefix("sip:+") && sipCandidate == nil {
                        sipCandidate = candidate
                    } else if lower.hasPrefix("tel:") && telCandidate == nil {
                        telCandidate = candidate
                    } else if lower.hasPrefix("sip:") && sipCandidate == nil {
                        sipCandidate = candidate
                    }
                }
            }
            // Prefer sip:+number, then tel:+number (Vodafone DE bars sip:IMSI@...), then any sip:
            if let sip = sipCandidate, sip.lowercased().hasPrefix("sip:+") { return sip }
            if let tel = telCandidate { return tel }
            if let sip = sipCandidate { return sip }
        }
        return activeIMPU
    }

    private func sendSIPDatagram(_ sipData: Data, label: String) async throws {
        VoWiFiPacketTracer.shared.recordSIP(isOutbound: true, sipData: sipData, srcPort: currentViaPort(), dstPort: remotePort)
        let outerNH: UInt8 = activeUseIPv6 ? 41 : 4
        let gmSnapshot: (esp: Data, portS: UInt16)? = try {
            gmLock.lock()
            defer { gmLock.unlock() }
            guard var gm = activeGm else { return nil }
            let udp: Data
            if activeUseIPv6 {
                guard let u6 = IPv6UDPPacket.buildUDP(srcIP: activeLocalIP, srcPort: clientPortC, dstIP: activePCSCFIP, dstPort: gm.serverPortS, payload: sipData) else {
                    throw IMSClientError.missingConfig("构造 Gm IPv6/UDP 失败")
                }
                udp = u6
            } else {
                let udpLen = UInt16(8 + sipData.count)
                udp = Data([
                    UInt8(clientPortC >> 8), UInt8(clientPortC & 0xFF),
                    UInt8(gm.serverPortS >> 8), UInt8(gm.serverPortS & 0xFF),
                    UInt8(udpLen >> 8), UInt8(udpLen & 0xFF),
                    0x00, 0x00
                ]) + sipData
            }
            let gmESP = try gm.wrapESP(udpDatagram: udp)
            activeGm = gm
            return (gmESP, gm.serverPortS)
        }()
        if let gmSnapshot {
            let gmESP = gmSnapshot.esp
            let frags: [Data]
            if activeUseIPv6 {
                frags = IPv6UDPPacket.buildFragments(srcIP: activeLocalIP, dstIP: activePCSCFIP, nextHeader: 50, payload: gmESP, maxPacketBytes: 1380)
            } else {
                guard let rawIP = IPv4UDPPacket.buildRawIPv4(srcIP: activeLocalIP, dstIP: activePCSCFIP, proto: 50, payload: gmESP) else {
                    throw IMSClientError.missingConfig("构造 Gm IPsec IPv4 包失败")
                }
                frags = IPv4UDPPacket.fragmentIPv4(rawIP, maxBytesPerFragment: 1276)
            }
            try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)
        } else {
            let frags: [Data]
            if activeUseIPv6 {
                guard let udp = IPv6UDPPacket.buildUDP(srcIP: activeLocalIP, srcPort: localPort, dstIP: activePCSCFIP, dstPort: remotePort, payload: sipData) else {
                    throw IMSClientError.missingConfig("构造 IPv6/UDP 失败")
                }
                frags = IPv6UDPPacket.buildFragments(srcIP: activeLocalIP, dstIP: activePCSCFIP, nextHeader: 17, payload: udp, maxPacketBytes: 1380)
            } else {
                frags = IPv4UDPPacket.buildFragments(srcIP: activeLocalIP, srcPort: localPort, dstIP: activePCSCFIP, dstPort: remotePort, payload: sipData)
            }
            try await session.sendESPPackets(tunnel: tunnel, ipPackets: frags, nextHeader: outerNH, label: label)
        }
    }

    private func reassembleIPv4IfNeeded(_ ipPacket: Data) -> Data? {
        guard ipPacket.count >= 20, (ipPacket[0] >> 4) == 4 else { return ipPacket }
        let ihl = Int(ipPacket[0] & 0x0F) * 4
        guard ihl >= 20, ipPacket.count >= ihl else { return nil }
        let totalLenField = Int((UInt16(ipPacket[2]) << 8) | UInt16(ipPacket[3]))
        let packetEnd = (totalLenField >= ihl && totalLenField <= ipPacket.count) ? totalLenField : ipPacket.count
        let flagsAndOffset = (UInt16(ipPacket[6]) << 8) | UInt16(ipPacket[7])
        let moreFrags = (flagsAndOffset & 0x2000) != 0
        let fragOffset = Int(flagsAndOffset & 0x1FFF) * 8
        guard moreFrags || fragOffset != 0 else {
            return packetEnd == ipPacket.count ? ipPacket : ipPacket.subdata(in: 0..<packetEnd)
        }

        let chunk = ipPacket.subdata(in: ihl..<packetEnd)
        guard !chunk.isEmpty, fragOffset + chunk.count <= 65_535 else { return nil }
        let ipID = (UInt16(ipPacket[4]) << 8) | UInt16(ipPacket[5])
        let proto = ipPacket[9]
        let key = "\(ipPacket[12]).\(ipPacket[13]).\(ipPacket[14]).\(ipPacket[15])-\(ipPacket[16]).\(ipPacket[17]).\(ipPacket[18]).\(ipPacket[19])-\(proto)-\(ipID)"
        let now = Date()

        rxStateLock.lock()
        defer { rxStateLock.unlock() }
        if ipv4FragBuffers.count >= 32 {
            ipv4FragBuffers = ipv4FragBuffers.filter { now.timeIntervalSince($0.value.createdAt) < 15 }
            if ipv4FragBuffers.count >= 32,
               let oldest = ipv4FragBuffers.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                ipv4FragBuffers.removeValue(forKey: oldest)
            }
        }
        var entry = ipv4FragBuffers[key] ?? (header: ipPacket.subdata(in: 0..<20), parts: [:], totalLen: nil, createdAt: now)
        if fragOffset == 0 {
            entry.header = ipPacket.subdata(in: 0..<20)
        }
        entry.parts[fragOffset] = chunk
        if !moreFrags {
            entry.totalLen = fragOffset + chunk.count
        }
        ipv4FragBuffers[key] = entry

        guard let totalPayloadLen = entry.totalLen, totalPayloadLen > 0, 20 + totalPayloadLen <= 65_535 else { return nil }
        var combined = Data(count: totalPayloadLen)
        var cursor = 0
        while cursor < totalPayloadLen {
            guard let part = entry.parts[cursor], !part.isEmpty else { return nil }
            guard cursor + part.count <= totalPayloadLen else {
                ipv4FragBuffers.removeValue(forKey: key)
                return nil
            }
            combined.replaceSubrange(cursor..<(cursor + part.count), with: part)
            cursor += part.count
        }
        ipv4FragBuffers.removeValue(forKey: key)

        var hdr = entry.header
        hdr[0] = 0x45 // IHL = 5 (20 bytes)
        let newTotal = UInt16(20 + totalPayloadLen)
        hdr[2] = UInt8(newTotal >> 8)
        hdr[3] = UInt8(newTotal & 0xFF)
        hdr[6] = 0x00
        hdr[7] = 0x00
        return hdr + combined
    }

    private func reassembleIPv6IfNeeded(_ p6: (nextHeader: UInt8, payload: Data)) -> (nextHeader: UInt8, payload: Data)? {
        guard p6.nextHeader == 44, p6.payload.count >= 8 else { return p6 }
        let b = [UInt8](p6.payload)
        let origNH = b[0]
        let offField = (UInt16(b[2]) << 8) | UInt16(b[3])
        let offset = Int(offField >> 3) * 8
        let more = (offField & 1) != 0
        let ident = (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7])
        let chunk = p6.payload.subdata(in: 8..<p6.payload.count)
        guard !chunk.isEmpty, offset + chunk.count <= 65_535 else { return nil }

        let now = Date()
        rxStateLock.lock()
        defer { rxStateLock.unlock() }
        if ipv6FragBuffers.count >= 32 {
            ipv6FragBuffers = ipv6FragBuffers.filter { now.timeIntervalSince($0.value.createdAt) < 15 }
            if ipv6FragBuffers.count >= 32,
               let oldest = ipv6FragBuffers.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                ipv6FragBuffers.removeValue(forKey: oldest)
            }
        }
        var entry = ipv6FragBuffers[ident] ?? (nextHeader: origNH, parts: [:], totalLen: nil, createdAt: now)
        entry.parts[offset] = chunk
        if !more {
            entry.totalLen = offset + chunk.count
        }
        ipv6FragBuffers[ident] = entry

        guard let totalLen = entry.totalLen, totalLen > 0, totalLen <= 65_535 else { return nil }
        var combined = Data(count: totalLen)
        var cursor = 0
        while cursor < totalLen {
            guard let part = entry.parts[cursor], !part.isEmpty else { return nil }
            guard cursor + part.count <= totalLen else {
                // Invalid overlapping/mismatched fragment length; drop buffer cleanly
                ipv6FragBuffers.removeValue(forKey: ident)
                return nil
            }
            combined.replaceSubrange(cursor..<(cursor + part.count), with: part)
            cursor += part.count
        }
        ipv6FragBuffers.removeValue(forKey: ident)
        return (entry.nextHeader, combined)
    }

    private func handleInboundESPPacket(_ espIn: Data) {
        guard let decapped = try? tunnel.decapsulate(espPacket: espIn) else {
            log("   [IMS RX] ESP 解封失败 (\(espIn.count)B)")
            return
        }
        callLock.lock()
        let localRTP = activeCallLocalRTPPort
        callLock.unlock()

        let innerIP = decapped.payload
        let rawSIP: Data?
        if activeUseIPv6, let parsed6 = IPv6UDPPacket.parsePacket(innerIP) {
            guard let p6 = reassembleIPv6IfNeeded(parsed6) else { return }
            if p6.nextHeader == 50, let gm = snapshotActiveGm(), let innerUDP = try? gm.unwrapESP(espPacket: p6.payload), innerUDP.count > 8 {
                rawSIP = innerUDP.subdata(in: 8..<innerUDP.count)
            } else if p6.nextHeader == 17, p6.payload.count > 8 {
                let dstP = (UInt16(p6.payload[2]) << 8) | UInt16(p6.payload[3])
                if localRTP != 0 && dstP == localRTP {
                    let rtp = p6.payload.subdata(in: 8..<p6.payload.count)
                    let rxCount = withCallLock { () -> Int in
                        rtpRxCount += 1
                        return rtpRxCount
                    }
                    if rxCount == 1 {
                        log("   [RTP RX] 首包已收 [IPv6] :\(dstP) (\(rtp.count)B)")
                    }
                    rtpEngine.playInboundRTP(rtp)
                    return
                }
                rawSIP = p6.payload.subdata(in: 8..<p6.payload.count)
            } else {
                log("   [IMS RX] 未处理的 IPv6 nextHeader=\(p6.nextHeader) (\(p6.payload.count)B)")
                rawSIP = nil
            }
        } else if !activeUseIPv6 {
            guard let reassembled4 = reassembleIPv4IfNeeded(innerIP) else { return }
            if let raw = IPv4UDPPacket.parseRawIPv4(reassembled4), raw.proto == 50, let gm = snapshotActiveGm(),
               let innerUDP = try? gm.unwrapESP(espPacket: raw.payload), innerUDP.count > 8 {
                rawSIP = innerUDP.subdata(in: 8..<innerUDP.count)
            } else if let udp = IPv4UDPPacket.parse(reassembled4) {
                if localRTP != 0 && udp.dstPort == localRTP {
                    let rxCount = withCallLock { () -> Int in
                        rtpRxCount += 1
                        return rtpRxCount
                    }
                    if rxCount == 1 {
                        log("   [RTP RX] 首包已收 [IPv4] :\(udp.dstPort) (\(udp.payload.count)B)")
                    }
                    rtpEngine.playInboundRTP(udp.payload)
                    return
                }
                rawSIP = udp.payload
            } else {
                log("   [IMS RX] 未识别的内层包 (\(reassembled4.count)B, nh=\(decapped.nextHeader))")
                rawSIP = nil
            }
        } else {
            log("   [IMS RX] 未识别的内层包 (\(innerIP.count)B, nh=\(decapped.nextHeader))")
            rawSIP = nil
        }

        guard let sipBytes = rawSIP, !sipBytes.isEmpty else { return }
        VoWiFiPacketTracer.shared.recordSIP(isOutbound: false, sipData: sipBytes, srcPort: remotePort, dstPort: currentViaPort())
        let sep = Data("\r\n\r\n".utf8)
        guard let range = sipBytes.range(of: sep),
              let headerText = String(data: sipBytes.subdata(in: 0..<range.lowerBound), encoding: .utf8) else {
            return
        }
        let bodyData = sipBytes.subdata(in: range.upperBound..<sipBytes.count)
        let lines = headerText.components(separatedBy: "\r\n")
        guard let firstLine = lines.first else { return }

        var headers: [String: String] = [:]
        var lastHeaderKey: String?
        for line in lines.dropFirst() {
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), let k = lastHeaderKey {
                headers[k] = (headers[k] ?? "") + " " + line.trimmingCharacters(in: .whitespaces)
                continue
            }
            if let colon = line.firstIndex(of: ":") {
                let k = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                if let existing = headers[k], !existing.isEmpty {
                    headers[k] = existing + ", " + v
                } else {
                    headers[k] = v
                }
                lastHeaderKey = k
            }
        }

        if firstLine.hasPrefix("SIP/2.0 ") {
            let parts = firstLine.split(separator: " ", maxSplits: 2)
            let code = parts.count >= 2 ? (Int(parts[1]) ?? 0) : 0
            let reason = parts.count >= 3 ? String(parts[2]) : ""
            if code > 0 {
                log("← [IMS RX] \(code) \(reason)")
                if code >= 400 {
                    let preview = headerText.replacingOccurrences(of: "\r\n", with: " | ").prefix(1000)
                    log("   [IMS 详情] \(preview)")
                    if !bodyData.isEmpty, let bodyText = String(data: bodyData, encoding: .utf8) {
                        log("   [IMS 体] \(bodyText.replacingOccurrences(of: "\r\n", with: " | ").prefix(400))")
                    }
                }
            }
            if code == 401,
               let cseqVal = headers["cseq"]?.uppercased(),
               cseqVal.contains("REGISTER"),
               let wwwAuth = headers["www-authenticate"] {
                Task { [weak self] in
                    await self?.handleReRegister401(wwwAuth: wwwAuth)
                }
                return
            }
            if code >= 300,
               headers["cseq"]?.uppercased().split(separator: " ").last == "MESSAGE",
               let callID = headers["call-id"] {
                smsRelay.reject(callID: callID, reason: "SIP MESSAGE 被拒绝（\(code) \(reason)）")
            }
            handleCallSIPResponse(code: code, reason: reason, headers: headers, bodyData: bodyData)
            return
        }

        if firstLine.hasPrefix("OPTIONS ") {
            sendSimple200OK(headers: headers)
            return
        }

        if firstLine.hasPrefix("INVITE ") {
            handleIncomingInvite(headers: headers, bodyData: bodyData)
            return
        }

        if firstLine.hasPrefix("ACK ") {
            return
        }

        if firstLine.hasPrefix("BYE ") {
            sendSimple200OK(headers: headers)
            callLock.lock()
            let matches = activeCallID != nil && headers["call-id"] == activeCallID
            callLock.unlock()
            if matches {
                log("📞 对方已挂断 (BYE)")
                clearCallState(callID: headers["call-id"], reason: "对方已挂断")
            }
            return
        }

        if firstLine.hasPrefix("CANCEL ") {
            sendSimple200OK(headers: headers)
            callLock.lock()
            let matches = activeCallID != nil && headers["call-id"] == activeCallID && !activeCallConnected
            let inviteHdrs = activeIncomingInviteHeaders
            callLock.unlock()
            if matches {
                if let inviteHdrs {
                    sendStatusResponse(code: 487, reason: "Request Terminated", headers: inviteHdrs)
                }
                log("📞 对方已取消呼叫 (CANCEL)")
                clearCallState(callID: headers["call-id"], reason: "对方已取消")
            }
            return
        }

        if firstLine.hasPrefix("NOTIFY ") {
            log("← [IMS RX] NOTIFY")
            sendSimple200OK(headers: headers)
            return
        }

        if firstLine.hasPrefix("MESSAGE ") {
            let contentType = headers["content-type"]?.lowercased() ?? ""
            if contentType.contains("vnd.3gpp.sms"), let rp = SMSPDU.parseRP(bodyData) {
                switch rp.mti {
                case 0x01:
                    // Send SIP 200 OK first, then RP-ACK sequentially (3GPP TS 24.341 §5.3.1.2.3)
                    // so the SMSC immediately releases subsequent concatenated SMS segments.
                    let incomingHeaders = headers
                    let msgRef = rp.msgRef
                    Task { [weak self] in
                        await self?.sendStatusResponseNow(code: 200, reason: "OK", headers: incomingHeaders)
                        try? await Task.sleep(nanoseconds: 40_000_000)
                        await self?.sendRPAckNow(msgRef: msgRef, incomingHeaders: incomingHeaders)
                    }
                    if let sms = SMSPDU.decodeDeliver(tpdu: rp.tpdu) {
                        let concatTag = sms.concat.map { "\($0.ref):\($0.part)/\($0.total)" } ?? "single"
                        // Include TPDU header (which contains 7-byte TP-SCTS timestamp) so back-to-back OTPs with identical Part-1 text are never deduplicated
                        let tpduHeaderHex = rp.tpdu.prefix(28).map { String(format: "%02X", $0) }.joined()
                        let fp = "\(rp.msgRef)|\(tpduHeaderHex)|\(sms.sender)|\(concatTag)|\(sms.text)"
                        let now = Date()
                        rxStateLock.lock()
                        if recentSMSFingerprints.count >= 200 {
                            recentSMSFingerprints = recentSMSFingerprints.filter { now.timeIntervalSince($0.value) < 300 }
                        }
                        let isDuplicate = recentSMSFingerprints[fp].map { now.timeIntervalSince($0) < 300 } ?? false
                        recentSMSFingerprints[fp] = now
                        rxStateLock.unlock()
                        if !isDuplicate {
                            rxStateLock.withLock { onIncomingSMS }?(sms.sender, sms.text, sms.concat)
                        } else {
                            log("ℹ️ 忽略重复推送的短信 (msgRef=\(rp.msgRef), \(sms.sender))")
                        }
                    } else {
                        let rawHex = rp.tpdu.prefix(64).map { String(format: "%02X", $0) }.joined()
                        log("⚠️ 收到 RP-DATA (msgRef=\(rp.msgRef)) 但 SMS-DELIVER 解码失败 (\(rp.tpdu.count)B, head=\(rawHex))")
                    }
                case 0x03:
                    sendSimple200OK(headers: headers)
                    smsRelay.receive(ref: rp.msgRef, reply: .accepted)
                    log("✅ 短信已送达 SMSC (RP-ACK msgRef=\(rp.msgRef))")
                case 0x05:
                    sendSimple200OK(headers: headers)
                    let c = rp.cause
                    let desc = c.map { "\($0) \(SMSPDU.rpCauseDescription($0))" } ?? "unknown"
                    smsRelay.receive(ref: rp.msgRef, reply: .rejected("SMSC 拒收（\(desc)）"))
                    let hexBody = bodyData.map { String(format: "%02X", $0) }.joined()
                    let fromH = headers["from"] ?? "<none>"
                    log("❌ 短信被 SMSC 拒绝 (RP-ERROR msgRef=\(rp.msgRef), cause=\(desc))")
                    log("   [RP-ERROR] from=\(fromH) raw=\(hexBody)")
                default:
                    sendSimple200OK(headers: headers)
                    log("ℹ️ 收到 3GPP SMS 控制帧 mti=0x\(String(format: "%02X", rp.mti)) ref=\(rp.msgRef) (\(bodyData.count)B)")
                }
            } else if contentType.contains("vnd.3gpp.sms") {
                sendSimple200OK(headers: headers)
                let hexBody = bodyData.prefix(64).map { String(format: "%02X", $0) }.joined()
                log("⚠️ 收到 3GPP SMS 但 RP 层解析失败 (len=\(bodyData.count)B, head=\(hexBody))")
            } else if contentType.contains("text/plain"), let text = String(data: bodyData, encoding: .utf8), !text.isEmpty {
                sendSimple200OK(headers: headers)
                let from = extractSIPUser(headers["from"]) ?? "未知号码"
                log("📩 收到文本消息来自 \(from)：\(text)")
                rxStateLock.withLock { onIncomingSMS }?(from, text, nil)
            } else {
                sendSimple200OK(headers: headers)
                log("ℹ️ 收到未识别 MESSAGE ct=\(contentType) len=\(bodyData.count)B")
            }
        }
    }

    private func handleCallSIPResponse(code: Int, reason: String, headers: [String: String], bodyData: Data) {
        let cseqHeader = headers["cseq"]?.uppercased() ?? ""
        guard cseqHeader.contains("INVITE") else {
            return
        }
        let respCallID = headers["call-id"] ?? ""

        callLock.lock()
        if code == 487, !respCallID.isEmpty, cancelledCallIDs.remove(respCallID) != nil {
            let ctx = cancelledCallContexts.removeValue(forKey: respCallID)
            callLock.unlock()
            if let ctx {
                let toHdr = headers["to"] ?? "<\(ctx.remoteTarget)>"
                let fromHdr = headers["from"] ?? ctx.fromHdr
                sendCallACK(
                    callID: respCallID,
                    remoteTarget: ctx.remoteTarget,
                    fromHdr: fromHdr,
                    toHdr: toHdr,
                    cseq: ctx.cseq,
                    route: ctx.route,
                    branch: ctx.branch
                )
            }
            log("📞 已确认呼叫取消 (487 ACK)")
            return
        }
        guard let callIDVal = activeCallID, respCallID == callIDVal, !activeCallEnding else {
            callLock.unlock()
            return
        }
        let number = activeCallNumber

        if let toHdr = headers["to"] {
            activeCallToHeader = toHdr
            if let tagRange = toHdr.lowercased().range(of: "tag=") {
                let rest = toHdr[tagRange.upperBound...]
                activeCallToTag = String(rest.prefix(while: { $0 != ";" && $0 != " " && $0 != ">" }))
            }
        }
        if let contact = headers["contact"],
           let l = contact.firstIndex(of: "<"),
           let r = contact.firstIndex(of: ">"), l < r {
            activeCallRemoteTarget = String(contact[contact.index(after: l)..<r])
        }
        if let rr = headers["record-route"], !rr.isEmpty {
            // RFC 3261 §12.1.2: UAC builds Route set by reversing Record-Route entries from response
            let reversed = rr.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .reversed()
                .joined(separator: ", ")
            activeCallRecordRoute = reversed.isEmpty ? rr : reversed
        }

        if let sdpText = String(data: bodyData, encoding: .utf8), !sdpText.isEmpty, let parsedSDP = parseSDP(sdpText) {
            activeCallRemoteIP = parsedSDP.ip
            activeCallRemoteRTPPort = parsedSDP.port
            activeCallCodec = parsedSDP.codec
            activeCallDTMFPT = parsedSDP.dtmfPT
            activeCallDTMFRate = parsedSDP.dtmfRate
        }
        let remoteIP = activeCallRemoteIP
        let remotePort = activeCallRemoteRTPPort
        let codec = activeCallCodec
        let remoteTarget = activeCallRemoteTarget
        let fromHdr = activeCallFromHeader
        let toHdr = activeCallToHeader
        let recRoute = activeCallRecordRoute
        let origCSeq = activeCallCSeq
        let origBranch = activeCallBranch
        let alreadyConnected = activeCallConnected
        let earlyMediaStarted = activeCallEarlyMediaStarted
        let mediaKey = activeCallMediaKey
        let probeIdx = activeCallProbeIndex
        let autoProbe = activeCallAutoProbeEnabled
        let orderedProfiles = SDPProbeProfile.ordered(forPLMN: identity.plmn)
        let curProfile = orderedProfiles[min(probeIdx, orderedProfiles.count - 1)]
        let nextMediaKey = "\(remoteIP):\(remotePort):\(codec.kind.rawValue):\(codec.payloadType):\(codec.octetAligned)"

        if code == 200 && !alreadyConnected {
            activeCallConnected = true
        }
        let shouldStartEarly = (code == 183 || code == 180) && !remoteIP.isEmpty && remotePort > 0 && (!earlyMediaStarted || mediaKey != nextMediaKey)
        let shouldStartConnected = (code == 200 && !alreadyConnected) && (!earlyMediaStarted || mediaKey != nextMediaKey)
        callLock.unlock()

        if code == 180 || code == 183 {
            SDPProbeProfile.savePreferred(curProfile, forPLMN: identity.plmn)
            let sdpInfo = !remoteIP.isEmpty ? " SDP=\(remoteIP):\(remotePort) \(codec.displayName)" : ""
            let reqHdr = headers["require"].map { " Require=\($0)" } ?? ""
            log("📞 对方振铃中 (\(code) \(reason)) [命中: \(curProfile.label)]\(sdpInfo)\(reqHdr)")
            if shouldStartEarly {
                log("   🔊 启动早媒体回铃音 (\(codec.displayName))")
                let started = startRTPMedia(callID: callIDVal, remoteIP: remoteIP, remotePort: remotePort, codec: codec)
                withCallLock {
                    guard activeCallID == callIDVal, !activeCallEnding else { return }
                    activeCallEarlyMediaStarted = started
                    activeCallMediaKey = started ? nextMediaKey : ""
                }
            }
            if !alreadyConnected { publishCallState(.ringing(number), callID: callIDVal) }
            return
        }

        if code == 200 && alreadyConnected {
            // RFC 3261 §13.2.2.4: re-ACK retransmitted 200 OK so carrier SBC doesn't drop call after Timer H (~32s)
            sendCallACK(callID: callIDVal, remoteTarget: remoteTarget, fromHdr: fromHdr, toHdr: toHdr, cseq: origCSeq, route: recRoute, branch: nil)
            return
        }

        if code == 200 && !alreadyConnected {
            SDPProbeProfile.savePreferred(curProfile, forPLMN: identity.plmn)
            sendCallACK(callID: callIDVal, remoteTarget: remoteTarget, fromHdr: fromHdr, toHdr: toHdr, cseq: origCSeq, route: recRoute, branch: nil)
            if shouldStartConnected {
                log("✅ 呼叫已接通，启动 \(codec.displayName) RTP (\(remoteIP):\(remotePort))")
                guard startRTPMedia(callID: callIDVal, remoteIP: remoteIP, remotePort: remotePort, codec: codec) else {
                    Task { await self.hangupCall(expectedCallID: callIDVal, reason: "无法启动通话音频，请检查麦克风和音频设备") }
                    return
                }
            } else {
                log("✅ 呼叫已接通（无缝衔接早媒体 RTP \(remoteIP):\(remotePort)）")
            }
            publishCallState(.connected(number, Date()), callID: callIDVal)
            return
        }

        if code == 488 && autoProbe && probeIdx + 1 < orderedProfiles.count {
            let shouldRetry = withCallLock { () -> Bool in
                guard activeCallID == callIDVal && activeCallAutoProbeEnabled else { return false }
                activeCallAutoProbeEnabled = false
                return true
            }
            sendCallACK(callID: callIDVal, remoteTarget: remoteTarget, fromHdr: fromHdr, toHdr: toHdr, cseq: origCSeq, route: recRoute, branch: origBranch)
            guard shouldRetry else { return }
            log("ℹ️ 探测 [\(curProfile.label)] 返回 488，自动切换下一种 SDP 配置重试…")
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self else { return }
                let stillSame = self.withCallLock { self.activeCallID == callIDVal }
                guard stillSame else { return }
                try? await self.sendInvite(to: number, probeIndex: probeIdx + 1, replacing: callIDVal)
            }
            return
        }

        if code >= 400 {
            sendCallACK(callID: callIDVal, remoteTarget: remoteTarget, fromHdr: fromHdr, toHdr: toHdr, cseq: origCSeq, route: recRoute, branch: origBranch)
            var diagParts: [String] = []
            for k in ["reason", "warning", "require", "unsupported", "retry-after"] {
                if let v = headers[k], !v.isEmpty {
                    diagParts.append("\(k)=\(v)")
                }
            }
            let diagText = diagParts.isEmpty ? "" : " [\(diagParts.joined(separator: "; "))]"
            log("❌ 呼叫被拒绝或失败：\(code) \(reason)\(diagText)")
            clearCallState(callID: callIDVal, reason: "呼叫失败 (\(code))")
        }
    }

    private func handleIncomingInvite(headers: [String: String], bodyData: Data) {
        guard let callIDVal = headers["call-id"] else { return }
        callLock.lock()
        let currentCallID = activeCallID
        let connected = activeCallConnected
        let existingToTag = activeCallToTag
        callLock.unlock()
        if let currentCallID {
            if currentCallID == callIDVal {
                // Retransmitted INVITE for active dialog: re-send 180 Ringing (or 200 OK if already answered) instead of 486 Busy
                if !connected {
                    var ringHeaders = headers
                    if let t = existingToTag, var to = ringHeaders["to"], !to.lowercased().contains("tag=") {
                        to += ";tag=\(t)"
                        ringHeaders["to"] = to
                    }
                    sendStatusResponse(code: 180, reason: "Ringing", headers: ringHeaders)
                }
                return
            }
            sendStatusResponse(code: 486, reason: "Busy Here", headers: headers)
            return
        }
        let caller = extractSIPUser(headers["from"]) ?? "未知来电"
        let toTag = String(UUID().uuidString.prefix(8)).lowercased()
        let localRTP = UInt16(Int.random(in: 16384...32760) & ~1)
        let sdpText = String(data: bodyData, encoding: .utf8) ?? ""
        let parsedSDP = parseSDP(sdpText)

        var toHdr = headers["to"] ?? "<\(activeIMPU)>"
        if !toHdr.lowercased().contains("tag=") {
            toHdr += ";tag=\(toTag)"
        }
        var remoteTarget = activeIMPU
        if let contact = headers["contact"],
           let l = contact.firstIndex(of: "<"),
           let r = contact.firstIndex(of: ">"), l < r {
            remoteTarget = String(contact[contact.index(after: l)..<r])
        }

        callLock.lock()
        guard activeCallID == nil, !callsStopped else {
            callLock.unlock()
            sendStatusResponse(code: 486, reason: "Busy Here", headers: headers)
            return
        }
        activeCallID = callIDVal
        activeCallToTag = toTag
        activeCallFromHeader = headers["from"] ?? ""
        activeCallToHeader = toHdr
        activeCallRemoteTarget = remoteTarget
        activeCallRemoteIP = parsedSDP?.ip ?? ""
        activeCallRemoteRTPPort = parsedSDP?.port ?? 0
        activeCallCodec = parsedSDP?.codec ?? .defaultPCMU
        activeCallDTMFPT = parsedSDP?.dtmfPT ?? 101
        activeCallDTMFRate = parsedSDP?.dtmfRate ?? 8000
        activeCallLocalRTPPort = localRTP
        activeCallNumber = caller
        activeCallConnected = false
        activeCallIsIncoming = true
        activeCallRecordRoute = headers["record-route"]
        activeIncomingInviteHeaders = headers
        callLock.unlock()

        log("📲 收到来电：\(caller) (RTP \(parsedSDP?.ip ?? "—"):\(parsedSDP?.port ?? 0), \(parsedSDP?.codec.displayName ?? "—"))")
        var ringingHeaders = headers
        ringingHeaders["to"] = toHdr
        sendStatusResponse(code: 180, reason: "Ringing", headers: ringingHeaders)
        publishCallState(.incoming(caller), callID: callIDVal)
    }

    private func sendCallACK(callID: String, remoteTarget: String, fromHdr: String, toHdr: String, cseq: Int, route: String?, branch: String? = nil) {
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = currentViaPort()
        let viaBranch = (branch?.isEmpty == false) ? branch! : "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        var lines = [
            "ACK \(remoteTarget) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(viaBranch);rport",
            "Max-Forwards: 70",
            "From: \(fromHdr)",
            "To: \(toHdr)",
            "Call-ID: \(callID)",
            "CSeq: \(cseq) ACK"
        ]
        if let rr = route ?? activeServiceRoute, !rr.isEmpty {
            lines.append("Route: \(rr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            lines.append("Require: sec-agree")
            lines.append("Proxy-Require: sec-agree")
            lines.append("Security-Verify: \(sv)")
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        let data = Data(lines.joined(separator: "\r\n").utf8)
        Task {
            try? await sendSIPDatagram(data, label: "SIP ACK")
        }
    }

    private func buildStatusResponseData(code: Int, reason: String, headers: [String: String]) -> Data {
        var lines = ["SIP/2.0 \(code) \(reason)"]
        if let via = headers["via"] {
            for hop in via.split(separator: ",") {
                let trimmed = hop.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    lines.append("Via: \(trimmed)")
                }
            }
        }
        if let from = headers["from"] {
            lines.append("From: \(from)")
        }
        if var to = headers["to"] {
            if code >= 200 && !to.lowercased().contains("tag=") {
                to += ";tag=\(String(UUID().uuidString.prefix(8)).lowercased())"
            }
            lines.append("To: \(to)")
        }
        if let callID = headers["call-id"] {
            lines.append("Call-ID: \(callID)")
        }
        if let cseq = headers["cseq"] {
            lines.append("CSeq: \(cseq)")
        }
        lines.append("Content-Length: 0")
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    private func sendStatusResponseNow(code: Int, reason: String, headers: [String: String]) async {
        let data = buildStatusResponseData(code: code, reason: reason, headers: headers)
        try? await sendSIPDatagram(data, label: "SIP \(code) \(reason)")
    }

    private func sendStatusResponse(code: Int, reason: String, headers: [String: String]) {
        let data = buildStatusResponseData(code: code, reason: reason, headers: headers)
        Task {
            try? await sendSIPDatagram(data, label: "SIP \(code) \(reason)")
        }
    }

    private func sendSimple200OK(headers: [String: String]) {
        sendStatusResponse(code: 200, reason: "OK", headers: headers)
    }

    /// Selects the IP-SM-GW Request-URI for MT SMS RP-ACK per 3GPP TS 24.341 §5.3.1.2.3:
    /// prefers a `sip:` URI from `P-Asserted-Identity`, then `sip:` from `From`, then any URI, then home domain.
    static func resolveRPAckTargetURI(pAssertedIdentity: String?, fromHeader: String?, fallbackDomain: String) -> String {
        func extractURIs(from header: String?) -> [String] {
            guard let header, !header.isEmpty else { return [] }
            var uris: [String] = []
            for part in header.split(separator: ",") {
                let s = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if let l = s.firstIndex(of: "<"), let r = s.firstIndex(of: ">"), l < r {
                    let uri = String(s[s.index(after: l)..<r]).trimmingCharacters(in: .whitespaces)
                    if !uri.isEmpty { uris.append(uri) }
                } else {
                    let token = String(s.prefix(while: { $0 != ";" && $0 != " " }))
                    let lower = token.lowercased()
                    if lower.hasPrefix("sip:") || lower.hasPrefix("sips:") || lower.hasPrefix("tel:") {
                        uris.append(token)
                    }
                }
            }
            return uris
        }

        let paiURIs = extractURIs(from: pAssertedIdentity)
        if let sip = paiURIs.first(where: { $0.lowercased().hasPrefix("sip:") || $0.lowercased().hasPrefix("sips:") }) {
            return sip
        }
        let fromURIs = extractURIs(from: fromHeader)
        if let sip = fromURIs.first(where: { $0.lowercased().hasPrefix("sip:") || $0.lowercased().hasPrefix("sips:") }) {
            return sip
        }
        if let anyPAI = paiURIs.first { return anyPAI }
        if let anyFrom = fromURIs.first { return anyFrom }
        return "sip:\(fallbackDomain)"
    }

    private func sendRPAckNow(msgRef: UInt8, incomingHeaders: [String: String]) async {
        let ack = SMSPDU.buildRPAckMS2Net(msgRef: msgRef)
        let hostToken = activeUseIPv6 ? "[\(activeLocalIP)]" : activeLocalIP
        let viaPort = currentViaPort()
        let branch = "z9hG4bK-\(UUID().uuidString.prefix(8).lowercased())"
        let prefURI = preferredSMSIdentityURI()
        let reqURI = Self.resolveRPAckTargetURI(
            pAssertedIdentity: incomingHeaders["p-asserted-identity"],
            fromHeader: incomingHeaders["from"],
            fallbackDomain: activeHomeDomain
        )
        let newCallID = UUID().uuidString.lowercased()
        let incomingCallID = incomingHeaders["call-id"]?.trimmingCharacters(in: .whitespacesAndNewlines)

        var headerLines = [
            "MESSAGE \(reqURI) SIP/2.0",
            "Via: SIP/2.0/UDP \(hostToken):\(viaPort);branch=\(branch);rport",
            "Max-Forwards: 70",
            "From: <\(prefURI)>;tag=\(String(UUID().uuidString.prefix(8)).lowercased())",
            "To: <\(reqURI)>",
            "Call-ID: \(newCallID)",
            "CSeq: 1 MESSAGE",
            "P-Preferred-Identity: <\(prefURI)>",
            "P-Access-Network-Info: IEEE-802.11;i-wlan-node-id=\(iWlanNodeID)",
            "Request-Disposition: no-fork"
        ]
        if let incomingCallID, !incomingCallID.isEmpty {
            headerLines.append("In-Reply-To: \(incomingCallID)")
        }
        if let sr = activeServiceRoute, !sr.isEmpty {
            headerLines.append("Route: \(sr)")
        }
        if let sv = activeSecurityVerify, !sv.isEmpty {
            headerLines.append("Require: sec-agree")
            headerLines.append("Proxy-Require: sec-agree")
            headerLines.append("Security-Verify: \(sv)")
        }
        headerLines.append("Content-Type: application/vnd.3gpp.sms")
        headerLines.append("Content-Length: \(ack.count)")
        headerLines.append("")
        headerLines.append("")
        var packet = Data(headerLines.joined(separator: "\r\n").utf8)
        packet.append(ack)
        do {
            try await sendSIPDatagram(packet, label: "SIP MESSAGE (RP-ACK)")
            log("→ 发送 RP-ACK (msgRef=\(msgRef)) → \(reqURI)")
        } catch {
            log("⚠️ 发送 RP-ACK (msgRef=\(msgRef)) 失败：\(error.localizedDescription)")
        }
    }

    private func extractSIPUser(_ fromHeader: String?) -> String? {
        guard let fromHeader else { return nil }
        let lower = fromHeader.lowercased()
        if let start = lower.range(of: "tel:")?.upperBound {
            let idx = fromHeader.index(fromHeader.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: start))
            let rest = fromHeader[idx...]
            let user = rest.prefix(while: { $0 != ";" && $0 != ">" && $0 != " " })
            if !user.isEmpty { return String(user) }
        }
        if let start = lower.range(of: "sip:")?.upperBound {
            let idx = fromHeader.index(fromHeader.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: start))
            let rest = fromHeader[idx...]
            if let end = rest.firstIndex(of: "@") {
                return String(rest[..<end])
            }
        }
        return nil
    }

    private func computeAKAv1MD5Response(
        username: String,
        realm: String,
        resBytes: Data,
        method: String,
        uri: String,
        nonce: String,
        qop: String?,
        nc: String,
        cnonce: String
    ) -> String {
        func md5Hex(_ data: Data) -> String {
            Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        var ha1Input = Data("\(username):\(realm):".utf8)
        ha1Input.append(resBytes)
        let ha1 = md5Hex(ha1Input)
        let ha2 = md5Hex(Data("\(method):\(uri)".utf8))
        if let qop, qop.contains("auth") {
            return md5Hex(Data("\(ha1):\(nonce):\(nc):\(cnonce):auth:\(ha2)".utf8))
        } else {
            return md5Hex(Data("\(ha1):\(nonce):\(ha2)".utf8))
        }
    }
}
