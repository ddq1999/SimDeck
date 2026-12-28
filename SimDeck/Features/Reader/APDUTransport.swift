import Foundation

struct APDUCommand: Equatable {
    let cla: UInt8
    let ins: UInt8
    let p1: UInt8
    let p2: UInt8
    let data: Data
    let le: UInt8?

    func serialized() -> Data {
        var bytes = Data([cla, ins, p1, p2])
        if !data.isEmpty {
            bytes.append(UInt8(data.count))
            bytes.append(data)
        }
        if let le {
            bytes.append(le)
        }
        return bytes
    }
}

struct APDUResponse: Equatable {
    let data: Data
    let sw1: UInt8
    let sw2: UInt8

    var isSuccess: Bool { sw1 == 0x90 && sw2 == 0x00 }
    var statusWord: UInt16 { (UInt16(sw1) << 8) | UInt16(sw2) }
}

protocol APDUTransportProtocol: AnyObject {
    var isConnected: Bool { get }
    func transmit(_ command: APDUCommand) async throws -> APDUResponse
}

struct LPAActivationCode: Equatable {
    let smdpAddress: String
    let matchingID: String
    let oid: String?
    let confirmationCodeRequired: Bool

    static func parse(_ raw: String) -> LPAActivationCode? {
        let normalized = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\t", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalized.uppercased().hasPrefix("LPA:1$") else { return nil }
        let parts = normalized.dropFirst(6).split(separator: "$", omittingEmptySubsequences: false)
        guard !parts.isEmpty else { return nil }

        var smdp = String(parts[0]).trimmingCharacters(in: .whitespacesAndNewlines)
        if smdp.lowercased().hasPrefix("https://") {
            smdp = String(smdp.dropFirst(8))
        } else if smdp.lowercased().hasPrefix("http://") {
            smdp = String(smdp.dropFirst(7))
        }
        smdp = smdp.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !smdp.isEmpty else { return nil }

        let matchingID = parts.count >= 2
            ? String(parts[1]).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let oidRaw = parts.count >= 3
            ? String(parts[2]).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        let oid = oidRaw.isEmpty ? nil : oidRaw
        let ccRaw = parts.count >= 4
            ? String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            : ""
        let requiresCC = (ccRaw == "1" || ccRaw == "true" || ccRaw == "yes")
        return LPAActivationCode(
            smdpAddress: smdp,
            matchingID: matchingID,
            oid: oid,
            confirmationCodeRequired: requiresCC
        )
    }
}
