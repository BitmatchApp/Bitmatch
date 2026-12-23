import Combine
import Foundation
@testable import BitMatch

/// What BitMatch says about finished cards: the notices it would send and the
/// sounds it would play. Nothing reaches the system.
@MainActor
final class HeardAnnouncements {
    private(set) var notices: [TransferFinishNotice] = []
    private(set) var signals: [TransferSignal] = []
    private var subscription: AnyCancellable?

    init(_ coordinator: SharedAppCoordinator) {
        coordinator.transferNotifier.interceptNotice = { [weak self] in self?.notices.append($0) }
        subscription = coordinator.transferSignals.sink { [weak self] in self?.signals.append($0) }
    }

    /// Waits for one of each, and then a little longer for one too many.
    func settle() async throws {
        await waitUntil(timeout: .seconds(20)) { !notices.isEmpty && !signals.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
    }
}
