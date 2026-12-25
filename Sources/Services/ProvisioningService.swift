import Foundation
import UserNotifications

enum RenewalUrgency: Equatable, Sendable {
    case healthy
    case warning   // <= 48 hours
    case urgent    // <= 12 hours
    case expired
}

struct ProvisioningInfo: Equatable, Sendable {
    let creationDate: Date?
    let expirationDate: Date
    let teamName: String?

    var remainingInterval: TimeInterval {
        expirationDate.timeIntervalSinceNow
    }

    var totalDuration: TimeInterval {
        guard let creationDate else { return 7 * 86_400 }
        return max(3600, expirationDate.timeIntervalSince(creationDate))
    }

    var remainingFraction: Double {
        let rem = max(0, remainingInterval)
        return min(1, max(0, rem / totalDuration))
    }

    var urgency: RenewalUrgency {
        let rem = remainingInterval
        if rem <= 0 { return .expired }
        if rem <= 12 * 3600 { return .urgent }
        if rem <= 48 * 3600 { return .warning }
        return .healthy
    }

    var shouldShowBanner: Bool {
        urgency == .warning || urgency == .urgent || urgency == .expired
    }

    var compactRemainingText: String {
        let rem = remainingInterval
        if rem <= 0 { return "Hết hạn" }
        let totalMinutes = Int(rem / 60)
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        if days >= 2 {
            return "Còn \(days) ngày"
        }
        if days == 1 {
            return hours > 0 ? "Còn 1 ngày \(hours)g" : "Còn 1 ngày"
        }
        if hours >= 1 {
            return minutes > 0 ? "Còn \(hours)g \(minutes)p" : "Còn \(hours) giờ"
        }
        return "Còn \(max(1, minutes)) phút"
    }

    var detailedRemainingText: String {
        let rem = remainingInterval
        if rem <= 0 { return "Đã hết hạn" }
        let totalMinutes = Int(rem / 60)
        let days = totalMinutes / (24 * 60)
        let hours = (totalMinutes % (24 * 60)) / 60
        let minutes = totalMinutes % 60

        if days >= 1 {
            return hours > 0 ? "\(days) ngày \(hours) giờ" : "\(days) ngày"
        }
        if hours >= 1 {
            return minutes > 0 ? "\(hours) giờ \(minutes) phút" : "\(hours) giờ"
        }
        return "\(max(1, minutes)) phút"
    }
}

enum ProvisioningService {
    private static let reminder24hId = "com.may.renewal.24h"
    private static let reminder6hId = "com.may.renewal.6h"

    /// Reads exact ExpirationDate & CreationDate from the app bundle's embedded.mobileprovision.
    static func readEmbeddedProfile() -> ProvisioningInfo? {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url) else {
            return nil
        }

        let startMarker = Data("<plist".utf8)
        let endMarker = Data("</plist>".utf8)
        guard let startRange = data.range(of: startMarker),
              let endRange = data.range(of: endMarker, in: startRange.lowerBound..<data.endIndex) else {
            return nil
        }

        let plistData = data[startRange.lowerBound..<endRange.upperBound]
        guard let raw = try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil),
              let dict = raw as? [String: Any],
              let expiration = dict["ExpirationDate"] as? Date else {
            return nil
        }

        let creation = dict["CreationDate"] as? Date
        let teamName = dict["TeamName"] as? String
        return ProvisioningInfo(creationDate: creation, expirationDate: expiration, teamName: teamName)
    }

    static func notificationAuthorizationStatus() async -> UNAuthorizationStatus {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        return settings.authorizationStatus
    }

    static func requestAndScheduleReminders(for info: ProvisioningInfo) async -> Bool {
        let center = UNUserNotificationCenter.current()
        let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .badge])) ?? false
        guard granted else { return false }
        await scheduleRemindersIfAuthorized(for: info)
        return true
    }

    static func scheduleRemindersIfAuthorized(for info: ProvisioningInfo) async {
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        guard settings.authorizationStatus == .authorized || settings.authorizationStatus == .provisional else {
            return
        }

        cancelReminders()

        let now = Date()
        let reminders: [(id: String, lead: TimeInterval, title: String, body: String)] = [
            (
                reminder24hId,
                24 * 3600,
                "Gia hạn Mây",
                "Ứng dụng còn 1 ngày hết hạn. Bật PC chung Wi-Fi để Sideloadly tự gia hạn."
            ),
            (
                reminder6hId,
                6 * 3600,
                "Mây sắp hết hạn",
                "Chỉ còn 6 giờ nữa. Bật PC chung Wi-Fi hoặc mở Sideloadly để gia hạn ngay."
            )
        ]

        for item in reminders {
            let fireDate = info.expirationDate.addingTimeInterval(-item.lead)
            guard fireDate.timeIntervalSince(now) > 60 else { continue }

            let content = UNMutableNotificationContent()
            content.title = item.title
            content.body = item.body
            content.sound = .default

            let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
            let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
            let request = UNNotificationRequest(identifier: item.id, content: content, trigger: trigger)
            try? await center.add(request)
        }
    }

    static func cancelReminders() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(
            withIdentifiers: [reminder24hId, reminder6hId]
        )
    }
}
