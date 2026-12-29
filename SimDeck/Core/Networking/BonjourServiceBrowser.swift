import Foundation
import Network

struct DiscoveredGateway: Identifiable, Hashable {
    let id: String
    let name: String
    let type: String
    let domain: String
}

@MainActor
final class BonjourServiceBrowser: ObservableObject {
    @Published private(set) var services: [DiscoveredGateway] = []
    @Published private(set) var isSearching = false
    @Published private(set) var lastError: String?

    private var browsers: [NWBrowser] = []
    private var resultsByType: [String: [DiscoveredGateway]] = [:]
    private var failedTypes: Set<String> = []
    private var totalTypesCount = 0
    private var scanGeneration: UInt64 = 0
    private let queue = DispatchQueue(label: "com.example.simdeck.bonjour")

    func start(types: [String] = ["_simdeck._tcp", "_http._tcp"]) {
        stop()
        scanGeneration &+= 1
        let gen = scanGeneration
        resultsByType.removeAll()
        failedTypes.removeAll()
        totalTypesCount = types.count
        services = []
        isSearching = !types.isEmpty
        lastError = nil

        for type in types {
            let descriptor = NWBrowser.Descriptor.bonjour(type: type, domain: nil)
            let params = NWParameters()
            params.includePeerToPeer = true
            let browser = NWBrowser(for: descriptor, using: params)

            browser.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    guard let self, self.scanGeneration == gen else { return }
                    if case .failed(let error) = state {
                        self.failedTypes.insert(type)
                        self.lastError = error.localizedDescription
                        if self.failedTypes.count >= self.totalTypesCount {
                            self.isSearching = false
                        }
                    } else if case .ready = state {
                        self.failedTypes.remove(type)
                    }
                }
            }

            browser.browseResultsChangedHandler = { [weak self] results, _ in
                let mapped: [DiscoveredGateway] = results.compactMap { result in
                    guard case let .service(name, svcType, domain, _) = result.endpoint else {
                        return nil
                    }
                    let id = "\(name).\(svcType).\(domain)"
                    return DiscoveredGateway(id: id, name: name, type: svcType, domain: domain)
                }
                Task { @MainActor in
                    guard let self, self.scanGeneration == gen else { return }
                    self.resultsByType[type] = mapped
                    var seen = Set<String>()
                    let merged = self.resultsByType.values.flatMap { $0 }.filter { seen.insert($0.id).inserted }
                    self.services = merged.sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
                }
            }

            browsers.append(browser)
            browser.start(queue: queue)
        }
    }

    func stop() {
        scanGeneration &+= 1
        for browser in browsers {
            browser.stateUpdateHandler = nil
            browser.browseResultsChangedHandler = nil
            browser.cancel()
        }
        browsers.removeAll()
        resultsByType.removeAll()
        isSearching = false
    }
}
