import Foundation
import CryptoKit
import SwiftUI

/// Standard smartphone TAC presets for VoWiFi IKEv2 DEVICE_IDENTITY & SIP `+sip.instance`.
enum VoWiFiDeviceModelPreset: String, Codable, CaseIterable, Identifiable {
    case custom = "custom"
    case iPhone17 = "iphone17"
    case iPhone16Pro = "iphone16pro"
    case iPhone15Pro = "iphone15pro"
    case pixel9Pro = "pixel9pro"
    case galaxyS24Ultra = "galaxys24u"
    case xperia1VI = "xperia1vi"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .custom: return "自定义 / 留空"
        case .iPhone17: return "Apple iPhone 17"
        case .iPhone16Pro: return "Apple iPhone 16 Pro"
        case .iPhone15Pro: return "Apple iPhone 15 Pro"
        case .pixel9Pro: return "Google Pixel 9 Pro"
        case .galaxyS24Ultra: return "Samsung Galaxy S24 Ultra"
        case .xperia1VI: return "Sony Xperia 1 VI"
        }
    }

    /// Representative 8-digit GSMA TAC prefix for each handset family.
    var tacPrefix: String {
        switch self {
        case .custom: return ""
        case .iPhone17: return "35721984"
        case .iPhone16Pro: return "35584921"
        case .iPhone15Pro: return "35412867"
        case .pixel9Pro: return "35948215"
        case .galaxyS24Ultra: return "35361942"
        case .xperia1VI: return "35874129"
        }
    }

    /// Generates a deterministic, Luhn-valid 15-digit IMEI for the given card seed so the carrier
    /// sees a consistent device identity per SIM across re-registrations.
    func deterministicIMEI(seed: String) -> String {
        guard !tacPrefix.isEmpty else { return "" }
        let digest = SHA256.hash(data: Data("\(rawValue)|\(seed)".utf8))
        let bytes = Array(digest)
        var snr = ""
        for i in 0..<6 {
            snr.append(String(bytes[i] % 10))
        }
        let body14 = tacPrefix + snr
        let check = Self.luhnCheckDigit(for14Digits: body14)
        return body14 + String(check)
    }

    static func luhnCheckDigit(for14Digits digits14: String) -> Int {
        let nums = digits14.compactMap { Int(String($0)) }
        guard nums.count == 14 else { return 0 }
        var sum = 0
        for (idx, d) in nums.enumerated() {
            if idx % 2 == 1 {
                let doubled = d * 2
                sum += doubled >= 10 ? (doubled - 9) : doubled
            } else {
                sum += d
            }
        }
        return (10 - (sum % 10)) % 10
    }
}

/// Per-SIM (keyed by ICCID, falling back to PLMN) VoWiFi configuration profile.
struct VoWiFiCardPolicy: Codable, Equatable {
    var customEPDGOverride: String = ""
    var customIMSDomain: String = ""
    var customPCSCFOverride: String = ""
    var customAPN: String = "ims"
    var customSMSC: String = ""
    var deviceModelPreset: VoWiFiDeviceModelPreset = .custom
    var customIMEI: String = ""
    var useDoHBypassFakeIP: Bool = false
    var keepaliveSeconds: Int = 20
    var socks5Enabled: Bool = false
    var socks5Host: String = ""
    var socks5Port: Int = 1080
    var socks5Username: String = ""
}

@MainActor
final class VoWiFiCardPolicyStore: ObservableObject {
    static let shared = VoWiFiCardPolicyStore()

    @Published private(set) var policies: [String: VoWiFiCardPolicy] = [:]
    private let storageKey = "simdeck.vowifi.card_policies.v1"
    private let keychain = KeychainStore(service: "com.example.simdeck.vowifi.proxy")

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode([String: VoWiFiCardPolicy].self, from: data) {
            policies = decoded
        }
    }

    static func makeKey(iccid: String?, plmn: String?) -> String {
        let cleanICCID = (iccid ?? "").filter(\.isNumber)
        if cleanICCID.count >= 10 {
            return "iccid:\(cleanICCID)"
        }
        let cleanPLMN = (plmn ?? "").filter(\.isNumber)
        if !cleanPLMN.isEmpty {
            return "plmn:\(cleanPLMN)"
        }
        return "global"
    }

    func policy(forKey key: String) -> VoWiFiCardPolicy? {
        policies[key]
    }

    func save(_ policy: VoWiFiCardPolicy, forKey key: String) {
        guard !key.isEmpty else { return }
        policies[key] = policy
        if let data = try? JSONEncoder().encode(policies) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func exportAll() -> [String: VoWiFiCardPolicy] {
        policies
    }

    func mergeAll(_ incoming: [String: VoWiFiCardPolicy]) {
        guard !incoming.isEmpty else { return }
        for (k, v) in incoming where !k.isEmpty {
            policies[k] = v
        }
        if let data = try? JSONEncoder().encode(policies) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }

    func socks5Password(forKey key: String) -> String {
        keychain.get(for: "socks5.pwd.\(key)") ?? ""
    }

    func setSocks5Password(_ password: String, forKey key: String) {
        guard !key.isEmpty else { return }
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            keychain.delete(for: "socks5.pwd.\(key)")
        } else {
            keychain.set(trimmed, for: "socks5.pwd.\(key)")
        }
    }
}

/// A single VoWiFi state span used to render the VoHive 2-style status timeline bar and compute uptime %.
struct VoWiFiTimelineSegment: Identifiable, Codable, Equatable {
    enum State: String, Codable {
        case online
        case connecting
        case disconnected
        case offline

        var label: String {
            switch self {
            case .online: return "稳定在线"
            case .connecting: return "握手/重连"
            case .disconnected: return "意外断线"
            case .offline: return "已停止"
            }
        }
    }

    let id: UUID
    var state: State
    var startedAt: Date
    var endedAt: Date?
    var detail: String
    var registrationMs: Int?
    var plmn: String

    init(
        id: UUID = UUID(),
        state: State,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        detail: String = "",
        registrationMs: Int? = nil,
        plmn: String = ""
    ) {
        self.id = id
        self.state = state
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.detail = detail
        self.registrationMs = registrationMs
        self.plmn = plmn
    }

    func durationSeconds(now: Date = Date()) -> TimeInterval {
        max(1, (endedAt ?? now).timeIntervalSince(startedAt))
    }
}

/// Tracks VoWiFi connection reliability, registration latency, reconnect counts, and status timeline history.
@MainActor
final class VoWiFiDiagnosticsTracker: ObservableObject {
    static let shared = VoWiFiDiagnosticsTracker()

    @Published private(set) var connectedSince: Date?
    @Published private(set) var reconnectCount: Int = 0
    @Published private(set) var totalAttempts: Int = 0
    @Published private(set) var successfulAttempts: Int = 0
    @Published private(set) var disconnectCount: Int = 0
    @Published private(set) var lastRegistrationMs: Int?
    @Published private(set) var registrationSamplesMs: [Int] = []
    @Published private(set) var segments: [VoWiFiTimelineSegment] = []

    private var currentAttemptStart: Date?
    private let storageKey = "simdeck.vowifi.diagnostics.v1"
    private let maxSegments = 80

    private struct PersistedState: Codable {
        var totalAttempts: Int
        var successfulAttempts: Int
        var disconnectCount: Int
        var lastRegistrationMs: Int?
        var registrationSamplesMs: [Int]
        var segments: [VoWiFiTimelineSegment]
        var lastSeenAt: Date?
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: storageKey),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: data) {
            totalAttempts = decoded.totalAttempts
            successfulAttempts = decoded.successfulAttempts
            disconnectCount = decoded.disconnectCount
            lastRegistrationMs = decoded.lastRegistrationMs
            registrationSamplesMs = decoded.registrationSamplesMs
            let now = Date()
            let fallbackEnd = decoded.lastSeenAt ?? now
            var didFix = false
            segments = decoded.segments.map { seg in
                var copy = seg
                if copy.endedAt == nil {
                    copy.endedAt = min(now, max(seg.startedAt, fallbackEnd))
                    didFix = true
                }
                return copy
            }
            if didFix {
                save()
            }
        }
    }

    func recordHeartbeat(at date: Date = Date()) {
        guard segments.last?.endedAt == nil else { return }
        save(heartbeat: date)
    }

    var successRatePercent: Double {
        guard totalAttempts > 0 else { return 0 }
        return (Double(successfulAttempts) / Double(totalAttempts)) * 100.0
    }

    var avgRegistrationSeconds: Double? {
        guard !registrationSamplesMs.isEmpty else {
            return lastRegistrationMs.map { Double($0) / 1000.0 }
        }
        let sum = registrationSamplesMs.reduce(0, +)
        return Double(sum) / Double(registrationSamplesMs.count) / 1000.0
    }

    func imsUptimePercent(now: Date = Date()) -> Double {
        let cutoff = now.addingTimeInterval(-24 * 3600)
        var onlineSec: TimeInterval = 0
        var activeSec: TimeInterval = 0
        for seg in segments where (seg.endedAt ?? now) > cutoff {
            let start = max(seg.startedAt, cutoff)
            let end = seg.endedAt ?? now
            let dur = max(0, end.timeIntervalSince(start))
            guard dur > 0 else { continue }
            switch seg.state {
            case .online:
                onlineSec += dur
                activeSec += dur
            case .connecting, .disconnected:
                activeSec += dur
            case .offline:
                break
            }
        }
        guard activeSec > 0 else { return connectedSince != nil ? 100.0 : 0.0 }
        return min(100.0, (onlineSec / activeSec) * 100.0)
    }

    func formattedUptime(at now: Date = Date()) -> String {
        guard let since = connectedSince else { return "00:00:00" }
        let total = max(0, Int(now.timeIntervalSince(since)))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return String(format: "%02d:%02d:%02d", h, m, s)
    }

    func recordHandshakeStarted(plmn: String, isReconnect: Bool) {
        let now = Date()
        currentAttemptStart = now
        totalAttempts += 1
        if isReconnect {
            reconnectCount += 1
        }
        appendSegment(state: .connecting, at: now, detail: isReconnect ? "自动重连中" : "发起 VoWiFi 握手", plmn: plmn)
    }

    func recordHandshakeSucceeded(plmn: String, isReconnect: Bool) {
        let now = Date()
        let durMs = currentAttemptStart.map { max(100, Int(now.timeIntervalSince($0) * 1000)) }
        currentAttemptStart = nil
        successfulAttempts += 1
        if !isReconnect {
            reconnectCount = 0
        }
        connectedSince = now
        if let durMs {
            lastRegistrationMs = durMs
            registrationSamplesMs.append(durMs)
            if registrationSamplesMs.count > 30 {
                registrationSamplesMs.removeFirst(registrationSamplesMs.count - 30)
            }
        }
        let secStr = durMs.map { String(format: "注册耗时 %.2fs", Double($0) / 1000.0) } ?? "注册成功"
        appendSegment(state: .online, at: now, detail: "稳定注册在线 · \(secStr)", registrationMs: durMs, plmn: plmn)
    }

    func recordHandshakeFailed(plmn: String, reason: String, willRetry: Bool = false) {
        let now = Date()
        currentAttemptStart = nil
        connectedSince = nil
        appendSegment(
            state: .disconnected,
            at: now,
            endedAt: willRetry ? nil : now.addingTimeInterval(1),
            detail: "握手失败：\(reason)",
            plmn: plmn
        )
    }

    func recordUnexpectedDisconnect(plmn: String, reason: String, willAutoReconnect: Bool = false) {
        let now = Date()
        connectedSince = nil
        disconnectCount += 1
        appendSegment(
            state: .disconnected,
            at: now,
            endedAt: willAutoReconnect ? nil : now.addingTimeInterval(1),
            detail: "意外断线：\(reason)",
            plmn: plmn
        )
    }

    func recordAutoReconnectExhausted(plmn: String) {
        let now = Date()
        closeLastSegmentIfOpen(at: now)
        save()
    }

    func recordManualStop(plmn: String) {
        let now = Date()
        currentAttemptStart = nil
        connectedSince = nil
        reconnectCount = 0
        closeLastSegmentIfOpen(at: now)
        save()
    }

    func resetStats() {
        totalAttempts = 0
        successfulAttempts = 0
        disconnectCount = 0
        reconnectCount = 0
        lastRegistrationMs = nil
        registrationSamplesMs = []
        if let since = connectedSince {
            segments = [VoWiFiTimelineSegment(state: .online, startedAt: since, detail: "稳定注册在线")]
        } else {
            segments = []
        }
        save()
    }

    func snapshotDict(now: Date = Date()) -> [String: Any] {
        let fmt = ISO8601DateFormatter()
        let recent = Array(segments.suffix(24))
        let segDicts: [[String: Any]] = recent.map { seg in
            [
                "id": seg.id.uuidString,
                "state": seg.state.rawValue,
                "label": seg.state.label,
                "started_at": fmt.string(from: seg.startedAt),
                "ended_at": seg.endedAt.map { fmt.string(from: $0) } ?? "",
                "duration_seconds": Int(seg.durationSeconds(now: now)),
                "detail": seg.detail,
                "registration_ms": seg.registrationMs ?? 0,
                "plmn": seg.plmn
            ]
        }
        return [
            "connected_since": connectedSince.map { fmt.string(from: $0) } ?? "",
            "uptime_seconds": connectedSince.map { max(0, Int(now.timeIntervalSince($0))) } ?? 0,
            "uptime_text": formattedUptime(at: now),
            "reconnect_count": reconnectCount,
            "total_attempts": totalAttempts,
            "successful_attempts": successfulAttempts,
            "success_rate_percent": Double(Int(successRatePercent * 10)) / 10.0,
            "avg_registration_seconds": avgRegistrationSeconds.map { Double(Int($0 * 100)) / 100.0 } ?? 0,
            "last_registration_seconds": lastRegistrationMs.map { Double($0) / 1000.0 } ?? 0,
            "disconnect_count": disconnectCount,
            "ims_uptime_percent": Double(Int(imsUptimePercent(now: now) * 10)) / 10.0,
            "segments": segDicts
        ]
    }

    private func closeLastSegmentIfOpen(at date: Date) {
        if let lastIdx = segments.indices.last, segments[lastIdx].endedAt == nil {
            segments[lastIdx].endedAt = date
        }
    }

    private func appendSegment(
        state: VoWiFiTimelineSegment.State,
        at date: Date,
        endedAt: Date? = nil,
        detail: String,
        registrationMs: Int? = nil,
        plmn: String
    ) {
        closeLastSegmentIfOpen(at: date)
        segments.append(VoWiFiTimelineSegment(
            state: state,
            startedAt: date,
            endedAt: endedAt,
            detail: detail,
            registrationMs: registrationMs,
            plmn: plmn
        ))
        if segments.count > maxSegments {
            segments.removeFirst(segments.count - maxSegments)
        }
        save()
    }

    private func save(heartbeat: Date = Date()) {
        let state = PersistedState(
            totalAttempts: totalAttempts,
            successfulAttempts: successfulAttempts,
            disconnectCount: disconnectCount,
            lastRegistrationMs: lastRegistrationMs,
            registrationSamplesMs: registrationSamplesMs,
            segments: segments,
            lastSeenAt: heartbeat
        )
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(data, forKey: storageKey)
        }
    }
}
