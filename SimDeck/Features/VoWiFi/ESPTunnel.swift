import Foundation
import Security

/// Pure-Swift userspace IPsec ESP encapsulator/decapsulator supporting both
/// AES-128/256-CBC + HMAC-SHA1/256/384 and RFC 4106 AES-128/256-GCM-16 AEAD.
final class UserspaceESPTunnel {
    let initiatorSPI: Data // 4 bytes (inbound SPI)
    let responderSPI: Data // 4 bytes (outbound SPI)
    let encKeyOut: Data    // 16 or 32 bytes
    let intKeyOut: Data
    let encKeyIn: Data
    let intKeyIn: Data
    let integAlg: UInt16   // 2=HMAC-SHA1-96, 12=HMAC-SHA256-128, 13=HMAC-SHA384-192
    let isAEAD: Bool       // true for ENCR_AES_GCM_16 (RFC 4106)
    let saltOut: Data      // 4 bytes when isAEAD
    let saltIn: Data       // 4 bytes when isAEAD
    let innerIPv4: String
    let innerIPv6: String
    let pcscfAddresses: [String]
    let pcscfIPv6Addresses: [String]
    let dnsAddresses: [String]
    let dnsIPv6Addresses: [String]
    let ikeSuiteSummary: String
    let espSuiteSummary: String

    private let seqLock = NSLock()
    private var outboundSeq: UInt32 = 0
    private var icvBytes: Int { isAEAD ? 16 : (integAlg == 2 ? 12 : (integAlg == 13 ? 24 : 16)) }

    func currentOutboundSeq() -> UInt32 {
        seqLock.lock()
        defer { seqLock.unlock() }
        return outboundSeq
    }

    init(
        initiatorSPI: Data,
        responderSPI: Data,
        encKeyOut: Data,
        intKeyOut: Data,
        encKeyIn: Data,
        intKeyIn: Data,
        integAlg: UInt16 = 12,
        isAEAD: Bool = false,
        saltOut: Data = Data(),
        saltIn: Data = Data(),
        innerIPv4: String,
        innerIPv6: String = "",
        pcscfAddresses: [String],
        pcscfIPv6Addresses: [String] = [],
        dnsAddresses: [String],
        dnsIPv6Addresses: [String] = [],
        ikeSuiteSummary: String = "",
        espSuiteSummary: String = "",
        initialOutboundSeq: UInt32 = 0
    ) {
        self.initiatorSPI = initiatorSPI
        self.responderSPI = responderSPI
        self.encKeyOut = encKeyOut
        self.intKeyOut = intKeyOut
        self.encKeyIn = encKeyIn
        self.intKeyIn = intKeyIn
        self.integAlg = integAlg
        self.isAEAD = isAEAD
        self.saltOut = saltOut
        self.saltIn = saltIn
        self.innerIPv4 = innerIPv4
        self.innerIPv6 = innerIPv6
        self.pcscfAddresses = pcscfAddresses
        self.pcscfIPv6Addresses = pcscfIPv6Addresses
        self.dnsAddresses = dnsAddresses
        self.dnsIPv6Addresses = dnsIPv6Addresses
        self.ikeSuiteSummary = ikeSuiteSummary
        self.espSuiteSummary = espSuiteSummary
        self.outboundSeq = initialOutboundSeq
    }

    func encapsulate(ipPacket: Data, nextHeader: UInt8 = 4) throws -> Data {
        seqLock.lock()
        outboundSeq &+= 1
        let seq = outboundSeq
        seqLock.unlock()

        var espHeader = Data()
        espHeader.append(responderSPI)
        espHeader.append(contentsOf: [
            UInt8((seq >> 24) & 0xFF),
            UInt8((seq >> 16) & 0xFF),
            UInt8((seq >> 8) & 0xFF),
            UInt8(seq & 0xFF)
        ])

        if isAEAD {
            // RFC 4106 ESP AES-GCM-16: 4-byte alignment padding, 8-byte explicit IV, AAD = SPI || Seq
            let rawLen = ipPacket.count + 2
            let padLen = (4 - (rawLen % 4)) % 4
            var plaintext = ipPacket
            if padLen > 0 {
                for i in 1...padLen { plaintext.append(UInt8(i)) }
            }
            plaintext.append(UInt8(padLen))
            plaintext.append(nextHeader)

            var iv8 = [UInt8](repeating: 0, count: 8)
            _ = SecRandomCopyBytes(kSecRandomDefault, 8, &iv8)
            let ivData = Data(iv8)
            let ctAndTag = try AESGCMHelper.seal(plaintext: plaintext, key: encKeyOut, salt: saltOut, iv8: ivData, aad: espHeader)
            var esp = espHeader
            esp.append(ivData)
            esp.append(ctAndTag)
            return esp
        }

        var iv = [UInt8](repeating: 0, count: 16)
        _ = SecRandomCopyBytes(kSecRandomDefault, 16, &iv)
        let ivData = Data(iv)

        // RFC 4303 ESP padding to 16-byte block boundary (payload + pad + padLen(1) + nextHeader(1))
        let rawLen = ipPacket.count + 2
        let padLen = (16 - (rawLen % 16)) % 16
        var plaintext = ipPacket
        if padLen > 0 {
            for i in 1...padLen { plaintext.append(UInt8(i)) }
        }
        plaintext.append(UInt8(padLen))
        plaintext.append(nextHeader)

        let ciphertext = try AESCBCHelper.encrypt(data: plaintext, key: encKeyOut, iv: ivData)

        var esp = espHeader
        esp.append(ivData)
        esp.append(ciphertext)
        esp.append(IKEv2Keys.computeICV(alg: integAlg, key: intKeyOut, data: esp))
        return esp
    }

    func decapsulate(espPacket: Data) throws -> (payload: Data, nextHeader: UInt8) {
        if isAEAD {
            guard espPacket.count >= 8 + 8 + 2 + 16 else {
                throw IKEv2CryptoError.invalidPadding
            }
            let aad = espPacket.subdata(in: 0..<8)
            let iv8 = espPacket.subdata(in: 8..<16)
            let ctAndTag = espPacket.subdata(in: 16..<espPacket.count)
            let plaintext = try AESGCMHelper.open(ciphertextAndTag: ctAndTag, key: encKeyIn, salt: saltIn, iv8: iv8, aad: aad)
            guard plaintext.count >= 2 else {
                throw IKEv2CryptoError.invalidPadding
            }
            let nextHeader = plaintext[plaintext.count - 1]
            let padLen = Int(plaintext[plaintext.count - 2])
            guard padLen + 2 <= plaintext.count else {
                throw IKEv2CryptoError.invalidPadding
            }
            let payload = plaintext.prefix(plaintext.count - padLen - 2)
            return (Data(payload), nextHeader)
        }

        let icvLen = icvBytes
        guard espPacket.count >= 8 + 16 + 16 + icvLen else {
            throw IKEv2CryptoError.invalidPadding
        }
        let authData = espPacket.prefix(espPacket.count - icvLen)
        let icv = espPacket.suffix(icvLen)
        let expected = IKEv2Keys.computeICV(alg: integAlg, key: intKeyIn, data: authData)
        guard Self.constantTimeEqual(icv, expected) else {
            throw IKEv2CryptoError.icvMismatch
        }

        let iv = authData.subdata(in: 8..<24)
        let ciphertext = authData.subdata(in: 24..<authData.count)
        let plaintext = try AESCBCHelper.decrypt(data: ciphertext, key: encKeyIn, iv: iv)
        guard plaintext.count >= 2 else {
            throw IKEv2CryptoError.invalidPadding
        }
        let nextHeader = plaintext[plaintext.count - 1]
        let padLen = Int(plaintext[plaintext.count - 2])
        guard padLen + 2 <= plaintext.count else {
            throw IKEv2CryptoError.invalidPadding
        }
        let payload = plaintext.prefix(plaintext.count - padLen - 2)
        return (Data(payload), nextHeader)
    }

    static func constantTimeEqual(_ lhs: Data, _ rhs: Data) -> Bool {
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for (a, b) in zip(lhs, rhs) {
            diff |= (a ^ b)
        }
        return diff == 0
    }
}
