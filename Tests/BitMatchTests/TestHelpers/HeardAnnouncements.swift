import Combine
import Foundation
import Testing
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

    /// One notice and one sound, and both give the same verdict.
    func expectOne(safe: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        let signal: TransferSignal = safe ? .safeToErase : .attention
        let ending = safe ? " is safe to erase" : ": keep the card"
        #expect(signals == [signal], sourceLocation: sourceLocation)
        #expect(notices.count == 1, sourceLocation: sourceLocation)
        #expect(notices.first?.title.hasSuffix(ending) == true, sourceLocation: sourceLocation)
    }
}

extension CoordinatorFolders {
    /// How the run of one card starts. "Notify for each card in a queue" is on
    /// only for the last.
    enum Start: CaseIterable, Sendable { case direct, queued, queuedWithEachCard }

    /// Returns when the run, or its queue of one card, has ended.
    @MainActor
    func runCard(in coordinator: SharedAppCoordinator, _ start: Start) async throws {
        coordinator.generalSettings.notifyForEachCardInQueue = start == .queuedWithEachCard
        coordinator.destinationURLs = [primary]
        coordinator.verificationMode = .standard
        coordinator.generateASCMHL = false
        coordinator.reportSettings.makeReport = false
        coordinator.sourceURL = try physicalCardRoot()
        try #require(await waitUntil(timeout: .seconds(25)) {
            coordinator.transferReadiness.isReady && !coordinator.isAnalysingSource
        })
        if start == .direct {
            await coordinator.startOperation()
        } else {
            _ = try await coordinator.startSetupTransfersPrepared()
            try #require(await waitUntil(timeout: .seconds(30)) {
                coordinator.queueSessionEnded && !coordinator.isOperationInProgress
            })
        }
        try #require(coordinator.transferJournal.records.map(\.state) == [.completed])
    }
}
