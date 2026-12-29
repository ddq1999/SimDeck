import Foundation

/// Minimal zero-dependency 3GPP TS 24.011 (RP-DATA / RP-ACK) + TS 23.040 (SMS-DELIVER / SMS-SUBMIT) codec.
enum SMSPDU {
    struct ConcatInfo: Equatable {
        let ref: UInt16
        let total: Int
        let part: Int
    }

    struct DecodedSMS: Equatable {
        let sender: String
        let text: String
        let concat: ConcatInfo?

        init(sender: String, text: String, concat: ConcatInfo? = nil) {
            self.sender = sender
            self.text = text
            self.concat = concat
        }
    }

    struct ParsedRPData {
        let mti: UInt8
        let msgRef: UInt8
        let tpdu: Data
    }

    struct ParsedRP {
        let mti: UInt8
        let msgRef: UInt8
        let cause: UInt8?
        let tpdu: Data
    }

    // MARK: - RP-LAYER (TS 24.011)

    /// Parse RP-DATA (0x01/0x00), RP-ACK (0x03/0x02), or RP-ERROR (0x05/0x04).
    static func parseRP(_ data: Data) -> ParsedRP? {
        guard data.count >= 2 else { return nil }
        let bytes = [UInt8](data)
        let mti = bytes[0]
        let ref = bytes[1]
        if mti == 0x02 || mti == 0x03 {
            return ParsedRP(mti: mti, msgRef: ref, cause: nil, tpdu: Data())
        }
        if mti == 0x04 || mti == 0x05 {
            // RP-Cause LV: bytes[2] = len, bytes[3] = cause value
            let cause: UInt8? = (bytes.count >= 4 && bytes[2] >= 1) ? (bytes[3] & 0x7F) : nil
            return ParsedRP(mti: mti, msgRef: ref, cause: cause, tpdu: Data())
        }
        guard mti == 0x01 || mti == 0x00, bytes.count >= 4 else { return nil }
        var idx = 2
        let origLen = Int(bytes[idx]); idx += 1 + origLen
        guard idx < bytes.count else { return nil }
        let destLen = Int(bytes[idx]); idx += 1 + destLen
        guard idx < bytes.count else { return nil }
        // 3GPP TS 24.011 §7.3.1: RP-User-Data can be encoded as TLV (IEI 0x41 + Len + TPDU) or LV (Len + TPDU).
        // Skip IEI 0x41 unless 0x41 (65 bytes) is itself the exact LV length of the remaining bytes.
        if bytes[idx] == 0x41 &&
           (idx + 1 + 0x41 != bytes.count) &&
           (idx + 2 < bytes.count) &&
           ((idx + 2 + Int(bytes[idx + 1]) == bytes.count) ||
            (idx + 1 + 0x41 > bytes.count && idx + 2 + Int(bytes[idx + 1]) <= bytes.count)) {
            idx += 1
        }
        let udLen = Int(bytes[idx]); idx += 1
        guard idx + udLen <= bytes.count else { return nil }
        return ParsedRP(mti: mti, msgRef: ref, cause: nil, tpdu: Data(bytes[idx..<(idx + udLen)]))
    }

    /// Parse RP-DATA (MTI=0x01 network→MS, 0x00 MS→network) and extract TPDU.
    static func parseRPData(_ data: Data) -> ParsedRPData? {
        guard let p = parseRP(data), p.mti == 0x01 || p.mti == 0x00 else { return nil }
        return ParsedRPData(mti: p.mti, msgRef: p.msgRef, tpdu: p.tpdu)
    }

    /// Build RP-DATA (MS→Network) wrapping an SMS-SUBMIT TPDU.
    static func buildRPDataMS2Net(msgRef: UInt8, tpdu: Data, smsc: String = "") -> Data {
        var out = Data([0x00, msgRef]) // MTI=0x00 (RP-DATA MS→Network)
        out.append(0x00)               // RP-OA length = 0 (omit originator)
        if smsc.isEmpty {
            out.append(0x00)           // RP-DA length = 0 (let IMS core use default SMSC)
        } else {
            let da = encodeAddress(smsc, includeLengthInDigits: false)
            out.append(UInt8(da.count))
            out.append(da)
        }
        out.append(UInt8(tpdu.count))
        out.append(tpdu)
        return out
    }

    /// Build RP-ACK (MS→Network) with empty SMS-DELIVER-REPORT (3GPP TS 24.011 §7.3.3 / TS 23.040 §9.2.2.1a).
    static func buildRPAckMS2Net(msgRef: UInt8) -> Data {
        Data([0x02, msgRef, 0x41, 0x02, 0x00, 0x00])
    }

    static func rpCauseDescription(_ cause: UInt8) -> String {
        switch cause {
        case 1: return "号码未分配"
        case 8: return "运营商禁止"
        case 10: return "呼叫/短信被限制"
        case 21: return "短信传输被拒绝"
        case 27: return "目标不可达"
        case 28: return "无效号码"
        case 29: return "服务未开通"
        case 30: return "未知用户"
        case 38: return "网络故障"
        case 41: return "临时故障 (Temporary failure)"
        case 42: return "网络拥塞"
        case 50: return "功能未订阅"
        case 69: return "功能未实现"
        case 96: return "缺少必填字段"
        case 111: return "协议错误"
        default: return "未知原因"
        }
    }

    static func presetSMSC(for plmn: String) -> String {
        switch plmn {
        case "23415", "23487": return "+447785016005" // Vodafone UK / Lebara UK
        case "26202": return "+491722270333"          // Vodafone DE
        default: return ""
        }
    }

    // MARK: - SMS-DELIVER (Network→MS)

    static func decodeDeliver(tpdu: Data) -> DecodedSMS? {
        let b = [UInt8](tpdu)
        guard b.count >= 12 else { return nil }
        let firstOctet = b[0]
        let hasUDH = (firstOctet & 0x40) != 0
        var idx = 1

        // TP-OA: digits count, TON/NPI, packed bytes
        guard idx + 2 <= b.count else { return nil }
        let addrDigits = Int(b[idx])
        let toa = b[idx + 1]
        idx += 2
        let addrByteLen = (addrDigits + 1) / 2
        guard idx + addrByteLen <= b.count else { return nil }
        let oaBytes = Array(b[idx..<(idx + addrByteLen)])
        idx += addrByteLen
        let sender = decodeAddress(bytes: oaBytes, numSemiOctets: addrDigits, toa: toa)

        // TP-PID (1B), TP-DCS (1B), TP-SCTS (7B)
        guard idx + 9 <= b.count else { return nil }
        // let pid = b[idx]
        let dcs = b[idx + 1]
        idx += 9

        // TP-UDL (1B)
        guard idx < b.count else { return nil }
        let udl = Int(b[idx])
        idx += 1
        guard idx <= b.count else { return nil }
        let udBytes = Array(b[idx...])

        let concatInfo = hasUDH ? parseUDHConcat(udBytes: udBytes) : nil

        let text: String
        let coding = Self.dcsCodingScheme(dcs)
        if coding == 2 {
            // UCS-2 (UTF-16BE): respect TP-UDL byte length to strip trailing 0xFF EF_SMS padding
            var payload = Array(udBytes.prefix(min(udBytes.count, udl)))
            if hasUDH, !payload.isEmpty {
                let udhl = Int(payload[0])
                let skip = min(payload.count, 1 + udhl)
                payload = Array(payload[skip...])
            }
            let evenLen = (payload.count / 2) * 2
            var units: [UInt16] = []
            var i = 0
            while i + 1 < evenLen {
                units.append((UInt16(payload[i]) << 8) | UInt16(payload[i + 1]))
                i += 2
            }
            text = String(utf16CodeUnits: units, count: units.count)
        } else if coding == 1 {
            // 8-bit data: respect TP-UDL byte length
            var payload = Array(udBytes.prefix(min(udBytes.count, udl)))
            if hasUDH, !payload.isEmpty {
                let udhl = Int(payload[0])
                let skip = min(payload.count, 1 + udhl)
                payload = Array(payload[skip...])
            }
            text = String(bytes: payload, encoding: .utf8) ?? payload.map { String(format: "%02X", $0) }.joined()
        } else {
            // GSM-7 default alphabet
            let unpacked = unpackGSM7(bytes: udBytes, septetCount: udl)
            var start = 0
            if hasUDH, !udBytes.isEmpty {
                let udhl = Int(udBytes[0])
                let udhBytes = 1 + udhl
                start = (udhBytes * 8 + 6) / 7
            }
            let slice = start < unpacked.count ? Array(unpacked[start...]) : []
            text = decodeGSM7(septets: slice)
        }
        return DecodedSMS(sender: sender.isEmpty ? "未知号码" : sender, text: text, concat: concatInfo)
    }

    private static func parseUDHConcat(udBytes: [UInt8]) -> ConcatInfo? {
        guard !udBytes.isEmpty else { return nil }
        let udhl = Int(udBytes[0])
        let end = min(udBytes.count, 1 + udhl)
        var idx = 1
        while idx + 2 <= end {
            let iei = udBytes[idx]
            let iedl = Int(udBytes[idx + 1])
            idx += 2
            guard idx + iedl <= end else { break }
            if iei == 0x00 && iedl == 3 {
                let ref = UInt16(udBytes[idx])
                let total = Int(udBytes[idx + 1])
                let part = Int(udBytes[idx + 2])
                if total >= 2 && part >= 1 && part <= total {
                    return ConcatInfo(ref: ref, total: total, part: part)
                }
            } else if iei == 0x08 && iedl == 4 {
                let ref = (UInt16(udBytes[idx]) << 8) | UInt16(udBytes[idx + 1])
                let total = Int(udBytes[idx + 2])
                let part = Int(udBytes[idx + 3])
                if total >= 2 && part >= 1 && part <= total {
                    return ConcatInfo(ref: ref, total: total, part: part)
                }
            }
            idx += iedl
        }
        return nil
    }

    /// Decodes 3GPP TS 23.038 §4 TP-DCS into: 0 = GSM-7, 1 = 8-bit data, 2 = UCS-2.
    static func dcsCodingScheme(_ dcs: UInt8) -> UInt8 {
        let hiNibble = dcs >> 4
        switch hiNibble {
        case 0x0...0x7:
            // General Data Coding (00xx) & Automatic Deletion (01xx): bits 3..2 select alphabet
            let alpha = (dcs >> 2) & 0x03
            return alpha == 3 ? 0 : alpha
        case 0xC, 0xD:
            // Message Waiting Indication Group: Discard / Store Message (GSM-7 default alphabet)
            return 0
        case 0xE:
            // Message Waiting Indication Group: Store Message (UCS-2)
            return 2
        case 0xF:
            // Data coding / message class: bit 2 = 0 -> GSM-7, 1 -> 8-bit
            return (dcs & 0x04) != 0 ? 1 : 0
        default:
            return 0
        }
    }

    static func isValidDestination(_ raw: String) -> Bool {
        !raw.filter(\.isNumber).isEmpty
    }

    static func segmentMetrics(for text: String) -> (isGSM7: Bool, units: Int, segments: Int) {
        guard !text.isEmpty else { return (true, 0, 0) }
        if let gsm7 = encodeGSM7IfPossible(text) {
            let count = gsm7.count
            if count <= 160 {
                return (true, count, 1)
            }
            // Count actual 153-septet segments without splitting an escape (0x1B) pair across boundaries
            var segs = 0
            var offset = 0
            while offset < count {
                var end = min(count, offset + 153)
                if end < count && gsm7[end - 1] == 0x1B && end > offset + 1 {
                    end -= 1
                }
                segs += 1
                offset = end
            }
            return (true, count, segs)
        } else {
            let units = Array(text.utf16)
            if units.count <= 70 {
                return (false, units.count, 1)
            }
            var segs = 0
            var offset = 0
            while offset < units.count {
                var end = min(units.count, offset + 67)
                if end < units.count && end > offset + 1 {
                    let last = units[end - 1]
                    if last >= 0xD800 && last <= 0xDBFF {
                        end -= 1
                    }
                }
                segs += 1
                offset = end
            }
            return (false, units.count, segs)
        }
    }

    // MARK: - SMS-SUBMIT (MS→Network)

    static func encodeSubmit(destination: String, text: String, msgRef: UInt8) -> Data {
        var tpdu = Data([
            0x11,   // SMS-SUBMIT + TP-VPF=relative (10)
            msgRef, // TP-MR
        ])
        let da = encodeAddress(destination, includeLengthInDigits: true)
        tpdu.append(da)
        tpdu.append(0x00) // TP-PID

        if let gsm7 = encodeGSM7IfPossible(text), gsm7.count <= 160 {
            tpdu.append(0x00) // TP-DCS = GSM-7
            tpdu.append(0xA7) // TP-VP = 24 hours
            tpdu.append(UInt8(gsm7.count))
            tpdu.append(packGSM7(septets: gsm7))
        } else {
            // UCS-2 (UTF-16BE), max 70 UTF-16 code units per single SMS
            let utf16 = Array(text.utf16.prefix(70))
            tpdu.append(0x08) // TP-DCS = UCS-2
            tpdu.append(0xA7) // TP-VP = 24 hours
            tpdu.append(UInt8(utf16.count * 2))
            for u in utf16 {
                tpdu.append(UInt8((u >> 8) & 0xFF))
                tpdu.append(UInt8(u & 0xFF))
            }
        }
        return tpdu
    }

    /// Encodes short or long SMS into 1 or more SMS-SUBMIT TPDUs (3GPP TS 23.040 UDH CSMS, up to 8 parts).
    static func encodeSubmitParts(
        destination: String,
        text: String,
        msgRefStart: UInt8,
        csmsRef: UInt8 = UInt8.random(in: 1...255),
        maxParts: Int = 8
    ) -> [Data] {
        let clampedMax = max(1, min(maxParts, 255))
        if let gsm7 = encodeGSM7IfPossible(text) {
            if gsm7.count <= 160 {
                return [encodeSubmit(destination: destination, text: text, msgRef: msgRefStart)]
            }
            var chunks: [[UInt8]] = []
            var offset = 0
            while offset < gsm7.count && chunks.count < clampedMax {
                var end = min(gsm7.count, offset + 153)
                // Avoid splitting a GSM-7 escape pair (0x1B + extCode) across two segments
                if end < gsm7.count && gsm7[end - 1] == 0x1B && end > offset + 1 {
                    end -= 1
                }
                chunks.append(Array(gsm7[offset..<end]))
                offset = end
            }
            let total = chunks.count
            let da = encodeAddress(destination, includeLengthInDigits: true)
            return chunks.enumerated().map { idx, chunk in
                let partNum = idx + 1
                var tpdu = Data([
                    0x51, // SMS-SUBMIT + TP-VPF=relative + TP-UDHI=1
                    msgRefStart &+ UInt8(idx)
                ])
                tpdu.append(da)
                tpdu.append(0x00) // TP-PID
                tpdu.append(0x00) // TP-DCS = GSM-7
                tpdu.append(0xA7) // TP-VP = 24h
                let udh: [UInt8] = [0x05, 0x00, 0x03, csmsRef, UInt8(total), UInt8(partNum)]
                // 6-byte UDH = 48 bits -> 7 septets header (49 bits, 1 fill bit)
                tpdu.append(UInt8(7 + chunk.count))
                tpdu.append(contentsOf: udh)
                tpdu.append(packGSM7(septets: chunk, fillBits: 1))
                return tpdu
            }
        } else {
            let units = Array(text.utf16)
            if units.count <= 70 {
                return [encodeSubmit(destination: destination, text: text, msgRef: msgRefStart)]
            }
            var chunks: [[UInt16]] = []
            var offset = 0
            while offset < units.count && chunks.count < clampedMax {
                var end = min(units.count, offset + 67)
                // Avoid splitting a UTF-16 surrogate pair (e.g. Emoji) across two SMS segments
                if end < units.count && end > offset + 1 {
                    let last = units[end - 1]
                    if last >= 0xD800 && last <= 0xDBFF {
                        end -= 1
                    }
                }
                chunks.append(Array(units[offset..<end]))
                offset = end
            }
            let total = chunks.count
            let da = encodeAddress(destination, includeLengthInDigits: true)
            return chunks.enumerated().map { idx, chunk in
                let partNum = idx + 1
                var tpdu = Data([
                    0x51, // SMS-SUBMIT + TP-VPF=relative + TP-UDHI=1
                    msgRefStart &+ UInt8(idx)
                ])
                tpdu.append(da)
                tpdu.append(0x00) // TP-PID
                tpdu.append(0x08) // TP-DCS = UCS-2
                tpdu.append(0xA7) // TP-VP = 24h
                let udh: [UInt8] = [0x05, 0x00, 0x03, csmsRef, UInt8(total), UInt8(partNum)]
                tpdu.append(UInt8(udh.count + chunk.count * 2))
                tpdu.append(contentsOf: udh)
                for u in chunk {
                    tpdu.append(UInt8((u >> 8) & 0xFF))
                    tpdu.append(UInt8(u & 0xFF))
                }
                return tpdu
            }
        }
    }

    // MARK: - Address Helpers

    private static func encodeAddress(_ raw: String, includeLengthInDigits: Bool) -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let isIntl = trimmed.hasPrefix("+")
        let digits = String(trimmed.filter(\.isNumber).prefix(20))
        let toa: UInt8 = isIntl ? 0x91 : 0x81
        var out = Data()
        if includeLengthInDigits {
            out.append(UInt8(digits.count))
        }
        out.append(toa)
        let chars = Array(digits)
        var i = 0
        while i < chars.count {
            let low = UInt8(String(chars[i])) ?? 0x0F
            let high: UInt8 = (i + 1 < chars.count) ? (UInt8(String(chars[i + 1])) ?? 0x0F) : 0x0F
            out.append((high << 4) | low)
            i += 2
        }
        return out
    }

    private static func decodeAddress(bytes: [UInt8], numSemiOctets: Int, toa: UInt8) -> String {
        let ton = (toa >> 4) & 0x07
        if ton == 0x05 {
            // Alphanumeric sender (GSM-7 packed in bytes)
            let septetCount = (numSemiOctets * 4) / 7
            let unpacked = unpackGSM7(bytes: bytes, septetCount: septetCount)
            return decodeGSM7(septets: unpacked)
        }
        var s = ""
        for b in bytes {
            let d1 = b & 0x0F
            let d2 = (b >> 4) & 0x0F
            if d1 < 10 { s.append(String(d1)) }
            if d2 < 10 { s.append(String(d2)) }
        }
        if ton == 0x01 && !s.isEmpty {
            return "+" + s
        }
        return s
    }

    // MARK: - GSM-7 Packing / Alphabet

    private static let gsm7Basic: [Character] = Array(
        "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞ\u{1B}ÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà"
    )

    private static let gsm7BasicMap: [Character: UInt8] = {
        var m: [Character: UInt8] = [:]
        for (i, ch) in gsm7Basic.enumerated() {
            if i != 0x1B { m[ch] = UInt8(i) }
        }
        return m
    }()

    private static let gsm7ExtDecode: [UInt8: Character] = [
        0x0A: "\u{000C}", 0x14: "^", 0x28: "{", 0x29: "}",
        0x2F: "\\", 0x3C: "[", 0x3D: "~", 0x3E: "]", 0x40: "|", 0x65: "€"
    ]

    private static let gsm7ExtEncode: [Character: UInt8] = {
        var m: [Character: UInt8] = [:]
        for (code, ch) in gsm7ExtDecode {
            m[ch] = code
        }
        return m
    }()

    private static func unpackGSM7(bytes: [UInt8], septetCount: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(septetCount)
        for i in 0..<septetCount {
            let bitPos = i * 7
            let byteIdx = bitPos / 8
            let bitOffset = bitPos % 8
            guard byteIdx < bytes.count else { break }
            var val = UInt16(bytes[byteIdx]) >> bitOffset
            if bitOffset > 1 && byteIdx + 1 < bytes.count {
                val |= UInt16(bytes[byteIdx + 1]) << (8 - bitOffset)
            }
            out.append(UInt8(val & 0x7F))
        }
        return out
    }

    private static func packGSM7(septets: [UInt8], fillBits: Int = 0) -> Data {
        let totalBits = fillBits + septets.count * 7
        let totalBytes = (totalBits + 7) / 8
        var buf = [UInt8](repeating: 0, count: totalBytes)
        for (i, s) in septets.enumerated() {
            let bitPos = fillBits + i * 7
            let byteIdx = bitPos / 8
            let bitOffset = bitPos % 8
            buf[byteIdx] |= (s & 0x7F) << bitOffset
            if bitOffset > 1 && byteIdx + 1 < buf.count {
                buf[byteIdx + 1] |= (s & 0x7F) >> (8 - bitOffset)
            }
        }
        return Data(buf)
    }

    private static func decodeGSM7(septets: [UInt8]) -> String {
        var result = ""
        var escaped = false
        for s in septets {
            if escaped {
                if let ch = gsm7ExtDecode[s] {
                    result.append(ch)
                }
                escaped = false
                continue
            }
            if s == 0x1B {
                escaped = true
                continue
            }
            let idx = Int(s)
            if idx < gsm7Basic.count {
                result.append(gsm7Basic[idx])
            }
        }
        return result
    }

    static func encodeGSM7IfPossible(_ text: String) -> [UInt8]? {
        var out: [UInt8] = []
        for ch in text {
            if let code = gsm7BasicMap[ch] {
                out.append(code)
            } else if let ext = gsm7ExtEncode[ch] {
                out.append(0x1B)
                out.append(ext)
            } else {
                return nil
            }
        }
        return out
    }
}

/// Thread-safe reassembler for 3GPP TS 23.040 concatenated (multi-part UDH) SMS messages.
final class SMSConcatAssembler: @unchecked Sendable {
    private struct Bucket {
        let sender: String
        let total: Int
        var parts: [Int: String]
        let createdAt: Date
    }

    private let lock = NSLock()
    private var buckets: [String: Bucket] = [:]
    private let maxBuckets = 64

    /// Inserts a decoded SMS segment. Returns `(completed, nil)` when ready to deliver immediately,
    /// or `(nil, pendingKey)` when waiting for remaining parts.
    func insert(_ sms: SMSPDU.DecodedSMS, now: Date = Date()) -> (completed: SMSPDU.DecodedSMS?, pendingKey: String?) {
        guard let concat = sms.concat, concat.total >= 2 else {
            return (sms, nil)
        }
        let key = "\(sms.sender)|\(concat.ref)|\(concat.total)"
        lock.lock()
        defer { lock.unlock() }

        if buckets.count >= maxBuckets {
            buckets = buckets.filter { now.timeIntervalSince($0.value.createdAt) < 60 }
            if buckets.count >= maxBuckets,
               let oldest = buckets.min(by: { $0.value.createdAt < $1.value.createdAt })?.key {
                buckets.removeValue(forKey: oldest)
            }
        }

        var bucket = buckets[key] ?? Bucket(sender: sms.sender, total: concat.total, parts: [:], createdAt: now)
        bucket.parts[concat.part] = sms.text
        if bucket.parts.count >= bucket.total {
            buckets.removeValue(forKey: key)
            let joined = (1...bucket.total).compactMap { bucket.parts[$0] }.joined()
            return (SMSPDU.DecodedSMS(sender: bucket.sender, text: joined, concat: nil), nil)
        }
        buckets[key] = bucket
        return (nil, key)
    }

    /// Flushes a specific incomplete bucket (e.g. after timeout) so partial SMS is never lost.
    func flush(key: String) -> SMSPDU.DecodedSMS? {
        lock.lock()
        guard let bucket = buckets.removeValue(forKey: key) else {
            lock.unlock()
            return nil
        }
        lock.unlock()
        let ordered = bucket.parts.keys.sorted().compactMap { bucket.parts[$0] }.joined()
        guard !ordered.isEmpty else { return nil }
        return SMSPDU.DecodedSMS(sender: bucket.sender, text: ordered, concat: nil)
    }

    func clear() {
        lock.lock()
        buckets.removeAll()
        lock.unlock()
    }
}
