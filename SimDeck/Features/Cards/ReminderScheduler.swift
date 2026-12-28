import Foundation
import UserNotifications

@MainActor
final class ReminderScheduler {
    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current()
                .requestAuthorization(options: [.alert, .sound, .badge])
        } catch {
            return false
        }
    }

    func scheduleReminder(for card: SimCardRecord) async {
        let center = UNUserNotificationCenter.current()
        let identifier = notificationID(for: card.id)
        center.removePendingNotificationRequests(withIdentifiers: [identifier])

        guard card.autoRenewReminderEnabled, let expiry = card.expiryDate else { return }

        let settings = await center.notificationSettings()
        let granted: Bool
        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            granted = true
        case .notDetermined:
            granted = await requestAuthorization()
        default:
            granted = false
        }
        guard granted else { return }

        guard let rawFireDay = Calendar.current.date(
            byAdding: .day,
            value: -max(0, card.reminderLeadDays),
            to: expiry
        ) else {
            return
        }

        var components = Calendar.current.dateComponents([.year, .month, .day], from: rawFireDay)
        components.hour = 9
        components.minute = 0
        components.second = 0

        guard let scheduledDate = Calendar.current.date(from: components), scheduledDate > Date() else {
            return
        }

        let content = UNMutableNotificationContent()
        content.title = "SIM 保号提醒：\(card.nickname)"
        content.body = "\(card.carrier) 将于 \(card.reminderLeadDays) 天后到期，请及时检查余额或保号。"
        content.sound = .default

        let trigger = UNCalendarNotificationTrigger(dateMatching: components, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
        do {
            try await center.add(request)
        } catch {
            print("[ReminderScheduler] Failed to schedule reminder for \(card.id): \(error.localizedDescription)")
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
