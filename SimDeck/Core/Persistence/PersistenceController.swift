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
}
