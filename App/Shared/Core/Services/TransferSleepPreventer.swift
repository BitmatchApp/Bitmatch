// TransferSleepPreventer.swift - Keeps the device awake while BitMatch works
import Foundation

/// Seam over `ProcessInfo` activities so tests can observe begin and end
/// without taking real power assertions.
@MainActor
protocol TransferSleepPreventing {
    /// Returns `nil` when this platform needs no activity.
    func beginActivity(reason: String) -> NSObjectProtocol?
    func endActivity(_ activity: NSObjectProtocol)
}

/// Holds an idle-sleep activity on macOS. On iPad and iPhone it keeps the
/// screen from locking, if the person's switch allows it.
struct ProcessInfoSleepPreventer: TransferSleepPreventing {
    func beginActivity(reason: String) -> NSObjectProtocol? {
        #if os(macOS)
        return ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: reason
        )
        #else
        let owner = UUID()
        DisplayWakeRequests.shared.set(true, for: owner)
        return owner as NSUUID
        #endif
    }

    func endActivity(_ activity: NSObjectProtocol) {
        #if os(macOS)
        ProcessInfo.processInfo.endActivity(activity)
        #else
        guard let owner = activity as? NSUUID else { return }
        DisplayWakeRequests.shared.set(false, for: owner as UUID)
        #endif
    }
}

/// One operation's hold on the activity. `release()` is safe to call more
/// than once; only the first call ends the activity.
@MainActor
final class TransferKeepAwake {
    private let preventer: TransferSleepPreventing
    private var activity: NSObjectProtocol?

    init(preventer: TransferSleepPreventing, reason: String) {
        self.preventer = preventer
        self.activity = preventer.beginActivity(reason: reason)
    }

    func release() {
        guard let activity else { return }
        self.activity = nil
        preventer.endActivity(activity)
    }
}

/// Read-only checks may run alongside a cart display in another window.
/// Release only this check's wake request, even on error or cancellation.
@MainActor
final class CheckKeepAwake {
    private let activity: TransferKeepAwake

    init(reason: String) {
        activity = TransferKeepAwake(preventer: ProcessInfoSleepPreventer(), reason: reason)
    }

    func release() { activity.release() }
}
