import Foundation

/// The row about the system's permission. It appears only when somebody wants
/// notices and can't get them.
enum NotificationPermissionNotice: Equatable, Sendable {
    case ask(isAsking: Bool), failed, off

    static func make(wantsNotices: Bool, isKnown: Bool, authorization: NotificationAuthorizationPresentation,
                     isRequesting: Bool, requestFailed: Bool) -> Self? {
        guard wantsNotices, isKnown else { return nil }
        switch authorization {
        case .authorized: return nil
        case .denied: return .off
        case .notAsked: return requestFailed && !isRequesting ? .failed : .ask(isAsking: isRequesting)
        }
    }
}
