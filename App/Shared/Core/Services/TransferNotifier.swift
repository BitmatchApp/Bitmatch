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

/// Applies the saved notification choices and never posts while BitMatch is
/// in front: the screen already shows the verdict.
@MainActor
final class TransferNotifier: ObservableObject {
    private let settings: GeneralSettings
    private let authorizationClient: any NotificationAuthorizationClient
    @Published private(set) var authorization = NotificationAuthorizationPresentation.notAsked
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
    }

    /// Tests set this to see each notice instead of sending it.
    var interceptNotice: ((TransferFinishNotice) -> Void)?

    /// `safeCards` are the transfers this notice calls safe to erase. Leave it
    /// empty for anything that also warns.
    func post(_ notice: TransferFinishNotice, safeCards: Set<UUID> = []) {
        if let interceptNotice {
            interceptNotice(notice)
            return
        }
        guard TransferNotificationPolicy.shouldPost(
            kind: notice.kind,
            appIsInFront: Self.appIsInFront,
            notifyAttention: settings.notifyWhenCardNeedsAttention,
            notifyFinish: settings.notifyWhenTransferOrQueueFinishes,
            notifyEachQueuedCard: settings.notifyForEachCardInQueue
        ) else { return }
        let content = Self.content(for: notice, safeCards: safeCards)
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                SharedLogger.warning("Could not post the finish notification: \(error.localizedDescription)", category: .transfer)
            }
        }
    }

    /// Uses the system's notification sound. The person turns it off in the
    /// system's notification settings, not here.
    static func content(for notice: TransferFinishNotice, safeCards: Set<UUID> = []) -> UNMutableNotificationContent {
        let content = UNMutableNotificationContent()
        content.title = notice.title
        content.body = notice.body
        content.sound = .default
        // Saved with the notice, which outlives the app.
        if !safeCards.isEmpty { content.userInfo = [safeCardsKey: safeCards.map(\.uuidString)] }
        return content
    }

    private nonisolated static let safeCardsKey = "safeCards"

    nonisolated static func callsSafe(_ content: UNNotificationContent, anyOf cards: Set<UUID>) -> Bool {
        let named = content.userInfo[safeCardsKey] as? [String] ?? []
        return named.contains { UUID(uuidString: $0).map(cards.contains) == true }
    }

    /// Tests set this to see which transfers lose their notice.
    var interceptWithdrawal: ((Set<UUID>) -> Void)?

    /// Takes "safe to erase" for these transfers out of Notification Center.
    /// Warnings stay.
    func withdrawSafeNotices(for cards: Set<UUID>) {
        guard !cards.isEmpty else { return }
        if let interceptWithdrawal {
            interceptWithdrawal(cards)
            return
        }
        Self.removeDelivered(cards)
    }

    /// The system answers on its own queue.
    private nonisolated static func removeDelivered(_ cards: Set<UUID>) {
        UNUserNotificationCenter.current().getDeliveredNotifications { @Sendable delivered in
            let outdated = delivered.map(\.request).filter { TransferNotifier.callsSafe($0.content, anyOf: cards) }.map(\.identifier)
            guard !outdated.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: outdated)
        }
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
    private static var appIsInFront: Bool {
        UIApplication.shared.applicationState == .active
    }
    #endif
}
