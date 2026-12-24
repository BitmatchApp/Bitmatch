import Foundation
import UserNotifications
@testable import BitMatch

/// Notification Center as a list. Like the real one, a notice with the same
/// name takes the place of the older one.
@MainActor
final class ListedNotices: NoticeCenter {
    private var shown: [UNNotificationRequest] = []
    /// False when the system does not list what it was just given.
    var listsNotices = true
    var names: [String] { shown.map(\.identifier) }
    var titles: [String] { shown.map(\.content.title) }

    func add(_ request: UNNotificationRequest) async throws {
        shown.removeAll { $0.identifier == request.identifier }
        shown.append(request)
    }

    func delivered() async -> [(name: String, subject: NoticeSubject)] {
        // The real one answers later, so an order that only holds by luck shows.
        try? await Task.sleep(for: .milliseconds(20))
        guard listsNotices else { return [] }
        return shown.map { (name: $0.identifier, subject: TransferNotifier.subject(of: $0.content)) }
    }

    func remove(_ names: [String]) { shown.removeAll { names.contains($0.identifier) } }
}
