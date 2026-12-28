import Foundation
import CryptoKit
import CommonCrypto

enum IKEv2CryptoError: LocalizedError {
    case invalidKeyLength
    case cryptoFailed(Int32)
    case icvMismatch
    case invalidPadding
    case invalidPublicKey

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "加密密钥长度无效"
        case .cryptoFailed(let status): return "AES 加解密失败 (CCCrypt status=\(status))"
        case .icvMismatch: return "IKEv2/ESP 完整性校验 (ICV) 不匹配"
        case .invalidPadding: return "IKEv2/ESP 填充格式无效"
        case .invalidPublicKey: return "无效的 DH ECP-256 公钥长度"
        }
    }
}

enum AESCBCHelper {
    static func encrypt(data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES256,
              iv.count == kCCBlockSizeAES128 else {
            throw IKEv2CryptoError.invalidKeyLength
        }
        var outLength = 0
        let outCapacity = data.count
        var outBuffer = Data(count: outCapacity)
        let status = outBuffer.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCEncrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0), // Manual RFC 7296 / RFC 4303 padding
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw IKEv2CryptoError.cryptoFailed(status)
        }
        outBuffer.count = outLength
        return outBuffer
    }

    static func decrypt(data: Data, key: Data, iv: Data) throws -> Data {
        guard key.count == kCCKeySizeAES128 || key.count == kCCKeySizeAES256,
              iv.count == kCCBlockSizeAES128 else {
            throw IKEv2CryptoError.invalidKeyLength
        }
        var outLength = 0
        let outCapacity = data.count
        var outBuffer = Data(count: outCapacity)
        let status = outBuffer.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { inPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(
                            CCOperation(kCCDecrypt),
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(0),
                            keyPtr.baseAddress, key.count,
                            ivPtr.baseAddress,
                            inPtr.baseAddress, data.count,
                            outPtr.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }
        guard status == kCCSuccess else {
            throw IKEv2CryptoError.cryptoFailed(status)
        }
        outBuffer.count = outLength
        return outBuffer
    }
}

enum AESGCMHelper {
    /// RFC 5282 / RFC 4106 AES-GCM-16 encryption: 12-byte nonce = salt(4B) || explicitIV(8B), returns ciphertext || tag(16B).
    static func seal(plaintext: Data, key: Data, salt: Data, iv8: Data, aad: Data) throws -> Data {
        guard (key.count == 16 || key.count == 32), salt.count == 4, iv8.count == 8 else {
            throw IKEv2CryptoError.invalidKeyLength
        }
        let nonce = try AES.GCM.Nonce(data: salt + iv8)
        let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: key), nonce: nonce, authenticating: aad)
        return sealed.ciphertext + sealed.tag
    }

    /// RFC 5282 / RFC 4106 AES-GCM-16 decryption: `ciphertextAndTag` must end with 16-byte GCM tag.
    static func open(ciphertextAndTag: Data, key: Data, salt: Data, iv8: Data, aad: Data) throws -> Data {
        guard (key.count == 16 || key.count == 32), salt.count == 4, iv8.count == 8, ciphertextAndTag.count >= 16 else {
            throw IKEv2CryptoError.invalidKeyLength
        }
        let nonce = try AES.GCM.Nonce(data: salt + iv8)
        let ct = ciphertextAndTag.prefix(ciphertextAndTag.count - 16)
        let tag = ciphertextAndTag.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        do {
            return try AES.GCM.open(box, using: SymmetricKey(data: key), authenticating: aad)
        } catch {
            throw IKEv2CryptoError.icvMismatch
        }
    }
}

struct NegotiatedSuite: Equatable {
    var encrKeyBytes: Int = 32   // 16 (AES-128) or 32 (AES-256)
    var isAEAD: Bool = false     // true for ENCR_AES_GCM_16 (Transform ID 20)
    var prfAlg: UInt16 = 5       // 2=HMAC-SHA1, 5=HMAC-SHA2-256, 6=HMAC-SHA2-384
    var integAlg: UInt16 = 12    // 2=HMAC-SHA1-96, 12=HMAC-SHA2-256-128, 13=HMAC-SHA2-384-192 (ignored for AEAD)

    var prfKeyBytes: Int { prfAlg == 2 ? 20 : (prfAlg == 6 ? 48 : 32) }
    var integKeyBytes: Int { isAEAD ? 0 : (integAlg == 2 ? 20 : (integAlg == 13 ? 48 : 32)) }
    var saltBytes: Int { isAEAD ? 4 : 0 }
    var icvBytes: Int { isAEAD ? 16 : (integAlg == 2 ? 12 : (integAlg == 13 ? 24 : 16)) }

    var summary: String {
        let prf = prfAlg == 2 ? "PRF-SHA1" : (prfAlg == 6 ? "PRF-SHA384" : "PRF-SHA256")
        if isAEAD {
            let enc = encrKeyBytes == 16 ? "AES-128-GCM-16" : "AES-256-GCM-16"
            return "\(enc) / \(prf)"
        }
        let enc = encrKeyBytes == 16 ? "AES-128-CBC" : "AES-256-CBC"
        let int = integAlg == 2 ? "SHA1-96" : (integAlg == 13 ? "SHA384-192" : "SHA256-128")
        return "\(enc) / \(prf) / \(int)"
    }
}

struct IKEv2Keys {
    let suite: NegotiatedSuite
    let skD: Data
    let skAi: Data
    let skAr: Data
    let skEi: Data
    let skEr: Data
    let saltI: Data
    let saltR: Data
    let skPi: Data
    let skPr: Data

    static func prf(alg: UInt16, key: Data, data: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        if alg == 2 {
            return Data(HMAC<Insecure.SHA1>.authenticationCode(for: data, using: symKey))
        } else if alg == 6 || alg == 13 {
            return Data(HMAC<SHA384>.authenticationCode(for: data, using: symKey))
        }
        return Data(HMAC<SHA256>.authenticationCode(for: data, using: symKey))
    }

    static func prfSHA256(key: Data, data: Data) -> Data {
        prf(alg: 5, key: key, data: data)
    }

    static func computeICV(alg: UInt16, key: Data, data: Data) -> Data {
        let full = prf(alg: alg, key: key, data: data)
        let len = alg == 2 ? 12 : (alg == 13 ? 24 : 16)
        return full.prefix(len)
    }

    static func hmacSHA256_128(key: Data, data: Data) -> Data {
        computeICV(alg: 12, key: key, data: data)
    }

    /// RFC 7296 §2.13 prf+ expansion
    static func prfPlus(alg: UInt16, key: Data, seed: Data, length: Int) -> Data {
        var result = Data()
        var prev = Data()
        var counter: UInt8 = 1
        while result.count < length {
            var input = Data()
            input.append(prev)
            input.append(seed)
            input.append(counter)
            prev = prf(alg: alg, key: key, data: input)
            result.append(prev)
            counter &+= 1
        }
        return Data(result.prefix(length))
    }

    static func derive(
        suite: NegotiatedSuite,
        sharedSecret: Data,
        nonceI: Data,
        nonceR: Data,
        spiI: Data,
        spiR: Data
    ) -> IKEv2Keys {
        let skeySeed = prf(alg: suite.prfAlg, key: nonceI + nonceR, data: sharedSecret)
        let seed = nonceI + nonceR + spiI + spiR
        let encMaterialBytes = suite.encrKeyBytes + suite.saltBytes
        let totalLen = suite.prfKeyBytes + suite.integKeyBytes * 2 + encMaterialBytes * 2 + suite.prfKeyBytes * 2
        let keymat = prfPlus(alg: suite.prfAlg, key: skeySeed, seed: seed, length: totalLen)
        var off = 0
        func take(_ n: Int) -> Data {
            guard n > 0 else { return Data() }
            let slice = keymat.subdata(in: off..<(off + n))
            off += n
            return slice
        }
        let skD = take(suite.prfKeyBytes)
        let skAi = take(suite.integKeyBytes)
        let skAr = take(suite.integKeyBytes)
        let skEi = take(suite.encrKeyBytes)
        let saltI = take(suite.saltBytes)
        let skEr = take(suite.encrKeyBytes)
        let saltR = take(suite.saltBytes)
        let skPi = take(suite.prfKeyBytes)
        let skPr = take(suite.prfKeyBytes)
        return IKEv2Keys(
            suite: suite,
            skD: skD,
            skAi: skAi,
            skAr: skAr,
            skEi: skEi,
            skEr: skEr,
            saltI: saltI,
            saltR: saltR,
            skPi: skPi,
            skPr: skPr
        )
    }

    /// RFC 7296 §2.17 Child SA KEYMAT (supports both CBC+HMAC and RFC 4106 AES-GCM-16 AEAD with 4-byte salt)
    func deriveChildSAKeys(
        nonceI: Data,
        nonceR: Data,
        espEncBytes: Int = 32,
        espIntBytes: Int = 32,
        espIsAEAD: Bool = false
    ) -> (encI: Data, intI: Data, saltI: Data, encR: Data, intR: Data, saltR: Data) {
        let saltLen = espIsAEAD ? 4 : 0
        let intLen = espIsAEAD ? 0 : espIntBytes
        let keymat = Self.prfPlus(alg: suite.prfAlg, key: skD, seed: nonceI + nonceR, length: (espEncBytes + saltLen + intLen) * 2)
        var off = 0
        func take(_ n: Int) -> Data {
            guard n > 0 else { return Data() }
            let s = keymat.subdata(in: off..<(off + n))
            off += n
            return s
        }
        let encI = take(espEncBytes)
        let saltI = take(saltLen)
        let intI = take(intLen)
        let encR = take(espEncBytes)
        let saltR = take(saltLen)
        let intR = take(intLen)
        return (encI, intI, saltI, encR, intR, saltR)
    }
}

/// RFC 4187 EAP-AKA (FIPS 186-2 SHA-1 PRF) and RFC 5448 EAP-AKA' (HMAC-SHA-256 PRF') key derivation & AT_MAC helper.
struct EAPAKACrypto {
    let kEncr: Data     // 16 bytes
    let kAut: Data      // 16 bytes (EAP-AKA) or 32 bytes (EAP-AKA')
    let msk: Data       // 64 bytes
    let emsk: Data      // 64 bytes
    let isAKAPrime: Bool

    static func deriveKeys(identity: String, ik: Data, ck: Data) -> EAPAKACrypto {
        var mkInput = Data(identity.utf8)
        mkInput.append(ik)
        mkInput.append(ck)
        let mk = Data(Insecure.SHA1.hash(data: mkInput)) // 20 bytes

        // RFC 4187 §7: 160 bytes output (K_encr=16, K_aut=16, MSK=64, EMSK=64)
        let keyStream = fips186_2_PRF(key: mk, outputBytes: 160)
        return EAPAKACrypto(
            kEncr: keyStream.subdata(in: 0..<16),
            kAut: keyStream.subdata(in: 16..<32),
            msk: keyStream.subdata(in: 32..<96),
            emsk: keyStream.subdata(in: 96..<160),
            isAKAPrime: false
        )
    }

    /// 3GPP TS 33.402 Annex A.2: derives CK' and IK' from USIM CK, IK, SQN^AK (first 6 bytes of AUTN) and network name.
    static func deriveCKPrimeIKPrime(ck: Data, ik: Data, sqnXorAk: Data, networkName: Data) -> (ckPrime: Data, ikPrime: Data) {
        let key = ck + ik
        var s = Data([0x20]) // FC = 0x20
        s.append(networkName)
        let l0 = UInt16(networkName.count)
        s.append(contentsOf: [UInt8(l0 >> 8), UInt8(l0 & 0xFF)])
        let sqn6 = Data(sqnXorAk.prefix(6))
        s.append(sqn6)
        let l1 = UInt16(sqn6.count)
        s.append(contentsOf: [UInt8(l1 >> 8), UInt8(l1 & 0xFF)])

        let out = Data(HMAC<SHA256>.authenticationCode(for: s, using: SymmetricKey(data: key)))
        return (out.subdata(in: 0..<16), out.subdata(in: 16..<32))
    }

    /// RFC 5448 §3.3 EAP-AKA' PRF' key derivation (208 bytes: K_encr(16) || K_aut(32) || K_re(32) || MSK(64) || EMSK(64)).
    static func deriveKeysAKAPrime(identity: String, ikPrime: Data, ckPrime: Data) -> EAPAKACrypto {
        let mkKey = ikPrime + ckPrime
        let seed = Data("EAP-AKA'".utf8) + Data(identity.utf8)
        let keyStream = IKEv2Keys.prfPlus(alg: 5, key: mkKey, seed: seed, length: 208)
        return EAPAKACrypto(
            kEncr: keyStream.subdata(in: 0..<16),
            kAut: keyStream.subdata(in: 16..<48),
            msk: keyStream.subdata(in: 80..<144),
            emsk: keyStream.subdata(in: 144..<208),
            isAKAPrime: true
        )
    }

    static func hmacSHA1_128(kAut: Data, data: Data) -> Data {
        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: data, using: SymmetricKey(data: kAut))
        return Data(mac).prefix(16)
    }

    static func hmacSHA256_128(kAut: Data, data: Data) -> Data {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: kAut))
        return Data(mac).prefix(16)
    }

    /// Minimal FIPS 186-2 Change Notice 1 PRF (without mod q) used by RFC 4187 EAP-AKA
    private static func fips186_2_PRF(key: Data, outputBytes: Int) -> Data {
        var xkey = Data(key.prefix(20))
        if xkey.count < 20 {
            xkey.append(Data(repeating: 0, count: 20 - xkey.count))
        }
        var out = Data()
        let numBlocks = (outputBytes + 39) / 40
        for _ in 0..<numBlocks {
            for _ in 0..<2 {
                // SHA-1 G(t, XVAL) where t = standard SHA-1 initial IV
                let w = sha1CompressNoPadding(block20: xkey)
                out.append(w)
                // XKEY = (1 + XKEY + w_0) mod 2^160
                xkey = addMod160(a: xkey, b: w)
            }
        }
        return Data(out.prefix(outputBytes))
    }

    private static func addMod160(a: Data, b: Data) -> Data {
        var res = [UInt8](repeating: 0, count: 20)
        var carry: UInt16 = 1
        for i in stride(from: 19, through: 0, by: -1) {
            let sum = UInt16(a[i]) + UInt16(b[i]) + carry
            res[i] = UInt8(sum & 0xFF)
            carry = sum >> 8
        }
        return Data(res)
    }

    private static func sha1CompressNoPadding(block20: Data) -> Data {
        var padded = [UInt8](block20)
        if padded.count < 64 {
            padded.append(contentsOf: [UInt8](repeating: 0, count: 64 - padded.count))
        }
        var w = [UInt32](repeating: 0, count: 80)
        for i in 0..<16 {
            w[i] = (UInt32(padded[i*4]) << 24) |
                   (UInt32(padded[i*4+1]) << 16) |
                   (UInt32(padded[i*4+2]) << 8) |
                   UInt32(padded[i*4+3])
        }
        for i in 16..<80 {
            let val = w[i-3] ^ w[i-8] ^ w[i-14] ^ w[i-16]
            w[i] = (val << 1) | (val >> 31)
        }

        var h0: UInt32 = 0x67452301
        var h1: UInt32 = 0xEFCDAB89
        var h2: UInt32 = 0x98BADCFE
        var h3: UInt32 = 0x10325476
        var h4: UInt32 = 0xC3D2E1F0

        var a = h0, b = h1, c = h2, d = h3, e = h4
        for i in 0..<80 {
            let f: UInt32
            let k: UInt32
            switch i {
            case 0..<20:
                f = (b & c) | ((~b) & d)
                k = 0x5A827999
            case 20..<40:
                f = b ^ c ^ d
                k = 0x6ED9EBA1
            case 40..<60:
                f = (b & c) | (b & d) | (c & d)
                k = 0x8F1BBCDC
            default:
                f = b ^ c ^ d
                k = 0xCA62C1D6
            }
            let rotA = (a << 5) | (a >> 27)
            let temp = rotA &+ f &+ e &+ k &+ w[i]
            e = d
            d = c
            c = (b << 30) | (b >> 2)
            b = a
            a = temp
        }

        h0 &+= a; h1 &+= b; h2 &+= c; h3 &+= d; h4 &+= e
        var out = Data()
        for word in [h0, h1, h2, h3, h4] {
            out.append(contentsOf: [
                UInt8((word >> 24) & 0xFF),
                UInt8((word >> 16) & 0xFF),
                UInt8((word >> 8) & 0xFF),
                UInt8(word & 0xFF)
            ])
        }
        return out
    }
}
