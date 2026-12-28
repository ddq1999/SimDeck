import XCTest
import CryptoKit
import Security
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

    func testEncryptedBackupRoundTripAndWrongPasswordRejection() throws {
        let sample = Data("{\"schemaVersion\":1,\"cards\":[]}".utf8)
        let encrypted = try SimDeckBackupManager.encryptBackupData(sample, password: "MySecret#2026")
        XCTAssertTrue(SimDeckBackupManager.isEncryptedBackup(encrypted))
        XCTAssertFalse(SimDeckBackupManager.isEncryptedBackup(sample))

        let decrypted = try SimDeckBackupManager.decryptBackupData(encrypted, password: "MySecret#2026")
        XCTAssertEqual(decrypted, sample)

        XCTAssertThrowsError(try SimDeckBackupManager.decryptBackupData(encrypted, password: "WrongPassword"))
    }

    func testConcatenatedSMSGSM7AndUCS2RoundTripAndAssembly() {
        // Test 1: Long GSM-7 message (>160 chars) splits cleanly into 2 parts
        let longASCII = String(repeating: "SimDeck123", count: 20) // 200 chars
        let asciiParts = SMSPDU.encodeSubmitParts(destination: "+447700900123", text: longASCII, msgRefStart: 1, csmsRef: 42)
        XCTAssertEqual(asciiParts.count, 2)

        // Test 2: Long UCS-2 Chinese message (>70 chars) splits cleanly into 2 parts with UDH
        let longChinese = String(repeating: "验证码测试短信内容超长分片拼接校验", count: 6) // 102 chars
        let ucs2Parts = SMSPDU.encodeSubmitParts(destination: "+447700900123", text: longChinese, msgRefStart: 10, csmsRef: 99)
        XCTAssertEqual(ucs2Parts.count, 2)

        // Test 3: SMSConcatAssembler reassembles out-of-order segments and flushes incomplete buckets on timeout
        let assembler = SMSConcatAssembler()
        let p2 = SMSPDU.DecodedSMS(sender: "HSBC", text: "世界！", concat: .init(ref: 7, total: 2, part: 2))
        let p1 = SMSPDU.DecodedSMS(sender: "HSBC", text: "你好，", concat: .init(ref: 7, total: 2, part: 1))
        let r1 = assembler.insert(p2)
        XCTAssertNil(r1.completed)
        XCTAssertNotNil(r1.pendingKey)
        let r2 = assembler.insert(p1)
        XCTAssertEqual(r2.completed?.sender, "HSBC")
        XCTAssertEqual(r2.completed?.text, "你好，世界！")

        let incomplete = SMSPDU.DecodedSMS(sender: "Bank", text: "第一段", concat: .init(ref: 8, total: 2, part: 1))
        let r3 = assembler.insert(incomplete)
        XCTAssertNil(r3.completed)
        let flushed = assembler.flush(key: r3.pendingKey!)
        XCTAssertEqual(flushed?.text, "第一段")
        XCTAssertNil(assembler.flush(key: r3.pendingKey!))
    }

    func testSMSRuleEngineMatchingAndRouting() {
        let engine = SMSRuleEngine(defaults: testDefaults)
        let botID = UUID()
        let muteRule = SMSAutomationRule(
            name: "屏蔽广告",
            senderPattern: "Promo|AD",
            bodyPattern: "退订",
            actionType: .muteForward,
            markAsRead: true
        )
        let routeRule = SMSAutomationRule(
            name: "银行定向",
            senderPattern: "HSBC",
            bodyPattern: "",
            actionType: .routeToBots,
            targetBotIDs: [botID]
        )
        engine.add(muteRule)
        engine.add(routeRule)

        let adMsg = SMSMessage(peer: "PromoUK", body: "促销活动，回复TD退订", direction: .incoming, status: "已收到")
        let adEval = engine.evaluate(message: adMsg)
        XCTAssertTrue(adEval.suppressDefaultForward)
        XCTAssertTrue(adEval.markAsRead)

        let bankMsg = SMSMessage(peer: "HSBC", body: "Transaction alert", direction: .incoming, status: "已收到")
        let bankEval = engine.evaluate(message: bankMsg)
        XCTAssertFalse(bankEval.suppressDefaultForward)
        XCTAssertEqual(bankEval.restrictedBotIDs, Set([botID]))
    }

    func testLocalGatewayPrivateIPFilterAndPCAPSanitization() {
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("192.168.1.25"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("10.0.0.5"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("172.16.8.1"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("100.100.12.34"))
        XCTAssertFalse(LocalGatewayServer.isPrivateNetworkIP("8.8.8.8"))
        XCTAssertFalse(LocalGatewayServer.isPrivateNetworkIP("172.32.0.1"))

        let rawSIP = Data("REGISTER sip:ims SIP/2.0\r\nAuthorization: Digest response=\"deadbeef1234\", auts=\"abcd==\"\r\n\r\n".utf8)
        let cleaned = String(data: VoWiFiPacketTracer.sanitizeSIP(rawSIP), encoding: .utf8) ?? ""
        XCTAssertFalse(cleaned.contains("deadbeef1234"))
        XCTAssertFalse(cleaned.contains("abcd=="))
        XCTAssertTrue(cleaned.contains("response=\"<redacted>\""))

        let tracer = VoWiFiPacketTracer.shared
        tracer.clear()
        tracer.recordSIP(isOutbound: true, sipData: rawSIP)
        let pcap = tracer.exportPCAPData()
        XCTAssertGreaterThan(pcap.count, 24)
        XCTAssertEqual(pcap.prefix(4), Data([0xD4, 0xC3, 0xB2, 0xA1]))
        tracer.clear()
    }

    func testDERBuilderAndACMECryptoHelpers() throws {
        // Test RFC 7638 JWK thumbprint & DNS-01 TXT value determinism
        let key = P256.Signing.PrivateKey()
        let tp = CloudflareACMEClient.jwkThumbprint(for: key)
        XCTAssertEqual(tp.count, 43) // base64url of 32-byte SHA256
        let txt = CloudflareACMEClient.dns01TXTValue(token: "abc123token", jwkThumbprint: tp)
        XCTAssertEqual(txt.count, 43)

        // Test ephemeral EC key -> X.509 self-signed cert & PKCS#10 CSR build cleanly
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256
        ]
        var err: Unmanaged<CFError>?
        let priv = try XCTUnwrap(SecKeyCreateRandomKey(attrs as CFDictionary, &err))
        let certDER = try DERBuilder.buildSelfSignedCertificate(
            privateKey: priv,
            commonName: "SimDeck Test",
            dnsNames: ["localhost"],
            ipAddresses: ["192.168.1.88"]
        )
        XCTAssertNotNil(SecCertificateCreateWithData(nil, certDER as CFData))

        let csrDER = try DERBuilder.buildPKCS10CSR(privateKey: priv, domain: "sim.example.com")
        XCTAssertEqual(csrDER.first, 0x30)
        XCTAssertGreaterThan(csrDER.count, 100)
    }
}
