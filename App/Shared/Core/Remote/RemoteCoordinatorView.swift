import Foundation
import BitMatchEngine

enum RemoteConnectionFreshness: Hashable, Sendable {
    case live
    case stale(since: Date)
    case disconnected
}

extension RemoteCommandBody {
    var startsTransfer: Bool {
        switch self {
        case .start, .startQueue: true
        default: false
        }
    }

    /// Reads or changes what Setup on the Mac shows. While a waiting card is
    /// edited there, that is this card, not the next one. A start would save
    /// the unfinished edit; another card or project would end it.
    var usesSetupValues: Bool {
        switch self {
        case .project, .selectSource, .setDestinations, .setVerificationMode, .start, .enqueue, .chooseFolder: true
        case .setSettings(let patch):
            patch.generateASCMHL != nil || patch.reportSettingsJSON != nil
                || patch.appleDoubleEnabled != nil || patch.cameraLabel != nil
                || patch.skipFinderViewFiles != nil
        default: false
        }
    }
}

/// Both Start buttons share one request. A receipt confirms admission only.
/// Only the Mac's transfer result can say whether the copy verified.
enum RemoteStartConfirmation: Equatable {
    case sending(RequestID)
    case unconfirmed(RequestID)
    case accepted
    case refused

    var request: RequestID? {
        switch self {
        case .sending(let id), .unconfirmed(let id): id
        case .accepted, .refused: nil
        }
    }
}

/// The Mac's current verdict on one card, always with that card's name.
struct RemoteCardVerdict: Equatable {
    let recordID: UUID
    let text: String
    /// Set only while the card is safe to erase.
    let ejectTitle: String?
}

/// The client's mirror of a Mac's coordinator: what the installed snapshot
/// says, and intents that become commands at the revisions it carries. It
/// decides no verdict; a safety claim is shown only while the lease says the
/// host's claim is still current.
@MainActor
final class RemoteCoordinatorView: ObservableObject {
    static let notConnectedWording = "Not connected to a Mac yet."
    static let noOperationWording = "No transfer is running on the Mac."
    static let unknownCardWording = "That card is no longer on the Mac."
    static let unmanagedBackupWording = "the Mac has a backup this device cannot manage"
    static let notWaitingWording = "Only waiting cards can be reordered."
    static let disconnectedReason = "disconnected; check the Mac"
    static let sessionChangedReason = "the Mac session changed; check the Mac"

    @Published private(set) var startConfirmation: RemoteStartConfirmation?
    var startBlocked: Bool { startConfirmation?.request != nil }

    /// Reviewing the Mac lets the operator make a new decision. It never sends a command.
    func acknowledgeStart() {
        if case .sending = startConfirmation { return }
        startConfirmation = nil
    }

    private func noteStartOutcome(_ outcome: RemoteCommandOutcome, for request: RequestID) {
        guard startConfirmation?.request == request else { return }
        let late = startConfirmation == .unconfirmed(request)
        switch outcome {
        case .pending, .unknown: startConfirmation = .unconfirmed(request)
        case .done: startConfirmation = late ? .accepted : nil
        case .rejected: startConfirmation = late ? .refused : nil
        }
    }

    @Published private(set) var applier = RemoteStateApplier()
    @Published private(set) var latestProgress: RemoteProgressSample?
    @Published private(set) var connection: RemoteConnectionFreshness = .disconnected
    /// Replies to commands. The sender registers a request here before it
    /// transmits it; `receive(.outcome)` resolves it.
    let pendingOutcomes = RemotePendingOutcomes()

    private var sender: (any RemoteCommandSender)?
    private var senderClock: (@Sendable () -> Date)?
    private var onGap: (@MainActor () -> Void)?
    let leaseLength: TimeInterval
    private var lease: RemoteSafetyLease
    private var lastActivity: Date?
    private var progressReceivedAt: Date?

    /// Only project current host state. Device clocks may disagree, so both
    /// ages are based on local receipt time. Heartbeats do not refresh a sample.
    func cartDisplay(at now: Date) -> RemoteCartDisplay? {
        guard connection == .live, let snapshot, let lastActivity,
              (0...leaseLength).contains(now.timeIntervalSince(lastActivity)) else { return nil }
        return RemoteCartDisplay(snapshot: snapshot, sample: currentProgress(at: now),
                                 isSafeToErase: snapshot.outcome.map { isSafeToErase($0, at: now) } ?? false)
    }

    /// An active heartbeat confirms the connection, not the last speed or ETA.
    func currentProgress(at now: Date) -> RemoteProgressSample? {
        guard connection == .live, let lastActivity, (0...leaseLength).contains(now.timeIntervalSince(lastActivity)),
              let sample = latestProgress, sample.operationID == snapshot?.operationID,
              let progressReceivedAt, (0..<30).contains(now.timeIntervalSince(progressReceivedAt)) else { return nil }
        return sample
    }
    /// When the installed state was last known current; set while a gap
    /// leaves it behind.
    private var staleSince: Date?

    init(sender: (any RemoteCommandSender)? = nil, leaseLength: TimeInterval = 10) {
        self.sender = sender
        self.leaseLength = leaseLength
        lease = RemoteSafetyLease(leaseLength: leaseLength)
    }

    /// A client core needs the view to deliver replies, so it is created
    /// after the view and installs itself here. `onGap` runs when an update
    /// shows the installed state is behind: the core closes the link so the
    /// transport reconnects and the attach snapshot repairs the state.
    func useSender(_ sender: any RemoteCommandSender, now: (@Sendable () -> Date)? = nil,
                   onGap: (@MainActor () -> Void)? = nil) {
        self.senderClock = now
        self.sender = sender
        self.onGap = onGap
    }

    isolated deinit {
        pendingOutcomes.failAll(reason: Self.disconnectedReason)
    }

    // MARK: - Read side (names as in `RemoteSurface`)

    var snapshot: RemoteSnapshot? { applier.installed }
    var currentMode: AppMode? { snapshot.flatMap { AppMode(rawValue: $0.mode) } }
    var verificationMode: VerificationMode? { snapshot?.verificationMode }
    var generateASCMHL: Bool? { snapshot?.settings.generateASCMHL }
    var reportSettings: ReportPrefs? {
        snapshot.flatMap { try? JSONDecoder().decode(ReportPrefs.self, from: $0.settings.reportSettingsJSON) }
    }

    func currentSafetyClaim(at now: Date) -> RemoteSafetyClaim? {
        lease.currentClaim(at: now)
    }

    /// The one card a claim may be about: the selected card or, once a
    /// finished copy cleared the selection, the card the claim names.
    private static func claimCard(in snapshot: RemoteSnapshot) -> RemoteCardSummary? {
        if let id = snapshot.selectedCardID { return snapshot.cards.first { $0.id == id } }
        // A chosen folder that is on none of the cards.
        guard snapshot.controls?.selectedSourceName == nil, let claim = snapshot.safetyClaim else { return nil }
        let matching = snapshot.cards.filter { $0.media == claim.media }
        return matching.count == 1 ? matching.first : nil
    }

    /// What the Mac says now about the last finished transfer. Its saved
    /// message only says how the card was at the time.
    func isSafeToErase(_ outcome: RemoteOutcome, at now: Date) -> Bool {
        guard let claim = currentSafetyClaim(at: now) else { return false }
        return claim.isSafeToErase && claim.recordID == outcome.recordID
    }

    /// Nil for every card except the one the claim is about.
    func cardVerdict(for card: RemoteCardSummary, at now: Date) -> RemoteCardVerdict? {
        guard let snapshot, card.id == Self.claimCard(in: snapshot)?.id, let claim = currentSafetyClaim(at: now),
              claim.media == card.media else { return nil }
        return RemoteCardVerdict(recordID: claim.recordID, text: card.name + ": " + claim.wording,
                                 ejectTitle: claim.isSafeToErase ? "Eject " + card.name : nil)
    }

    // MARK: - Incoming

    func receive(_ message: RemoteMessage, at now: Date) {
        switch message {
        case .snapshot(let snapshot):
            let identityChanged = applier.installed.map {
                $0.host != snapshot.host || $0.session != snapshot.session
            } ?? true
            switch applier.install(snapshot) {
            case .installed: break
            case .alreadyCurrent:
                // A reattach in a quiet session: nothing changed, but the
                // snapshot is fresh evidence, which lifts the backgrounding latch.
                noteInstalled(at: now, fromSnapshot: true)
                return
            case .ignoredOlder: return
            }
            // A new host or session restarts revisions; the lease never
            // lowers the revision it has seen, so it starts over too. Replies
            // from the old session will never come.
            if identityChanged {
                lease = RemoteSafetyLease(leaseLength: leaseLength)
                latestProgress = nil
                pendingOutcomes.failAll(reason: Self.sessionChangedReason)
            }
            noteInstalled(at: now, fromSnapshot: true)
        case .update(let update):
            // A delayed patch cannot establish a new connection after sleep.
            refreshConnection(at: now)
            guard connection == .live else { return }
            switch applier.apply(update) {
            case .applied:
                noteInstalled(at: now, fromSnapshot: false)
            case .gap:
                // The installed state is behind; only a fresh snapshot may
                // show a claim again, and only a reconnect brings one.
                lease.noteDisconnected()
                if staleSince == nil { staleSince = lastActivity ?? now }
                connection = .stale(since: staleSince ?? now)
                onGap?()
            case .ignoredOlder:
                break
            }
        case .progress(let sample):
            guard connection == .live, snapshot?.operationID == sample.operationID else { return }
            progressReceivedAt = now
            latestProgress = sample
        case .heartbeat(let heartbeat):
            // A late heartbeat must not revive an expired lease between ticks.
            refreshConnection(at: now)
            guard let snapshot, connection == .live else { return }
            if heartbeat.stateRevision != snapshot.revisions.state {
                if !applier.needsSnapshot {
                    lease.noteDisconnected()
                    connection = .stale(since: lastActivity ?? now)
                    onGap?()
                }
                return
            }
            lease.noteHeartbeat(heartbeat, at: now)
            noteActivity(at: now)
        case .outcome(let request, let outcome):
            // The original waiter may have ended while the Mac kept working.
            noteStartOutcome(outcome, for: request)
            pendingOutcomes.resolve(request, outcome)
        case .command:
            break // Commands flow from client to host only.
        }
    }

    func noteDisconnected() {
        lease.noteDisconnected()
        latestProgress = nil
        connection = .disconnected
        if case .sending(let request) = startConfirmation {
            startConfirmation = .unconfirmed(request)
        }
        pendingOutcomes.failAll(reason: Self.disconnectedReason)
    }

    /// The claim stays hidden until a snapshot installs, and the host sends one
    /// only on attach, so backgrounding also asks the client core to drop the
    /// link. The transport must reattach only once the app is in the
    /// foreground again: a snapshot read from a socket opened in the
    /// background would be the same old news the latch exists to hide.
    /// Open waits end `unknown`; their commands stay retryable.
    func noteBackgrounded() {
        latestProgress = nil
        lease.noteBackgrounded()
        connection = .disconnected
        onGap?()
    }

    /// Marks the connection stale once nothing has arrived for a lease length.
    func refreshConnection(at now: Date) {
        guard connection == .live, let lastActivity else { return }
        let age = now.timeIntervalSince(lastActivity)
        guard age < 0 || age > leaseLength else { return }
        connection = .stale(since: lastActivity)
        lease.noteDisconnected()
        onGap?()
    }

    /// Only a snapshot lifts the backgrounding latch: an update that arrives
    /// after the iPad slept may be the last thing the host sent before it.
    private func noteInstalled(at now: Date, fromSnapshot: Bool) {
        guard let installed = applier.installed else { return }
        if latestProgress?.operationID != installed.operationID || (fromSnapshot && connection != .live) {
            latestProgress = nil
        }
        staleSince = nil
        lease.noteMedia(Self.claimCard(in: installed)?.media)
        lease.noteState(revision: installed.revisions.state, claim: installed.safetyClaim, at: now, fromSnapshot: fromSnapshot)
        noteActivity(at: now)
    }

    /// Heartbeats keep a connection live, but never one whose state is
    /// behind: that stays stale until a snapshot installs.
    private func noteActivity(at now: Date) {
        lastActivity = now
        if applier.needsSnapshot {
            if staleSince == nil { staleSince = now }
            connection = .stale(since: staleSince ?? now)
        } else {
            connection = .live
        }
    }

    // MARK: - Intents (names as in `RemoteSurface`)

    func chooseSourcePrepared(cardID: String, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed) { .selectSource(cardID: cardID, selectionRevision: $0.revisions.selection) }
    }

    /// Refused while the Mac has a backup this client has no ID for: the
    /// command carries the whole list and would leave that backup out. The
    /// Mac adds it through `addBackupsPrepared`.
    func addDestination(backupID: String, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        if let refusal = unmanagedBackupRefusal() { return refusal }
        return await send(from: displayed) { snapshot in
            let ids = snapshot.selectedBackupIDs.contains(backupID)
                ? snapshot.selectedBackupIDs : snapshot.selectedBackupIDs + [backupID]
            return .setDestinations(backupIDs: ids, selectionRevision: snapshot.revisions.selection)
        }
    }

    func removeDestinationFolder(backupID: String, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        if let refusal = unmanagedBackupRefusal() { return refusal }
        return await send(from: displayed) {
            .setDestinations(backupIDs: $0.selectedBackupIDs.filter { $0 != backupID },
                             selectionRevision: $0.revisions.selection)
        }
    }

    // MARK: Folders on the Mac

    /// False for an older Mac, which drops the connection on a command it
    /// cannot read. The commands below are never sent to one.
    var canBrowseFolders: Bool { snapshot?.controls?.canBrowseFolders == true }

    /// Nil lists the drives and shared folders. Folder IDs belong to the
    /// session, so a page is never read across a reconnect.
    func browseFolders(_ folderID: String?, cursor: String? = nil, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        guard canBrowseFolders else { return noFolders() }
        return await send(from: displayed, matching: .session) { _ in .browseFolders(folderID: folderID, cursor: cursor) }
    }

    func chooseFolder(_ folderID: String, use: RemoteFolderUse, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        guard canBrowseFolders else { return noFolders() }
        return await send(from: displayed) {
            .chooseFolder(folderID: folderID, use: use, selectionRevision: $0.revisions.selection)
        }
    }

    func switchToCopyAndVerify(from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        guard canBrowseFolders else { return noFolders() }
        return await send(from: displayed, matching: .session) { _ in .switchToCopyAndVerify }
    }

    private func noFolders() -> RemoteCommandOutcome {
        .rejected(.unsupported(wording: "Update BitMatch on the Mac to do this from here."))
    }

    func saveVerificationMode(_ mode: VerificationMode, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .settings) { .setVerificationMode(mode, settingsRevision: $0.revisions.settings) }
    }

    func startSetupTransfersPrepared(from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed) { .start(selectionRevision: $0.revisions.selection) }
    }

    func enqueueSelectionPrepared(from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed) { .enqueue(selectionRevision: $0.revisions.selection) }
    }

    func project(_ action: RemoteProjectAction, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .project) { .project(action, selectionRevision: $0.revisions.selection) }
    }

    func changeSettings(_ patch: RemoteSettingsPatch, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .settings) { snapshot in
            var change = patch
            change.settingsRevision = snapshot.revisions.settings
            return .setSettings(change)
        }
    }

    func reviewPaused(_ id: UUID, skip: Bool, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .queue) {
            skip ? .skipPaused(recordID: id, queueRevision: $0.revisions.queue)
                 : .reviewPaused(recordID: id, queueRevision: $0.revisions.queue)
        }
    }

    func history(after cursor: String?, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .session) { _ in .pageHistory(cursor: cursor) }
    }

    func export(_ record: UUID, format: String, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .session) { _ in .requestExport(recordID: record, format: format) }
    }

    func startQueue(from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .queue) { .startQueue(queueRevision: $0.revisions.queue) }
    }

    func pauseOperation(from displayed: RemoteSnapshot) async -> RemoteCommandOutcome {
        guard let id = displayed.operationID else { return noOperation() }
        return await send(from: displayed, matching: .operation) { _ in .pause(operationID: id) }
    }

    func resumeOperation(from displayed: RemoteSnapshot) async -> RemoteCommandOutcome {
        guard let id = displayed.operationID else { return noOperation() }
        return await send(from: displayed, matching: .operation) { _ in .resume(operationID: id) }
    }

    /// `targetID` is the `cancellationTargetID` the user confirmed against,
    /// so a confirmation for an earlier attempt cannot cancel a later one.
    func cancelOperation(ifCurrentTargetID targetID: UUID, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .operation) { _ in .cancel(operationID: targetID) }
    }

    func retryTransferPrepared(_ id: UUID, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .queue) { .retry(recordID: id, queueRevision: $0.revisions.queue) }
    }

    func removeQueuedTransfer(_ id: UUID, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        await send(from: displayed, matching: .queue) { .removeQueued(recordID: id, queueRevision: $0.revisions.queue) }
    }

    /// `destinationIndex` counts waiting cards only, as on the Mac.
    func moveQueuedTransfer(id: UUID, to destinationIndex: Int, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        guard let snapshot = displayed ?? snapshot else { return notConnected() }
        let waiting = snapshot.queue.filter { $0.stateRaw == LocalTransferState.queued.rawValue }.map(\.recordID)
        guard waiting.contains(id) else { return .rejected(.hostRefused(wording: Self.notWaitingWording)) }
        var order = waiting.filter { $0 != id }
        order.insert(id, at: min(max(destinationIndex, 0), order.count))
        return await send(from: displayed, matching: .queue) { .reorderQueue(recordIDs: order, queueRevision: $0.revisions.queue) }
    }

    /// Bound to the card's media as last installed, so a swapped card is refused.
    func ejectQueueSource(_ recordID: UUID, cardID: String, from displayed: RemoteSnapshot? = nil) async -> RemoteCommandOutcome {
        guard let snapshot else { return notConnected() }
        guard let media = snapshot.cards.first(where: { $0.id == cardID })?.media else {
            return .rejected(.unsupported(wording: Self.unknownCardWording))
        }
        // The button may have been drawn before a queue update, a remount
        // or the last heartbeat expiring. Never retarget a delayed tap.
        guard connection == .live else { return notConnected() }
        guard let claim = currentSafetyClaim(at: Date()), claim.isSafeToErase else {
            return .rejected(.notSafeToErase(wording: "Wait for the Mac to confirm the card is safe to eject."))
        }
        guard Self.claimCard(in: snapshot)?.id == cardID, claim.recordID == recordID, claim.media == media else {
            return .rejected(.mediaChanged)
        }
        return await send(from: displayed) { _ in .eject(cardID: cardID, media: media, recordID: recordID) }
    }

    // MARK: - Sending

    private enum Resource {
        case session, selection, project, settings, queue, operation

        func isCurrent(_ displayed: RemoteSnapshot, on current: RemoteSnapshot) -> Bool {
            guard displayed.host == current.host, displayed.session == current.session else { return false }
            switch self {
            case .session: return true
            case .selection: return displayed.revisions.selection == current.revisions.selection
            case .project:
                return displayed.revisions.selection == current.revisions.selection
                    && displayed.controls?.project == current.controls?.project
            case .settings: return displayed.revisions.settings == current.revisions.settings
            case .queue: return displayed.revisions.queue == current.revisions.queue
            case .operation:
                return displayed.operationID == current.operationID
                    && displayed.cancellationTargetID == current.cancellationTargetID
                    && displayed.revisions.operation == current.revisions.operation
            }
        }
    }

    /// A tap can wait for a Task or a confirmation while the Mac sends a
    /// replacement snapshot. Never rebase it onto the new selection or job.
    /// Unrelated updates (such as progress) can safely arrive in between.
    private func send(
        from displayed: RemoteSnapshot?,
        matching resource: Resource = .selection,
        _ body: (RemoteSnapshot) -> RemoteCommandBody
    ) async -> RemoteCommandOutcome {
        guard let snapshot else { return notConnected() }
        if let displayed, !resource.isCurrent(displayed, on: snapshot) {
            return .rejected(.staleRevision(current: snapshot.revisions))
        }
        return await transmit(body(displayed ?? snapshot))
    }

    /// Registers the request before transmitting it, so a reply that beats
    /// the await is kept, then waits for the host's `.outcome`.
    private func transmit(_ body: RemoteCommandBody) async -> RemoteCommandOutcome {
        // An expired lease can synchronously tear down the link. Check before
        // registering a waiter, so a tap that never left is not "unconfirmed".
        if let senderClock { refreshConnection(at: senderClock()) }
        guard connection == .live, let sender else { return notConnected() }
        let request = RequestID()
        if body.startsTransfer {
            guard !startBlocked else { return .pending }
            startConfirmation = .sending(request)
        }
        let pending = pendingOutcomes.register(request)
        do {
            try await sender.send(body, request: request)
        } catch {
            if startConfirmation?.request == request {
                switch error {
                case RemoteLinkSendFailure.notDelivered, is RemoteClientCore.NothingInstalled:
                    startConfirmation = nil
                default: break
                }
            }
            pendingOutcomes.resolve(request, .unknown(reason: RemoteClientCore.sendFailureReason(error)))
        }
        let outcome = await pending.value()
        // Timeouts and cancellation can resolve a waiter without a wire reply.
        if startConfirmation == .sending(request) { noteStartOutcome(outcome, for: request) }
        return outcome
    }

    private func notConnected() -> RemoteCommandOutcome {
        .rejected(.unsupported(wording: Self.notConnectedWording))
    }

    private func unmanagedBackupRefusal() -> RemoteCommandOutcome? {
        guard let count = snapshot?.unmanagedDestinationCount, count != 0 else { return nil }
        return .rejected(.hostRefused(wording: Self.unmanagedBackupWording))
    }

    private func noOperation() -> RemoteCommandOutcome {
        .rejected(.unsupported(wording: Self.noOperationWording))
    }
}
