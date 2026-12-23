import Foundation
import Testing
import UserNotifications
@testable import BitMatch

@MainActor
struct TransferNotifierContentTests {
    /// Whether a notice makes a sound is the system's setting, not ours.
    @Test(arguments: [TransferNotificationKind.standaloneFinish, .queuedCardSuccess, .attention, .queueFinished])
    func noticesUseTheSystemSound(kind: TransferNotificationKind) {
        let content = TransferNotifier.content(for: .init(title: "A001", body: "Done", kind: kind))
        #expect(content.title == "A001")
        #expect(content.body == "Done")
        #expect(content.sound == .default)
    }
}
