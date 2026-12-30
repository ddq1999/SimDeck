import Foundation

/// Button labels are plain text. Only the message body uses Telegram HTML.
enum TelegramMenu {
    typealias Button = [String: String]
    typealias Rows = [[Button]]

    static func button(_ text: String, _ action: String) -> Button {
        ["text": text, "callback_data": action]
    }

    static var home: Button { button("‹ 首页", "cmd:menu") }
    static var more: Button { button("‹ 更多", "cmd:more") }
    static func refresh(_ action: String) -> Button { button("↻ 刷新", action) }
    static func keyboard(_ rows: Rows) -> [String: Any] { ["inline_keyboard": rows] }

    static func mainRows(cards: Int, unread: Int, connected: Bool, allowSMS: Bool) -> Rows {
        [
            [button(cards > 0 ? "卡片 · \(cards)" : "卡片", "cmd:list"),
             button(unread > 0 ? "收件箱 · \(unread)" : "收件箱", "cmd:recent")],
            [connected ? button("管理连接", "cmd:connection") : button("开启 VoWiFi", "cmd:vowifi_on"),
             allowSMS ? button("写短信", "cmd:sms_start") : button("多卡巡检", "cmd:patrol")],
            [refresh("cmd:status"), button("更多 ›", "cmd:more")]
        ]
    }

    static func moreRows(slotCount: Int) -> Rows {
        var devices = [button("多卡巡检", "cmd:patrol")]
        if slotCount > 1 { devices.append(button("卡槽 · \(slotCount)", "cmd:slots")) }
        return [devices, [button("运行日志", "cmd:log"), button("指令帮助", "cmd:help_card")],
                [home, refresh("cmd:more")]]
    }

    enum Patrol: Equatable {
        case idle, running, stopping, restoring, pendingRestore

        init(running: Bool, stopping: Bool, restoring: Bool, pendingRestore: Bool) {
            if restoring { self = .restoring }
            else if stopping { self = .stopping }
            else if running { self = .running }
            else if pendingRestore { self = .pendingRestore }
            else { self = .idle }
        }

        var label: String {
            switch self {
            case .idle: return "巡检空闲"
            case .running: return "巡检中"
            case .stopping: return "正在停止巡检"
            case .restoring: return "正在恢复主卡"
            case .pendingRestore: return "主卡待恢复"
            }
        }

        var rows: Rows {
            var rows: Rows = []
            switch self {
            case .idle: rows.append([button("开始巡检", "patrol:start")])
            case .running: rows.append([button("停止巡检", "patrol:stop")])
            default: break
            }
            return rows + [[more, refresh("cmd:patrol")]]
        }
    }

    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    static func compact(_ value: String, limit: Int = 24) -> String {
        let line = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }

    static func dashboard(status: String, card: String, connection: String, slot: String,
                          unread: Int, patrol: String, allowSMS: Bool) -> String {
        let inbox = unread > 0 ? "未读 \(unread) 条" : "暂无未读"
        let permission = allowSMS ? "" : "\n<i>短信仅可查看</i>"
        return """
        <b>SimDeck</b>  ·  \(escape(status))

        <blockquote><b>\(escape(compact(card)))</b>
        VoWiFi \(escape(connection))　·　\(escape(compact(slot, limit: 16)))
        \(inbox)　·　\(escape(patrol))</blockquote>\(permission)
        """
    }
}

struct TelegramChat: Hashable {
    let token: String
    let chatID: String
}

/// Temporary references are valid only in the chat receiving the button.
struct TelegramReferences<Value> {
    private struct Entry {
        let id: String
        let chat: TelegramChat
        let value: Value
        let expires: Date
    }
    private var entries: [Entry] = []
    let capacity: Int
    let lifetime: TimeInterval

    init(capacity: Int = 128, lifetime: TimeInterval = 900) {
        self.capacity = max(1, capacity)
        self.lifetime = lifetime
    }

    mutating func insert(_ value: Value, for chat: TelegramChat, now: Date = Date()) -> String {
        entries.removeAll { $0.expires <= now }
        if entries.count >= capacity { entries.removeFirst() }
        let id = UUID().uuidString
        entries.append(Entry(id: id, chat: chat, value: value, expires: now.addingTimeInterval(lifetime)))
        return id
    }

    mutating func lookup(_ id: String, for chat: TelegramChat, consume: Bool = false, now: Date = Date()) -> Value? {
        entries.removeAll { $0.expires <= now }
        guard let i = entries.firstIndex(where: { $0.id == id && $0.chat == chat }) else { return nil }
        return consume ? entries.remove(at: i).value : entries[i].value
    }

    mutating func retain(_ chats: Set<TelegramChat>) {
        entries.removeAll { !chats.contains($0.chat) }
    }
}

enum TelegramDelivery: Equatable {
    case delivered, retryPlain, replaceMissing, failed

    static func result(status: Int, data: Data, editing: Bool, html: Bool) -> Self {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return .failed }
        if (200...299).contains(status), json["ok"] as? Bool == true { return .delivered }
        guard status == 400, let description = (json["description"] as? String)?.lowercased() else { return .failed }
        if editing, description.contains("message is not modified") { return .delivered }
        if editing, description.contains("message to edit not found") || description.contains("message can't be edited") {
            return .replaceMissing
        }
        if html, description.contains("parse entities") || description.contains("message is too long") { return .retryPlain }
        return .failed
    }
}
