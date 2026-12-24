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

/// What is in Notification Center. Tests use a list instead.
@MainActor
protocol NoticeCenter {
    func add(_ request: UNNotificationRequest) async throws
    func delivered() async -> [(name: String, cards: [UUID])]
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

    func delivered() async -> [(name: String, cards: [UUID])] {
        await withCheckedContinuation { done in
            center.getDeliveredNotifications { @Sendable notices in
                done.resume(returning: notices.map {
                    (name: $0.request.identifier, cards: TransferNotifier.cards(in: $0.request.content))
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
    var appIsInFront: @MainActor () -> Bool = { TransferNotifier.appIsActive }
    /// Sending and taking back happen in the order they were asked for.
    private var lastWork: Task<Void, Never>?
    /// The cards of each notice sent since launch, by its name. The system can
    /// list a notice late, and a queue's notice has only one card in its name.
    private var sent: [String: [UUID]] = [:]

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
            if !notice.cards.isEmpty { sent[request.identifier] = notice.cards }
            do { try await center.add(request) } catch {
                SharedLogger.warning("Could not post the finish notification: \(error.localizedDescription)", category: .transfer)
            }
        }
    }

    /// Takes back every notice that speaks about these cards. Notification
    /// Center must not go on saying "safe to erase" once that has ended.
    @discardableResult
    func withdraw(cards: Set<UUID>) -> Task<Void, Never> {
        inOrder { [self, center] in
            let listed = await center.delivered().filter { !cards.isDisjoint(with: $0.cards) }.map(\.name)
            let known = sent.filter { !cards.isDisjoint(with: $0.value) }.map(\.key)
            let names = Set(listed + known + cards.map(TransferFinishNotice.name(card:)))
            for name in names { sent[name] = nil }
            center.remove(Array(names))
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

    nonisolated static func cards(in content: UNNotificationContent) -> [UUID] {
        (content.userInfo[cardsKey] as? [String] ?? []).compactMap(UUID.init(uuidString:))
    }

    /// Uses the system's notification sound. The person turns it off in the
    /// system's notification settings, not here.
    static func content(for notice: TransferFinishNotice) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        if !notice.cards.isEmpty { content.userInfo = [cardsKey: notice.cards.map(\.uuidString)] }
        return content
    }

    private static var appIsActive: Bool {
        #if os(macOS)
        NSApp?.isActive ?? false
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }
}
