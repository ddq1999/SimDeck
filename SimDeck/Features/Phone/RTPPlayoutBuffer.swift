import Foundation

/// Times are monotonic, in seconds. A deadline also releases short streams that
/// end before the three-packet prebuffer fills.
struct RTPPlayoutBuffer {
    struct Frame {
        let seq: UInt16
        let pt: UInt8
        let payload: [UInt8]
        let arrival: TimeInterval
    }
    private(set) var frames: [Frame] = []
    private var last: UInt16?
    private var primed = false
    private let maxWait: TimeInterval = 0.080

    var deadline: TimeInterval? { frames.first.map { $0.arrival + maxWait } }

    mutating func insert(_ frame: Frame) -> Bool {
        if let last, Int16(bitPattern: frame.seq &- last) <= 0 { return false }
        guard !frames.contains(where: { $0.seq == frame.seq }) else { return false }
        frames.append(frame)
        frames.sort { Int16(bitPattern: $0.seq &- $1.seq) < 0 }
        return true
    }

    mutating func drain(now: TimeInterval) -> (frames: [Frame], gaps: Int) {
        var ready: [Frame] = []
        var gaps = 0
        if frames.count >= 3 || (deadline.map { $0 <= now } ?? false) { primed = true }
        while primed, let head = frames.first {
            if let last, head.seq != last &+ 1 {
                guard frames.count > 12 || now >= head.arrival + maxWait else { break }
                gaps += 1
            }
            last = head.seq
            ready.append(frames.removeFirst())
        }
        return (ready, gaps)
    }
}
