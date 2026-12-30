import Foundation

enum DialAddress {
    static func normalize(_ input: String) -> String? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if !raw.contains("*") && !raw.contains("#") { return SMSPDU.normalizedDestination(raw) }
        let code = raw.filter { !" ()-".contains($0) }
        guard code.count <= 40, code.utf8.contains(where: { (48...57).contains($0) }),
              code.utf8.allSatisfy({ (48...57).contains($0) || $0 == 42 || $0 == 35 }) else { return nil }
        return code
    }
}
