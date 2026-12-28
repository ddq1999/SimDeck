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

    func testSMSConversationsIsolateByPLMNWhenRecipientEmpty() {
        let store = SMSStore(defaults: testDefaults)
        store.append(SMSMessage(peer: "Bank", body: "uk", direction: .incoming, status: "已收到", plmn: "23415", recipient: ""))
        store.append(SMSMessage(peer: "Bank", body: "de", direction: .incoming, status: "已收到", plmn: "26202", recipient: ""))
        XCTAssertEqual(store.conversations.count, 2)
        store.deleteConversation(id: "Bank|23415")
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(store.messages.first?.plmn, "26202")
    }

    func testDedupOrderedIDsPreservesFirstOccurrence() {
        let result = CardOrganizationStore.dedupOrderedIDs(["A", "B", "", "A", "C", "B"])
        XCTAssertEqual(result, ["A", "B", "C"])
    }

    func testConstantTimeEqualAndESPTunnelRejectsTamperedICV() throws {
        XCTAssertTrue(UserspaceESPTunnel.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 3])))
        XCTAssertFalse(UserspaceESPTunnel.constantTimeEqual(Data([1, 2, 3]), Data([1, 2, 4])))
        XCTAssertFalse(UserspaceESPTunnel.constantTimeEqual(Data([1, 2]), Data([1, 2, 3])))

        let key = Data(repeating: 0x11, count: 32)
        let intKey = Data(repeating: 0x22, count: 32)
        let tunnel = UserspaceESPTunnel(
            initiatorSPI: Data([0x01, 0x02, 0x03, 0x04]),
            responderSPI: Data([0x05, 0x06, 0x07, 0x08]),
            encKeyOut: key,
            intKeyOut: intKey,
            encKeyIn: key,
            intKeyIn: intKey,
            integAlg: 12,
            innerIPv4: "10.0.0.1",
            pcscfAddresses: [],
            dnsAddresses: []
        )
        let payload = Data("hello-esp".utf8)
        var esp = try tunnel.encapsulate(ipPacket: payload, nextHeader: 4)
        let decapped = try tunnel.decapsulate(espPacket: esp)
        XCTAssertEqual(decapped.payload, payload)
        XCTAssertEqual(decapped.nextHeader, 4)

        esp[esp.count - 1] ^= 0xFF
        XCTAssertThrowsError(try tunnel.decapsulate(espPacket: esp))
    }
}
