import Foundation
import Observation
import UserNotifications

public struct SigningCountdownSnapshot: Sendable, Equatable {
    public let installedAt: Date
    public let lastRefreshedAt: Date
    public let expiresAt: Date
    public let remainingSeconds: TimeInterval
    public let daysRemaining: Int
    public let hoursRemaining: Int
    /// 1.0 = freshly signed (7 days left), 0.0 = expired.
    public let progressFraction: Double
    public let isUrgent: Bool
    public let isExpired: Bool

    public static func compute(
        installedAt: Date,
        lastRefreshedAt: Date,
        now: Date = Date()
    ) -> SigningCountdownSnapshot {
        let sevenDays: TimeInterval = 7.0 * 86_400.0
        let expiresAt = lastRefreshedAt.addingTimeInterval(sevenDays)
        let remaining = max(0.0, expiresAt.timeIntervalSince(now))
        let totalHours = Int(ceil(remaining / 3600.0))
        let days = totalHours / 24
        let hours = totalHours % 24
        let fraction = max(0.0, min(1.0, remaining / sevenDays))
        return SigningCountdownSnapshot(
            installedAt: installedAt,
            lastRefreshedAt: lastRefreshedAt,
            expiresAt: expiresAt,
            remainingSeconds: remaining,
            daysRemaining: days,
            hoursRemaining: hours,
            progressFraction: fraction,
            isUrgent: remaining <= (48.0 * 3600.0),
            isExpired: remaining <= 0.0
        )
    }
}

/// Manages the 7-day SideStore / LiveContainer signing countdown persisted in
/// `market_candles.sqlite` (`app_meta`) and schedules Day 5 (48h left) and
/// Day 6 (24h left) local notifications via `UNUserNotificationCenter` ONLY when
/// running outside LiveContainer inside a valid `.app` bundle.
@MainActor
@Observable
public final class SigningReminderScheduler {
    public static let day5NotificationID = "kairos.signing.reminder.day5"
    public static let day6NotificationID = "kairos.signing.reminder.day6"

    private let marketDataStore: MarketDataStore

    public private(set) var snapshot: SigningCountdownSnapshot
    public private(set) var notificationAuthStatus: UNAuthorizationStatus = .notDetermined
    public private(set) var lastScheduleError: String?
    public private(set) var isUsingInAppReminderFallback: Bool = false
    public private(set) var inAppReminderStatusMessage: String?

    public init(marketDataStore: MarketDataStore) {
        self.marketDataStore = marketDataStore
        let now = Date()
        self.snapshot = SigningCountdownSnapshot.compute(installedAt: now, lastRefreshedAt: now, now: now)
        if !Self.canUseSystemNotificationCenter() {
            self.isUsingInAppReminderFallback = true
            self.inAppReminderStatusMessage = "In-app signing reminders active (LiveContainer mode)"
        }
    }

    /// Guards every `UNUserNotificationCenter.current()` access so unsigned LiveContainer /
    /// xctest host runs never crash trying to access system notification proxies.
    public static func canUseSystemNotificationCenter() -> Bool {
        guard NSClassFromString("UNUserNotificationCenter") != nil else { return false }
        guard Bundle.main.bundleURL.pathExtension == "app" else { return false }
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return false }
        if ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil { return false }
        if Bundle.main.bundlePath.contains("/LiveContainer/") { return false }
        if NSHomeDirectory().contains("/LiveContainer/") { return false }
        return true
    }

    /// Loads or initializes persisted install/refresh timestamps from `market_candles.sqlite`
    /// and ensures Day 5 & Day 6 notifications are scheduled when authorized and supported.
    public func bootstrap() async {
        let now = Date()
        do {
            let installedEpoch: TimeInterval
            if let rawInstalled = try await marketDataStore.getMeta(.signingInstalledAt),
               let parsed = TimeInterval(rawInstalled), parsed > 0
            {
                installedEpoch = parsed
            } else {
                installedEpoch = now.timeIntervalSince1970
                try await marketDataStore.setMeta(.signingInstalledAt, value: String(installedEpoch))
            }

            let refreshedEpoch: TimeInterval
            if let rawRefreshed = try await marketDataStore.getMeta(.signingLastRefreshedAt),
               let parsed = TimeInterval(rawRefreshed), parsed > 0
            {
                refreshedEpoch = parsed
            } else {
                refreshedEpoch = installedEpoch
                try await marketDataStore.setMeta(.signingLastRefreshedAt, value: String(refreshedEpoch))
            }

            let installedDate = Date(timeIntervalSince1970: installedEpoch)
            let refreshedDate = Date(timeIntervalSince1970: refreshedEpoch)
            self.snapshot = SigningCountdownSnapshot.compute(
                installedAt: installedDate,
                lastRefreshedAt: refreshedDate,
                now: now
            )

            guard Self.canUseSystemNotificationCenter() else {
                self.isUsingInAppReminderFallback = true
                self.inAppReminderStatusMessage = "In-app signing reminders active (LiveContainer mode)"
                return
            }

            self.isUsingInAppReminderFallback = false
            await refreshNotificationAuthorizationStatus()
            if notificationAuthStatus == .authorized || notificationAuthStatus == .provisional {
                await scheduleDay5AndDay6Reminders(refreshedAt: refreshedDate)
            }
        } catch {
            self.lastScheduleError = error.localizedDescription
        }
    }

    /// Recomputes countdown display without mutating SQLite.
    public func refreshCountdown(now: Date = Date()) {
        self.snapshot = SigningCountdownSnapshot.compute(
            installedAt: snapshot.installedAt,
            lastRefreshedAt: snapshot.lastRefreshedAt,
            now: now
        )
    }

    /// Records a user-confirmed SideStore/LiveContainer signing refresh today and
    /// reschedules the Day 5 (48h left) and Day 6 (24h left) local notifications when supported.
    public func markRefreshedToday() async {
        let now = Date()
        do {
            try await marketDataStore.setMeta(
                .signingLastRefreshedAt,
                value: String(now.timeIntervalSince1970)
            )
            self.snapshot = SigningCountdownSnapshot.compute(
                installedAt: snapshot.installedAt,
                lastRefreshedAt: now,
                now: now
            )
            if Self.canUseSystemNotificationCenter() {
                self.isUsingInAppReminderFallback = false
                let granted = await requestNotificationPermissionIfNeeded()
                if granted {
                    await scheduleDay5AndDay6Reminders(refreshedAt: now)
                }
            } else {
                self.isUsingInAppReminderFallback = true
                self.inAppReminderStatusMessage = "Refresh saved — in-app 7-day countdown active"
            }
            self.lastScheduleError = nil
        } catch {
            self.lastScheduleError = error.localizedDescription
        }
    }

    public func requestNotificationPermissionIfNeeded() async -> Bool {
        guard Self.canUseSystemNotificationCenter() else {
            self.isUsingInAppReminderFallback = true
            self.inAppReminderStatusMessage = "In-app signing reminders active (LiveContainer mode)"
            return false
        }
        let center = UNUserNotificationCenter.current()
        let settings = await center.notificationSettings()
        self.notificationAuthStatus = settings.authorizationStatus

        switch settings.authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
                await refreshNotificationAuthorizationStatus()
                return granted
            } catch {
                self.lastScheduleError = error.localizedDescription
                return false
            }
        case .denied:
            return false
        @unknown default:
            return false
        }
    }

    public func refreshNotificationAuthorizationStatus() async {
        guard Self.canUseSystemNotificationCenter() else {
            self.isUsingInAppReminderFallback = true
            self.notificationAuthStatus = .notDetermined
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        self.notificationAuthStatus = settings.authorizationStatus
    }

    private func scheduleDay5AndDay6Reminders(refreshedAt: Date) async {
        guard Self.canUseSystemNotificationCenter() else {
            self.isUsingInAppReminderFallback = true
            return
        }
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [
            Self.day5NotificationID,
            Self.day6NotificationID,
        ])

        let now = Date()
        let day5FireDate = refreshedAt.addingTimeInterval(5.0 * 86_400.0)
        let day6FireDate = refreshedAt.addingTimeInterval(6.0 * 86_400.0)

        let reminders: [(id: String, fireDate: Date, title: String, body: String)] = [
            (
                Self.day5NotificationID,
                day5FireDate,
                "Kairos Signing Expires in 48 Hours",
                "Refresh Kairos in SideStore / LiveContainer within 2 days to keep your local data uninterrupted."
            ),
            (
                Self.day6NotificationID,
                day6FireDate,
                "Kairos Signing Expires in 24 Hours",
                "Final 24h warning: refresh Kairos in SideStore / LiveContainer today to avoid app lockout."
            ),
        ]

        for reminder in reminders {
            let interval = reminder.fireDate.timeIntervalSince(now)
            guard interval > 60 else { continue }

            let content = UNMutableNotificationContent()
            content.title = reminder.title
            content.body = reminder.body
            content.sound = .default

            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: interval, repeats: false)
            let request = UNNotificationRequest(identifier: reminder.id, content: content, trigger: trigger)
            do {
                try await center.add(request)
            } catch {
                self.lastScheduleError = error.localizedDescription
            }
        }
    }
}
