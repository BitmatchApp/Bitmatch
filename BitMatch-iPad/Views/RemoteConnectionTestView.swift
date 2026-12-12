import BitMatchEngine
import SwiftUI

/// A measurement belongs to one live connection. The controller can recover
/// before an old async request returns, so match both request and session.
struct RemoteConnectionCheck {
    struct Attempt: Equatable {
        let id = UUID()
        let session: SessionID
        let started: ContinuousClock.Instant
        let interfaces: String
    }

    enum Result: Equatable {
        case idle
        case noReply
        case replied(elapsed: Duration, interfaces: String, changed: Bool)
    }

    private(set) var session: SessionID?
    private(set) var attempt: Attempt?
    private(set) var result = Result.idle
    private(set) var recovery: Duration?
    private var disconnectedAt: ContinuousClock.Instant?

    mutating func observe(_ next: SessionID?, at now: ContinuousClock.Instant = .now) {
        guard session != next else { return }
        session = next
        attempt = nil
        result = .idle
        if next == nil {
            disconnectedAt = now
            recovery = nil
        } else {
            recovery = disconnectedAt?.duration(to: now)
            disconnectedAt = nil
        }
    }

    mutating func begin(interfaces: String, at now: ContinuousClock.Instant = .now) {
        guard let session, attempt == nil else { return }
        result = .idle
        attempt = Attempt(session: session, started: now, interfaces: interfaces)
    }

    /// An empty History page is a valid reply. A missing or unreadable
    /// response must not count as a successful round trip.
    static func receivedHistory(_ reply: RemoteCommandOutcome) -> Bool {
        guard case .done(let result) = reply, let data = result.payload else { return false }
        return (try? JSONDecoder().decode([RemoteQueueRow].self, from: data)) != nil
    }

    mutating func finish(_ request: Attempt, success: Bool, interfaces: String,
                         at now: ContinuousClock.Instant = .now) {
        guard attempt == request, session == request.session else { return }
        attempt = nil
        result = success ? .replied(elapsed: request.started.duration(to: now), interfaces: interfaces,
                                   changed: request.interfaces != interfaces) : .noReply
    }
}

struct RemoteConnectionTestView: View {
    @ObservedObject var remote: RemoteCoordinatorView
    let interfaces: () -> String
    @Environment(\.dismiss) private var dismiss
    @State private var check = RemoteConnectionCheck()

    private var liveSession: SessionID? {
        remote.connection == .live ? remote.snapshot?.session : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Mac") {
                    if liveSession != nil, let name = remote.snapshot?.hostName {
                        Label("Connected to " + name, systemImage: "link")
                    } else {
                        Label("Waiting for the Mac…", systemImage: "arrow.triangle.2.circlepath")
                    }
                    if let recovery = check.recovery {
                        LabeledContent("Reconnected in", value: recovery.formatted(.units(allowed: [.seconds, .milliseconds])))
                    }
                }
                Section {
                    Button("Check connection") { check.begin(interfaces: interfaces()) }
                        .disabled(liveSession == nil || check.attempt != nil)
                    if check.attempt != nil { ProgressView("Waiting for a reply…") }
                    if check.session == liveSession {
                        switch check.result {
                        case .idle: EmptyView()
                        case .noReply:
                            Text("No successful reply. Check the Mac and try again.")
                        case .replied(let elapsed, let path, let changed):
                            LabeledContent("Mac replied in", value: elapsed.formatted(.units(allowed: [.milliseconds])))
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("remoteCheckReply")
                            LabeledContent("Interfaces at reply", value: displayNames(path))
                            if changed { Text("The connection changed during this check. Run it again.") }
                        }
                    }
                } footer: {
                    Text("This reads one page of Mac history and discards it. No transfer starts or changes.")
                }
                Section {
                    DisclosureGroup("How do I check a USB cable?") {
                        Text("Before a job, connect a data cable and approve any trust prompts. Keep this screen open.")
                        Text("With no other network in use, turn off Wi-Fi on both devices. Wait for the Mac to reconnect, then check again. Restore Wi-Fi when you finish.")
                        Text("The cable can charge your device even if it provides no network. An Ethernet label alone cannot confirm USB.")
                    }
                }
            }
            .navigationTitle("Connection test")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .onChange(of: liveSession, initial: true) { _, session in check.observe(session) }
        .task(id: check.attempt?.id) {
            guard let request = check.attempt, request.session == liveSession else { return }
            let reply = await remote.history(after: nil)
            guard !Task.isCancelled, request.session == liveSession else { return }
            check.finish(request, success: RemoteConnectionCheck.receivedHistory(reply), interfaces: interfaces())
        }
    }

    private func displayNames(_ paths: String) -> String {
        paths.split(separator: ",").map { type in
            switch type {
            case "wifi": "Wi-Fi"
            case "ethernet": "Ethernet"
            default: type.capitalized
            }
        }.joined(separator: ", ")
    }
}
