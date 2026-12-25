import AppKit

enum TransferExitGuardPolicy {
    static let title = "Stop this transfer and quit?"
    /// The queue moved on while the first question was open.
    static let againTitle = "BitMatch is still working. Stop and quit?"
    static let message = "Files already copied stay on the backups, but this card isn’t fully verified. Do not erase the card."
    static let keepCopyingTitle = "Keep Copying"
    static let stopTransferTitle = "Stop and Quit"

    static func shouldAsk(
        isOperationInProgress: Bool,
        queueIsRunning: Bool,
        isCopyAndVerifyMode: Bool,
        lastOperationWasCompare: Bool
    ) -> Bool {
        // A queue can be preparing its next card while a prior Compare is
        // still the last recorded operation. It still requires settlement.
        queueIsRunning || (isOperationInProgress
            && isCopyAndVerifyMode
            && !lastOperationWasCompare
        )
    }
}

/// An alert's button holds one key only, and Return already presses the
/// harmless one. This gives it Escape too.
enum AlertEscapeKey {
    /// The button to press for this key, or nil to let the key through.
    @MainActor
    static func button(for keyCode: UInt16, in buttons: [NSButton]) -> NSButton? {
        keyCode == 53 ? buttons.first : nil
    }
}

/// "Cancel this transfer?" from the menu is about one transfer. It closes when
/// that one ends, so it never stands there about a card it cannot cancel.
struct TransferCancelPrompt {
    private(set) var target: UUID?

    mutating func ask(about target: UUID) { self.target = target }
    mutating func close() { target = nil }

    func isShown(running: UUID?) -> Bool { target != nil && target == running }

    mutating func runningChanged(to running: UUID?) {
        if !isShown(running: running) { close() }
    }
}

/// A running transfer belongs to the app, not to the main window's view.
/// Closing that window keeps its SwiftUI tree and the shared coordinator alive;
/// Quit still goes through `TransferExitGuardPolicy` and journal settlement.
enum MacMainWindowClosePolicy {
    enum Action: Equatable { case close, hideAndContinue }

    static func action(transferRequiresSettlement: Bool) -> Action {
        transferRequiresSettlement ? .hideAndContinue : .close
    }
}

/// Pure state transitions for AppKit's asynchronous quit/close contract.
/// The delegate owns the alert and performs the effects this model requests.
struct TransferExitGuardStateMachine {
    enum State: Equatable { case idle, prompting, settling }
    enum Request: Equatable { case allowNow, presentPrompt, keepWaiting }
    enum Action: Equatable { case quit, closeWindow }
    enum Choice: Equatable { case keepCopying, stopTransfer }
    enum Resolution: Equatable { case denyExit, allowExit, requestCancellation }

    private(set) var state: State = .idle

    mutating func request(needsGuard: Bool) -> Request {
        guard needsGuard else { return .allowNow }
        guard state == .idle else { return .keepWaiting }
        state = .prompting
        return .presentPrompt
    }

    mutating func resolve(_ choice: Choice, for action: Action) -> Resolution {
        guard state == .prompting else { return .denyExit }
        switch choice {
        case .keepCopying:
            state = .idle
            return .denyExit
        case .stopTransfer:
            state = .settling
            return .requestCancellation
        }
    }

    mutating func settlementFinished(success: Bool) -> Resolution {
        guard state == .settling else { return .denyExit }
        state = .idle
        return success ? .allowExit : .denyExit
    }

    /// The answer was about work that has ended, and other work runs now.
    /// Ask about that instead of dropping the request to quit.
    mutating func askAgain() -> Bool {
        guard state == .settling else { return false }
        state = .prompting
        return true
    }
}
