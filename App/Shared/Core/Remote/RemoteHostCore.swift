import Combine
import Foundation
import BitMatchEngine

/// The Mac's end of remote control. Each attached link gets a snapshot, then
/// updates, heartbeats and command outcomes, in the order they were made.
/// Surface changes are coalesced into one update per main-actor turn and sent
/// to every attached link. Commands run through `RemoteCommandExecutor`, and
/// a reconnecting controller can recover its own last Start outcome.
@MainActor
final class RemoteHostCore {
    static let restartedReason = "the Mac restarted before this command finished; check the Mac"
    static let protocolVersionWording = "protocol version"

    private final class Attachment {
        let link: any RemoteLink
        let authenticatedClient: ClientID
        let outbox: AsyncStream<RemoteEnvelope>.Continuation
        /// Clients that sent a command on this link; their admissions are kept.
        var clients: Set<ClientID> = []
        var commands: [UUID: Task<Void, Never>] = [:]
        var sending: Task<Void, Never>?
        var receiving: Task<Void, Never>?

        func enqueue(_ envelope: RemoteEnvelope) {
            if case .dropped = outbox.yield(envelope) { link.close(); outbox.finish() }
        }

        init(link: any RemoteLink, authenticatedClient: ClientID, outbox: AsyncStream<RemoteEnvelope>.Continuation) {
            self.authenticatedClient = authenticatedClient
            self.link = link
            self.outbox = outbox
        }
    }

    private let surface: any RemoteSurface
    private let host: RemoteHostState
    private let admission: RemoteAdmissionStore
    private let hostName: String
    private let heartbeatInterval: TimeInterval
    private let safeToErase: @MainActor (UUID, MediaIncarnation) -> Bool
    private let folders: RemoteFolderBrowser?
    /// Flushes a change still waiting for its deferred update before every
    /// revision check and before `.done` reads the revisions.
    private lazy var executor = RemoteCommandExecutor(
        surface: surface, host: host, admission: admission, folders: folders, safeToErase: safeToErase,
        refreshRevisions: { [weak self] in self?.flushPendingChanges() })
    private let scheduler: any RemoteScheduler
    private let now: @Sendable () -> Date
    private var attachments: [SessionID: Attachment] = [:]
    // One lookup key per controller. The admission store owns the answer.
    private var lastStart: [ClientID: RemoteCommand] = [:]
    /// The surface as last diffed, at the host's revisions; the next update
    /// is the difference from it. It is kept while no client is attached, so
    /// a change made offline still moves the revisions and a command from
    /// before a disconnect is stale after it.
    private var published: RemoteSnapshot
    private var publishedSelectionGeneration: Int?
    private var publishedGeneration: Int
    /// A saved backup edit can keep the same title and record ID. Compare
    /// journal revisions on the Mac without sending resource URLs or tokens.
    private var publishedWaitingRevisions: [UUID: UInt64]

    private static func waitingRevisions(_ surface: any RemoteSurface) -> [UUID: UInt64] {
        let ids = surface.queueSessionRecordIDs
        guard !ids.isEmpty else { return [:] }
        var revisions: [UUID: UInt64] = [:]
        for record in surface.transferJournal.records where record.state == .queued && ids.contains(record.id) {
            revisions[record.id] = record.revision ?? 0
        }
        return revisions
    }
    private var changes: AnyCancellable?
    private var flushScheduled = false
    private var heartbeat: RemoteScheduledAction?

    /// `safeToErase` is the Mac's eject check for a remote eject.
    init(surface: any RemoteSurface, host: RemoteHostState, admission: RemoteAdmissionStore,
         hostName: String, folders: RemoteFolderBrowser? = nil, heartbeatInterval: TimeInterval = 2,
         safeToErase: @escaping @MainActor (UUID, MediaIncarnation) -> Bool,
         scheduler: any RemoteScheduler = RemoteTaskScheduler(),
         now: @escaping @Sendable () -> Date = Date.init) {
        self.surface = surface
        self.host = host
        self.admission = admission
        self.hostName = hostName
        self.heartbeatInterval = heartbeatInterval
        self.scheduler = scheduler
        self.now = now
        self.safeToErase = safeToErase
        self.folders = folders
        // Each update names its own session, so the session here is only a placeholder.
        published = RemoteSnapshotBuilder(surface: surface, host: host, hostName: hostName, session: SessionID(),
                                          canBrowseFolders: folders != nil)
            .snapshot(now: now())
        publishedSelectionGeneration = surface.projectStation?.remoteSelectionGeneration
        publishedGeneration = host.registrationGeneration
        publishedWaitingRevisions = Self.waitingRevisions(surface)
        // A card or backup registered in `host` changes the snapshot as a
        // surface change does. Both are main-actor isolated, so their
        // `objectWillChange` is sent on the main actor; this traps if that
        // ever stops being true.
        var observed = Self.willChange(surface)
        if let coordinator = surface.projectStation {
            observed = observed.merge(with: coordinator.photographerJobViewModel.objectWillChange,
                coordinator.appleDoubleSelection.objectWillChange, coordinator.cameraLabels.objectWillChange).eraseToAnyPublisher()
        }
        changes = observed
            .merge(with: host.objectWillChange, surface.transferJournal.objectWillChange,
                   surface.stateService.objectWillChange, surface.generalSettings.objectWillChange)
            .sink { [weak self] in
                MainActor.assumeIsolated { self?.stateWillChange() }
            }
    }

    private static func willChange<Surface: RemoteSurface>(_ surface: Surface) -> AnyPublisher<Void, Never> {
        surface.objectWillChange.map { _ in () }.eraseToAnyPublisher()
    }

    // MARK: - Links

    /// Sessions with an attached link.
    var attachedSessions: Set<SessionID> { Set(attachments.keys) }

    func attach(_ link: any RemoteLink, session: SessionID, authenticatedClient: ClientID) {
        detach(session: session)
        // A reconnect needs fresh evidence even when registration and the
        // selected path look identical to the previous connection.
        // With none selected, any finished card may be the one shown.
        surface.transferJournal.refreshLiveChecks(for: surface.sourceURL, using: surface.selectionWorker)
        // A change made earlier in this turn moves the revisions first, so
        // the snapshot never pairs new values with the old revisions. Its
        // update goes only to the links already attached.
        flushPendingChanges()
        let (outgoing, outbox) = AsyncStream<RemoteEnvelope>.makeStream(bufferingPolicy: .bufferingOldest(32))
        let attachment = Attachment(link: link, authenticatedClient: authenticatedClient, outbox: outbox)
        attachments[session] = attachment
        outbox.yield(RemoteEnvelope(message: .snapshot(builder(for: session).snapshot(now: now()))))
        // A reply can be lost after the Mac commits it. Restore just that
        // controller's receipt after its snapshot, without running a command.
        if let start = lastStart[authenticatedClient],
           case .duplicateDone(let outcome) = existing(start) {
            attachment.enqueue(RemoteEnvelope(message: .outcome(request: start.request, outcome)))
        }
        // One sender per link, so envelopes arrive in the order they were made.
        attachment.sending = Task { [weak self] in
            for await envelope in outgoing {
                do {
                    try await link.send(envelope)
                } catch {
                    guard !Task.isCancelled else { return } // `detach` stopped it
                    // The client has lost its place in the stream, and only a
                    // snapshot mends that: drop the link, so the transport
                    // reconnects and `attach` sends a fresh one.
                    SharedLogger.warning("Remote message to session \(session.rawValue) was not sent: \(error)")
                    if self?.attachments[session] === attachment { self?.detach(session: session) }
                    return
                }
            }
        }
        attachment.receiving = Task { [weak self] in
            for await envelope in link.incoming { self?.route(envelope, from: session) }
            if self?.attachments[session] === attachment { self?.detach(session: session) }
        }
        if heartbeat == nil { scheduleHeartbeat() }
    }

    /// Stops reading and sending at once, even a send that is stalled, and
    /// closes the link so the client knows it is no longer heard. Called too
    /// when a send fails or the client's side of the link ends.
    func detach(session: SessionID, revoked: Bool = false) {
        guard let attachment = attachments.removeValue(forKey: session) else { return }
        folders?.forget(session: session)
        attachment.outbox.finish()
        attachment.sending?.cancel()
        attachment.receiving?.cancel()
        if revoked {
            lastStart[attachment.authenticatedClient] = nil
            attachment.commands.values.forEach { $0.cancel() }
        }
        attachment.link.close()
        if attachments.isEmpty {
            heartbeat?.cancel()
            heartbeat = nil
        }
    }

    /// For transports that carry bytes. A command that cannot be decoded
    /// (another protocol version, a content hash that does not match its
    /// body) is answered when its request can still be read: `unsupported`
    /// for another version, `contentMismatch` otherwise. Anything else
    /// unreadable is dropped.
    func receive(encoded data: Data, session: SessionID) {
        let envelope: RemoteEnvelope
        do {
            envelope = try JSONDecoder().decode(RemoteEnvelope.self, from: data)
        } catch {
            guard let request = try? JSONDecoder().decode(CommandRequestProbe.self, from: data).request else {
                SharedLogger.warning("Remote message from session \(session.rawValue) could not be read: \(error)")
                return
            }
            SharedLogger.warning("Remote command \(request.rawValue) could not be decoded: \(error)")
            let rejection: RemoteRejection = if case RemoteProtocolError.unsupportedProtocolVersion = error {
                .unsupported(wording: Self.protocolVersionWording)
            } else {
                .contentMismatch
            }
            attachments[session]?.enqueue(RemoteEnvelope(message: .outcome(request: request, .rejected(rejection))))
            return
        }
        route(envelope, from: session)
    }

    private func existing(_ command: RemoteCommand) -> RemoteAdmissionStore.Admission? {
        admission.existing(client: command.client, request: command.request, contentHash: command.contentHash)
    }

    /// Commands run concurrently, so a duplicate of one still running is
    /// answered `pending` by admission instead of waiting behind it. A
    /// command naming another session is refused unless the store already
    /// knows it, so a retry across a reconnect still hears its answer.
    private func route(_ envelope: RemoteEnvelope, from session: SessionID) {
        guard case .command(let command) = envelope.message, let attachment = attachments[session] else { return }
        // Clients hear about a change made earlier in this turn before this
        // command's outcome, which is sent after it on the same link.
        flushPendingChanges()
        if command.client != attachment.authenticatedClient {
            detach(session: session)
            return
        }
        if command.session != session {
            // An old session can only ask what happened. Never hand a stale
            // command to the executor, even if its entry expires after lookup.
            let answer: RemoteCommandOutcome
            switch existing(command) {
            case .duplicateDone(let outcome): answer = outcome
            case .duplicatePending: answer = .pending
            case .contentMismatch: answer = .rejected(.contentMismatch)
            case nil, .admitted: answer = .rejected(.unauthorized)
            }
            attachment.enqueue(RemoteEnvelope(message: .outcome(request: command.request, answer)))
            return
        }
        attachment.clients.insert(command.client)
        guard attachment.commands.count < 12 else {
            attachment.enqueue(RemoteEnvelope(message: .outcome(request: command.request,
                .rejected(.hostRefused(wording: "The station is busy.")))))
            return
        }
        let taskID = UUID()
        attachment.commands[taskID] = Task { [weak self, executor] in
            defer { attachment.commands[taskID] = nil }
            guard !Task.isCancelled, self?.attachments[session] === attachment else { return }
            if command.body.startsTransfer { self?.lastStart[command.client] = command }
            let outcome = await executor.execute(command)
            let reply = RemoteEnvelope(message: .outcome(request: command.request, outcome))
            if self?.attachments[session] === attachment {
                attachment.enqueue(reply)
            } else if let self, self.lastStart[command.client] == command {
                // The controller reattached while Start was still in progress.
                for current in self.attachments.values where current.authenticatedClient == command.client {
                    current.enqueue(reply)
                }
            }
        }
    }

    // MARK: - Launch

    /// Commands still pending when the Mac last stopped did not finish here.
    /// Each becomes `unknown` unless `proof` shows its outcome, so a retry
    /// hears an answer instead of running it again. Call it before the first
    /// `attach`: until then a retry of such a command would hear `pending`.
    func reconcilePendingAtLaunch(using proof: (ClientID, RequestID) -> RemoteCommandOutcome?) {
        for (client, request) in admission.pendingAtLoad() {
            do {
                if let outcome = proof(client, request) {
                    try admission.complete(client: client, request: request, outcome: outcome)
                } else {
                    try admission.markUnknown(client: client, request: request, reason: Self.restartedReason)
                }
            } catch {
                SharedLogger.error("Remote command \(request.rawValue) could not be reconciled: \(error)")
            }
        }
    }

    // MARK: - State

    /// `objectWillChange` fires before the change, so the update is built on
    /// a later turn, after it, and once for every change made in this turn.
    /// Anything that reads the revisions sooner (a command's checks, an
    /// attach) flushes first through `flushPendingChanges`.
    private func stateWillChange() {
        guard !flushScheduled else { return }
        flushScheduled = true
        Task { [weak self] in self?.flushPendingChanges() }
    }

    /// Builds and sends the update now if a change is waiting for one. Only
    /// call it from code that runs after the change itself, never from an
    /// `objectWillChange` sink.
    private func flushPendingChanges() {
        guard flushScheduled else { return }
        flushChanges()
    }

    private func flushChanges() {
        flushScheduled = false
        let builder = builder(for: published.session)
        let now = now()
        let generation = host.registrationGeneration
        let waiting = Self.waitingRevisions(surface)
        let changed = generation != publishedGeneration ||
            publishedSelectionGeneration != surface.projectStation?.remoteSelectionGeneration
        guard let update = builder.patch(from: published, registrationsChanged: changed,
                                         waitingPlansChanged: waiting != publishedWaitingRevisions,
                                         now: now) else { return }
        publishedWaitingRevisions = waiting
        self.published = builder.snapshot(now: now)
        publishedSelectionGeneration = surface.projectStation?.remoteSelectionGeneration
        publishedGeneration = generation
        for (session, attachment) in attachments {
            var patch = update.snapshotPatch
            patch.session = session
            attachment.enqueue(RemoteEnvelope(message: .update(RemoteStateUpdate(
                baseRevision: update.baseRevision, newRevision: update.newRevision, snapshotPatch: patch))))
        }
    }

    private func builder(for session: SessionID) -> RemoteSnapshotBuilder {
        RemoteSnapshotBuilder(surface: surface, host: host, hostName: hostName, session: session,
                              canBrowseFolders: folders != nil)
    }

    func publishProgress(_ sample: RemoteProgressSample) {
        flushPendingChanges()
        for attachment in attachments.values {
            attachment.enqueue(RemoteEnvelope(message: .progress(sample)))
        }
    }

    // MARK: - Heartbeat

    private func scheduleHeartbeat() {
        heartbeat = scheduler.schedule(after: heartbeatInterval) { [weak self] in self?.beat() }
    }

    private func beat() {
        flushPendingChanges() // the heartbeat names the latest state revision
        let message = RemoteEnvelope(message: .heartbeat(
            RemoteHeartbeat(hostTime: now(), stateRevision: host.revisions.state)))
        for attachment in attachments.values { attachment.enqueue(message) }
        do {
            try admission.purgeExpired(keepingClients: attachments.values.reduce(into: []) { $0.formUnion($1.clients) })
            lastStart = lastStart.filter { existing($0.value) != nil }
        } catch {
            SharedLogger.warning("Remote admissions were not purged: \(error)")
        }
        scheduleHeartbeat()
    }
}

/// The request ID of an encoded `.command` envelope, read without checking
/// its version or content.
private struct CommandRequestProbe: Decodable {
    let request: RequestID

    private enum EnvelopeKeys: String, CodingKey { case message }
    private enum MessageKeys: String, CodingKey { case command }
    private enum CommandKeys: String, CodingKey { case value = "_0" }
    private enum FieldKeys: String, CodingKey { case request }

    init(from decoder: Decoder) throws {
        let command = try decoder.container(keyedBy: EnvelopeKeys.self)
            .nestedContainer(keyedBy: MessageKeys.self, forKey: .message)
            .nestedContainer(keyedBy: CommandKeys.self, forKey: .command)
            .nestedContainer(keyedBy: FieldKeys.self, forKey: .value)
        request = try command.decode(RequestID.self, forKey: .request)
    }
}
