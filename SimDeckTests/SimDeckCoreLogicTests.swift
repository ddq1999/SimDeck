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
        store.deleteConversation(id: store.messages[0].conversationID)
        XCTAssertEqual(store.messages.count, 1)
        XCTAssertEqual(store.messages.first?.plmn, "26202")
    }

    func testSubmitRejectsWholeOversizeMessage() {
        for (character, count, expected) in [("a", 1224, 8), ("a", 1225, 0), ("中", 536, 8), ("中", 537, 0), ("€", 608, 8), ("€", 609, 0), ("😀", 264, 8), ("😀", 265, 0)] {
            let body = String(repeating: character, count: count)
            let encoded = SMSPDU.encodeSubmitParts(destination: "10086", text: body, msgRefStart: 253)
            XCTAssertEqual(encoded.count, expected)
            XCTAssertEqual(SMSPDU.segmentMetrics(for: body).segments, expected == 0 ? 9 : expected)
        }
        XCTAssertEqual(SMSPDU.normalizedDestination(" +44 (7700) 900-123 "), "+447700900123")
        for raw in ["", "+", "++123", "123abc", "123\n456", "1+23", "９９９", String(repeating: "1", count: 21)] {
            XCTAssertNil(SMSPDU.normalizedDestination(raw))
            XCTAssertTrue(SMSPDU.encodeSubmitParts(destination: raw, text: "hi", msgRefStart: 0).isEmpty)
        }
    }

    func testReadAndDeleteIsolateSameOperatorAndPreserveLegacy() throws {
        let store = SMSStore(defaults: testDefaults)
        let a = SMSMessage(peer: "10086", body: " A ", direction: .incoming, status: "已收到", plmn: "46000", localLineID: "a")
        let b = SMSMessage(peer: "10086", body: "B", direction: .incoming, status: "已收到", plmn: "46000", localLineID: "b")
        let legacy = SMSMessage(peer: "10086", body: "old", direction: .incoming, status: "已收到", plmn: "46000")
        [a, b, legacy].forEach { store.append($0) }
        XCTAssertEqual(store.conversations.count, 3)
        store.markConversationRead(id: a.conversationID)
        XCTAssertEqual(store.unreadIDs, Set([b.id, legacy.id]))
        store.deleteConversation(id: a.conversationID)
        let reloaded = SMSStore(defaults: testDefaults)
        XCTAssertEqual(reloaded.messages.map(\.id), [b.id, legacy.id])
        XCTAssertEqual(reloaded.unreadIDs, Set([b.id, legacy.id]))
        XCTAssertNil(try JSONDecoder().decode(SMSMessage.self, from: JSONEncoder().encode(legacy)).localLineID)
    }

    func testRelayMatchesOnlySubmittedSegments() throws {
        let tracker = SMSRelayTracker()
        let refs = try XCTUnwrap(tracker.reserve(callIDs: ["first", "second"]))
        tracker.receive(ref: refs[1], reply: .accepted)
        XCTAssertNil(tracker.snapshot(refs).replies[1])
        for ref in refs { XCTAssertTrue(tracker.beginSending(ref)) }
        tracker.receive(ref: refs[1], reply: .accepted)
        tracker.receive(ref: refs[1], reply: .rejected("duplicate"))
        tracker.reject(callID: "first", reason: "403")
        let replies = tracker.snapshot(refs).replies
        XCTAssertEqual(replies, [.rejected("403"), .accepted])
        XCTAssertFalse(SMSRelayTracker.outcome(replies, submitted: 2).accepted)
        XCTAssertFalse(SMSRelayTracker.outcome([nil], submitted: 1).accepted)
        XCTAssertTrue(SMSRelayTracker.outcome([.accepted, .accepted], submitted: 2).accepted)
        tracker.retire(refs)
        tracker.stop()
        XCTAssertNil(tracker.reserve(callIDs: ["stopped"]))
    }

    func testPlayoutTailGapAndSequenceWrap() {
        var buffer = RTPPlayoutBuffer()
        for seq: UInt16 in [65534, 0, 65535] {
            XCTAssertTrue(buffer.insert(.init(seq: seq, pt: 0, payload: [], arrival: 0)))
        }
        XCTAssertEqual(buffer.drain(now: 0).frames.map(\.seq), [65534, 65535, 0])
        XCTAssertTrue(buffer.insert(.init(seq: 2, pt: 0, payload: [], arrival: 0)))
        XCTAssertTrue(buffer.drain(now: 0.079).frames.isEmpty)
        let due = buffer.drain(now: 0.080)
        XCTAssertEqual(due.frames.map(\.seq), [2])
        XCTAssertEqual(due.gaps, 1)
        XCTAssertNil(buffer.deadline)
        XCTAssertFalse(buffer.insert(.init(seq: 1, pt: 0, payload: [], arrival: 0.1)))
    }

    func testVaultRetryDoesNotPublishFailedWrites() throws {
        var stored: String?
        var attempts = 0
        let vault = LPAVaultStore { value in
            attempts += 1
            guard attempts > 1 else { return false }
            stored = value
            return true
        }
        let item = LPAVaultItem(title: "test", lpaString: "sample")
        XCTAssertFalse(vault.mergeAll([item]))
        XCTAssertTrue(vault.items.isEmpty)
        XCTAssertTrue(vault.mergeAll([item, item]))
        XCTAssertEqual(vault.items, [item])
        let bytes = Data(try XCTUnwrap(stored).utf8)
        XCTAssertEqual(try JSONDecoder().decode([LPAVaultItem].self, from: bytes).map(\.id), [item.id])
    }

    func testGatewayURLValidation() {
        for bad in ["ftp://host", "example.com", "https://", "http://user:pass@server", "http://bad host", "https://host:70000"] {
            XCTAssertNil(GatewayClient.validatedURL(bad))
        }
        XCTAssertNotNil(GatewayClient.validatedURL("https://example.org/api/status"))
        XCTAssertNotNil(GatewayClient.validatedURL("http://[::1]:8080"))
    }

    func testPartialSMSPersistsAcrossSessionsWithoutCrossingLines() throws {
        func part(_ body: String, _ line: String = "a") -> SMSMessage {
            SMSMessage(peer: "123", body: body, direction: .incoming, status: "已收到", localLineID: line)
        }
        let initial = SMSStore(defaults: testDefaults, storageKey: "multipart", unreadStorageKey: "multipart.unread")
        let tail = part("B")
        initial.receive(tail, concat: .init(ref: 4, total: 2, part: 2))
        XCTAssertTrue(try XCTUnwrap(initial.messages.first).isPartial)
        initial.receive(part("X", "b"), concat: .init(ref: 4, total: 2, part: 1))
        let store = SMSStore(defaults: testDefaults, storageKey: "multipart", unreadStorageKey: "multipart.unread")
        XCTAssertEqual(store.conversations.count, 2)
        store.markAllRead()
        store.receive(part("A"), concat: .init(ref: 4, total: 2, part: 1))
        store.receive(part("B"), concat: .init(ref: 4, total: 2, part: 2))
        XCTAssertEqual(store.messages.count, 2)
        XCTAssertEqual(store.messages.first?.id, tail.id)
        XCTAssertEqual(store.messages.first?.body, "AB")
        XCTAssertFalse(store.messages[0].isPartial)
        XCTAssertTrue(store.messages[1].isPartial)
        XCTAssertEqual(store.unreadIDs, Set([tail.id]))
        XCTAssertEqual(store.conversations.first { $0.id == tail.conversationID }?.latest.body, "AB")
    }

    func testDraftPersistenceAndIsolation() {
        let store = SMSStore(defaults: testDefaults, storageKey: "draft")
        store.setDraft("  body  ", for: "thread.a")
        store.setDraft("next", for: "quick.a")
        store.setDraft("other", for: "thread.b")
        let reloaded = SMSStore(defaults: testDefaults, storageKey: "draft")
        XCTAssertEqual(reloaded.draft("thread.a"), "  body  ")
        reloaded.deleteConversation(id: "a")
        XCTAssertEqual(reloaded.draft("thread.a"), "")
        XCTAssertEqual(reloaded.draft("quick.a"), "")
        XCTAssertEqual(reloaded.draft("thread.b"), "other")
    }

    func testRequestCacheRejectsConcurrentAndConflictingReuse() {
        let id = UUID(), now = Date()
        var cache = SMSRequestCache()
        func begin(_ body: String, after seconds: Double = 0) -> SMSRequestCache.Decision {
            cache.begin(id, line: "a", to: "123", text: body, now: now.addingTimeInterval(seconds))
        }
        guard case .start = begin("a"), case .busy = begin("a"), case .conflict = begin("b") else {
            return XCTFail("Duplicate request was accepted")
        }
        cache.finish(id, result: SMSSubmission(accepted: true, status: "ok"), now: now)
        guard case .replay(let result) = begin("a"), case .start = begin("a", after: 301) else {
            return XCTFail("Expected cached result followed by expiration")
        }
        XCTAssertTrue(result.accepted)
    }

    func testDialAndSMSValidation() {
        XCTAssertEqual(DialAddress.normalize("+44 (20) 123"), "+4420123")
        XCTAssertEqual(DialAddress.normalize("*123#"), "*123#")
        for number in ["++91", "12ext3", "1+2", "#*", "１２３", "+0123", "555\n555"] {
            XCTAssertNil(DialAddress.normalize(number))
        }
        XCTAssertFalse(SMSPDU.canSubmit(to: "123", text: "  "))
        XCTAssertFalse(SMSPDU.canSubmit(to: "123", text: String(repeating: "中", count: 537)))
        XCTAssertTrue(SMSPDU.canSubmit(to: "123", text: String(repeating: "中", count: 536)))
    }

    func testBackupConflictPlan() throws {
        let a = UUID(), b = UUID(), c = UUID(), d = UUID()
        let plan = try BackupCardPlan(local: [.init(a, "11"), .init(b, "22")],
                                      incoming: [.init(c, "1 1"), .init(b, "33"), .init(d, "44")])
        XCTAssertEqual(plan.conflicts, Set([b, c]))
        XCTAssertEqual(plan.ambiguous, Set([b]))
        XCTAssertEqual(plan.matches[c], a)
        let repeated = try BackupCardPlan(local: [], incoming: [.init(a, "11"), .init(b, "11")])
        XCTAssertEqual(repeated.ambiguous, Set([a, b]))
        XCTAssertNil(try? BackupCardPlan(local: [], incoming: [.init(a, "11"), .init(a, "22")]))
    }

    func testCompleteTLVRejectsTruncatedNestedValues() {
        XCTAssertNotNil(BERTLV.parseComplete(Data([0xA0, 0x81, 0x02, 0xE3, 0x00])))
        XCTAssertNil(BERTLV.parseComplete(Data([0xA0, 0x03, 0xE3, 0x02, 0x5A])))
        XCTAssertNil(BERTLV.parseComplete(Data([0xBF, 0x2D, 0x82, 0x02])))
    }

    func testInterruptedWAVRecoveryPreservesAudio() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let header: [UInt8] = [82,73,70,70,36,0,0,0,87,65,86,69,102,109,116,32,16,0,0,0,
                               1,0,1,0,64,31,0,0,128,62,0,0,2,0,16,0,100,97,116,97,0,0,0,0]
        let audio = Data(repeating: 11, count: 16000)
        try (Data(header) + audio).write(to: url)
        let item = try CallRecorder.recoverWAV(at: url)
        XCTAssertEqual(item.durationSeconds, 1)
        XCTAssertEqual(try Data(contentsOf: url).dropFirst(44), audio)
        try Data([1,2,3]).write(to: url)
        XCTAssertNil(try? CallRecorder.recoverWAV(at: url))
        XCTAssertEqual(try Data(contentsOf: url), Data([1,2,3]))
    }

    func testBackupCopyUsesStableIdentity() {
        let id = UUID()
        let first = SimDeckBackupManager.copyID(for: id, iccid: "89 12")
        XCTAssertEqual(first, SimDeckBackupManager.copyID(for: id, iccid: "8912"))
        XCTAssertNotEqual(first, SimDeckBackupManager.copyID(for: id, iccid: "8913"))
        XCTAssertNotEqual(first, id)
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
        engine.pruneDeletedBotID(botID)
        XCTAssertEqual(engine.evaluate(message: bankMsg).restrictedBotIDs, Set<UUID>())
    }

    func testLocalGatewayPrivateIPFilterAndPCAPSanitization() {
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("192.168.1.25"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("10.0.0.5"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("172.16.8.1"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("100.100.12.34"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("198.18.0.1"))
        XCTAssertTrue(LocalGatewayServer.isPrivateNetworkIP("::ffff:c0a8:0101"))
        XCTAssertFalse(LocalGatewayServer.isPrivateNetworkIP("10.evil.com"))
        XCTAssertFalse(LocalGatewayServer.isPrivateNetworkIP("fc::1"))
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

    func testEAPAKAPrimeKeyDerivationAndAESGCM16Tunnel() throws {
        // 1. 3-digit MNC NAI formatting (e.g., T-Mobile US 310260)
        let usIdentity = USIMIdentity(imsi: "310260123456789", mcc: "310", mnc: "260")
        XCTAssertEqual(usIdentity.defaultEPDGHost, "epdg.epc.mnc260.mcc310.pub.3gppnetwork.org")
        XCTAssertEqual(usIdentity.eapAKANAI, "0310260123456789@nai.epc.mnc260.mcc310.3gppnetwork.org")
        XCTAssertEqual(usIdentity.eapAKAPrimeNAI, "6310260123456789@nai.epc.mnc260.mcc310.3gppnetwork.org")

        // 2. RFC 5448 EAP-AKA' CK'/IK' + PRF' key derivation lengths & determinism
        let ck = Data(repeating: 0xAA, count: 16)
        let ik = Data(repeating: 0xBB, count: 16)
        let sqn = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06])
        let (ckP, ikP) = EAPAKACrypto.deriveCKPrimeIKPrime(ck: ck, ik: ik, sqnXorAk: sqn, networkName: Data("WLAN".utf8))
        XCTAssertEqual(ckP.count, 16)
        XCTAssertEqual(ikP.count, 16)
        let akaP = EAPAKACrypto.deriveKeysAKAPrime(identity: usIdentity.eapAKAPrimeNAI, ikPrime: ikP, ckPrime: ckP)
        XCTAssertTrue(akaP.isAKAPrime)
        XCTAssertEqual(akaP.kEncr.count, 16)
        XCTAssertEqual(akaP.kAut.count, 32)
        XCTAssertEqual(akaP.msk.count, 64)
        let mac = EAPAKACrypto.hmacSHA256_128(kAut: akaP.kAut, data: Data("test-eap-aka-prime".utf8))
        XCTAssertEqual(mac.count, 16)

        // 3. RFC 4106 ESP AES-256-GCM-16 round-trip + tamper detection
        let key256 = Data(repeating: 0x42, count: 32)
        let salt = Data([0xDE, 0xAD, 0xBE, 0xEF])
        let gcmTunnel = UserspaceESPTunnel(
            initiatorSPI: Data([0x10, 0x20, 0x30, 0x40]),
            responderSPI: Data([0x50, 0x60, 0x70, 0x80]),
            encKeyOut: key256,
            intKeyOut: Data(),
            encKeyIn: key256,
            intKeyIn: Data(),
            integAlg: 0,
            isAEAD: true,
            saltOut: salt,
            saltIn: salt,
            innerIPv4: "10.0.0.2",
            innerIPv6: "2001:db8::2",
            pcscfAddresses: [],
            dnsAddresses: []
        )
        let inner = Data("ipv6-aead-payload".utf8)
        var esp = try gcmTunnel.encapsulate(ipPacket: inner, nextHeader: 41)
        let out = try gcmTunnel.decapsulate(espPacket: esp)
        XCTAssertEqual(out.payload, inner)
        XCTAssertEqual(out.nextHeader, 41)

        esp[esp.count - 1] ^= 0x01
        XCTAssertThrowsError(try gcmTunnel.decapsulate(espPacket: esp))
    }

    func testLPACompatibilityES9HostPortAndDNSAAAAParser() {
        // Non-standard LPA variants: lowercase, https:// prefix, custom port, newlines, empty matchingID, $true CC
        let lpa1 = LPAActivationCode.parse("  lpa:1$https://smdp.carrier.io:8443/$MATCH-01$1.2.3$true\n")
        XCTAssertEqual(lpa1?.smdpAddress, "smdp.carrier.io:8443")
        XCTAssertEqual(lpa1?.matchingID, "MATCH-01")
        XCTAssertEqual(lpa1?.oid, "1.2.3")
        XCTAssertEqual(lpa1?.confirmationCodeRequired, true)

        let lpa2 = LPAActivationCode.parse("LPA:1$smds.gsma.com")
        XCTAssertEqual(lpa2?.smdpAddress, "smds.gsma.com")
        XCTAssertEqual(lpa2?.matchingID, "")

        let hp1 = ES9Client.splitHostAndPort("https://smdp.carrier.io:8443/")
        XCTAssertEqual(hp1.host, "smdp.carrier.io")
        XCTAssertEqual(hp1.port, 8443)
        let hp2 = ES9Client.splitHostAndPort("smdp.carrier.io")
        XCTAssertEqual(hp2.host, "smdp.carrier.io")
        XCTAssertEqual(hp2.port, 443)

        // Synthetic DNS AAAA response for a.b -> 2001:db8::1 with compressed answer name (C0 0C)
        var dnsResp = Data([
            0x12, 0x34, 0x81, 0x80,
            0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00,
            0x01, 0x61, 0x01, 0x62, 0x00, // QNAME: a.b
            0x00, 0x1C, 0x00, 0x01,       // QTYPE=AAAA, QCLASS=IN
            0xC0, 0x0C,                   // NAME pointer to offset 12
            0x00, 0x1C, 0x00, 0x01,       // TYPE=AAAA, CLASS=IN
            0x00, 0x00, 0x00, 0x3C,       // TTL=60
            0x00, 0x10                    // RDLENGTH=16
        ])
        dnsResp.append(contentsOf: [0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x01])
        let ips6 = VoWiFiManager.parseDNSRecords(from: dnsResp, recordType: 28)
        XCTAssertEqual(ips6, ["2001:db8::1"])

        XCTAssertGreaterThanOrEqual(CarrierVoWiFiPreset.builtIn.count, 30)
        XCTAssertTrue(USBSmartCardReaderManager.threeDigitMNCMCCs.contains("310"))
        XCTAssertEqual(TelegramBotController.escapeHTML("a < b & c > d"), "a &lt; b &amp; c &gt; d")

        // Verify 65-byte (0x41) RP-DATA TPDU is not misparsed as IEI 0x41
        let tpdu65 = Data([0x04]) + Data(repeating: 0xAA, count: 64)
        let rpData65 = Data([0x01, 0x07, 0x00, 0x00, 0x41]) + tpdu65
        let parsed65 = SMSPDU.parseRP(rpData65)
        XCTAssertEqual(parsed65?.tpdu.count, 65)
        XCTAssertEqual(parsed65?.tpdu, tpdu65)

        // Verify ESP initialOutboundSeq preserves monotonic sequence across DNS -> IMS handoff
        let k = Data(repeating: 0x33, count: 16)
        let t1 = UserspaceESPTunnel(
            initiatorSPI: Data([1, 2, 3, 4]),
            responderSPI: Data([5, 6, 7, 8]),
            encKeyOut: k,
            intKeyOut: Data(),
            encKeyIn: k,
            intKeyIn: Data(),
            isAEAD: true,
            saltOut: Data([1, 2, 3, 4]),
            saltIn: Data([1, 2, 3, 4]),
            innerIPv4: "10.0.0.1",
            pcscfAddresses: [],
            dnsAddresses: [],
            initialOutboundSeq: 3
        )
        _ = try? t1.encapsulate(ipPacket: Data("x".utf8), nextHeader: 4)
        XCTAssertEqual(t1.currentOutboundSeq(), 4)

        // Verify CountryCardTheme.resolveISO prioritizes explicit countryCode over +1/+7 phone prefixes
        XCTAssertEqual(CountryCardTheme.resolveISO(countryCode: "CA", phone: "+14165550199", iccid: ""), "CA")
        XCTAssertEqual(CountryCardTheme.resolveISO(countryCode: "KZ", phone: "+77015550199", iccid: ""), "KZ")
        XCTAssertEqual(CountryCardTheme.resolveISO(countryCode: "美国", phone: "", iccid: ""), "US")

        // Verify SMSPDU.decodeDeliver trims trailing EF_SMS 0xFF padding on UCS-2 payload
        let ucs2TPDU = Data([
            0x04,                   // SMS-DELIVER
            0x02, 0x91, 0x21,       // OA: +12
            0x00, 0x08,             // PID=0, DCS=UCS-2 (0x08)
            0x62, 0x21, 0x82, 0x01, 0x00, 0x00, 0x00, // SCTS
            0x04,                   // UDL = 4 bytes ("Hi" in UTF-16BE)
            0x00, 0x48, 0x00, 0x69, // "Hi"
            0xFF, 0xFF, 0xFF, 0xFF  // EF_SMS trailing padding
        ])
        let decodedUCS2 = SMSPDU.decodeDeliver(tpdu: ucs2TPDU)
        XCTAssertEqual(decodedUCS2?.text, "Hi")

        // Verify 3GPP TS 24.341 §5.3.1.2.3 RP-ACK target prefers P-Asserted-Identity SIP URI over From
        let ackTarget = IMSClient.resolveRPAckTargetURI(
            pAssertedIdentity: "<tel:+639910000000>, <sip:ipsmgw@ims.mnc066.mcc515.3gppnetwork.org>",
            fromHeader: "<sip:Maya@ims.mnc066.mcc515.3gppnetwork.org>;tag=abc",
            fallbackDomain: "ims.mnc066.mcc515.3gppnetwork.org"
        )
        XCTAssertEqual(ackTarget, "sip:ipsmgw@ims.mnc066.mcc515.3gppnetwork.org")

        // Verify VoWiFiDeviceModelPreset deterministic Luhn-valid 15-digit IMEI & per-card key
        let imei1 = VoWiFiDeviceModelPreset.iPhone17.deterministicIMEI(seed: "iccid:89636626000100204295")
        let imei2 = VoWiFiDeviceModelPreset.iPhone17.deterministicIMEI(seed: "iccid:89636626000100204295")
        XCTAssertEqual(imei1.count, 15)
        XCTAssertEqual(imei1, imei2)
        XCTAssertTrue(imei1.hasPrefix(VoWiFiDeviceModelPreset.iPhone17.tacPrefix))
        XCTAssertEqual(
            Int(String(imei1.last!)),
            VoWiFiDeviceModelPreset.luhnCheckDigit(for14Digits: String(imei1.prefix(14)))
        )
        XCTAssertEqual(VoWiFiCardPolicyStore.makeKey(iccid: "8963 6626 0001 0020 4295", plmn: "51566"), "iccid:89636626000100204295")
        XCTAssertEqual(VoWiFiCardPolicyStore.makeKey(iccid: "", plmn: "51566"), "plmn:51566")
    }

    func testSOCKS5UDPDatagramWrapUnwrap() throws {
        let payload = Data([0xDE, 0xAD, 0xBE, 0xEF, 0x42])
        let v4Packet = try SOCKS5UDPClient.wrapUDPDatagram(dstHost: "203.0.113.5", dstPort: 4500, payload: payload)
        let v4Unwrapped = SOCKS5UDPClient.unwrapUDPDatagram(v4Packet)
        XCTAssertEqual(v4Unwrapped?.srcHost, "203.0.113.5")
        XCTAssertEqual(v4Unwrapped?.srcPort, 4500)
        XCTAssertEqual(v4Unwrapped?.payload, payload)

        let v6Packet = try SOCKS5UDPClient.wrapUDPDatagram(dstHost: "2001:db8::1", dstPort: 500, payload: payload)
        let v6Unwrapped = SOCKS5UDPClient.unwrapUDPDatagram(v6Packet)
        XCTAssertEqual(v6Unwrapped?.srcHost, "2001:db8::1")
        XCTAssertEqual(v6Unwrapped?.srcPort, 500)
        XCTAssertEqual(v6Unwrapped?.payload, payload)

        let fqdnPacket = try SOCKS5UDPClient.wrapUDPDatagram(dstHost: "epdg.epc.mnc066.mcc515.pub.3gppnetwork.org", dstPort: 4500, payload: payload)
        let fqdnUnwrapped = SOCKS5UDPClient.unwrapUDPDatagram(fqdnPacket)
        XCTAssertEqual(fqdnUnwrapped?.srcHost, "epdg.epc.mnc066.mcc515.pub.3gppnetwork.org")
        XCTAssertEqual(fqdnUnwrapped?.srcPort, 4500)
        XCTAssertEqual(fqdnUnwrapped?.payload, payload)
    }

    func testSMSPDUDCSCodingGSM7ExtAndLineBadgeDeduplication() {
        // 3GPP TS 23.038 §4 TP-DCS coding schemes
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0x00), 0) // General GSM-7
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0x04), 1) // General 8-bit
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0x08), 2) // General UCS-2
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0xC8), 0) // MWI Discard GSM-7 (must not misdecode as UCS-2)
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0xD4), 0) // MWI Store GSM-7 (must not misdecode as 8-bit)
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0xE0), 2) // MWI Store UCS-2 (must not misdecode as GSM-7)
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0xF0), 0) // Data coding GSM-7
        XCTAssertEqual(SMSPDU.dcsCodingScheme(0xF4), 1) // Data coding 8-bit

        // GSM-7 extension table encoding (€, [, ], {, }) stays in GSM-7 instead of UCS-2
        let euroText = "Price: €10 [OK]"
        let gsm7 = SMSPDU.encodeGSM7IfPossible(euroText)
        XCTAssertNotNil(gsm7)
        XCTAssertEqual(gsm7?.count, 18) // 15 chars + 3 escape septets (€, [, ])
        let metrics = SMSPDU.segmentMetrics(for: euroText)
        XCTAssertTrue(metrics.isGSM7)
        XCTAssertEqual(metrics.units, 18)
        XCTAssertEqual(metrics.segments, 1)

        // Destination validation rejects 0-digit strings
        XCTAssertFalse(SMSPDU.isValidDestination("+++"))
        XCTAssertTrue(SMSPDU.isValidDestination("+447700900123"))

        // ProfileMetadataStore.lineBadge does not duplicate leading flag emoji
        let badge = ProfileMetadataStore.shared.lineBadge(
            forPhoneNumber: "+639340245074",
            plmn: "51566",
            fallbackDisplay: "🇵🇭 +639340245074"
        )
        XCTAssertFalse(badge.contains("🇵🇭 🇵🇭"))

        // ASN.1 DER non-negative INTEGER encoding for eUICC notification seqNumber (prevents negative decode for >= 128)
        XCTAssertEqual(USBSmartCardReaderManager.encodeASN1UnsignedInt(0), Data([0x00]))
        XCTAssertEqual(USBSmartCardReaderManager.encodeASN1UnsignedInt(1), Data([0x01]))
        XCTAssertEqual(USBSmartCardReaderManager.encodeASN1UnsignedInt(127), Data([0x7F]))
        XCTAssertEqual(USBSmartCardReaderManager.encodeASN1UnsignedInt(128), Data([0x00, 0x80]))
        XCTAssertEqual(USBSmartCardReaderManager.encodeASN1UnsignedInt(255), Data([0x00, 0xFF]))
        XCTAssertEqual(USBSmartCardReaderManager.encodeASN1UnsignedInt(256), Data([0x01, 0x00]))
        XCTAssertEqual(USBSmartCardReaderManager.encodeASN1UnsignedInt(32768), Data([0x00, 0x80, 0x00]))
        for v: UInt64 in [0, 1, 42, 127, 128, 255, 256, 32768, 65535] {
            XCTAssertEqual(BERTLV.parseUnsignedInt(USBSmartCardReaderManager.encodeASN1UnsignedInt(v)), v)
        }
    }
}
