// TransferNotifier.swift - Sends the "transfer finished" notification.
import Foundation
import UserNotifications
import BitMatchEngine
#if os(macOS)
import AppKit
#else
import UIKit
#endif

@MainActor
enum TransferSummaryPasteboard {
    #if os(macOS)
    static func copy(_ text: String, to pasteboard: NSPasteboard = .general) -> Bool {
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
    }
    #else
    static func copy(_ text: String) -> Bool {
        UIPasteboard.general.string = text
        return true
    }
    #endif
}

@MainActor
protocol NotificationAuthorizationClient {
    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool
    func authorizationStatus() async -> UNAuthorizationStatus
}

@MainActor
final class SystemNotificationAuthorizationClient: NotificationAuthorizationClient {
    private let center = UNUserNotificationCenter.current()

    func requestAuthorization(options: UNAuthorizationOptions) async throws -> Bool {
        try await center.requestAuthorization(options: options)
    }

    func authorizationStatus() async -> UNAuthorizationStatus {
        await center.notificationSettings().authorizationStatus
    }
}

/// What a notice in Notification Center speaks about.
struct NoticeSubject: Sendable {
    let cards: [UUID]
    let saysSafeToErase: Bool
}

/// What is in Notification Center. Tests use a list instead.
@MainActor
protocol NoticeCenter {
    func add(_ request: UNNotificationRequest) async throws
    func delivered() async -> [(name: String, subject: NoticeSubject)]
    func remove(_ names: [String])
}

@MainActor
final class SystemNoticeCenter: NoticeCenter {
    private let center = UNUserNotificationCenter.current()

    func add(_ request: UNNotificationRequest) async throws {
        try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
            center.add(request) { @Sendable error in
                if let error { done.resume(throwing: error) } else { done.resume() }
            }
        }
    }

    func delivered() async -> [(name: String, subject: NoticeSubject)] {
        await withCheckedContinuation { done in
            center.getDeliveredNotifications { @Sendable notices in
                done.resume(returning: notices.map {
                    (name: $0.request.identifier, subject: TransferNotifier.subject(of: $0.request.content))
                })
            }
        }
    }

    func remove(_ names: [String]) {
        center.removePendingNotificationRequests(withIdentifiers: names)
        center.removeDeliveredNotifications(withIdentifiers: names)
    }
}

/// Applies the saved notification choices and never posts while BitMatch is
/// in front: the screen already shows the verdict.
@MainActor
final class TransferNotifier: ObservableObject {
    private let settings: GeneralSettings
    private let authorizationClient: any NotificationAuthorizationClient
    @Published private(set) var authorization = NotificationAuthorizationPresentation.notAsked
    /// False until the system has answered once. Until then "not asked" is
    /// only a starting value, and Settings says nothing about it.
    @Published private(set) var authorizationIsKnown = false
    @Published private(set) var isRequestingAuthorization = false
    @Published private(set) var authorizationRequestFailed = false

    init(
        settings: GeneralSettings,
        authorizationClient: any NotificationAuthorizationClient = SystemNotificationAuthorizationClient()
    ) {
        self.settings = settings
        self.authorizationClient = authorizationClient
    }

    /// Compatibility for the finish screen while its redesign lands: this
    /// controls finish notifications only.
    var isEnabled: Bool { settings.notifyWhenTransferOrQueueFinishes }

    /// The only authorization request in the app. Callers invoke it from an
    /// explicit Enable Notifications action, never during launch or Start.
    @discardableResult
    func enable() async -> Bool {
        guard !isRequestingAuthorization else { return false }
        isRequestingAuthorization = true
        authorizationRequestFailed = false
        defer { isRequestingAuthorization = false }
        do {
            let granted = try await authorizationClient
                .requestAuthorization(options: [.alert, .sound, .badge])
            await refreshAuthorizationStatus()
            // Some system failures return false without changing permission.
            authorizationRequestFailed = !granted && authorization == .notAsked
            return granted
        } catch is CancellationError {
            return false
        } catch {
            await refreshAuthorizationStatus()
            authorizationRequestFailed = authorization == .notAsked
            let failure = error as NSError
            SharedLogger.warning(
                "Notification permission request failed (\(failure.domain), code \(failure.code))",
                category: .transfer
            )
            return false
        }
    }

    func disable() {
        settings.notifyWhenTransferOrQueueFinishes = false
    }

    func refreshAuthorizationStatus() async {
        authorization = NotificationAuthorizationPresentation.make(
            status: await authorizationClient.authorizationStatus()
        )
        if authorization != .notAsked { authorizationRequestFailed = false }
        if !authorizationIsKnown { authorizationIsKnown = true }
    }

    /// Tests replace both.
    var center: any NoticeCenter = SystemNoticeCenter()
    var appIsInFront: @MainActor () -> Bool = { TransferNotifier.appIsInFront }
    /// Sending and taking back happen in the order they were asked for.
    private var lastWork: Task<Void, Never>?
    /// The notices sent since launch, by name. The system can list a notice
    /// late, and a queue's notice has only one card in its name.
    private var sent: [String: NoticeSubject] = [:]

    /// Tests set this to see each notice instead of sending it.
    var interceptNotice: ((TransferFinishNotice) -> Void)?

    func post(_ notice: TransferFinishNotice) {
        if let interceptNotice {
            interceptNotice(notice)
            return
        }
        guard TransferNotificationPolicy.shouldPost(
            kind: notice.kind,
            appIsInFront: appIsInFront(),
            notifyAttention: settings.notifyWhenCardNeedsAttention,
            notifyFinish: settings.notifyWhenTransferOrQueueFinishes,
            notifyEachQueuedCard: settings.notifyForEachCardInQueue
        ) else { return }
        let request = UNNotificationRequest(identifier: notice.name, content: Self.content(for: notice), trigger: nil)
        inOrder { [self, center] in
            do {
                try await center.add(request)
                if !notice.cards.isEmpty { sent[request.identifier] = Self.subject(of: request.content) }
            } catch {
                SharedLogger.warning("Could not post the finish notification: \(error.localizedDescription)", category: .transfer)
            }
        }
    }

    /// Tests set this to see which cards lose their notice.
    var interceptWithdrawal: ((Set<UUID>) -> Void)?

    /// Takes every notice that calls one of these cards safe to erase out of
    /// Notification Center. A notice that only says to keep a card stays.
    @discardableResult
    func withdrawSafeNotices(for cards: Set<UUID>) -> Task<Void, Never> {
        if let interceptWithdrawal {
            if !cards.isEmpty { interceptWithdrawal(cards) }
            return Task {}
        }
        return inOrder { [self, center] in
            var notices = Dictionary(await center.delivered().map { ($0.name, $0.subject) }, uniquingKeysWith: { $1 })
            // The list can still show the notice that a newer one replaced.
            notices.merge(sent) { $1 }
            let names = notices.filter {
                $0.value.saysSafeToErase && !cards.isDisjoint(with: $0.value.cards)
            }.map(\.key)
            guard !names.isEmpty else { return }
            for name in names { sent[name] = nil }
            center.remove(names)
        }
    }

    @discardableResult
    private func inOrder(_ work: @escaping @MainActor () async -> Void) -> Task<Void, Never> {
        let previous = lastWork
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        lastWork = task
        return task
    }

    private nonisolated static let cardsKey = "cards"

    private nonisolated static let safeKey = "saysSafeToErase"

    /// A notice that names cards but has no mark may say "safe to erase", so
    /// it counts as if it did: a lost warning still stands in History, but a
    /// wrong "safe to erase" can cost the footage. Version 0.3.3 and earlier
    /// named no cards, so their notices are never taken back.
    nonisolated static func subject(of content: UNNotificationContent) -> NoticeSubject {
        NoticeSubject(cards: (content.userInfo[cardsKey] as? [String] ?? []).compactMap(UUID.init(uuidString:)),
                      saysSafeToErase: content.userInfo[safeKey] as? Bool ?? true)
    }

    /// Uses the system's notification sound. The person turns it off in the
    /// system's notification settings, not here.
    static func content(for notice: TransferFinishNotice) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        if !notice.cards.isEmpty {
            content.userInfo = [cardsKey: notice.cards.map(\.uuidString), safeKey: notice.saysSafeToErase]
        }
        return content
    }

    #if os(macOS)
    /// The window that shows the verdict, set by the app delegate.
    static weak var mainWindow: NSWindow?

    static var appIsInFront: Bool {
        isInFront(appIsActive: NSApp?.isActive ?? false, window: mainWindow)
    }

    /// The Mac app stays active after its window is closed or minimized, and
    /// then nothing on screen shows the verdict.
    static func isInFront(appIsActive: Bool, window: NSWindow?) -> Bool {
        guard appIsActive, let window else { return false }
        return window.isVisible && !window.isMiniaturized
    }
    #else
    static var appIsInFront: Bool {
        UIApplication.shared.applicationState == .active
    }
    #endif
}
