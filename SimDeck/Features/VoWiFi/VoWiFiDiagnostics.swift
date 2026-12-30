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
        // MARK: - 欧洲（主流 + 小众）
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
            id: "telekom-de",
            flag: "🇩🇪",
            name: "Telekom DE / Congstar（德国电信）",
            plmn: "26201",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc262.3gppnetwork.org",
            smsc: "+491710760000",
            recommendDoH: true,
            tip: "Telekom 核心网支持 AES-GCM 与 EAP-AKA；建议欧洲 IP。"
        ),
        .init(
            id: "o2-de",
            flag: "🇩🇪",
            name: "O2 DE / Aldi Talk（德国）",
            plmn: "26207",
            apn: "ims",
            imsDomain: "ims.mnc007.mcc262.3gppnetwork.org",
            smsc: "+491760000443",
            recommendDoH: true,
            tip: "Telefónica DE 底层，部分子品牌使用 PLMN 26203。"
        ),
        .init(
            id: "lebara-de",
            flag: "🇩🇪",
            name: "Lebara DE（德国 · O2 DE）",
            plmn: "26207",
            apn: "ims",
            imsDomain: "ims.mnc007.mcc262.3gppnetwork.org",
            smsc: "+491760000443",
            recommendDoH: false,
            tip: "Telefónica O2 DE 底层网络，建议关闭 DoH 以保留代理域名分流规则。"
        ),
        .init(
            id: "lebara-uk-23487",
            flag: "🇬🇧",
            name: "Lebara UK（英国 · PLMN 23487）",
            plmn: "23487",
            apn: "ims",
            imsDomain: "ims.mnc087.mcc234.3gppnetwork.org",
            smsc: "+447785016005",
            recommendDoH: false,
            tip: "Lebara UK 独立 MNC 087 核心网，建议关闭 DoH 配合英国节点域名规则，并启用预设机型 IMEI。"
        ),
        .init(
            id: "lebara-uk",
            flag: "🇬🇧",
            name: "Lebara UK（英国 · 23415 Vodafone）",
            plmn: "23415",
            apn: "ims",
            imsDomain: "ims.mnc015.mcc234.3gppnetwork.org",
            smsc: "+447785016005",
            recommendDoH: false,
            tip: "Vodafone UK 底层网络，支持收发短信与 AMR-WB 语音；建议关闭 DoH 配合英国节点域名分流。"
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
            id: "ee-uk",
            flag: "🇬🇧",
            name: "EE / Lycamobile UK（英国）",
            plmn: "23430",
            apn: "ims",
            imsDomain: "ims.mnc030.mcc234.3gppnetwork.org",
            smsc: "+447958879879",
            recommendDoH: true,
            tip: "EE 强校验英国出口 IP 及部分设备标识，建议纯净英国 IP。"
        ),
        .init(
            id: "three-uk",
            flag: "🇬🇧",
            name: "Three UK / SMARTY（英国）",
            plmn: "23420",
            apn: "ims",
            imsDomain: "ims.mnc020.mcc234.3gppnetwork.org",
            smsc: "+447782000800",
            recommendDoH: true,
            tip: "Three UK 核心网支持双栈 IPv4/IPv6，遇 Fake-IP 开启 DoH。"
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
        ),
        .init(
            id: "orange-fr",
            flag: "🇫🇷",
            name: "Orange FR / Sosh（法国）",
            plmn: "20801",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc208.3gppnetwork.org",
            smsc: "+33689004000",
            recommendDoH: true,
            tip: "支持 EAP-AKA' 与 REDIRECT 负载均衡，建议使用法国 IP。"
        ),
        .init(
            id: "free-fr",
            flag: "🇫🇷",
            name: "Free Mobile（法国）",
            plmn: "20815",
            apn: "ims",
            imsDomain: "ims.mnc015.mcc208.3gppnetwork.org",
            smsc: "+33695000695",
            recommendDoH: true,
            tip: "需在 Free 官网后台手动开启 VoWiFi 选项。"
        ),
        .init(
            id: "lebara-fr",
            flag: "🇫🇷",
            name: "Lebara FR（法国 · SFR）",
            plmn: "20810",
            apn: "ims",
            imsDomain: "ims.mnc010.mcc208.3gppnetwork.org",
            smsc: "+33609001390",
            recommendDoH: false,
            tip: "SFR 底层网络，建议关闭 DoH 以保留法国/欧洲节点域名分流规则。"
        ),
        .init(
            id: "movistar-es",
            flag: "🇪🇸",
            name: "Movistar / O2 ES（西班牙）",
            plmn: "21407",
            apn: "ims",
            imsDomain: "ims.mnc007.mcc214.3gppnetwork.org",
            smsc: "+34609090909",
            recommendDoH: true,
            tip: "Telefónica 西班牙核心网，建议使用西班牙出口 IP。"
        ),
        .init(
            id: "vdf-es",
            flag: "🇪🇸",
            name: "Vodafone ES / Lowi（西班牙）",
            plmn: "21401",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc214.3gppnetwork.org",
            smsc: "+34607003110",
            recommendDoH: true,
            tip: "Vodafone 欧洲标准套件，支持收发短信与高清语音。"
        ),
        .init(
            id: "tim-it",
            flag: "🇮🇹",
            name: "TIM IT（意大利）",
            plmn: "22201",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc222.3gppnetwork.org",
            smsc: "+393359609600",
            recommendDoH: true,
            tip: "TIM 仅限意大利本土 IP 访问 ePDG，请确保使用意大利节点。"
        ),
        .init(
            id: "kpn-nl",
            flag: "🇳🇱",
            name: "KPN / Simyo（荷兰）",
            plmn: "20408",
            apn: "ims",
            imsDomain: "ims.mnc008.mcc204.3gppnetwork.org",
            smsc: "+31653131313",
            recommendDoH: true,
            tip: "KPN 核心网通常优先 IPv6 P-CSCF，已自动支持双栈隧道。"
        ),
        .init(
            id: "lebara-nl",
            flag: "🇳🇱",
            name: "Lebara NL（荷兰 · Vodafone）",
            plmn: "20404",
            apn: "ims",
            imsDomain: "ims.mnc004.mcc204.3gppnetwork.org",
            smsc: "+316540950000",
            recommendDoH: false,
            tip: "Vodafone NL 底层网络（部分卡为 KPN 20408），建议关闭 DoH 配合荷兰/欧洲出口规则。"
        ),
        .init(
            id: "lebara-dk",
            flag: "🇩🇰",
            name: "Lebara DK（丹麦 · Telenor）",
            plmn: "23802",
            apn: "ims",
            imsDomain: "ims.mnc002.mcc238.3gppnetwork.org",
            smsc: "+4540590000",
            recommendDoH: false,
            tip: "Telenor DK 底层网络，建议关闭 DoH 配合丹麦/欧洲出口规则。"
        ),
        .init(
            id: "orange-pl",
            flag: "🇵🇱",
            name: "Orange PL / Flex（波兰）",
            plmn: "26003",
            apn: "ims",
            imsDomain: "ims.mnc003.mcc260.3gppnetwork.org",
            smsc: "+48501200777",
            recommendDoH: true,
            tip: "Orange Flex 热门 eSIM，全球多数地区可直连或经欧洲 IP 连接。"
        ),
        .init(
            id: "swisscom-ch",
            flag: "🇨🇭",
            name: "Swisscom（瑞士）",
            plmn: "22801",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc228.3gppnetwork.org",
            smsc: "+41794999000",
            recommendDoH: true,
            tip: "支持国际漫游 Wi-Fi Calling，默认使用 AES-GCM/CBC。"
        ),
        .init(
            id: "lebara-ch",
            flag: "🇨🇭",
            name: "Lebara CH（瑞士 · Sunrise）",
            plmn: "22802",
            apn: "ims",
            imsDomain: "ims.mnc002.mcc228.3gppnetwork.org",
            smsc: "+41765980000",
            recommendDoH: false,
            tip: "Sunrise CH 底层网络，建议关闭 DoH 配合瑞士/欧洲出口规则。"
        ),
        .init(
            id: "a1-at",
            flag: "🇦🇹",
            name: "A1 / yesss!（奥地利）",
            plmn: "23201",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc232.3gppnetwork.org",
            smsc: "+436640501",
            recommendDoH: true,
            tip: "奥地利主流核心网，SMSC 留空亦可优先读取卡内 EF_SMSP。"
        ),
        .init(
            id: "telia-ee",
            flag: "🇪🇪",
            name: "Telia EE（爱沙尼亚）",
            plmn: "24801",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc248.3gppnetwork.org",
            smsc: "+3725099000",
            recommendDoH: true,
            tip: "北欧/波罗的海小众优质 eSIM，支持标准 IMS 注册。"
        ),
        .init(
            id: "kyivstar-ua",
            flag: "🇺🇦",
            name: "Kyivstar（乌克兰）",
            plmn: "25503",
            apn: "ims",
            imsDomain: "ims.mnc003.mcc255.3gppnetwork.org",
            smsc: "+380672021111",
            recommendDoH: true,
            tip: "需在 My Kyivstar 开通 VoLTE/VoWiFi，建议使用乌克兰/欧洲 IP。"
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
            id: "turkcell-tr",
            flag: "🇹🇷",
            name: "Turkcell（土耳其）",
            plmn: "28601",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc286.3gppnetwork.org",
            smsc: "+905329010000",
            recommendDoH: true,
            tip: "需发送官方短信开通 HD Ses / VoWiFi 服务。"
        ),

        // MARK: - 北美（3位 MNC + E911）
        .init(
            id: "tmo-us",
            flag: "🇺🇸",
            name: "T-Mobile / Ultra / Mint / Tello（美国）",
            plmn: "310260",
            apn: "ims",
            imsDomain: "ims.mnc260.mcc310.3gppnetwork.org",
            smsc: "+12063130004",
            recommendDoH: true,
            tip: "3位 MNC（已自动经 EF_AD 识别）；需先在官网登记 E911 地址方可拉起。"
        ),
        .init(
            id: "att-us",
            flag: "🇺🇸",
            name: "AT&T / RedPocket GSMA（美国）",
            plmn: "310410",
            apn: "ims",
            imsDomain: "ims.mnc410.mcc310.3gppnetwork.org",
            smsc: "+13123149810",
            recommendDoH: true,
            tip: "AT&T 强校验 E911 与 IMEI 白名单，建议填入有效设备 IMEI。"
        ),
        .init(
            id: "verizon-us",
            flag: "🇺🇸",
            name: "Verizon / Visible / US Mobile Warp（美国）",
            plmn: "311480",
            apn: "ims",
            imsDomain: "ims.mnc480.mcc311.3gppnetwork.org",
            smsc: "",
            recommendDoH: true,
            tip: "Verizon 使用 IPv6 优先与 EAP-AKA'，需先在账号中开启 Wi-Fi Calling。"
        ),
        .init(
            id: "rogers-ca",
            flag: "🇨🇦",
            name: "Rogers / Fido / Chatr（加拿大）",
            plmn: "302720",
            apn: "ims",
            imsDomain: "ims.mnc720.mcc302.3gppnetwork.org",
            smsc: "+17057969300",
            recommendDoH: true,
            tip: "3位 MNC，全球漫游 Wi-Fi Calling 友好，需先完成 E911 注册。"
        ),

        // MARK: - 港澳台与亚太 / 中东
        .init(
            id: "three-hk",
            flag: "🇭🇰",
            name: "3HK / SoSIM（中国香港）",
            plmn: "45403",
            apn: "ims",
            imsDomain: "ims.mnc003.mcc454.3gppnetwork.org",
            smsc: "+85294000000",
            recommendDoH: false,
            tip: "香港 IP 或直连通常延迟较低；部分套餐需开启 VoWiFi 服务。"
        ),
        .init(
            id: "cmhk-hk",
            flag: "🇭🇰",
            name: "CMHK / MySim（中国香港）",
            plmn: "45412",
            apn: "ims",
            imsDomain: "ims.mnc012.mcc454.3gppnetwork.org",
            smsc: "+85292040031",
            recommendDoH: false,
            tip: "CMHK 漫游 Wi-Fi Calling 稳定，建议开启香港/直连线路。"
        ),
        .init(
            id: "csl-hk",
            flag: "🇭🇰",
            name: "csl / Club SIM / 1O1O（中国香港）",
            plmn: "45400",
            apn: "ims",
            imsDomain: "ims.mnc000.mcc454.3gppnetwork.org",
            smsc: "+85290000000",
            recommendDoH: false,
            tip: "部分 Club SIM 需通过官方 App 激活 VoWiFi 权限。"
        ),
        .init(
            id: "ctm-mo",
            flag: "🇲🇴",
            name: "CTM 澳门电讯（中国澳门）",
            plmn: "45501",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc455.3gppnetwork.org",
            smsc: "+8536611101",
            recommendDoH: false,
            tip: "Chill Card 等预付 eSIM 建议先在 CTM Buddy 确认开通 VoLTE/VoWiFi。"
        ),
        .init(
            id: "cht-tw",
            flag: "🇹🇼",
            name: "中华电信 CHT（中国台湾）",
            plmn: "46692",
            apn: "ims",
            imsDomain: "ims.mnc092.mcc466.3gppnetwork.org",
            smsc: "+886932400821",
            recommendDoH: true,
            tip: "需开通免费 VoLTE/VoWiFi 业务，海外直连友好。"
        ),
        .init(
            id: "rakuten-jp",
            flag: "🇯🇵",
            name: "Rakuten Mobile（日本乐天）",
            plmn: "44011",
            apn: "ims",
            imsDomain: "ims.mnc011.mcc440.3gppnetwork.org",
            smsc: "",
            recommendDoH: true,
            tip: "纯云原生 4G/5G 核心网，建议使用日本出口 IP。"
        ),
        .init(
            id: "skt-kr",
            flag: "🇰🇷",
            name: "SK Telecom（韩国）",
            plmn: "45005",
            apn: "ims",
            imsDomain: "ims.mnc005.mcc450.3gppnetwork.org",
            smsc: "",
            recommendDoH: true,
            tip: "韩国本土网络策略较严格，建议搭配韩国住宅 IP 使用。"
        ),
        .init(
            id: "singtel-sg",
            flag: "🇸🇬",
            name: "Singtel / GOMO（新加坡）",
            plmn: "52501",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc525.3gppnetwork.org",
            smsc: "+6596197777",
            recommendDoH: true,
            tip: "新加坡主力核心网，支持标准 3GPP IKEv2 + EAP-AKA。"
        ),
        .init(
            id: "maxis-my",
            flag: "🇲🇾",
            name: "Maxis / Hotlink（马来西亚）",
            plmn: "50212",
            apn: "ims",
            imsDomain: "ims.mnc012.mcc502.3gppnetwork.org",
            smsc: "+60120000015",
            recommendDoH: true,
            tip: "热门保号 eSIM；部分线路对马来西亚本地 IP 响应更快。"
        ),
        .init(
            id: "ais-th",
            flag: "🇹🇭",
            name: "AIS（泰国）",
            plmn: "52003",
            apn: "ims",
            imsDomain: "ims.mnc003.mcc520.3gppnetwork.org",
            smsc: "+66931155555",
            recommendDoH: true,
            tip: "需拨号 *399*1# 或在 myAIS 开通 VoWiFi，全球漫游支持极佳。"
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
            id: "telstra-au",
            flag: "🇦🇺",
            name: "Telstra / Boost（澳大利亚）",
            plmn: "50501",
            apn: "ims",
            imsDomain: "ims.mnc001.mcc505.3gppnetwork.org",
            smsc: "+61418706700",
            recommendDoH: true,
            tip: "澳洲主力运营商，支持海外 Wi-Fi Calling 收发短信。"
        ),
        .init(
            id: "lebara-au",
            flag: "🇦🇺",
            name: "Lebara AU（澳大利亚 · Vodafone）",
            plmn: "50503",
            apn: "ims",
            imsDomain: "ims.mnc003.mcc505.3gppnetwork.org",
            smsc: "+61415011501",
            recommendDoH: false,
            tip: "Vodafone AU 底层网络，建议关闭 DoH 配合澳洲出口规则。"
        ),
        .init(
            id: "spark-nz",
            flag: "🇳🇿",
            name: "Spark / Skinny（新西兰）",
            plmn: "53005",
            apn: "ims",
            imsDomain: "ims.mnc005.mcc530.3gppnetwork.org",
            smsc: "+6427250000",
            recommendDoH: true,
            tip: "Skinny 新西兰保号神卡；如直连超时建议切换新西兰出口 IP。"
        ),
        .init(
            id: "etisalat-ae",
            flag: "🇦🇪",
            name: "e& / Etisalat（阿联酋）",
            plmn: "42402",
            apn: "ims",
            imsDomain: "ims.mnc002.mcc424.3gppnetwork.org",
            smsc: "+971502000100",
            recommendDoH: true,
            tip: "中东主流 eSIM 核心网，支持 AES-GCM 与标准 EAP-AKA。"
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
