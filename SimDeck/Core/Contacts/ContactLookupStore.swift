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

    private init() {
        authorizationStatus = CNContactStore.authorizationStatus(for: .contacts)
        if authorizationStatus == .authorized {
            Task { await loadContacts() }
        }
    }

    var isAuthorized: Bool {
        authorizationStatus == .authorized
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
        guard status == .authorized else { return }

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
