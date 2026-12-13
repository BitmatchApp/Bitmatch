import Foundation
import BitMatchEngine

/// The client's end of remote control. Every envelope from the Mac goes to
/// the view; the view's commands go to the Mac through `send`. A command
/// whose reply does not come within `replyTimeout` ends `.unknown("no
/// reply")` and is kept, so `retry` resends it unchanged: the same request
/// and content hash, which the Mac answers from its record instead of
/// running it again. A final reply that arrives after its wait ended is kept
/// too, and `retry` returns it without resending.
///
@MainActor
final class RemoteClientCore: RemoteCommandSender {
    static let noReplyReason = "no reply"
    static let forgottenReason = "the Mac's answer to that command is no longer kept; check the Mac"
    static let uncertainDeliveryReason = "the connection failed while sending; the Mac may have received that command, so check the Mac before trying again"

    /// A failure before anything left this device is "not sent". Any other
    /// failure may have been delivered, and the wording must not invite a
    /// second, new command for the same action.
    static func sendFailureReason(_ error: Error) -> String {
        switch error {
        case RemoteLinkSendFailure.notDelivered, is NothingInstalled:
            return "not sent: \(error.localizedDescription)"
        default:
            return uncertainDeliveryReason
        }
    }
    /// How many late replies are kept for `retry`.
    static let lateOutcomeLimit = 64

    struct NothingInstalled: LocalizedError {
        var errorDescription: String? { "no state from the Mac yet" }
    }

    /// The view owns this core as its sender; the core does not keep it alive.
    private weak var view: RemoteCoordinatorView?
    private var link: any RemoteLink
    private let client: ClientID
    private let replyTimeout: TimeInterval
    private let scheduler: any RemoteScheduler
    private let now: @Sendable () -> Date
    private var receiving: Task<Void, Never>?
    private var stateCheck: RemoteScheduledAction?
    private var writes: [RequestID: Task<Void, Error>] = [:]
    /// Commands sent and not finally answered, so a retry resends the same one.
    private var sent: [RequestID: RemoteCommand] = [:]
    private var sendOrder: [RequestID] = []
    /// Requests whose wait for a reply is still open.
    private var timeouts: [RequestID: RemoteScheduledAction] = [:]
    /// Final replies that arrived when nobody was waiting, oldest first.
    private var lateOutcomes: [(request: RequestID, outcome: RemoteCommandOutcome)] = []

    init(view: RemoteCoordinatorView, link: any RemoteLink, client: ClientID, replyTimeout: TimeInterval = 10,
         scheduler: any RemoteScheduler = RemoteTaskScheduler(), now: @escaping @Sendable () -> Date = Date.init) {
        self.view = view
        self.link = link
        self.client = client
        self.replyTimeout = replyTimeout
        self.scheduler = scheduler
        self.now = now
        view.useSender(self, now: now, onGap: { [weak self] in self?.stop() })
    }

    /// A delivered command can reach the Mac before the transport returns
    /// from send. Its write deadline remains active until then.
    var hasPendingWrites: Bool { !writes.isEmpty }

    /// Sent requests nobody is waiting on any more (no reply, a `pending`
    /// reply, or a disconnect), oldest first. Each can be retried.
    var unansweredRequests: [RequestID] {
        sendOrder.filter { timeouts[$0] == nil }
    }

    /// Reuse unanswered request IDs only for the same authenticated peer.
    func replaceLink(_ replacement: any RemoteLink) {
        stop()
        link = replacement
    }

    func start() {
        guard receiving == nil, let view else { return }
        scheduleStateCheck(after: view.leaseLength)
        receiving = Task { [weak self, link] in
            for await envelope in link.incoming {
                guard !Task.isCancelled else { return }
                self?.receive(envelope)
            }
            // The connection ended; `stop()` cancels first and disconnects itself.
            guard !Task.isCancelled else { return }
            self?.receiving = nil
            self?.disconnect()
        }
    }

    /// TLS can be ready without a single usable snapshot. Give the Mac one
    /// lease to send it, then keep checking even when the controls are hidden.
    /// Closing the link starts the mobile session's normal reconnect path.
    private func scheduleStateCheck(after delay: TimeInterval) {
        stateCheck = scheduler.schedule(after: delay) { [weak self] in
            guard let self, self.receiving != nil else { return }
            guard let view = self.view, view.connection == .live else {
                self.stop()
                return
            }
            view.refreshConnection(at: self.now())
            if self.receiving != nil { self.scheduleStateCheck(after: 1) }
        }
    }

    func stop() {
        receiving?.cancel()
        receiving = nil
        link.close()
        disconnect()
    }

    // MARK: - Sending

    func send(_ body: RemoteCommandBody, request: RequestID) async throws {
        guard let session = view?.snapshot?.session else { throw NothingInstalled() }
        try await transmit(RemoteCommand(client: client, request: request, session: session, body: body))
    }

    /// Resends an unanswered command as it was first sent and waits for the
    /// reply, or returns the Mac's reply if it has since arrived.
    func retry(_ request: RequestID) async -> RemoteCommandOutcome {
        if let late = lateOutcomes.last(where: { $0.request == request }) { return late.outcome }
        guard let view, let command = sent[request] else { return .unknown(reason: Self.forgottenReason) }
        guard writes[request] == nil, timeouts[request] == nil else { return .pending }
        let pending = view.pendingOutcomes.register(request)
        do {
            try await transmit(command)
        } catch {
            // The first send may have run; a failed resend says nothing about it.
            view.pendingOutcomes.resolve(request, .unknown(reason: Self.uncertainDeliveryReason))
        }
        return await pending.value()
    }

    /// The timeout starts before the send, so a reply that beats it is matched.
    private func transmit(_ command: RemoteCommand) async throws {
        view?.refreshConnection(at: now())
        guard view?.connection == .live else { throw NothingInstalled() }
        let request = command.request
        let isFirstSend = sent[request] == nil
        if isFirstSend { sendOrder.append(request) }
        sent[request] = command
        timeouts[request]?.cancel()
        timeouts[request] = scheduler.schedule(after: replyTimeout) { [weak self] in self?.timedOut(request) }
        // Receiving an answer and finishing a socket write are independent.
        // Bound the write even if an early answer cancels the reply timer.
        let write = Task { [link] in
            try Task.checkCancellation()
            try await link.send(RemoteEnvelope(message: .command(command)))
        }
        writes[request] = write
        let writeDeadline = scheduler.schedule(after: replyTimeout) { [weak self] in
            guard let self, self.writes[request] == write else { return }
            self.timedOut(request)
            self.stop()
        }
        defer {
            writeDeadline.cancel()
            if writes[request] == write { writes[request] = nil }
        }
        do {
            try await withTaskCancellationHandler {
                try await write.value
            } onCancel: { write.cancel() }
        } catch {
            // A disconnect may already have resolved this wait and a new link
            // may be retrying the same request. Leave that registration alone.
            guard writes[request] == write else { return }
            timeouts.removeValue(forKey: request)?.cancel()
            // Only a transport that promises the envelope never left lets the
            // command be forgotten; otherwise the Mac may have run it, and a
            // retry with the same request asks for its recorded answer.
            if isFirstSend, case RemoteLinkSendFailure.notDelivered = error { forget(request) }
            throw error
        }
    }

    private func timedOut(_ request: RequestID) {
        timeouts[request] = nil
        view?.pendingOutcomes.resolve(request, .unknown(reason: Self.noReplyReason))
    }

    private func forget(_ request: RequestID) {
        sent[request] = nil
        sendOrder.removeAll { $0 == request }
        timeouts.removeValue(forKey: request)?.cancel()
    }

    // MARK: - Incoming

    /// `pending` means the Mac is still running it, so the command stays
    /// retryable. A final reply nobody is waiting for is kept for `retry`.
    private func receive(_ envelope: RemoteEnvelope) {
        if case .outcome(let request, let outcome) = envelope.message {
            if outcome == .pending {
                timeouts.removeValue(forKey: request)?.cancel()
            } else {
                if sent[request] != nil, timeouts[request] == nil {
                    lateOutcomes.append((request, outcome))
                    if lateOutcomes.count > Self.lateOutcomeLimit { lateOutcomes.removeFirst() }
                }
                forget(request)
            }
        }
        view?.receive(envelope.message, at: now())
    }

    /// Open waits end `unknown` through the view; their commands stay retryable.
    private func disconnect() {
        stateCheck?.cancel()
        stateCheck = nil
        for write in writes.values { write.cancel() }
        writes.removeAll()
        for timeout in timeouts.values { timeout.cancel() }
        timeouts.removeAll()
        view?.noteDisconnected()
    }
}
