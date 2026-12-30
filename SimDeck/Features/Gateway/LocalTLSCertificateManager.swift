import Foundation
import Security
import CryptoKit
import Network
import SwiftUI

enum LocalTLSMode: String, CaseIterable, Identifiable, Codable {
    case off = "off"
    case selfSigned = "self_signed"
    case importedP12 = "imported_p12"
    case cloudflareACME = "cloudflare_acme"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return "关闭 HTTPS（仅 HTTP）"
        case .selfSigned: return "内置自签 HTTPS（开箱加密）"
        case .importedP12: return "导入 .p12 / .pfx 证书"
        case .cloudflareACME: return "Cloudflare 自动绿锁证书 (Let's Encrypt)"
        }
    }

    var shortBadge: String {
        switch self {
        case .off: return "HTTP"
        case .selfSigned: return "HTTPS · 自签"
        case .importedP12: return "HTTPS · P12"
        case .cloudflareACME: return "HTTPS · 绿锁"
        }
    }
}

enum LocalTLSError: LocalizedError {
    case keyGenerationFailed(String)
    case signingFailed(String)
    case certBuildFailed(String)
    case keychainError(String)
    case invalidP12(String)
    case missingCertificate(String)

    var errorDescription: String? {
        switch self {
        case .keyGenerationFailed(let m): return "生成私钥失败：\(m)"
        case .signingFailed(let m): return "证书签名失败：\(m)"
        case .certBuildFailed(let m): return "构造证书失败：\(m)"
        case .keychainError(let m): return "Keychain 存储异常：\(m)"
        case .invalidP12(let m): return "解析 .p12 证书失败：\(m)"
        case .missingCertificate(let m): return m
        }
    }
}

/// Pure-Swift ASN.1 DER encoder for X.509 v3 self-signed certificates and PKCS#10 CSRs (ECDSA P-256).
enum DERBuilder {
    static func tlv(tag: UInt8, content: Data) -> Data {
        var out = Data([tag])
        let len = content.count
        if len < 0x80 {
            out.append(UInt8(len))
        } else if len <= 0xFF {
            out.append(contentsOf: [0x81, UInt8(len)])
        } else if len <= 0xFFFF {
            out.append(contentsOf: [0x82, UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
        } else {
            out.append(contentsOf: [0x83, UInt8((len >> 16) & 0xFF), UInt8((len >> 8) & 0xFF), UInt8(len & 0xFF)])
        }
        out.append(content)
        return out
    }

    static func sequence(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return tlv(tag: 0x30, content: body)
    }

    static func set(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return tlv(tag: 0x31, content: body)
    }

    static func integer(_ value: Data) -> Data {
        var bytes = [UInt8](value)
        while bytes.count > 1 && bytes[0] == 0x00 && (bytes[1] & 0x80) == 0 {
            bytes.removeFirst()
        }
        if bytes.isEmpty { bytes = [0x00] }
        if (bytes[0] & 0x80) != 0 {
            bytes.insert(0x00, at: 0)
        }
        return tlv(tag: 0x02, content: Data(bytes))
    }

    static func smallInt(_ v: UInt8) -> Data {
        tlv(tag: 0x02, content: Data([v]))
    }

    static func bitString(_ data: Data, unusedBits: UInt8 = 0) -> Data {
        var body = Data([unusedBits])
        body.append(data)
        return tlv(tag: 0x03, content: body)
    }

    static func octetString(_ data: Data) -> Data {
        tlv(tag: 0x04, content: data)
    }

    static func utf8String(_ s: String) -> Data {
        tlv(tag: 0x0C, content: Data(s.utf8))
    }

    static func oid(_ components: [UInt64]) -> Data {
        guard components.count >= 2 else { return Data() }
        var body = Data([UInt8(components[0] * 40 + components[1])])
        for c in components.dropFirst(2) {
            if c < 128 {
                body.append(UInt8(c))
            } else {
                var stack: [UInt8] = [UInt8(c & 0x7F)]
                var v = c >> 7
                while v > 0 {
                    stack.append(UInt8((v & 0x7F) | 0x80))
                    v >>= 7
                }
                body.append(contentsOf: stack.reversed())
            }
        }
        return tlv(tag: 0x06, content: body)
    }

    static func utcTime(_ date: Date) -> Data {
        let fmt = DateFormatter()
        fmt.calendar = Calendar(identifier: .gregorian)
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.timeZone = TimeZone(secondsFromGMT: 0)
        fmt.dateFormat = "yyMMddHHmmss'Z'"
        return tlv(tag: 0x17, content: Data(fmt.string(from: date).utf8))
    }

    static func explicitContext(_ tagNum: UInt8, content: Data) -> Data {
        tlv(tag: 0xA0 | tagNum, content: content)
    }

    static func cnName(_ commonName: String) -> Data {
        // SEQUENCE { SET { SEQUENCE { OID(2.5.4.3), UTF8String(cn) } } }
        let atv = sequence([oid([2, 5, 4, 3]), utf8String(commonName)])
        return sequence([set([atv])])
    }

    static func ecP256SPKI(uncompressedPoint65: Data) -> Data {
        // id-ecPublicKey (1.2.840.10045.2.1) + prime256v1 (1.2.840.10045.3.1.7)
        let alg = sequence([
            oid([1, 2, 840, 10045, 2, 1]),
            oid([1, 2, 840, 10045, 3, 1, 7])
        ])
        return sequence([alg, bitString(uncompressedPoint65)])
    }

    static var ecdsaSHA256AlgID: Data {
        // ecdsa-with-SHA256 (1.2.840.10045.4.3.2)
        sequence([oid([1, 2, 840, 10045, 4, 3, 2])])
    }

    static func sanExtension(dnsNames: [String], ipAddresses: [String]) -> Data {
        var names: [Data] = []
        for dns in dnsNames where !dns.isEmpty {
            names.append(tlv(tag: 0x82, content: Data(dns.utf8)))
        }
        for ip in ipAddresses {
            let parts = ip.split(separator: ".").compactMap { UInt8($0) }
            if parts.count == 4 {
                names.append(tlv(tag: 0x87, content: Data(parts)))
            }
        }
        let sanValue = sequence(names)
        // subjectAltName OID = 2.5.29.17
        return sequence([oid([2, 5, 29, 17]), octetString(sanValue)])
    }

    /// Builds a standards-compliant self-signed X.509 v3 certificate signed by an ECDSA P-256 `SecKey`.
    static func buildSelfSignedCertificate(
        privateKey: SecKey,
        commonName: String,
        dnsNames: [String],
        ipAddresses: [String],
        validDays: Int = 397
    ) throws -> Data {
        guard let pubKey = SecKeyCopyPublicKey(privateKey) else {
            throw LocalTLSError.certBuildFailed("无法提取公钥")
        }
        var pubErr: Unmanaged<CFError>?
        guard let pubRaw = SecKeyCopyExternalRepresentation(pubKey, &pubErr) as Data?, pubRaw.count == 65 else {
            throw LocalTLSError.certBuildFailed("公钥格式无效")
        }

        var serialBytes = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, serialBytes.count, &serialBytes)
        serialBytes[0] &= 0x7F
        serialBytes[0] |= 0x01

        let notBefore = Date().addingTimeInterval(-3600)
        let notAfter = Date().addingTimeInterval(TimeInterval(validDays) * 86400)

        // Extensions: BasicConstraints (CA:FALSE), KeyUsage (digitalSignature), ExtKeyUsage (serverAuth), SAN
        let extBasic = sequence([oid([2, 5, 29, 19]), tlv(tag: 0x01, content: Data([0xFF])), octetString(sequence([]))])
        let extKeyUsage = sequence([oid([2, 5, 29, 15]), tlv(tag: 0x01, content: Data([0xFF])), octetString(bitString(Data([0x80]), unusedBits: 7))])
        let extServerAuth = sequence([oid([2, 5, 29, 37]), octetString(sequence([oid([1, 3, 6, 1, 5, 5, 7, 3, 1])]))])
        let extSAN = sanExtension(dnsNames: dnsNames, ipAddresses: ipAddresses)
        let extensions = explicitContext(3, content: sequence([extBasic, extKeyUsage, extServerAuth, extSAN]))

        let tbs = sequence([
            explicitContext(0, content: smallInt(2)), // v3
            integer(Data(serialBytes)),
            ecdsaSHA256AlgID,
            cnName(commonName),
            sequence([utcTime(notBefore), utcTime(notAfter)]),
            cnName(commonName),
            ecP256SPKI(uncompressedPoint65: pubRaw),
            extensions
        ])

        var signErr: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &signErr) as Data? else {
            let msg = signErr?.takeRetainedValue().localizedDescription ?? "unknown"
            throw LocalTLSError.signingFailed(msg)
        }

        return sequence([tbs, ecdsaSHA256AlgID, bitString(sig)])
    }

    /// Builds a PKCS#10 DER Certificate Signing Request (CSR) for ACME / Let's Encrypt issuance.
    static func buildPKCS10CSR(privateKey: SecKey, domain: String) throws -> Data {
        guard let pubKey = SecKeyCopyPublicKey(privateKey) else {
            throw LocalTLSError.certBuildFailed("无法提取公钥")
        }
        var pubErr: Unmanaged<CFError>?
        guard let pubRaw = SecKeyCopyExternalRepresentation(pubKey, &pubErr) as Data?, pubRaw.count == 65 else {
            throw LocalTLSError.certBuildFailed("公钥格式无效")
        }

        let extSAN = sanExtension(dnsNames: [domain], ipAddresses: [])
        // extensionRequest OID = 1.2.840.113549.1.9.14
        let extReqAttr = sequence([
            oid([1, 2, 840, 113549, 1, 9, 14]),
            set([sequence([extSAN])])
        ])
        let attributes = tlv(tag: 0xA0, content: extReqAttr) // [0] IMPLICIT Attributes

        let cri = sequence([
            smallInt(0), // version 0
            cnName(domain),
            ecP256SPKI(uncompressedPoint65: pubRaw),
            attributes
        ])

        var signErr: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, cri as CFData, &signErr) as Data? else {
            let msg = signErr?.takeRetainedValue().localizedDescription ?? "unknown"
            throw LocalTLSError.signingFailed(msg)
        }

        return sequence([cri, ecdsaSHA256AlgID, bitString(sig)])
    }

    static func parsePEMCertificates(_ pem: String) -> [Data] {
        var certs: [Data] = []
        let blocks = pem.components(separatedBy: "-----BEGIN CERTIFICATE-----")
        for block in blocks.dropFirst() {
            guard let endRange = block.range(of: "-----END CERTIFICATE-----") else { continue }
            let b64 = block[..<endRange.lowerBound]
                .components(separatedBy: .whitespacesAndNewlines)
                .joined()
            if let der = Data(base64Encoded: b64), !der.isEmpty {
                certs.append(der)
            }
        }
        return certs
    }

    static func sha256Fingerprint(_ certDER: Data) -> String {
        SHA256.hash(data: certDER)
            .map { String(format: "%02X", $0) }
            .joined(separator: ":")
    }
}

/// Manages TLS identities for `LocalGatewayServer`:
/// - On-device self-signed ECDSA P-256 certificate (with LAN IP SANs & `.cer` export)
/// - User-imported `.p12 / .pfx` certificate stored in Keychain
/// - Cloudflare DNS-01 Let's Encrypt full-chain certificate stored in Keychain
@MainActor
final class LocalTLSManager: ObservableObject {
    static let shared = LocalTLSManager()

    @Published var mode: LocalTLSMode {
        didSet { UserDefaults.standard.set(mode.rawValue, forKey: Keys.mode) }
    }
    @Published private(set) var selfSignedFingerprint: String = ""
    @Published private(set) var importedP12Summary: String = ""
    @Published private(set) var acmeDomain: String = ""
    @Published private(set) var acmeFingerprint: String = ""
    @Published private(set) var acmeExpiresAt: Date?
    @Published private(set) var acmeIsStaging: Bool = false

    private let keychain = KeychainStore(service: "com.example.simdeck.localtls")

    private enum Keys {
        static let mode = "simdeck.localtls.mode.v1"
        static let selfSignedTag = "com.example.simdeck.tls.selfsigned.key.v1"
        static let selfSignedActiveKeyTag = "simdeck.tls.selfsigned.active_key_tag.v1"
        static let selfSignedLabel = "com.example.simdeck.tls.selfsigned.cert.v1"
        static let selfSignedActiveCertLabel = "simdeck.tls.selfsigned.active_cert_label.v1"
        static let selfSignedDER = "selfsigned.cert.der.v1"
        static let p12B64 = "imported.p12.b64.v1"
        static let p12Password = "imported.p12.pwd.v1"
        static let p12Summary = "simdeck.localtls.p12.summary.v1"
        static let acmeKeyTag = "com.example.simdeck.tls.acme.leaf.key.v1"
        static let acmeActiveKeyTag = "simdeck.tls.acme.active_key_tag.v1"
        static let acmeCertLabel = "com.example.simdeck.tls.acme.leaf.cert.v1"
        static let acmeActiveCertLabel = "simdeck.tls.acme.active_cert_label.v1"
        static let acmeChainPEM = "acme.chain.pem.v1"
        static let acmeDomain = "simdeck.localtls.acme.domain.v1"
        static let acmeExpires = "simdeck.localtls.acme.expires.v1"
        static let acmeIsStaging = "simdeck.localtls.acme.is_staging.v1"
    }

    private init() {
        if let raw = UserDefaults.standard.string(forKey: Keys.mode),
           let m = LocalTLSMode(rawValue: raw) {
            mode = m
        } else {
            mode = .off
        }
        importedP12Summary = UserDefaults.standard.string(forKey: Keys.p12Summary) ?? ""
        acmeDomain = UserDefaults.standard.string(forKey: Keys.acmeDomain) ?? ""
        let exp = UserDefaults.standard.double(forKey: Keys.acmeExpires)
        acmeExpiresAt = exp > 0 ? Date(timeIntervalSince1970: exp) : nil

        if let b64 = keychain.get(for: Keys.selfSignedDER), let der = Data(base64Encoded: b64) {
            selfSignedFingerprint = DERBuilder.sha256Fingerprint(der)
        }
        if let pem = keychain.get(for: Keys.acmeChainPEM) {
            let ders = DERBuilder.parsePEMCertificates(pem)
            if let first = ders.first {
                acmeFingerprint = DERBuilder.sha256Fingerprint(first)
            }
            if UserDefaults.standard.object(forKey: Keys.acmeIsStaging) != nil {
                acmeIsStaging = UserDefaults.standard.bool(forKey: Keys.acmeIsStaging)
            } else {
                acmeIsStaging = Self.isStagingCertificateChain(ders: ders)
            }
        } else {
            acmeIsStaging = false
        }
    }

    var hasSelfSignedCert: Bool { !selfSignedFingerprint.isEmpty }
    var hasImportedP12: Bool { keychain.get(for: Keys.p12B64) != nil }
    var hasACMECert: Bool { !acmeFingerprint.isEmpty && keychain.get(for: Keys.acmeChainPEM) != nil }
    var hasProductionACMECert: Bool { hasACMECert && !acmeIsStaging }

    func hasUsableIdentity(for targetMode: LocalTLSMode) -> Bool {
        switch targetMode {
        case .off, .selfSigned:
            return true
        case .importedP12:
            return hasImportedP12
        case .cloudflareACME:
            return hasACMECert
        }
    }

    func badgeText(for targetMode: LocalTLSMode) -> String {
        if targetMode == .cloudflareACME && acmeIsStaging {
            return "HTTPS · Staging"
        }
        return targetMode.shortBadge
    }

    var acmeNeedsRenewalSoon: Bool {
        guard !acmeIsStaging, let exp = acmeExpiresAt else { return false }
        return exp.timeIntervalSinceNow < 25 * 86400
    }

    static func isStagingCertificateChain(ders: [Data]) -> Bool {
        let markers = [
            Data("(STAGING)".utf8),
            Data("Fake LE".utf8)
        ]
        for der in ders {
            for marker in markers {
                if der.range(of: marker) != nil {
                    return true
                }
            }
            if let cert = SecCertificateCreateWithData(nil, der as CFData),
               let summary = SecCertificateCopySubjectSummary(cert) as String?,
               (summary.contains("(STAGING)") || summary.contains("Fake LE")) {
                return true
            }
        }
        return false
    }

    // MARK: - Option A: On-Device Self-Signed ECDSA P-256 Certificate

    func generateSelfSignedCertificate(lanIPs: [String]) throws {
        var ips = lanIPs
        if !ips.contains("127.0.0.1") { ips.append("127.0.0.1") }
        let previousTag = UserDefaults.standard.string(forKey: Keys.selfSignedActiveKeyTag) ?? Keys.selfSignedTag
        let previousCertLabel = UserDefaults.standard.string(forKey: Keys.selfSignedActiveCertLabel) ?? Keys.selfSignedLabel
        let previousDERB64 = keychain.get(for: Keys.selfSignedDER)
        let previousDER = previousDERB64.flatMap { Data(base64Encoded: $0) }

        let stagingKeyTag = "\(Keys.selfSignedTag).\(UUID().uuidString)"
        let stagingCertLabel = "\(Keys.selfSignedLabel).\(UUID().uuidString)"
        let privKey = try generatePermanentECKey(tag: stagingKeyTag)
        var storedNewCert = false
        var updatedDER = false
        var builtCertDER: Data?

        do {
            let certDER = try DERBuilder.buildSelfSignedCertificate(
                privateKey: privKey,
                commonName: "SimDeck Local Gateway",
                dnsNames: ["localhost", "simdeck.local"],
                ipAddresses: ips
            )
            builtCertDER = certDER
            try storeCertificateInKeychain(der: certDER, label: stagingCertLabel)
            storedNewCert = true
            _ = try findKeychainIdentity(certLabel: stagingCertLabel, expectedDER: certDER)

            guard keychain.set(certDER.base64EncodedString(), for: Keys.selfSignedDER) else {
                throw LocalTLSError.keychainError("保存自签证书 DER 失败")
            }
            updatedDER = true

            UserDefaults.standard.set(stagingKeyTag, forKey: Keys.selfSignedActiveKeyTag)
            UserDefaults.standard.set(stagingCertLabel, forKey: Keys.selfSignedActiveCertLabel)
            selfSignedFingerprint = DERBuilder.sha256Fingerprint(certDER)

            if previousCertLabel != stagingCertLabel && previousDER != certDER {
                deleteCertificateInKeychain(label: previousCertLabel)
            }
            if previousTag != stagingKeyTag {
                deletePermanentKey(tag: previousTag)
            }
        } catch {
            if updatedDER {
                if let prev = previousDERB64 {
                    keychain.set(prev, for: Keys.selfSignedDER)
                } else {
                    keychain.delete(for: Keys.selfSignedDER)
                }
            }
            if storedNewCert {
                if let der = builtCertDER, previousDER == der {
                    try? storeCertificateInKeychain(der: der, label: previousCertLabel)
                } else {
                    deleteCertificateInKeychain(label: stagingCertLabel)
                }
            }
            deletePermanentKey(tag: stagingKeyTag)
            throw error
        }
    }

    func exportSelfSignedCERFile() -> URL? {
        guard let b64 = keychain.get(for: Keys.selfSignedDER),
              let der = Data(base64Encoded: b64) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SimDeck-Local-Gateway.cer")
        do {
            try der.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    // MARK: - Option B: Import .p12 / .pfx Certificate

    func importP12(data: Data, password: String) throws -> String {
        let (_, certs) = try parseP12Identity(data: data, password: password)
        let leafFP: String
        if let leaf = certs.first {
            let der = SecCertificateCopyData(leaf) as Data
            leafFP = DERBuilder.sha256Fingerprint(der)
        } else {
            leafFP = "已验证"
        }
        let summary = "已导入（\(certs.count) 级证书链 · 指纹 \(leafFP.prefix(23))…）"
        guard keychain.set(data.base64EncodedString(), for: Keys.p12B64),
              keychain.set(password, for: Keys.p12Password) else {
            throw LocalTLSError.keychainError("写入 .p12 证书到 Keychain 失败")
        }
        importedP12Summary = summary
        UserDefaults.standard.set(summary, forKey: Keys.p12Summary)
        return summary
    }

    func clearImportedP12() {
        keychain.delete(for: Keys.p12B64)
        keychain.delete(for: Keys.p12Password)
        importedP12Summary = ""
        UserDefaults.standard.removeObject(forKey: Keys.p12Summary)
        if mode == .importedP12 { mode = .off }
    }

    // MARK: - Option C: Cloudflare ACME Leaf Key & Issued Full-Chain Storage

    private var pendingACMEKeyTag: String?

    func discardPendingACMEKey() {
        if let tag = pendingACMEKeyTag {
            deletePermanentKey(tag: tag)
            pendingACMEKeyTag = nil
        }
    }

    func prepareNewACMELeafKeyAndCSR(domain: String) throws -> Data {
        discardPendingACMEKey()
        // Generate renewal key under a fresh tag so an aborted ACME run never destroys the currently active TLS key
        let stagingTag = "\(Keys.acmeKeyTag).\(UUID().uuidString)"
        let privKey = try generatePermanentECKey(tag: stagingTag)
        pendingACMEKeyTag = stagingTag
        return try DERBuilder.buildPKCS10CSR(privateKey: privKey, domain: domain)
    }

    func installACMECertificateChain(
        pem: String,
        domain: String,
        isStaging: Bool? = nil,
        allowOverwriteProductionWithStaging: Bool = false
    ) throws {
        let ders = DERBuilder.parsePEMCertificates(pem)
        guard let leafDER = ders.first else {
            throw LocalTLSError.certBuildFailed("ACME 返回的证书链为空")
        }

        let staging = isStaging ?? Self.isStagingCertificateChain(ders: ders)
        let hasValidProdCert = hasACMECert && !acmeIsStaging && ((acmeExpiresAt ?? .distantPast) > Date())
        if staging && hasValidProdCert && !allowOverwriteProductionWithStaging {
            discardPendingACMEKey()
            throw LocalTLSError.certBuildFailed("当前已有有效的正式绿锁证书（\(acmeDomain)），已阻止 Staging 测试证书覆盖；DNS-01 联调已通过，请关闭 Staging 后再签发正式证书。")
        }

        let previousPEM = keychain.get(for: Keys.acmeChainPEM)
        let previousDER = previousPEM.flatMap { DERBuilder.parsePEMCertificates($0).first }
        let previousKeyTag = UserDefaults.standard.string(forKey: Keys.acmeActiveKeyTag) ?? Keys.acmeKeyTag
        let previousCertLabel = UserDefaults.standard.string(forKey: Keys.acmeActiveCertLabel) ?? Keys.acmeCertLabel
        let newCertLabel = "\(Keys.acmeCertLabel).\(UUID().uuidString)"
        var storedNewCert = false
        var updatedPEM = false

        do {
            try storeCertificateInKeychain(der: leafDER, label: newCertLabel)
            storedNewCert = true
            _ = try findKeychainIdentity(certLabel: newCertLabel, expectedDER: leafDER)

            guard keychain.set(pem, for: Keys.acmeChainPEM) else {
                throw LocalTLSError.keychainError("保存 ACME 证书链失败")
            }
            updatedPEM = true

            UserDefaults.standard.set(newCertLabel, forKey: Keys.acmeActiveCertLabel)
            if let newTag = pendingACMEKeyTag {
                UserDefaults.standard.set(newTag, forKey: Keys.acmeActiveKeyTag)
                pendingACMEKeyTag = nil
                if previousKeyTag != newTag {
                    deletePermanentKey(tag: previousKeyTag)
                }
            }
            if previousCertLabel != newCertLabel && previousDER != leafDER {
                deleteCertificateInKeychain(label: previousCertLabel)
            }

            acmeDomain = domain
            acmeFingerprint = DERBuilder.sha256Fingerprint(leafDER)
            acmeIsStaging = staging
            // Let's Encrypt certificates are valid for 90 days
            let expires = Date().addingTimeInterval(90 * 86400)
            acmeExpiresAt = expires
            UserDefaults.standard.set(domain, forKey: Keys.acmeDomain)
            UserDefaults.standard.set(expires.timeIntervalSince1970, forKey: Keys.acmeExpires)
            UserDefaults.standard.set(staging, forKey: Keys.acmeIsStaging)
            mode = .cloudflareACME
        } catch {
            if updatedPEM {
                if let prev = previousPEM {
                    keychain.set(prev, for: Keys.acmeChainPEM)
                } else {
                    keychain.delete(for: Keys.acmeChainPEM)
                }
            }
            if storedNewCert {
                if previousDER == leafDER {
                    try? storeCertificateInKeychain(der: leafDER, label: previousCertLabel)
                } else {
                    deleteCertificateInKeychain(label: newCertLabel)
                }
            }
            discardPendingACMEKey()
            throw error
        }
    }

    // MARK: - NWParameters Factory for LocalGatewayServer

    func makeNWParameters(lanIPs: [String]) throws -> NWParameters {
        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true

        guard mode != .off else {
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.allowLocalEndpointReuse = true
            return params
        }

        let secIdentity: sec_identity_t
        switch mode {
        case .off:
            let params = NWParameters(tls: nil, tcp: tcpOptions)
            params.allowLocalEndpointReuse = true
            return params
        case .selfSigned:
            if !hasSelfSignedCert {
                try generateSelfSignedCertificate(lanIPs: lanIPs)
            }
            let certLabel = UserDefaults.standard.string(forKey: Keys.selfSignedActiveCertLabel) ?? Keys.selfSignedLabel
            let expectedDER = keychain.get(for: Keys.selfSignedDER).flatMap { Data(base64Encoded: $0) }
            let identity = try findKeychainIdentity(certLabel: certLabel, expectedDER: expectedDER)
            guard let wrapped = sec_identity_create(identity) else {
                throw LocalTLSError.keychainError("创建自签 sec_identity 失败")
            }
            secIdentity = wrapped

        case .importedP12:
            guard let b64 = keychain.get(for: Keys.p12B64),
                  let data = Data(base64Encoded: b64) else {
                throw LocalTLSError.missingCertificate("尚未导入 .p12 证书，请先在 HTTPS 设置中导入")
            }
            let pwd = keychain.get(for: Keys.p12Password) ?? ""
            let (identity, chain) = try parseP12Identity(data: data, password: pwd)
            let extras = chain.count > 1 ? Array(chain.dropFirst()) : []
            if !extras.isEmpty, let wrapped = sec_identity_create_with_certificates(identity, extras as CFArray) {
                secIdentity = wrapped
            } else if let wrapped = sec_identity_create(identity) {
                secIdentity = wrapped
            } else {
                throw LocalTLSError.invalidP12("无法构建 TLS 身份")
            }

        case .cloudflareACME:
            guard let pem = keychain.get(for: Keys.acmeChainPEM) else {
                throw LocalTLSError.missingCertificate("尚未签发 Cloudflare 绿锁证书，请先申请")
            }
            let ders = DERBuilder.parsePEMCertificates(pem)
            let certLabel = UserDefaults.standard.string(forKey: Keys.acmeActiveCertLabel) ?? Keys.acmeCertLabel
            let identity = try findKeychainIdentity(certLabel: certLabel, expectedDER: ders.first)
            let intermediates: [SecCertificate] = ders.dropFirst().compactMap {
                SecCertificateCreateWithData(nil, $0 as CFData)
            }
            if !intermediates.isEmpty, let wrapped = sec_identity_create_with_certificates(identity, intermediates as CFArray) {
                secIdentity = wrapped
            } else if let wrapped = sec_identity_create(identity) {
                secIdentity = wrapped
            } else {
                throw LocalTLSError.keychainError("无法构建 ACME 证书链身份")
            }
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, secIdentity)
        sec_protocol_options_set_min_tls_protocol_version(tlsOptions.securityProtocolOptions, .TLSv12)
        sec_protocol_options_add_tls_application_protocol(tlsOptions.securityProtocolOptions, "http/1.1")
        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        params.allowLocalEndpointReuse = true
        return params
    }

    // MARK: - Keychain Low-Level Helpers

    private func deletePermanentKey(tag: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: Data(tag.utf8)
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func deleteCertificateInKeychain(label: String) {
        let delQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecAttrLabel as String: label
        ]
        SecItemDelete(delQuery as CFDictionary)
    }

    private func generatePermanentECKey(tag: String) throws -> SecKey {
        let tagData = Data(tag.utf8)
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassKey,
            kSecAttrApplicationTag as String: tagData
        ]
        SecItemDelete(deleteQuery as CFDictionary)

        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: [
                kSecAttrIsPermanent as String: true,
                kSecAttrApplicationTag as String: tagData,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &err) else {
            let msg = err?.takeRetainedValue().localizedDescription ?? "unknown"
            throw LocalTLSError.keyGenerationFailed(msg)
        }
        return key
    }

    private func storeCertificateInKeychain(der: Data, label: String) throws {
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else {
            throw LocalTLSError.certBuildFailed("DER 数据不是合法 X.509 证书")
        }
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassCertificate,
            kSecValueRef as String: cert,
            kSecAttrLabel as String: label,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(addQuery as CFDictionary, nil)
        if status == errSecDuplicateItem {
            let matchQuery: [String: Any] = [
                kSecClass as String: kSecClassCertificate,
                kSecValueRef as String: cert
            ]
            let updateAttrs: [String: Any] = [
                kSecAttrLabel as String: label,
                kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            ]
            let updateStatus = SecItemUpdate(matchQuery as CFDictionary, updateAttrs as CFDictionary)
            guard updateStatus == errSecSuccess else {
                throw LocalTLSError.keychainError("更新证书标签失败 (OSStatus=\(updateStatus))")
            }
            return
        }
        guard status == errSecSuccess else {
            throw LocalTLSError.keychainError("写入证书失败 (OSStatus=\(status))")
        }
    }

    private func findKeychainIdentity(certLabel: String, expectedDER: Data? = nil) throws -> SecIdentity {
        let query: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecAttrLabel as String: certLabel,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        if status == errSecSuccess, let ref = item {
            let identity = ref as! SecIdentity
            if let expectedDER {
                var certRef: SecCertificate?
                if SecIdentityCopyCertificate(identity, &certRef) == errSecSuccess,
                   let certRef,
                   (SecCertificateCopyData(certRef) as Data) == expectedDER {
                    return identity
                }
            } else {
                return identity
            }
        }
        // Fallback: enumerate identities and match by certificate DER
        let allQuery: [String: Any] = [
            kSecClass as String: kSecClassIdentity,
            kSecReturnRef as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var allItem: CFTypeRef?
        if SecItemCopyMatching(allQuery as CFDictionary, &allItem) == errSecSuccess,
           let list = allItem as? [SecIdentity] {
            let targetDER: Data? = expectedDER ?? {
                if certLabel.hasPrefix(Keys.selfSignedLabel), let b64 = keychain.get(for: Keys.selfSignedDER) {
                    return Data(base64Encoded: b64)
                }
                if certLabel.hasPrefix(Keys.acmeCertLabel), let pem = keychain.get(for: Keys.acmeChainPEM) {
                    return DERBuilder.parsePEMCertificates(pem).first
                }
                return nil
            }()
            for id in list {
                var certRef: SecCertificate?
                if SecIdentityCopyCertificate(id, &certRef) == errSecSuccess,
                   let certRef,
                   let targetDER,
                   (SecCertificateCopyData(certRef) as Data) == targetDER {
                    return id
                }
            }
        }
        throw LocalTLSError.keychainError("未找到匹配的 TLS 私钥与证书配对（OSStatus=\(status)），请重新生成或申请证书")
    }

    private func parseP12Identity(data: Data, password: String) throws -> (SecIdentity, [SecCertificate]) {
        let options: [String: Any] = [kSecImportExportPassphrase as String: password]
        var rawItems: CFArray?
        let status = SecPKCS12Import(data as CFData, options as CFDictionary, &rawItems)
        guard status == errSecSuccess,
              let items = rawItems as? [[String: Any]],
              let first = items.first,
              let identityRef = first[kSecImportItemIdentity as String] else {
            let hint = status == errSecAuthFailed ? "密码错误" : "OSStatus=\(status)"
            throw LocalTLSError.invalidP12(hint)
        }
        let identity = identityRef as! SecIdentity
        let chain = (first[kSecImportItemCertChain as String] as? [SecCertificate]) ?? []
        return (identity, chain)
    }
}
