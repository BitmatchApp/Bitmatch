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

    /// Plant: in `content(for:safeCards:)`, leave out `userInfo`.
    @Test func onlyANoticeThatCallsTheCardSafeIsTakenBack() {
        let card = UUID(), other = UUID()
        let safe = TransferNotifier.content(
            for: .init(title: "A001 is safe to erase", body: "", kind: .standaloneFinish), safeCards: [card])
        let warning = TransferNotifier.content(for: .init(title: "A001: keep the card", body: "", kind: .attention))
        #expect(TransferNotifier.callsSafe(safe, anyOf: [card, other]))
        #expect(!TransferNotifier.callsSafe(safe, anyOf: [other]))
        #expect(!TransferNotifier.callsSafe(warning, anyOf: [card, other]))
    }
}
