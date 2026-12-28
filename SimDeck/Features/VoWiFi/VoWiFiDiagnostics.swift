import Foundation
import SwiftUI

struct VoWiFiCallQualitySnapshot: Equatable {
    var codecName: String = "—"
    var sampleRate: Int = 0
    var rxPackets: Int = 0
    var txPackets: Int = 0
    var jitterDepth: Int = 0
    var gapSkips: Int = 0
    var staleDrops: Int = 0
}

struct CarrierVoWiFiPreset: Identifiable, Equatable {
    let id: String
    let flag: String
    let name: String
    let plmn: String
    let apn: String
    let imsDomain: String
    let smsc: String
    let recommendDoH: Bool
    let tip: String

    static let builtIn: [CarrierVoWiFiPreset] = [
        .init(
            id: "vdf-de",
            flag: "🇩🇪",
            name: "Vodafone DE（德国沃达丰）",
            plmn: "26202",
            apn: "ims",
            imsDomain: "ims.mnc002.mcc262.3gppnetwork.org",
            smsc: "+491722270333",
            recommendDoH: true,
            tip: "建议使用德国/欧洲出口 IP；遇 Fake-IP 开启 DoH。"
        ),
        .init(
            id: "lebara-uk",
            flag: "🇬🇧",
            name: "Lebara UK（英国）",
            plmn: "23415",
            apn: "ims",
            imsDomain: "ims.mnc015.mcc234.3gppnetwork.org",
            smsc: "+447785016005",
            recommendDoH: true,
            tip: "Vodafone UK 底层网络，支持收发短信与 AMR-WB 语音。"
        ),
        .init(
            id: "voxi-uk",
            flag: "🇬🇧",
            name: "VOXI UK（英国）",
            plmn: "23415",
            apn: "ims",
            imsDomain: "ims.mnc015.mcc234.3gppnetwork.org",
            smsc: "+447785016005",
            recommendDoH: true,
            tip: "与 Vodafone UK 同核心网，需套餐内启用 Wi-Fi Calling。"
        ),
        .init(
            id: "three-hk",
            flag: "🇭🇰",
            name: "3HK / SOSIM（中国香港）",
            plmn: "45403",
            apn: "ims",
            imsDomain: "ims.mnc003.mcc454.3gppnetwork.org",
            smsc: "+85294000000",
            recommendDoH: false,
            tip: "香港 IP 或直连通常延迟较低；部分套餐需开启 VoWiFi 服务。"
        ),
        .init(
            id: "dito-ph",
            flag: "🇵🇭",
            name: "DITO（菲律宾）",
            plmn: "51566",
            apn: "ims",
            imsDomain: "ims.mnc066.mcc515.3gppnetwork.org",
            smsc: "",
            recommendDoH: true,
            tip: "原生 VoLTE/VoWiFi 运营商，SMSC 留空优先读取卡内 EF_SMSP。"
        ),
        .init(
            id: "cellfie-ge",
            flag: "🇬🇪",
            name: "Cellfie（格鲁吉亚）",
            plmn: "28204",
            apn: "ims",
            imsDomain: "ims.mnc004.mcc282.3gppnetwork.org",
            smsc: "",
            recommendDoH: true,
            tip: "如 ePDG 解析异常可尝试开启 DoH 绕过 Fake-IP。"
        ),
        .init(
            id: "tmo-us",
            flag: "🇺🇸",
            name: "T-Mobile / Ultra / Mint（美国）",
            plmn: "310260",
            apn: "ims",
            imsDomain: "ims.mnc260.mcc310.3gppnetwork.org",
            smsc: "+12063130004",
            recommendDoH: true,
            tip: "需在运营商后台先登记 E911 紧急地址后方可激活 Wi-Fi Calling。"
        ),
        .init(
            id: "giffgaff-uk",
            flag: "🇬🇧",
            name: "giffgaff / O2 UK（英国）",
            plmn: "23410",
            apn: "ims",
            imsDomain: "ims.mnc010.mcc234.3gppnetwork.org",
            smsc: "+447802002606",
            recommendDoH: true,
            tip: "建议英国住宅/纯净出口 IP；部分新卡需先完成官方 VoWiFi 开通。"
        )
    ]
}

/// Thread-safe ring buffer tracing sanitized SIP signaling and RTP headers for Wireshark `.pcap` export,
/// plus live VoWiFi call quality telemetry for the in-call HUD.
final class VoWiFiPacketTracer: @unchecked Sendable {
    static let shared = VoWiFiPacketTracer()

    private struct CapturedFrame {
        let timestamp: TimeInterval
        let ipPacket: Data
    }

    private let lock = NSLock()
    private var frames: [CapturedFrame] = []
    private let maxFrames = 500
    private var quality = VoWiFiCallQualitySnapshot()

    private init() {}

    var frameCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return frames.count
    }

    func snapshotQuality() -> VoWiFiCallQualitySnapshot {
        lock.lock()
        defer { lock.unlock() }
        return quality
    }

    func resetQuality(codecName: String = "—", sampleRate: Int = 0) {
        lock.lock()
        quality = VoWiFiCallQualitySnapshot(codecName: codecName, sampleRate: sampleRate)
        lock.unlock()
    }

    func recordRTPStats(isOutbound: Bool, jitterDepth: Int? = nil, gapSkipDelta: Int = 0, staleDropDelta: Int = 0) {
        lock.lock()
        if isOutbound {
            quality.txPackets += 1
        } else {
            quality.rxPackets += 1
        }
        if let jitterDepth {
            quality.jitterDepth = jitterDepth
        }
        quality.gapSkips += gapSkipDelta
        quality.staleDrops += staleDropDelta
        lock.unlock()
    }

    /// Records a sanitized SIP message wrapped in a synthetic IPv4/UDP packet (no IKE/ESP secrets, auth response masked).
    func recordSIP(isOutbound: Bool, sipData: Data, srcPort: UInt16 = 5060, dstPort: UInt16 = 5060) {
        let sanitized = Self.sanitizeSIP(sipData)
        let srcIP = isOutbound ? "10.0.0.2" : "10.0.0.1"
        let dstIP = isOutbound ? "10.0.0.1" : "10.0.0.2"
        guard let pkt = IPv4UDPPacket.build(srcIP: srcIP, srcPort: srcPort, dstIP: dstIP, dstPort: dstPort, payload: sanitized) else {
            return
        }
        appendFrame(pkt)
    }

    /// Records only the 12-byte RTP header (zero voice audio payload) so Wireshark can inspect seq/ts/SSRC/PT.
    func recordRTPHeader(isOutbound: Bool, rtpPacket: Data) {
        guard rtpPacket.count >= 12 else { return }
        let headerOnly = Data(rtpPacket.prefix(12))
        let srcIP = isOutbound ? "10.0.0.2" : "10.0.0.1"
        let dstIP = isOutbound ? "10.0.0.1" : "10.0.0.2"
        let srcPort: UInt16 = isOutbound ? 20000 : 30000
        let dstPort: UInt16 = isOutbound ? 30000 : 20000
        guard let pkt = IPv4UDPPacket.build(srcIP: srcIP, srcPort: srcPort, dstIP: dstIP, dstPort: dstPort, payload: headerOnly) else {
            return
        }
        appendFrame(pkt)
    }

    func clear() {
        lock.lock()
        frames.removeAll(keepingCapacity: true)
        lock.unlock()
    }

    /// Builds a standard Wireshark-compatible libpcap binary (LINKTYPE_RAW = 101).
    func exportPCAPData() -> Data {
        lock.lock()
        let copy = frames
        lock.unlock()

        var out = Data()
        func appendLE32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }
        func appendLE16(_ v: UInt16) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { out.append(contentsOf: $0) }
        }

        // PCAP Global Header (24 bytes)
        appendLE32(0xA1B2C3D4) // magic (microsecond resolution, little-endian)
        appendLE16(2)          // version_major
        appendLE16(4)          // version_minor
        appendLE32(0)          // thiszone
        appendLE32(0)          // sigfigs
        appendLE32(65535)      // snaplen
        appendLE32(101)        // LINKTYPE_RAW (raw IP packets)

        for frame in copy {
            let secs = UInt32(max(0, Int(frame.timestamp)))
            let usecs = UInt32(max(0, Int((frame.timestamp - floor(frame.timestamp)) * 1_000_000)))
            let len = UInt32(frame.ipPacket.count)
            appendLE32(secs)
            appendLE32(usecs)
            appendLE32(len)
            appendLE32(len)
            out.append(frame.ipPacket)
        }
        return out
    }

    func exportPCAPFile() -> URL? {
        let data = exportPCAPData()
        guard data.count > 24 else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("SimDeck_VoWiFi_Trace.pcap")
        do {
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    private func appendFrame(_ ipPacket: Data) {
        let now = Date().timeIntervalSince1970
        lock.lock()
        frames.append(CapturedFrame(timestamp: now, ipPacket: ipPacket))
        if frames.count > maxFrames {
            frames.removeFirst(frames.count - maxFrames)
        }
        lock.unlock()
    }

    static func sanitizeSIP(_ data: Data) -> Data {
        guard var text = String(data: data, encoding: .utf8) else { return data }
        for pattern in ["response=\"[^\"]+\"", "auts=\"[^\"]+\""] {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(text.startIndex..<text.endIndex, in: text)
                let key = pattern.hasPrefix("response") ? "response=\"<redacted>\"" : "auts=\"<redacted>\""
                text = regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: key)
            }
        }
        return Data(text.utf8)
    }
}
