import BitMatchEngine
import Foundation
import Network
import Testing
@testable import BitMatch_iPad

@MainActor
struct RemoteReplyFeedbackTests {
    @MainActor
    private final class Sender: RemoteCommandSender {
        var sent = 0
        var outcome: RemoteCommandOutcome = .pending
        weak var view: RemoteCoordinatorView?
        func send(_ body: RemoteCommandBody, request: RequestID) async throws {
            sent += 1
            view?.receive(.outcome(request: request, outcome), at: Date())
        }
    }

    private let host = HostID()
    private let session = SessionID()

    private func row(_ id: UUID, _ state: String) -> RemoteQueueRow {
        RemoteQueueRow(recordID: id, title: "A001", stateLabel: state, summary: "", stateRaw: state)
    }

    private func project(enabled: Bool = true, prepared: Bool = false) -> RemoteProjectState {
        RemoteProjectState(enabled: enabled, prepared: prepared, jobs: [], presets: [], activeJob: nil, preset: nil,
                           clientName: "", jobName: "", eventDate: nil, camera: "", contributor: "", route: nil,
                           uploadStatus: [], setupMessage: nil)
    }

    private func snapshot(session: SessionID? = nil, source: String = "A001", project: RemoteProjectState? = nil,
                          queue: [RemoteQueueRow] = [], outcome: RemoteOutcome? = nil, operation: UUID? = nil) -> RemoteSnapshot {
        var value = RemoteSnapshot(
            host: host, hostName: "Cart Mac", session: session ?? self.session, takenAt: .now,
            revisions: ResourceRevisions(selection: 1, queue: 1, operation: 1, settings: 1, state: 1),
            mode: AppMode.copyAndVerify.rawValue, verificationMode: .standard,
            cards: [], backups: [], selectedCardID: nil, selectedBackupIDs: [],
            readinessWording: "", readinessStatus: "ready", queue: queue,
            outcome: outcome, safetyClaim: nil, appleDoubleReview: nil,
            settings: RemoteSettings(generateASCMHL: true, copyWorkers: 0, verifyWorkers: 0,
                                     verifyWhileCopying: true, queueNewCardsAutomatically: false,
                                     autoEjectWhenSafe: false, reportSettingsJSON: Data("{}".utf8)),
            operationID: operation)
        value.controls = RemoteTransferControlsState(paused: false, runningQueue: false, pausedCard: nil,
                                                     message: nil, selectedSourceName: source)
        value.controls?.project = project
        return value
    }

    private let action = RemoteProjectAction.prepare(job: nil, client: "Client", title: "Job", date: .distantPast,
                                                     contributor: "Ana", camera: "A", preset: UUID())

    private func submission(_ sender: Sender) -> (RemoteCoordinatorView, RemoteProjectSubmission) {
        let view = RemoteCoordinatorView(sender: sender)
        sender.view = view
        let first = snapshot(project: project())
        view.receive(.snapshot(first), at: .now)
        return (view, RemoteProjectSubmission(remote: view, snapshot: first, state: project()))
    }

    // MARK: - Project form

    @Test func aRefusalStaysInTheFormAndOnlyAcceptanceClosesIt() async {
        let sender = Sender()
        let (_, form) = submission(sender)
        sender.outcome = .rejected(.hostRefused(wording: "This folder preset is no longer available."))
        #expect(await form.prepare(action) == false)
        #expect(form.message == "This folder preset is no longer available.")
        #expect(!form.working)
        sender.outcome = .unknown(reason: "no reply")
        #expect(await form.prepare(action) == false)
        #expect(form.message.contains("Check the Mac before trying again."))
        #expect(sender.sent == 2)
        sender.outcome = .done(.init(request: RequestID(),
            revisions: .init(selection: 1, queue: 1, operation: 1, settings: 1, state: 1)))
        #expect(await form.prepare(action))
        #expect(form.message.isEmpty)
        #expect(sender.sent == 3)
    }

    @Test func aReconnectRefusesTheTapThenLetsTheNextOneUseTheNamedSource() async {
        let sender = Sender()
        let (view, form) = submission(sender)
        sender.outcome = .done(.init(request: RequestID(),
            revisions: .init(selection: 1, queue: 1, operation: 1, settings: 1, state: 1)))
        view.receive(.snapshot(snapshot(session: SessionID(), source: "B002", project: project())), at: .now)
        #expect(await form.prepare(action) == false)
        #expect(sender.sent == 0)
        #expect(form.message.contains("B002"))
        // Nothing is sent until the operator taps again.
        await Task.yield()
        #expect(sender.sent == 0)
        #expect(await form.prepare(action))
        #expect(sender.sent == 1)
    }

    @Test func aCardPreparedByALostRequestIsReportedAfterReconnecting() async {
        let sender = Sender()
        let (view, form) = submission(sender)
        view.receive(.snapshot(snapshot(session: SessionID(), project: project(prepared: true))), at: .now)
        #expect(await form.prepare(action) == false)
        #expect(form.message.contains("already has a prepared card"))
        #expect(form.state.prepared)
        #expect(sender.sent == 0)
    }

    // MARK: - Spoken and shown replies

    @Test func reviewedNamesStartQueueOnlyWhileItIsOffered() {
        let waiting = [row(UUID(), "queued")]
        #expect(RemoteReplyFeedback.reviewed(snapshot(queue: waiting)) == "Reviewed. Tap Start queue to continue.")
        #expect(RemoteReplyFeedback.reviewed(snapshot()) == "Reviewed.")
        #expect(RemoteReplyFeedback.reviewed(snapshot(queue: waiting, operation: UUID())) == "Reviewed.")
    }

    @Test func onlyACardThatFinishesInViewIsSpoken() {
        let id = UUID()
        let result = RemoteOutcome(recordID: id, title: "A001", message: "Verified at transfer", isSuccess: true)
        let running = snapshot(queue: [row(id, "running")], operation: id)
        let finished = snapshot(queue: [row(id, "completed")], outcome: result)
        #expect(RemoteReplyFeedback.newResult(from: running, to: finished) == "A001. Verified at transfer")
        #expect(RemoteReplyFeedback.newResult(from: nil, to: finished) == nil)
        #expect(RemoteReplyFeedback.newResult(from: finished, to: finished) == nil)
        let reconnected = snapshot(session: SessionID(), queue: [row(id, "completed")], outcome: result)
        #expect(RemoteReplyFeedback.newResult(from: running, to: reconnected) == nil)
        // Deleting a newer History row can bring an older result back.
        let newer = UUID()
        let other = RemoteOutcome(recordID: newer, title: "A002", message: "Failed", isSuccess: false)
        let before = snapshot(queue: [row(id, "completed"), row(newer, "failed")], outcome: other)
        #expect(RemoteReplyFeedback.newResult(from: before, to: finished) == nil)
        // A project card has no queue row.
        let projectRun = snapshot(project: project(), operation: UUID())
        #expect(RemoteReplyFeedback.newResult(from: projectRun, to: snapshot(project: project(), outcome: result)) != nil)
        #expect(RemoteReplyFeedback.newResult(from: snapshot(project: project()),
                                             to: snapshot(project: project(), outcome: result)) == nil)
    }

    // MARK: - Reconnect help

    @Test func reconnectHelpStaysThroughTheNextAttemptAndClearsOnConnecting() async throws {
        let pair = RemotePair(client: ClientID(), key: RemoteNetworkKey(), name: "Cart")
        var sockets: [NWConnection] = []
        var ready: [@MainActor (NWConnection) -> Void] = []
        var endings: [@MainActor (String) -> Void] = []
        let session = MobileRemoteSession(loadPairs: { [pair] }, prepareSocket: { _, key in
            (NWConnection(to: key.endpoint, using: key.parameters()), .automatic)
        }, startSocket: { socket, start, end in
            sockets.append(socket)
            ready.append(start)
            endings.append(end)
        })
        session.resume()
        defer { session.suspend() }
        for _ in 0..<100 where sockets.isEmpty { await Task.yield() }
        let end = try #require(endings.first)
        end("Unreachable")
        #expect(session.message.contains("Unreachable"))
        #expect(session.message.contains("removed on the Mac"))
        // The session waits three seconds before it tries again.
        let limit = ContinuousClock.now + .seconds(15)
        while sockets.count < 2, ContinuousClock.now < limit { try await Task.sleep(for: .milliseconds(50)) }
        try #require(sockets.count == 2)
        #expect(session.message.contains("Unreachable"))
        ready[1](sockets[1])
        #expect(session.message.isEmpty)
    }
}
