import Foundation
import Contacts

/// Strictly read-only Contacts lookup to resolve phone numbers to display names
/// in SMS conversations and call history.
@MainActor
final class ContactLookupStore: ObservableObject {
    static let shared = ContactLookupStore()

    @Published private(set) var authorizationStatus: CNAuthorizationStatus
    @Published private(set) var isLoaded = false
    private var exactMap: [String: String] = [:]
    private var tailMap: [String: String] = [:]

    private static func statusAllowsLookup(_ status: CNAuthorizationStatus) -> Bool {
        if status == .authorized { return true }
        if #available(iOS 18.0, *), status == .limited { return true }
        return false
    }

    private init() {
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        if Self.statusAllowsLookup(authorizationStatus) {
            Task { await loadContacts() }
        }
    }

    var isAuthorized: Bool {
        Self.statusAllowsLookup(authorizationStatus)
    }

    func requestAccessAndLoad() async {
        let store = CNContactStore()
        do {
            let granted = try await store.requestAccess(for: .contacts)
            authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
            if granted {
                await loadContacts()
            }
        } catch {
            authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        }
    }

    func displayName(forPhoneNumber raw: String) -> String? {
        guard isAuthorized else { return nil }
        let digits = raw.filter(\.isNumber)
        guard digits.count >= 4 else { return nil }
        if let hit = exactMap[digits] {
            return hit
        }
        if digits.count >= 8 {
            let tail9 = String(digits.suffix(9))
            if let hit = tailMap[tail9] { return hit }
            let tail8 = String(digits.suffix(8))
            if let hit = tailMap[tail8] { return hit }
        }
        return nil
    }

    func loadContacts() async {
        let status = CNContactStore.authorizationStatus(for: .contacts)
        authorizationStatus = status
        guard Self.statusAllowsLookup(status) else { return }

        let maps = await Task.detached(priority: .utility) { () -> ([String: String], [String: String]) in
            var exact: [String: String] = [:]
            var tail: [String: String] = [:]
            let store = CNContactStore()
            let keys: [CNKeyDescriptor] = [
                CNContactGivenNameKey as CNKeyDescriptor,
                CNContactFamilyNameKey as CNKeyDescriptor,
                CNContactOrganizationNameKey as CNKeyDescriptor,
                CNContactPhoneNumbersKey as CNKeyDescriptor
            ]
            let req = CNContactFetchRequest(keysToFetch: keys)
            try? store.enumerateContacts(with: req) { contact, _ in
                let fullName = [contact.familyName, contact.givenName]
                    .filter { !$0.isEmpty }
                    .joined(separator: "")
                let name = fullName.isEmpty ? contact.organizationName : fullName
                guard !name.isEmpty else { return }
                for phone in contact.phoneNumbers {
                    let digits = phone.value.stringValue.filter(\.isNumber)
                    guard digits.count >= 4 else { continue }
                    exact[digits] = name
                    if digits.count >= 8 {
                        tail[String(digits.suffix(9))] = name
                        tail[String(digits.suffix(8))] = name
                    }
                }
            }
            return (exact, tail)
        }.value

        exactMap = maps.0
        tailMap = maps.1
        isLoaded = true
    }
}
