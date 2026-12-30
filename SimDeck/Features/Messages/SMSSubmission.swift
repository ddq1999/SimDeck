import Foundation

struct SMSSubmission {
    let accepted: Bool
    let status: String
    var conversationID: String? = nil

    static func failed(_ reason: String) -> Self {
        Self(accepted: false, status: "失败：\(reason)")
    }
}

/// A relay reference belongs to one IMS session. Keep it reserved after completion
/// so late replies cannot immediately be mistaken for a newer submission.
final class SMSRelayTracker: @unchecked Sendable {
    enum Reply: Equatable {
        case accepted
        case rejected(String)
    }

    private struct Segment {
        let callID: String
        var started = false
        var reply: Reply?
    }
    private let lock = NSLock()
    private let clock = ContinuousClock()
    private var next: UInt8 = 1
    private var stopped = false
    private var segments: [UInt8: Segment] = [:]
    private var retiredUntil: [UInt8: ContinuousClock.Instant] = [:]

    func reserve(callIDs: [String]) -> [UInt8]? {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, !callIDs.isEmpty else { return nil }
        let now = clock.now
        retiredUntil = retiredUntil.filter { $0.value > now }
        let free = (0..<256).map { next &+ UInt8($0) }.filter { segments[$0] == nil && retiredUntil[$0] == nil }
        guard free.count >= callIDs.count else { return nil }
        let refs = Array(free.prefix(callIDs.count))
        for (ref, callID) in zip(refs, callIDs) { segments[ref] = Segment(callID: callID) }
        if let last = refs.last { next = last &+ 1 }
        return refs
    }

    func beginSending(_ ref: UInt8) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped, segments[ref] != nil else { return false }
        segments[ref]?.started = true
        return true
    }

    func receive(ref: UInt8, reply: Reply) {
        lock.lock()
        defer { lock.unlock() }
        if segments[ref]?.started == true, segments[ref]?.reply == nil { segments[ref]?.reply = reply }
    }

    func reject(callID: String, reason: String) {
        lock.lock()
        defer { lock.unlock() }
        if let ref = segments.first(where: { $0.value.started && $0.value.callID == callID && $0.value.reply == nil })?.key {
            segments[ref]?.reply = .rejected(reason)
        }
    }

    func snapshot(_ refs: [UInt8]) -> (replies: [Reply?], stopped: Bool) {
        lock.lock()
        defer { lock.unlock() }
        return (refs.map { segments[$0]?.reply }, stopped)
    }

    func retire(_ refs: [UInt8]) {
        lock.lock()
        defer { lock.unlock() }
        let expiration = clock.now.advanced(by: .seconds(120))
        for ref in refs {
            if segments.removeValue(forKey: ref)?.started == true { retiredUntil[ref] = expiration }
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
    }

    static func outcome(_ replies: [Reply?], submitted: Int, failure: String? = nil) -> SMSSubmission {
        let accepted = replies.filter { $0 == .accepted }.count
        let rejected = replies.compactMap { reply -> String? in
            if case .rejected(let reason)? = reply { return reason }
            return nil
        }
        if !replies.isEmpty && accepted == replies.count {
            return SMSSubmission(accepted: true, status: "SMSC 已接受（未确认对方收件）")
        }
        let details = "\(accepted)/\(replies.count) 段已接受"
        if submitted > accepted + rejected.count || accepted > 0 {
            let reason = failure ?? rejected.first ?? "等待 SMSC 确认超时"
            return SMSSubmission(accepted: false, status: "\(details)，\(reason)。重发前请留意可能重复。")
        }
        return .failed(failure ?? rejected.first ?? "短信未发送")
    }
}

/// Owned by the gateway's main actor. The client may repeat a request after losing the response.
struct SMSRequestCache {
    private struct Entry {
        let line: String?
        let to: String
        let text: String
        var result: SMSSubmission?
        var updated: Date
    }
    enum Decision { case start, busy, conflict, replay(SMSSubmission) }
    private var entries: [UUID: Entry] = [:]

    mutating func begin(_ id: UUID, line: String?, to: String, text: String, now: Date = Date()) -> Decision {
        entries = entries.filter { $0.value.result == nil || now.timeIntervalSince($0.value.updated) < 300 }
        if let old = entries[id] {
            guard old.line == line, old.to == to, old.text == text else { return .conflict }
            if let result = old.result { return .replay(result) }
            return .busy
        }
        if entries.count >= 128 {
            guard let oldest = entries.filter({ $0.value.result != nil }).min(by: { $0.value.updated < $1.value.updated }) else { return .busy }
            entries.removeValue(forKey: oldest.key)
        }
        entries[id] = Entry(line: line, to: to, text: text, updated: now)
        return .start
    }

    mutating func finish(_ id: UUID, result: SMSSubmission, now: Date = Date()) {
        entries[id]?.updated = now
        entries[id]?.result = result
    }
}
