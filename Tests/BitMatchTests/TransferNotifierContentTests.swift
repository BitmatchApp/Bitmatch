import AppKit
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

    private final class FakeWindow: NSWindow {
        var visible = true
        var minimized = false
        override var isVisible: Bool { visible }
        override var isMiniaturized: Bool { minimized }
    }

    /// Plant: return `appIsActive` alone from `TransferNotifier.isInFront`.
    @Test func aClosedOrMinimizedWindowDoesNotHoldNoticesBack() {
        let window = FakeWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        #expect(TransferNotifier.isInFront(appIsActive: true, window: window))
        #expect(!TransferNotifier.isInFront(appIsActive: false, window: window))

        window.visible = false
        #expect(!TransferNotifier.isInFront(appIsActive: true, window: window))
        window.visible = true
        window.minimized = true
        #expect(!TransferNotifier.isInFront(appIsActive: true, window: window))
        #expect(!TransferNotifier.isInFront(appIsActive: true, window: nil))
    }

    /// Plant: delete the `mainWindow` line in `registerContentWindow`.
    @Test func theMainWindowDecidesWhetherNoticesAreHeldBack() {
        let previous = TransferNotifier.mainWindow
        defer { TransferNotifier.mainWindow = previous }
        let window = FakeWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        AppDelegate().registerContentWindow(window)
        #expect(TransferNotifier.mainWindow === window)
    }

    /// Plant: return `[]` from `optionsWhileActive`. That `willPresent` passes
    /// the options on needs a check by hand: a test cannot make its notification.
    @Test func aPostedNoticeIsShownWhileTheAppIsActive() {
        #expect(NotificationDelegate.optionsWhileActive == [.banner, .list, .sound])
    }

    /// Saved with the notice, which outlives the app.
    /// Plant: in `content(for:)`, leave out `userInfo`.
    @Test func aNoticeNamesItsCardsAndWhetherItCallsThemSafe() {
        let card = UUID()
        for safe in [true, false] {
            let subject = TransferNotifier.subject(of: TransferNotifier.content(
                for: .init(title: "A001", body: "", kind: .standaloneFinish, cards: [card], saysSafeToErase: safe)))
            #expect(subject.cards == [card])
            #expect(subject.saysSafeToErase == safe)
        }
    }
}
