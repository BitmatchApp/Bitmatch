import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// Records each transmission. When `replyThrough` is set, the host's reply
/// `outcome` comes back the way a real link delivers it, through
/// `receive(.outcome(...))`, before `send` returns.
@MainActor
final class FakeRemoteCommandSender: RemoteCommandSender {
    struct SendFailure: Error {}

    private(set) var bodies: [RemoteCommandBody] = []
    private(set) var requests: [RequestID] = []
    weak var replyThrough: RemoteCoordinatorView?
    var outcome: RemoteCommandOutcome = .pending
    var fails = false

    func send(_ body: RemoteCommandBody, request: RequestID) async throws {
        if fails { throw SendFailure() }
        bodies.append(body)
        requests.append(request)
        replyThrough?.receive(.outcome(request: request, outcome), at: Date())
    }
}

@MainActor
@Suite struct RemoteCoordinatorViewTests {
    private let hostID = HostID()
    private let session = SessionID()
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let media = MediaIncarnation(volumeIdentity: "vol-a001", mountGeneration: 1)

    private func snapshot(session: SessionID? = nil, selection: Int = 7, state: Int = 20,
                          claim: RemoteSafetyClaim? = nil, queue: [RemoteQueueRow] = [],
                          unmanagedDestinationCount: Int = 0) -> RemoteSnapshot {
        RemoteSnapshot(
            host: hostID, hostName: "Studio Mac", session: session ?? self.session, takenAt: now,
            revisions: ResourceRevisions(selection: selection, queue: 1, operation: 1, settings: 1, state: state),
            mode: AppMode.copyAndVerify.rawValue, verificationMode: .standard,
            cards: [RemoteCardSummary(id: "card-1", name: "A001", capacityBytes: nil, detectedCamera: nil,
                                      hasAccess: true, media: media)],
            backups: [], selectedCardID: "card-1", selectedBackupIDs: ["backup-1"],
            readinessWording: "Ready to start", readinessStatus: "ready", queue: queue,
            outcome: nil, safetyClaim: claim, appleDoubleReview: nil,
            settings: RemoteSettings(generateASCMHL: false, copyWorkers: 0, verifyWorkers: 0,
                                     verifyWhileCopying: true, queueNewCardsAutomatically: false,
                                     autoEjectWhenSafe: false, reportSettingsJSON: Data("{}".utf8)),
            unmanagedDestinationCount: unmanagedDestinationCount)
    }

    private func claim(revision: Int) -> RemoteSafetyClaim {
        RemoteSafetyClaim(recordID: UUID(), media: media, isSafeToErase: true,
                          wording: "Safe to erase", revision: revision)
    }

    private func row(_ id: UUID, _ state: LocalTransferState) -> RemoteQueueRow {
        RemoteQueueRow(recordID: id, title: "A00x", stateLabel: "x", summary: "", stateRaw: state.rawValue)
    }

    private func browsingView(advertised: Bool) -> (RemoteCoordinatorView, FakeRemoteCommandSender) {
        let view = RemoteCoordinatorView(), sender = FakeRemoteCommandSender()
        sender.replyThrough = view
        view.useSender(sender)
        var installed = snapshot()
        installed.controls = RemoteTransferControlsState(paused: false, runningQueue: false,
            pausedCard: nil, message: nil, selectedSourceName: nil)
        installed.controls?.canBrowseFolders = advertised ? true : nil
        view.receive(.snapshot(installed), at: Date())
        return (view, sender)
    }

    /// An older Mac drops the connection on a command it cannot read.
    /// Plant: drop the capability check from any of the three intents.
    @Test func anOlderMacIsNeverSentABrowsingCommand() async {
        let (view, sender) = browsingView(advertised: false)
        #expect(!view.canBrowseFolders)
        _ = await view.browseFolders(nil)
        _ = await view.chooseFolder("f1", use: .source)
        _ = await view.switchToCopyAndVerify()
        #expect(sender.bodies.isEmpty)
    }

    @Test func aFolderChoiceCarriesTheSelectionAndAnOldOneIsNotSent() async {
        let (view, sender) = browsingView(advertised: true)
        _ = await view.chooseFolder("f1", use: .backup, from: view.snapshot)
        #expect(sender.bodies == [.chooseFolder(folderID: "f1", use: .backup, selectionRevision: 7)])
        let current = view.snapshot!.revisions
        #expect(await view.chooseFolder("f1", use: .source, from: snapshot(selection: 6)) == .rejected(.staleRevision(current: current)))
        #expect(sender.bodies.count == 1)
    }

    @Test func pauseHidesThePreviousRateAndDriveActivityBeforeTheNextSample() {
        var current = snapshot()
        let id = UUID()
        current.operationID = id
        current.controls = RemoteTransferControlsState(paused: true, runningQueue: false,
            pausedCard: nil, message: nil, selectedSourceName: nil)
        let progress = OperationProgress(overallProgress: 0.25, currentFile: nil, filesProcessed: 1,
                                         totalFiles: 4, currentStage: .copying, speed: nil)
        var sample = RemoteProgressSample(operationID: id, hostTime: now, progress: progress)
        sample.display = RemoteProgressDisplay(title: "Copying", fraction: 0.25, speed: "50 MB/s",
            timeRemaining: "3 min", issue: nil, destinations: ["Shuttle · Copying"])
        let display = RemoteCartDisplay(snapshot: current, sample: sample)
        #expect(display.paused && display.title == "Paused")
        #expect(display.fraction == 0.25 && display.detail == "1 of 4 files")
        #expect(display.timeRemaining == nil && display.backups.isEmpty)
        let expired = RemoteCartDisplay(snapshot: current, sample: nil)
        #expect(expired.paused && expired.fraction == nil && expired.title == "Paused")
    }

    /// The operation is already gone, but the Mac still has the transfer.
    @Test func aCancelledTransferIsStoppingUntilItEnds() {
        var current = snapshot()
        current.operationID = nil
        current.cancellationTargetID = UUID()
        current.controls = RemoteTransferControlsState(paused: false, runningQueue: false,
            pausedCard: nil, message: nil, selectedSourceName: nil)
        #expect(RemoteCartDisplay(snapshot: current, sample: nil).title == "Preparing")
        current.controls?.stopping = true
        #expect(RemoteCartDisplay(snapshot: current, sample: nil).title == "Stopping")
    }

    /// Plant: use a live heartbeat as proof that the last speed sample is fresh.
    @Test func cartHidesOldOperationsStaleProgressAndDisconnectedState() {
        let view = RemoteCoordinatorView(leaseLength: 10)
        var current = snapshot()
        let id = UUID()
        current.operationID = id
        current.outcome = RemoteOutcome(recordID: UUID(), title: "Old card", message: "Finished", isSuccess: true)
        view.receive(.snapshot(current), at: now)
        let progress = OperationProgress(overallProgress: 0.25, currentFile: nil, filesProcessed: 1,
                                         totalFiles: 4, currentStage: .copying, speed: nil)
        var sample = RemoteProgressSample(operationID: id, hostTime: now.addingTimeInterval(99), progress: progress)
        sample.display = RemoteProgressDisplay(title: "Copying", fraction: 0.25, speed: "50 MB/s",
                                              timeRemaining: nil, issue: nil, destinations: ["Backup A"])
        view.receive(.progress(sample), at: now)
        #expect(view.currentProgress(at: now) != nil)
        #expect(view.currentProgress(at: now.addingTimeInterval(11)) == nil)
        #expect(view.cartDisplay(at: now)?.fraction == 0.25)
        #expect(view.cartDisplay(at: now)?.title == "Copying")
        #expect(view.cartDisplay(at: now.addingTimeInterval(11)) == nil)
        for second in [9, 18, 27] {
            view.receive(.heartbeat(.init(hostTime: now, stateRevision: 20)),
                         at: now.addingTimeInterval(Double(second)))
        }
        let later = now.addingTimeInterval(30)
        #expect(view.cartDisplay(at: later)?.fraction == nil)
        #expect(view.currentProgress(at: later) == nil)
        #expect(view.cartDisplay(at: later)?.title == "Waiting for progress")
        view.noteDisconnected()
        #expect(view.cartDisplay(at: later) == nil)
        view.receive(.snapshot(current), at: later)
        #expect(view.cartDisplay(at: later)?.fraction == nil)
        view.receive(.progress(sample), at: later)
        #expect(view.cartDisplay(at: later)?.fraction == 0.25)
        current.operationID = UUID()
        current.revisions = ResourceRevisions(selection: 7, queue: 1, operation: 2, settings: 1, state: 21)
        view.receive(.snapshot(current), at: later)
        view.receive(.progress(sample), at: later)
        #expect(view.cartDisplay(at: later)?.fraction == nil)
        #expect(view.cartDisplay(at: later)?.backups.isEmpty == true)
    }

    @Test func theViewShowsNoSafetyClaimAfterDisconnect() {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        let claim = claim(revision: 20)
        view.receive(.snapshot(snapshot(state: 20, claim: claim)), at: now)
        #expect(view.currentSafetyClaim(at: now.addingTimeInterval(1)) == claim)
        #expect(view.connection == .live)

        view.noteDisconnected()

        #expect(view.currentSafetyClaim(at: now.addingTimeInterval(1)) == nil)
        #expect(view.connection == .disconnected)
    }

    /// Plant: in `cardVerdict`, return `claim.wording` without the card's name.
    @Test func aVerdictNamesItsCardAndBelongsToNoOther() {
        let view = RemoteCoordinatorView()
        let safe = claim(revision: 20)
        view.receive(.snapshot(snapshot(claim: safe)), at: now)
        let card = RemoteCardSummary(id: "card-1", name: "A001", capacityBytes: nil, detectedCamera: nil,
                                     hasAccess: true, media: media)
        #expect(view.cardVerdict(for: card, at: now)
            == RemoteCardVerdict(recordID: safe.recordID, text: "A001: Safe to erase", ejectTitle: "Eject A001"))

        let other = RemoteCardSummary(id: "card-2", name: "B002", capacityBytes: nil, detectedCamera: nil,
                                      hasAccess: true, media: MediaIncarnation(volumeIdentity: "vol-b002", mountGeneration: 1))
        #expect(view.cardVerdict(for: other, at: now) == nil)

        let keep = RemoteSafetyClaim(recordID: safe.recordID, media: media, isSafeToErase: false,
                                     wording: "Keep the card", revision: 21)
        view.receive(.snapshot(snapshot(state: 21, claim: keep)), at: now)
        #expect(view.cardVerdict(for: card, at: now)
            == RemoteCardVerdict(recordID: safe.recordID, text: "A001: Keep the card", ejectTitle: nil))

        view.noteDisconnected()
        #expect(view.cardVerdict(for: card, at: now) == nil)
    }

    /// Plant: in `claimCard`, return the first card, or ignore a chosen folder.
    @Test func aFinishedCardKeepsItsVerdictAndEjectWithNoSourceChosen() async {
        let sender = FakeRemoteCommandSender()
        sender.outcome = .rejected(.mediaChanged)
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let safe = claim(revision: 20)
        let other = RemoteCardSummary(id: "card-0", name: "B002", capacityBytes: nil, detectedCamera: nil,
                                      hasAccess: true, media: MediaIncarnation(volumeIdentity: "vol-b002", mountGeneration: 1))
        let at = Date()
        var idle = snapshot(claim: safe)
        idle.selectedCardID = nil
        idle.cards.insert(other, at: 0)
        idle.outcome = RemoteOutcome(recordID: safe.recordID, title: "A001", message: "Verified at transfer", isSuccess: true)
        view.receive(.snapshot(idle), at: at)
        #expect(view.cardVerdict(for: idle.cards[1], at: at)?.ejectTitle == "Eject A001")
        #expect(view.cardVerdict(for: other, at: at) == nil)
        #expect(view.cartDisplay(at: at)?.title == "Safe to erase")
        _ = await view.ejectQueueSource(safe.recordID, cardID: "card-0")
        #expect(sender.bodies.isEmpty)
        _ = await view.ejectQueueSource(safe.recordID, cardID: "card-1")
        #expect(sender.bodies == [.eject(cardID: "card-1", media: media, recordID: safe.recordID)])

        // The same screen without the Mac's live word.
        let earlier = RemoteOutcome(recordID: UUID(), title: "Z009", message: "Verified at transfer", isSuccess: true)
        #expect(!view.isSafeToErase(earlier, at: at))
        #expect(view.cartDisplay(at: at.addingTimeInterval(11)) == nil)
        view.receive(.snapshot(snapshot(state: 21)), at: at)
        #expect(!view.isSafeToErase(idle.outcome!, at: at))

        // A chosen folder on no card, then the same card put back in.
        var folder = idle
        folder.revisions.state = 22
        folder.safetyClaim = claim(revision: 22)
        folder.controls = RemoteTransferControlsState(paused: false, runningQueue: false, pausedCard: nil,
                                                      message: nil, selectedSourceName: "Elsewhere")
        view.receive(.snapshot(folder), at: at)
        #expect(view.cardVerdict(for: idle.cards[1], at: at) == nil)
        var returned = idle
        returned.revisions.state = 23
        returned.safetyClaim = claim(revision: 23)
        returned.cards = [RemoteCardSummary(id: "card-1", name: "A001", capacityBytes: nil, detectedCamera: nil, hasAccess: true,
                                            media: MediaIncarnation(volumeIdentity: "vol-a001", mountGeneration: 2))]
        view.receive(.snapshot(returned), at: at)
        #expect(view.cardVerdict(for: returned.cards[0], at: at) == nil)
    }

    @Test func aRevisionGapHidesTheClaimUntilAFreshSnapshot() {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        view.receive(.snapshot(snapshot(state: 20, claim: claim(revision: 20))), at: now)
        #expect(view.currentSafetyClaim(at: now) != nil)

        view.receive(.update(RemoteStateUpdate(
            baseRevision: 22, newRevision: 23,
            snapshotPatch: RemoteSnapshotPatch(
                host: hostID, session: session, takenAt: now,
                revisions: ResourceRevisions(selection: 7, queue: 1, operation: 1, settings: 1, state: 23)))),
            at: now)

        #expect(view.applier.needsSnapshot)
        #expect(view.currentSafetyClaim(at: now) == nil)

        let fresh = claim(revision: 23)
        view.receive(.snapshot(snapshot(state: 23, claim: fresh)), at: now)
        #expect(view.currentSafetyClaim(at: now) == fresh)
    }

    @Test func aTapAfterLeaseExpiryNeverStartsAnUnconfirmedRequest() async {
        let view = RemoteCoordinatorView()
        let sender = FakeRemoteCommandSender()
        let expired = now.addingTimeInterval(20)
        view.useSender(sender, now: { expired }, onGap: { [weak view] in view?.noteDisconnected() })
        view.receive(.snapshot(snapshot(state: 20, claim: claim(revision: 20))), at: now)
        let outcome = await view.startQueue()
        #expect(outcome == .rejected(.unsupported(wording: RemoteCoordinatorView.notConnectedWording)))
        #expect(!view.startBlocked)
        #expect(sender.requests.isEmpty)
        #expect(view.currentSafetyClaim(at: expired) == nil)
    }

    @Test func backgroundingAsksTheClientCoreToDropTheLinkSoAReattachRestoresTheClaim() {
        let view = RemoteCoordinatorView()
        var closeRequests = 0
        view.useSender(FakeRemoteCommandSender(), onGap: { closeRequests += 1 })
        view.receive(.snapshot(snapshot(state: 20, claim: claim(revision: 20))), at: now)
        view.noteBackgrounded()
        #expect(closeRequests == 1)
        #expect(view.currentSafetyClaim(at: now) == nil)
    }

    @Test func anUpdateReceivedAfterBackgroundingDoesNotShowTheClaimButASnapshotDoes() {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        view.receive(.snapshot(snapshot(state: 20, claim: claim(revision: 20))), at: now)
        #expect(view.currentSafetyClaim(at: now) != nil)

        view.noteBackgrounded()
        #expect(view.currentSafetyClaim(at: now) == nil)

        let restamped = claim(revision: 21)
        view.receive(.update(RemoteStateUpdate(
            baseRevision: 20, newRevision: 21,
            snapshotPatch: RemoteSnapshotPatch(
                host: hostID, session: session, takenAt: now,
                revisions: ResourceRevisions(selection: 7, queue: 1, operation: 1, settings: 1, state: 21),
                safetyClaim: .set(restamped)))),
            at: now)
        #expect(view.currentSafetyClaim(at: now) == nil)

        #expect(view.connection == .disconnected)
        #expect(view.snapshot?.revisions.state == 20)
        let fresh = claim(revision: 22)
        view.receive(.snapshot(snapshot(state: 22, claim: fresh)), at: now)
        #expect(view.currentSafetyClaim(at: now) == fresh)
    }

    /// `onGap` is how the view asks its client core to close the link; the
    /// in-process tests show the core doing so.
    @Test func aGapMarksTheConnectionStaleAndClosesTheLink() {
        let view = RemoteCoordinatorView()
        var closeRequests = 0
        view.useSender(FakeRemoteCommandSender(), onGap: { closeRequests += 1 })
        view.receive(.snapshot(snapshot(state: 20)), at: now)
        #expect(view.connection == .live)

        view.receive(.update(RemoteStateUpdate(
            baseRevision: 22, newRevision: 23,
            snapshotPatch: RemoteSnapshotPatch(
                host: hostID, session: session, takenAt: now,
                revisions: ResourceRevisions(selection: 7, queue: 1, operation: 1, settings: 1, state: 23)))),
            at: now.addingTimeInterval(1))

        #expect(view.connection == .stale(since: now))
        #expect(closeRequests == 1)

        // Heartbeats do not make a state that is behind live again.
        view.receive(.heartbeat(RemoteHeartbeat(hostTime: now, stateRevision: 23)), at: now.addingTimeInterval(2))
        #expect(view.connection == .stale(since: now))

        // An older snapshot from the same session cannot repair it; a newer one does.
        view.receive(.snapshot(snapshot(state: 19)), at: now.addingTimeInterval(3))
        #expect(view.connection == .stale(since: now))
        view.receive(.snapshot(snapshot(state: 23)), at: now.addingTimeInterval(4))
        #expect(view.connection == .live)
        #expect(!view.applier.needsSnapshot)
    }

    @Test func anInSequenceUpdateAfterAGapDoesNotReviveTheClaim() {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        view.receive(.snapshot(snapshot(state: 20, claim: claim(revision: 20))), at: now)
        view.receive(.update(RemoteStateUpdate(
            baseRevision: 22, newRevision: 23,
            snapshotPatch: RemoteSnapshotPatch(
                host: hostID, session: session, takenAt: now,
                revisions: ResourceRevisions(selection: 7, queue: 1, operation: 1, settings: 1, state: 23)))),
            at: now)

        view.receive(.update(RemoteStateUpdate(
            baseRevision: 20, newRevision: 21,
            snapshotPatch: RemoteSnapshotPatch(
                host: hostID, session: session, takenAt: now,
                revisions: ResourceRevisions(selection: 7, queue: 1, operation: 1, settings: 1, state: 21),
                safetyClaim: .set(claim(revision: 21))))),
            at: now)

        #expect(view.applier.needsSnapshot)
        #expect(view.currentSafetyClaim(at: now) == nil)
    }

    @Test func aLateHeartbeatOrClockRollbackRequiresAFreshSnapshot() {
        for offset in [10.5, -1.0] {
            let view = RemoteCoordinatorView()
            var closes = 0
            view.useSender(FakeRemoteCommandSender(), onGap: { closes += 1 })
            view.receive(.snapshot(snapshot(state: 20, claim: claim(revision: 20))), at: now)
            let received = now.addingTimeInterval(offset)
            view.receive(.heartbeat(RemoteHeartbeat(hostTime: received, stateRevision: 20)), at: received)
            #expect(closes == 1)
            #expect(view.connection == .stale(since: now))
            #expect(view.currentSafetyClaim(at: received) == nil)
        }
    }

    @Test func aNewSessionStartsAFreshLease() {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        view.receive(.snapshot(snapshot(state: 50, claim: claim(revision: 50))), at: now)

        // The Mac restarted: revisions begin again below the old session's.
        let restarted = claim(revision: 2)
        view.receive(.snapshot(snapshot(session: SessionID(), state: 2, claim: restarted)), at: now)

        #expect(view.currentSafetyClaim(at: now) == restarted)
    }

    @Test func ejectTapRechecksTheCurrentCardAndVerdictBeforeSending() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let original = claim(revision: 20)

        // Simulate a tap already queued while the old button was visible.
        // The next connection timer has not run yet.
        view.receive(.snapshot(snapshot(claim: original)), at: Date().addingTimeInterval(-20))
        #expect(view.connection == .live)
        _ = await view.ejectQueueSource(original.recordID, cardID: "card-1")
        view.receive(.snapshot(snapshot(state: 21)), at: Date())
        _ = await view.ejectQueueSource(original.recordID, cardID: "card-1")
        let unsafe = RemoteSafetyClaim(recordID: original.recordID, media: media, isSafeToErase: false,
                                       wording: "Keep the card", revision: 22)
        view.receive(.snapshot(snapshot(state: 22, claim: unsafe)), at: Date())
        _ = await view.ejectQueueSource(original.recordID, cardID: "card-1")
        let latest = claim(revision: 23)
        view.receive(.snapshot(snapshot(state: 23, claim: latest)), at: Date())
        _ = await view.ejectQueueSource(original.recordID, cardID: "card-1")
        #expect(sender.bodies.isEmpty)

        _ = await view.ejectQueueSource(latest.recordID, cardID: "card-1")
        #expect(sender.bodies == [.eject(cardID: "card-1", media: media, recordID: latest.recordID)])
    }

    @Test func aStartTapBecomesAStartCommandAtTheInstalledSelectionRevision() async {
        let sender = FakeRemoteCommandSender()
        let reply = RemoteCommandOutcome.rejected(.staleRevision(
            current: ResourceRevisions(selection: 9, queue: 1, operation: 1, settings: 1, state: 22)))
        sender.outcome = reply
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        view.receive(.snapshot(snapshot(selection: 7, state: 20)), at: now)
        view.receive(.update(RemoteStateUpdate(
            baseRevision: 20, newRevision: 21,
            snapshotPatch: RemoteSnapshotPatch(
                host: hostID, session: session, takenAt: now,
                revisions: ResourceRevisions(selection: 8, queue: 1, operation: 1, settings: 1, state: 21),
                readinessWording: "Ready to start"))), at: now)

        let outcome = await view.startSetupTransfersPrepared()

        #expect(sender.bodies == [.start(selectionRevision: 8)])
        #expect(outcome == reply)
    }

    @Test func projectFormRejectsChangesWithUnchangedDriveSelection() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        var original = snapshot()
        original.controls = RemoteTransferControlsState(paused: false, runningQueue: false,
            pausedCard: nil, message: nil, selectedSourceName: nil)
        original.controls?.project = RemoteProjectState(enabled: true, prepared: false,
            jobs: [], presets: [], activeJob: nil, preset: nil, clientName: "", jobName: "First",
            eventDate: nil, camera: "", contributor: "", route: nil, uploadStatus: [], setupMessage: nil)
        view.receive(.snapshot(original), at: now)
        var current = original
        current.revisions.state += 1
        current.controls?.project = nil
        view.receive(.snapshot(current), at: now)
        #expect(await view.project(.enable(false), from: original) == .rejected(.staleRevision(current: current.revisions)))
        #expect(sender.bodies.isEmpty)
    }

    @Test func delayedTransferControlsCannotTargetTheNextOperationOrUndoANewerPause() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let original = UUID(), next = UUID()
        var displayed = snapshot()
        displayed.operationID = original
        displayed.cancellationTargetID = original
        view.receive(.snapshot(displayed), at: now)

        var current = displayed
        current.revisions.state += 1
        current.revisions.operation += 1
        view.receive(.snapshot(current), at: now)
        #expect(await view.resumeOperation(from: displayed) == .rejected(.staleRevision(current: current.revisions)))
        let earlier = current
        current.operationID = next
        current.cancellationTargetID = next
        current.revisions.state += 1
        view.receive(.snapshot(current), at: now)
        let stale = RemoteCommandOutcome.rejected(.staleRevision(current: current.revisions))
        #expect(await view.pauseOperation(from: earlier) == stale)
        #expect(await view.resumeOperation(from: earlier) == stale)
        #expect(await view.cancelOperation(ifCurrentTargetID: original, from: earlier) == stale)
        #expect(sender.bodies.isEmpty)

        _ = await view.pauseOperation(from: current)
        #expect(sender.bodies == [.pause(operationID: next)])
    }

    @Test func oldSetupAndQueueButtonsCannotBorrowNewRevisions() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let card = UUID()
        let displayed = snapshot(queue: [row(card, .queued)])
        view.receive(.snapshot(displayed), at: now)
        var changed = snapshot(selection: 8, state: 21, queue: [row(UUID(), .queued), row(card, .queued)])
        changed.revisions.queue += 1
        changed.revisions.settings += 1
        view.receive(.snapshot(changed), at: now)

        let stale = RemoteCommandOutcome.rejected(.staleRevision(current: changed.revisions))
        #expect(await view.startSetupTransfersPrepared(from: displayed) == stale)
        #expect(await view.enqueueSelectionPrepared(from: displayed) == stale)
        #expect(await view.addDestination(backupID: "backup-2", from: displayed) == stale)
        #expect(await view.changeSettings(.init(copyWorkers: 2), from: displayed) == stale)
        #expect(await view.startQueue(from: displayed) == stale)
        #expect(await view.retryTransferPrepared(card, from: displayed) == stale)
        #expect(await view.reviewPaused(card, skip: true, from: displayed) == stale)
        #expect(await view.removeQueuedTransfer(card, from: displayed) == stale)
        #expect(await view.moveQueuedTransfer(id: card, to: 0, from: displayed) == stale)
        #expect(view.startConfirmation == nil)
        #expect(sender.bodies.isEmpty)

        _ = await view.startQueue(from: changed)
        #expect(sender.bodies == [.startQueue(queueRevision: changed.revisions.queue)])
    }

    @Test func identicalRevisionNumbersFromAnotherSessionOrMacDoNotAuthorizeOldControls() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let operation = UUID()
        var displayed = snapshot()
        displayed.operationID = operation
        view.receive(.snapshot(displayed), at: now)
        let progress = OperationProgress(overallProgress: 0.25, currentFile: "clip.mov", filesProcessed: 1,
                                         totalFiles: 4, currentStage: .copying, speed: nil)
        view.receive(.progress(.init(operationID: operation, hostTime: now, progress: progress)), at: now)
        #expect(view.latestProgress?.operationID == operation)
        var replacement = snapshot(session: SessionID())
        replacement.operationID = operation
        view.receive(.snapshot(replacement), at: now)
        let stale = RemoteCommandOutcome.rejected(.staleRevision(current: replacement.revisions))
        #expect(view.latestProgress == nil)
        #expect(await view.pauseOperation(from: displayed) == stale)
        #expect(await view.startSetupTransfersPrepared(from: displayed) == stale)
        #expect(await view.project(.enable(true), from: displayed) == stale)
        #expect(await view.history(after: "cursor", from: displayed) == stale)

        var other = replacement
        other.host = HostID()
        view.receive(.snapshot(other), at: now)
        #expect(await view.startQueue(from: replacement) == stale)
        #expect(await view.saveVerificationMode(.paranoid, from: replacement) == stale)
        #expect(sender.bodies.isEmpty)
    }

    @Test func queueChangesAllowReadingHistoryButRequireReviewBeforeRetry() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let displayed = snapshot()
        let card = UUID()
        view.receive(.snapshot(displayed), at: now)
        var current = snapshot(state: 21)
        current.revisions.queue += 1
        view.receive(.snapshot(current), at: now)

        _ = await view.history(after: "cursor", from: displayed)
        _ = await view.export(card, format: "pdf", from: displayed)
        #expect(await view.retryTransferPrepared(card, from: displayed) ==
                .rejected(.staleRevision(current: current.revisions)))
        #expect(sender.bodies == [.pageHistory(cursor: "cursor"), .requestExport(recordID: card, format: "pdf")])
    }

    @Test func unrelatedStateUpdatesLeaveDisplayedTransferControlsUsable() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let displayed = snapshot()
        view.receive(.snapshot(displayed), at: now)
        var current = displayed
        current.revisions.state += 1
        current.revisions.settings += 1
        current.settings.copyWorkers = 2
        view.receive(.snapshot(current), at: now)
        #expect(await view.saveVerificationMode(.standard, from: displayed) ==
                .rejected(.staleRevision(current: current.revisions)))
        _ = await view.startSetupTransfersPrepared(from: displayed)
        #expect(sender.bodies == [.start(selectionRevision: displayed.revisions.selection)])
    }

    @Test func aCommandTheSenderCouldNotTransmitEndsAsUncertainDelivery() async {
        let sender = FakeRemoteCommandSender()
        sender.fails = true
        let view = RemoteCoordinatorView(sender: sender)
        view.receive(.snapshot(snapshot()), at: now)

        let outcome = await view.startQueue()

        guard case .unknown(let reason) = outcome else {
            Issue.record("expected unknown, got \(outcome)")
            return
        }
        #expect(reason == RemoteClientCore.uncertainDeliveryReason)
    }

    @Test func aBackupChangeIsRefusedWhileTheMacHasOneThisDeviceCannotManage() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        view.receive(.snapshot(snapshot(unmanagedDestinationCount: 1)), at: now)

        let added = await view.addDestination(backupID: "backup-2")
        let removed = await view.removeDestinationFolder(backupID: "backup-1")

        let refusal = RemoteCommandOutcome.rejected(.hostRefused(wording: RemoteCoordinatorView.unmanagedBackupWording))
        #expect(added == refusal)
        #expect(removed == refusal)
        #expect(sender.bodies.isEmpty)
    }

    @Test func aReorderCountsOnlyWaitingCards() async {
        let sender = FakeRemoteCommandSender()
        let view = RemoteCoordinatorView(sender: sender)
        sender.replyThrough = view
        let done = UUID(), running = UUID(), first = UUID(), second = UUID(), third = UUID()
        view.receive(.snapshot(snapshot(queue: [
            row(done, .completed), row(running, .running), row(first, .queued), row(second, .queued), row(third, .queued),
        ])), at: now)

        _ = await view.moveQueuedTransfer(id: third, to: 0)
        let refused = await view.moveQueuedTransfer(id: running, to: 0)

        #expect(sender.bodies == [.reorderQueue(recordIDs: [third, first, second], queueRevision: 1)])
        #expect(refused == .rejected(.hostRefused(wording: RemoteCoordinatorView.notWaitingWording)))
    }

    @Test func anOutcomeThatArrivesBeforeTheAwaitIsKept() async {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        let request = RequestID()
        let reply = RemoteCommandOutcome.rejected(.unauthorized)

        // Order: register, then transmit; the reply may come before the await.
        let pending = view.pendingOutcomes.register(request)
        view.receive(.outcome(request: request, reply), at: now)

        #expect(await pending.value() == reply)
    }

    @Test func aDisconnectEndsEveryPendingWaitAsUnknown() async {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        let pending = view.pendingOutcomes.register(RequestID())
        let waiter = Task { await pending.value() }
        await Task.yield()

        view.noteDisconnected()

        #expect(await waiter.value == .unknown(reason: RemoteCoordinatorView.disconnectedReason))
    }

    @Test func aCancelledWaitEndsAsUnknown() async {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        let pending = view.pendingOutcomes.register(RequestID())
        let waiter = Task { await pending.value() }
        await Task.yield()

        waiter.cancel()

        #expect(await waiter.value == .unknown(reason: RemotePendingOutcomes.cancelledReason))
    }

    @Test func aCancelledWaitDoesNotEndALaterRegistrationOfTheSameRequest() async {
        let view = RemoteCoordinatorView(sender: FakeRemoteCommandSender())
        let request = RequestID()
        let first = view.pendingOutcomes.register(request)
        let waiter = Task { await first.value() }
        await Task.yield()
        waiter.cancel()
        // Re-register before the cancellation's deferred cleanup has run.
        let second = view.pendingOutcomes.register(request)
        _ = await waiter.value
        await Task.yield()

        let reply = RemoteCommandOutcome.rejected(.unauthorized)
        view.receive(.outcome(request: request, reply), at: now)

        #expect(await second.value() == reply)
    }
}
