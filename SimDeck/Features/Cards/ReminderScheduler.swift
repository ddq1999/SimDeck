import Foundation
import Combine
import UserNotifications

@MainActor
final class ReminderScheduler: ObservableObject {
    @Published private(set) var isPermissionDenied = false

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
        let center = UNUserNotificationCenter.current()
        let identifier = notificationID(for: card.id)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])

        guard card.autoRenewReminderEnabled, let expiry = card.expiryDate else { return nil }

        let now = Date()
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)
        let expiryStart = cal.startOfDay(for: expiry)
        // Skip only cards that have already expired before today
        guard expiryStart >= todayStart else { return nil }

        let settings = await center.notificationSettings()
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
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func cancelReminder(for cardID: UUID) {
        UNUserNotificationCenter.current()
            .removePendingNotificationRequests(withIdentifiers: [notificationID(for: cardID)])
    }

    private func notificationID(for cardID: UUID) -> String {
        "simdeck.renewal.\(cardID.uuidString)"
    }
}
