import AppKit
import Foundation
import Testing
@testable import BitMatch

struct TransferExitGuardPolicyTests {
    @Test func warningCopyMatchesTheTransferRisk() {
        #expect(TransferExitGuardPolicy.title == "Stop this transfer and quit?")
        #expect(TransferExitGuardPolicy.message == "Files already copied stay on the backups, but this card isn’t fully verified. Do not erase the card.")
        #expect(TransferExitGuardPolicy.keepCopyingTitle == "Keep Copying")
        #expect(TransferExitGuardPolicy.stopTransferTitle == "Stop and Quit")
    }

    /// Plant: return `buttons.last` from `AlertEscapeKey.button`.
    @MainActor
    @Test func escapeKeepsCopyingAndReturnStillWorks() {
        let alert = NSAlert()
        let keep = alert.addButton(withTitle: TransferExitGuardPolicy.keepCopyingTitle)
        _ = alert.addButton(withTitle: TransferExitGuardPolicy.stopTransferTitle)
        #expect(AlertEscapeKey.button(for: 53, in: alert.buttons) === keep)
        #expect(AlertEscapeKey.button(for: 36, in: alert.buttons) == nil)
        #expect(keep.keyEquivalent == "\r")
    }

    @Test func asksOnlyForARunningCopyAndVerifyTransfer() {
        #expect(TransferExitGuardPolicy.shouldAsk(
            isOperationInProgress: true,
            queueIsRunning: false,
            isCopyAndVerifyMode: true,
            lastOperationWasCompare: false
        ))
        #expect(!TransferExitGuardPolicy.shouldAsk(
            isOperationInProgress: false,
            queueIsRunning: false,
            isCopyAndVerifyMode: true,
            lastOperationWasCompare: false
        ))
        #expect(!TransferExitGuardPolicy.shouldAsk(
            isOperationInProgress: true,
            queueIsRunning: false,
            isCopyAndVerifyMode: false,
            lastOperationWasCompare: true
        ))
        #expect(TransferExitGuardPolicy.shouldAsk(
            isOperationInProgress: false,
            queueIsRunning: true,
            isCopyAndVerifyMode: true,
            lastOperationWasCompare: false
        ))
        // The last Compare marker can remain during queue preflight.
        #expect(TransferExitGuardPolicy.shouldAsk(
            isOperationInProgress: false,
            queueIsRunning: true,
            isCopyAndVerifyMode: false,
            lastOperationWasCompare: true
        ))
    }

    @Test func repeatedQuitKeepsOnePromptAndOneSettlement() {
        var state = TransferExitGuardStateMachine()
        #expect(state.request(needsGuard: true) == .presentPrompt)
        #expect(state.request(needsGuard: true) == .keepWaiting)
        #expect(state.resolve(.stopTransfer, for: .quit) == .requestCancellation)
        #expect(state.request(needsGuard: true) == .keepWaiting)
        #expect(state.settlementFinished(success: true) == .allowExit)
        #expect(state.state == .idle)
        #expect(state.request(needsGuard: true) == .presentPrompt)
    }

    @Test func closingActiveTransferHidesWhileQuitStillPrompts() {
        #expect(MacMainWindowClosePolicy.action(transferRequiresSettlement: true) == .hideAndContinue)
        #expect(MacMainWindowClosePolicy.action(transferRequiresSettlement: false) == .close)

        var quit = TransferExitGuardStateMachine()
        #expect(quit.request(needsGuard: true) == .presentPrompt)
        #expect(quit.resolve(.keepCopying, for: .quit) == .denyExit)
        #expect(quit.state == .idle)
        #expect(quit.request(needsGuard: true) == .presentPrompt)
    }

    @Test func failedPersistenceDeniesExitAndRearmsTheGuard() {
        var state = TransferExitGuardStateMachine()
        #expect(state.request(needsGuard: true) == .presentPrompt)
        #expect(state.resolve(.stopTransfer, for: .quit) == .requestCancellation)
        #expect(state.settlementFinished(success: false) == .denyExit)
        #expect(state.request(needsGuard: true) == .presentPrompt)
    }

    @Test @MainActor func activeWindowClosesToHideAndReopensWithSameCoordinator() {
        let coordinator = SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            defaults: .isolatedWorkflowDefaults()
        )
        coordinator.isOperationInProgress = true
        let delegate = AppDelegate()
        delegate.coordinator = coordinator
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        // AppKit defaults this to true. The test keeps `window` in a Swift
        // local after the final close; letting AppKit release it as well
        // over-releases the object when that local goes out of scope.
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        delegate.registerContentWindow(window)
        window.makeKeyAndOrderFront(nil)
        #expect(delegate.focusExistingContentWindow())
        #expect(window.isVisible)
        window.performClose(nil)

        #expect(!window.isVisible)
        #expect(coordinator.isOperationInProgress)
        #expect(delegate.focusExistingContentWindow())
        #expect(window.isVisible)
        #expect(delegate.coordinator === coordinator)

        window.performClose(nil)
        #expect(!delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
        #expect(window.isVisible)

        coordinator.isOperationInProgress = false
        window.performClose(nil)
        #expect(!delegate.focusExistingContentWindow())
        #expect(delegate.applicationShouldHandleReopen(NSApplication.shared, hasVisibleWindows: false))
    }

    /// The question from the menu closes when its card ends. It stayed open
    /// over the next card, and its button did nothing.
    /// Plant: in `isShown`, compare only `target != nil`.
    @Test func theMenuCancelQuestionClosesWhenItsCardEnds() {
        let first = UUID(), next = UUID()
        var prompt = TransferCancelPrompt()
        #expect(!prompt.isShown(running: nil))
        prompt.ask(about: first)
        #expect(prompt.isShown(running: first))
        prompt.runningChanged(to: first)
        #expect(prompt.target == first)

        #expect(!prompt.isShown(running: next))
        #expect(!prompt.isShown(running: nil))
        prompt.runningChanged(to: next)
        #expect(prompt.target == nil)
        #expect(!prompt.isShown(running: first))
    }

    /// The queue starts the next card while the question about the last one is
    /// open. "Stop and Quit" then did nothing.
    /// Plant: in `cancelAndSettle`, drop `askAgain`.
    @Test @MainActor func stopAndQuitAsksAgainWhenTheQueueMovedOn() async throws {
        let coordinator = SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            defaults: .isolatedWorkflowDefaults()
        )
        func run(_ id: UUID) {
            coordinator.stateService.startOperation(
                id: id, sourceURL: URL(fileURLWithPath: "/card"), destinationURLs: [URL(fileURLWithPath: "/backup")],
                totalFiles: 1, totalBytes: 1, verificationMode: "standard", mode: "copy")
        }
        coordinator.isOperationInProgress = true
        run(UUID())
        let delegate = AppDelegate()
        delegate.coordinator = coordinator
        let replies = Locked<[Bool]>([])
        delegate.replyToQuit = { _, quits in replies.mutate { $0.append(quits) } }
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        delegate.registerContentWindow(window)
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }

        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateLater)
        let first = try #require(delegate.exitGuardAlert)
        #expect(first.messageText == TransferExitGuardPolicy.title)
        run(UUID())
        window.endSheet(first.window, returnCode: .alertSecondButtonReturn)

        #expect(await waitUntil(timeout: .seconds(5)) { delegate.exitGuardAlert.map { $0 !== first } == true })
        let second = try #require(delegate.exitGuardAlert)
        #expect(second.messageText == TransferExitGuardPolicy.againTitle)
        #expect(replies.value.isEmpty)
        #expect(coordinator.isOperationInProgress)

        window.endSheet(second.window, returnCode: .alertFirstButtonReturn)
        #expect(await waitUntil(timeout: .seconds(5)) { replies.value == [false] })
        coordinator.isOperationInProgress = false
    }

    @Test @MainActor func idleQuitTerminatesNowWithoutPrompt() {
        let delegate = AppDelegate()
        delegate.coordinator = SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            defaults: .isolatedWorkflowDefaults()
        )
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
    }

}
