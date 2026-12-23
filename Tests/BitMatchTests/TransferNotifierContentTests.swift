import Foundation
import Testing
import UserNotifications
@testable import BitMatch

@MainActor
struct TransferNotifierContentTests {
    /// The Sounds setting is off by default, so a Mac notice brings none.
    @Test(arguments: [TransferNotificationKind.standaloneFinish, .queuedCardSuccess, .attention, .queueFinished])
    func macNoticesAreSilent(kind: TransferNotificationKind) {
        let content = TransferNotifier.content(for: .init(title: "A001", body: "Done", kind: kind))
        #expect(content.title == "A001")
        #expect(content.body == "Done")
        #expect(content.sound == nil)
    }
}
