import Foundation
import Testing
import UserNotifications
import BitMatchEngine
@testable import BitMatch

/// A notice that says "safe to erase" goes when that stops being true.
@MainActor
struct NoticeWithdrawalTests {
    private func withNotifier(_ body: (TransferNotifier, ListedNotices) async -> Void) async throws {
        let suite = "BitMatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = ListedNotices()
        let notifier = TransferNotifier(settings: GeneralSettings(defaults: defaults))
        notifier.center = center
        notifier.appIsInFront = { false }
        await body(notifier, center)
    }

    private func safe(_ title: String, _ id: UUID) -> TransferFinishNotice {
        .init(title: "\(title) is safe to erase", body: "", kind: .standaloneFinish, cards: [id], saysSafeToErase: true)
    }

    private func keep(_ title: String, _ id: UUID) -> TransferFinishNotice {
        .init(title: "\(title): keep the card", body: "", kind: .attention, cards: [id])
    }

    /// Clearing a card must not take a warning about it away.
    /// Plant: in `withdraw`, ignore `onlySafeClaims`.
    @Test(arguments: [true, false])
    func onlyNoticesThatSaySafeGoWhenAskedFor(listed: Bool) async throws {
        try await withNotifier { notifier, center in
            let a1 = UUID(), a2 = UUID(), b1 = UUID(), b2 = UUID()
            center.listsNotices = listed
            notifier.post(safe("A001", a1))
            notifier.post(keep("A002", a2))
            notifier.post(.queueFinished(title: "Mixed", tally: "", cards: [a1, a2], saysSafeToErase: true))
            notifier.post(.queueFinished(title: "Problems", tally: "", cards: [a2, b1], saysSafeToErase: false))
            // The warning took the place of this card's "safe to erase".
            notifier.post(safe("B002", b2))
            notifier.post(keep("B002", b2))
            await notifier.withdraw(cards: [a1, a2, b1, b2], onlySafeClaims: true).value
            #expect(Set(center.titles) == ["A002: keep the card", "Problems: ", "B002: keep the card"])
            await notifier.withdraw(cards: [a2, b2]).value
            #expect(center.titles.isEmpty)
        }
    }

    /// Notices outlive the app. One that names its cards without the mark
    /// may say "safe to erase"; one from 0.3.3 names no cards.
    /// Plant: in `subject(of:)`, take a missing mark for false.
    @Test func aNoticeWithoutTheMarkCountsAsSafe() async throws {
        try await withNotifier { notifier, center in
            let id = UUID()
            let older: [(String, [AnyHashable: Any])] = [("unmarked", ["cards": [id.uuidString]]), ("0.3.3", [:])]
            for (name, info) in older {
                let content = UNMutableNotificationContent()
                content.title = name
                content.userInfo = info
                try? await center.add(UNNotificationRequest(identifier: name, content: content, trigger: nil))
            }
            await notifier.withdraw(cards: [id], onlySafeClaims: true).value
            #expect(center.titles == ["0.3.3"])
        }
    }

    /// Plant: remove only the notice named after the card.
    @Test func everyNoticeAboutTheCardGoesAndTheOthersStay() async throws {
        try await withNotifier { notifier, center in
            let a1 = UUID(), a2 = UUID(), b1 = UUID()
            notifier.post(safe("A001", a1))
            notifier.post(.queueFinished(title: "Queue", tally: "2 safe to erase", cards: [a2, a1], saysSafeToErase: true))
            notifier.post(safe("B001", b1))
            await notifier.withdraw(cards: []).value
            #expect(center.names.count == 3)
            await notifier.withdraw(cards: [a1]).value
            #expect(center.titles == ["B001 is safe to erase"])
        }
    }

    /// A queue's notice is named after its first card only.
    /// Plant: in `withdraw`, use only what `delivered` lists.
    @Test func aNoticeTheSystemDoesNotListYetGoesToo() async throws {
        try await withNotifier { notifier, center in
            let a1 = UUID(), a2 = UUID(), b1 = UUID()
            center.listsNotices = false
            notifier.post(.queueFinished(title: "Queue", tally: "2 safe to erase", cards: [a1, a2], saysSafeToErase: true))
            notifier.post(safe("B001", b1))
            await notifier.withdraw(cards: [a2]).value
            #expect(center.titles == ["B001 is safe to erase"])
        }
    }

    /// Plant: name every notice with a new UUID.
    @Test func aNewerNoticeReplacesTheOlderOne() async throws {
        try await withNotifier { notifier, center in
            let id = UUID()
            notifier.post(safe("A001", id))
            notifier.post(.init(title: "A001: keep the card", body: "", kind: .attention, cards: [id]))
            notifier.post(.queuePausedInBackground)
            notifier.post(.queuePausedInBackground)
            await notifier.withdraw(cards: []).value
            #expect(center.titles.filter { $0.hasPrefix("A001") } == ["A001: keep the card"])
            #expect(center.names.count == 3)
        }
    }

    /// The warning that follows a withdrawn claim must not go with it.
    /// Plant: in `post`, don't wait for what was asked for earlier.
    @Test func aWarningSentRightAfterwardsStays() async throws {
        try await withNotifier { notifier, center in
            let id = UUID()
            notifier.post(safe("A001", id))
            let taken = notifier.withdraw(cards: [id])
            notifier.post(.init(title: "A001: keep the card", body: "", kind: .attention, cards: [id]))
            await taken.value
            await notifier.withdraw(cards: []).value
            #expect(center.titles == ["A001: keep the card"])
        }
    }
}
