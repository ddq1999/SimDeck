import XCTest
@testable import SimDeck

final class TelegramMenuTests: XCTestCase {
    private func callbacks(_ rows: TelegramMenu.Rows) -> [String] {
        rows.flatMap { $0 }.compactMap { $0["callback_data"] }
    }

    func testHomeAndMoreRespectPermissionsAndSlotCount() {
        for allow in [true, false] {
            for connected in [true, false] {
                let rows = TelegramMenu.mainRows(cards: 7, unread: 2, connected: connected, allowSMS: allow)
                let actions = callbacks(rows)
                XCTAssertEqual(rows.map(\.count), [2, 2, 2])
                XCTAssertEqual(actions.contains("cmd:sms_start"), allow)
                XCTAssertEqual(actions.contains("cmd:patrol"), !allow)
                XCTAssertEqual(actions.contains("cmd:vowifi_on"), !connected)
                XCTAssertEqual(actions.contains("cmd:connection"), connected)
                XCTAssertTrue(actions.contains("cmd:more"))
                XCTAssertFalse(actions.contains("cmd:vowifi_off"))
                XCTAssertTrue(JSONSerialization.isValidJSONObject(TelegramMenu.keyboard(rows)))
            }
        }
        for count in 0...3 {
            let actions = callbacks(TelegramMenu.moreRows(slotCount: count))
            XCTAssertTrue(actions.contains("cmd:help_card"))
            XCTAssertEqual(actions.contains("cmd:slots"), count > 1)
        }
    }

    func testPatrolButtonsDescribeExactlyOneAction() {
        typealias Patrol = TelegramMenu.Patrol
        XCTAssertEqual(callbacks(Patrol.idle.rows).first, "patrol:start")
        XCTAssertEqual(callbacks(Patrol.running.rows).first, "patrol:stop")
        XCTAssertEqual(Patrol(running: true, stopping: true, restoring: true, pendingRestore: true), .restoring)
        XCTAssertEqual(Patrol(running: true, stopping: false, restoring: false, pendingRestore: true), .running)
        for state in [Patrol.stopping, .restoring, .pendingRestore] {
            XCTAssertEqual(callbacks(state.rows), ["cmd:more", "cmd:patrol"])
        }
    }

    func testReferencesExpireAndCannotMoveBetweenChatsOrBots() {
        let chat = TelegramChat(token: "botA", chatID: "1")
        let now = Date(timeIntervalSince1970: 10)
        var refs = TelegramReferences<String>(capacity: 2, lifetime: 5)
        let first = refs.insert("first", for: chat, now: now)
        XCTAssertNil(refs.lookup(first, for: TelegramChat(token: "botA", chatID: "2"), now: now))
        XCTAssertNil(refs.lookup(first, for: TelegramChat(token: "botB", chatID: "1"), now: now))
        XCTAssertEqual(refs.lookup(first, for: chat, now: now), "first")
        XCTAssertNil(refs.lookup(first, for: chat, now: now.addingTimeInterval(5)))
        var restarted = TelegramReferences<String>()
        let next = restarted.insert("second", for: chat)
        XCTAssertNil(restarted.lookup(first, for: chat))
        XCTAssertLessThanOrEqual("disconnect:\(next)".utf8.count, 64)
        XCTAssertEqual(restarted.lookup(next, for: chat, consume: true), "second")
        XCTAssertNil(restarted.lookup(next, for: chat))
    }

    func testReferenceCapacityAndPermissionChanges() {
        var refs = TelegramReferences<Int>(capacity: 1)
        let chat = TelegramChat(token: "A", chatID: "1")
        let old = refs.insert(1, for: chat)
        let new = refs.insert(2, for: chat)
        XCTAssertNil(refs.lookup(old, for: chat))
        XCTAssertEqual(refs.lookup(new, for: chat), 2)
        refs.retain([])
        XCTAssertNil(refs.lookup(new, for: chat))
    }

    func testOnlyMissingMessagesPermitReplacement() {
        func result(_ status: Int, _ description: String, html: Bool = true) throws -> TelegramDelivery {
            let data = try JSONSerialization.data(withJSONObject: ["ok": false, "description": description])
            return TelegramDelivery.result(status: status, data: data, editing: true, html: html)
        }
        XCTAssertEqual(try result(400, "Bad Request: message is not modified"), .delivered)
        XCTAssertEqual(try result(400, "Bad Request: message to edit not found"), .replaceMissing)
        XCTAssertEqual(try result(400, "Bad Request: can't parse entities"), .retryPlain)
        XCTAssertEqual(try result(400, "Bad Request: can't parse entities", html: false), .failed)
        for code in [200, 403, 429, 500] { XCTAssertEqual(try result(code, "error"), .failed) }
    }

    func testDashboardEscapesLabelsAndShowsReadOnlyState() {
        let panel = TelegramMenu.dashboard(status: "在线", card: "My <SIM> & Co", connection: "已连接",
                                           slot: "A\nB", unread: 2, patrol: "巡检空闲", allowSMS: false)
        XCTAssertTrue(panel.contains("My &lt;SIM&gt; &amp; Co"))
        XCTAssertTrue(panel.contains("A B"))
        XCTAssertTrue(panel.contains("短信仅可查看"))
        XCTAssertFalse(panel.contains("<SIM>"))
    }
}
