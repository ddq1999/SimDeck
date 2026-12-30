import Foundation
import Combine
import UserNotifications

@MainActor
final class ReminderScheduler: ObservableObject {
    @Published private(set) var isPermissionDenied = false

    @Published private(set) var errors: [UUID: String] = [:]
    @Published private(set) var nextDates: [UUID: Date] = [:]
    private var operations: [UUID: Task<String?, Never>] = [:]
    private var revisions: [UUID: UUID] = [:]

    func refreshStatus(for cardID: UUID) async {
        let revision = revisions[cardID]
        await refreshPermissionStatus()
        let requests = await UNUserNotificationCenter.current().pendingNotificationRequests()
        guard revision == revisions[cardID], operations[cardID] == nil else { return }
        let request = requests.first { $0.identifier == notificationID(for: cardID) }
        nextDates[cardID] = (request?.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate()
    }

    func refreshPermissionStatus() async {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        isPermissionDenied = (settings.authorizationStatus == .denied)
    }

    func requestAuthorization() async -> Bool {
        do {
            let granted = try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
            isPermissionDenied = !granted
            return granted
        } catch {
            return false
        }
    }

    @discardableResult
    func scheduleReminder(for card: SimCardRecord) async -> String? {
        guard !Task.isCancelled else { return nil }
        let id = card.id
        let previous = operations[id]
        let revision = UUID()
        revisions[id] = revision
        let task = Task<String?, Never> { @MainActor in
            _ = await previous?.value
            guard self.revisions[id] == revision else { return nil }
            let error = await self.applyReminder(for: card, id: id, revision: revision)
            guard self.revisions[id] == revision else { return nil }
            self.errors[id] = error
            self.operations[id] = nil
            return error
        }
        operations[id] = task
        return await task.value
    }

    private func applyReminder(for card: SimCardRecord, id: UUID, revision: UUID) async -> String? {
        let center = UNUserNotificationCenter.current()
        let identifier = notificationID(for: id)
        nextDates[id] = nil
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        guard card.autoRenewReminderEnabled, let expiry = card.expiryDate else { return nil }

        let now = Date()
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)
        let expiryStart = cal.startOfDay(for: expiry)
        // Skip only cards that have already expired before today
        guard expiryStart >= todayStart else { return nil }

        let settings = await center.notificationSettings()
        guard revisions[id] == revision else { return nil }
        let granted: Bool
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            isPermissionDenied = false
            granted = true
        case .notDetermined:
            granted = await requestAuthorization()
        default:
            isPermissionDenied = true
            granted = false
        }
        guard revisions[id] == revision else { return nil }
        guard granted else { return "未获通知权限" }

        guard let rawFireDay = cal.date(
            byAdding: .day,
            value: -max(0, card.reminderLeadDays),
            to: expiryStart
        ) else {
            return "无法计算提醒日期"
        }

        var components = cal.dateComponents([.year, .month, .day], from: rawFireDay)
        components.hour = 9
        components.minute = 0
        components.second = 0

        var scheduledDate = cal.date(from: components) ?? now
        if scheduledDate <= now {
            // Card expires within leadDays (or past 09:00 on reminder day): fall back to next 09:00 or +60s on expiry day
            var todayNine = cal.dateComponents([.year, .month, .day], from: now)
            todayNine.hour = 9
            todayNine.minute = 0
            todayNine.second = 0
            if let todayNineDate = cal.date(from: todayNine), todayNineDate > now {
                scheduledDate = todayNineDate
                components = todayNine
            } else if let tomorrowNine = cal.date(byAdding: .day, value: 1, to: cal.date(from: todayNine) ?? now),
                      cal.startOfDay(for: tomorrowNine) <= expiryStart {
                scheduledDate = tomorrowNine
                components = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: tomorrowNine)
            } else {
                scheduledDate = now.addingTimeInterval(60)
                components = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: scheduledDate)
            }
        }

        let fireDayStart = cal.startOfDay(for: scheduledDate)
        let actualDaysLeft = max(0, cal.dateComponents([.day], from: fireDayStart, to: expiryStart).day ?? 0)
        let cardLabel = card.carrier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? card.nickname : card.carrier
        let timingPhrase = actualDaysLeft == 0 ? "今日到期" : "将于 \(actualDaysLeft) 天后到期"

        let content = UNMutableNotificationContent()
        content.title = "SIM 保号提醒：\(card.nickname)"
        content.body = "\(cardLabel) \(timingPhrase)，请及时检查余额或保号。"
        content.sound = .default

        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await center.add(request)
            guard revisions[id] == revision else { return nil }
            let pending = await center.pendingNotificationRequests()
            guard revisions[id] == revision else { return nil }
            guard let stored = pending.first(where: { $0.identifier == identifier }),
                  let next = (stored.trigger as? UNCalendarNotificationTrigger)?.nextTriggerDate() else {
                return "系统未保留该提醒，请检查通知权限或待办数量"
            }
            nextDates[id] = next
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func cancelReminder(for cardID: UUID) {
        let previous = operations[cardID]
        let revision = UUID()
        revisions[cardID] = revision
        errors[cardID] = nil
        nextDates[cardID] = nil
        let identifier = notificationID(for: cardID)
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
        operations[cardID] = Task { @MainActor in
            _ = await previous?.value
            guard self.revisions[cardID] == revision else { return nil }
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [identifier])
            self.operations[cardID] = nil
            self.revisions[cardID] = nil
            return nil
        }
    }

    private func notificationID(for cardID: UUID) -> String {
        "simdeck.renewal.\(cardID.uuidString)"
    }
}
