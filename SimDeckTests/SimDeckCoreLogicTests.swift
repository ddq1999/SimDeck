import XCTest
@testable import SimDeck

@MainActor
final class SimDeckCoreLogicTests: XCTestCase {
    private var suiteName = ""
    private var testDefaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.example.simdeck.tests.\(UUID().uuidString)"
        testDefaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        testDefaults.removePersistentDomain(forName: suiteName)
        testDefaults = nil
        super.tearDown()
    }

    func testSMSMergeDeduplicatesWithinSameBatchAndCountsKept() {
        let store = SMSStore(defaults: testDefaults)

        let dupID = UUID()
        let msg1 = SMSMessage(id: dupID, peer: "+441234", body: "a", direction: .incoming, timestamp: Date(), status: "已收到")
        let msg2 = SMSMessage(id: dupID, peer: "+441234", body: "a", direction: .incoming, timestamp: Date(), status: "已收到")
        let res = store.mergeAll([msg1, msg2])
        XCTAssertEqual(res.addedKept, 1)
        XCTAssertEqual(res.skippedDuplicates, 1)
        XCTAssertEqual(store.messages.count, 1)
    }

    func testSMSMergeCountsKeptWhenAtCap() {
        let store = SMSStore(defaults: testDefaults)

        let base = Date(timeIntervalSince1970: 1_700_000_000)
        for i in 0..<200 {
            store.append(SMSMessage(
                peer: "P",
                body: "m\(i)",
                direction: .incoming,
                timestamp: base.addingTimeInterval(Double(i)),
                status: "已收到"
            ))
        }
        let newest = SMSMessage(
            peer: "P",
            body: "newest",
            direction: .incoming,
            timestamp: base.addingTimeInterval(500),
            status: "已收到"
        )
        let res = store.mergeAll([newest])
        XCTAssertEqual(res.addedKept, 1)
        XCTAssertEqual(res.evicted, 1)
        XCTAssertEqual(store.messages.count, 200)
    }

    func testCountryLPAParserRejectsInvalidInput() {
        XCTAssertNil(LPAActivationCode.parse("not-an-lpa"))
        let valid = LPAActivationCode.parse("LPA:1$smdp.example.com$MATCH123$$1")
        XCTAssertEqual(valid?.smdpAddress, "smdp.example.com")
        XCTAssertEqual(valid?.matchingID, "MATCH123")
        XCTAssertEqual(valid?.confirmationCodeRequired, true)
    }
}
