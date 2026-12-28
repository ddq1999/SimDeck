import Foundation
import SwiftData

enum PersistenceController {
    static func makeContainerResult(inMemory: Bool = false) -> Result<ModelContainer, Error> {
        let schema = Schema([
            SimCardRecord.self,
            CardBillRecord.self,
            GatewayEndpoint.self
        ])
        let configuration = ModelConfiguration(
            schema: schema,
            isStoredInMemoryOnly: inMemory,
            cloudKitDatabase: .none
        )
        do {
            let container = try ModelContainer(for: schema, configurations: [configuration])
            return .success(container)
        } catch {
            return .failure(error)
        }
    }

    static func makeContainer(inMemory: Bool = false) -> ModelContainer {
        switch makeContainerResult(inMemory: inMemory) {
        case .success(let container):
            return container
        case .failure(let error):
            fatalError("Failed to create SwiftData ModelContainer: \(error)")
        }
    }
}
