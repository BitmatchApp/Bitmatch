import BitMatchEngine
import SwiftUI

/// Sends one Prepare per tap and keeps the form's text until the Mac accepts
/// it. A changed setup or a new connection still refuses the tap. Only then
/// does the next tap use the current setup, which the message has named.
@MainActor
final class RemoteProjectSubmission: ObservableObject {
    @Published private(set) var state: RemoteProjectState
    @Published private(set) var message = ""
    @Published private(set) var working = false
    private let remote: RemoteCoordinatorView
    private var snapshot: RemoteSnapshot

    init(remote: RemoteCoordinatorView, snapshot: RemoteSnapshot, state: RemoteProjectState) {
        self.remote = remote
        self.snapshot = snapshot
        self.state = state
    }

    /// True once the Mac accepted the card and the form can close.
    func prepare(_ action: RemoteProjectAction) async -> Bool {
        guard !working else { return false }
        working = true
        message = ""
        defer { working = false }
        let outcome = await remote.project(action, from: snapshot)
        if case .done = outcome { return true }
        if let text = RemoteReplyFeedback.text(for: outcome) {
            message = text
        } else if let current = remote.snapshot {
            snapshot = current
            if let project = current.controls?.project { state = project }
            message = Self.changedMessage(current)
        } else {
            message = "This request didn’t run because the Mac isn’t connected. Try again when it reconnects."
        }
        return false
    }

    static func changedMessage(_ current: RemoteSnapshot) -> String {
        if current.controls?.project?.prepared == true {
            return "This request didn’t run. The Mac already has a prepared card. Close this form to review it."
        }
        let source = current.controls?.selectedSourceName
            ?? current.cards.first { $0.id == current.selectedCardID }?.name
        return "This request didn’t run. The Mac’s setup changed or the connection restarted. "
            + (source.map { "Source on the Mac: " + $0 + ". " } ?? "No source is selected on the Mac. ")
            + "Check these details before trying again."
    }
}

struct RemoteProjectForm: View {
    @StateObject private var submission: RemoteProjectSubmission
    @Environment(\.dismiss) private var dismiss
    @State private var job: UUID?
    @State private var preset: UUID?
    @State private var client = ""
    @State private var title = ""
    @State private var date = ProjectDay.chosen(Date())
    @State private var camera = ""
    @State private var contributor = ""

    init(remote: RemoteCoordinatorView, snapshot: RemoteSnapshot, state: RemoteProjectState) {
        _submission = StateObject(wrappedValue: RemoteProjectSubmission(remote: remote, snapshot: snapshot, state: state))
    }

    var body: some View {
        let state = submission.state
        NavigationStack {
            Form {
                Picker("Project", selection: $job) {
                    Text("New project").tag(nil as UUID?)
                    ForEach(state.jobs) { Text($0.name).tag(Optional($0.id)) }
                }
                if job == nil {
                    TextField("Client", text: $client)
                    TextField("Job name", text: $title)
                    DatePicker("Event date", selection: Binding(get: { date }, set: { date = ProjectDay.chosen($0) }), displayedComponents: .date)
                }
                TextField("Contributor", text: $contributor)
                TextField("Camera", text: $camera)
                Picker("Folder preset", selection: $preset) {
                    ForEach(state.presets) { Text($0.name).tag(Optional($0.id)) }
                }
                Section {
                    Button("Prepare card on Mac", action: prepare)
                        .disabled(state.prepared || preset == nil || contributor.isEmpty || camera.isEmpty
                                  || (job == nil && (client.isEmpty || title.isEmpty)))
                    if submission.working { ProgressView("Waiting for the Mac…") }
                } footer: {
                    if !submission.message.isEmpty {
                        Text(submission.message)
                            .font(.callout)
                            .foregroundStyle(.primary)
                            .accessibilityIdentifier("remoteProjectMessage")
                    }
                }
            }
            .disabled(submission.working)
            .navigationTitle("Set up project card")
            .toolbar { Button("Cancel") { dismiss() }.disabled(submission.working) }
            .onAppear {
                job = state.activeJob
                preset = state.preset
                date = state.eventDate ?? ProjectDay.chosen(Date())
                contributor = state.contributor
                camera = state.camera
            }
        }
        // A reply always ends the wait, or it times out.
        .interactiveDismissDisabled(submission.working)
    }

    private func prepare() {
        guard let preset else { return }
        let action = RemoteProjectAction.prepare(job: job, client: client, title: title, date: date,
                                                 contributor: contributor, camera: camera, preset: preset)
        Task {
            if await submission.prepare(action) { dismiss() }
            else if !submission.message.isEmpty {
                AccessibilityNotification.Announcement(submission.message).post()
            }
        }
    }
}
