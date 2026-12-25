import Foundation
import UserNotifications

final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler(Self.optionsWhileActive)
    }

    /// The Mac asks this for an active app even when its window is closed or
    /// minimized. `TransferNotifier` has already held back every notice the
    /// window shows, so one that gets here must be seen.
    static var optionsWhileActive: UNNotificationPresentationOptions {
        #if os(macOS)
        return [.banner, .list, .sound]
        #else
        return []
        #endif
    }
}
