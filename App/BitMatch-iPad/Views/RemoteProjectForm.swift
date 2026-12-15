import BitMatchEngine
import SwiftUI

struct RemoteProjectForm: View {
    let state: RemoteProjectState
    let prepare: (RemoteProjectAction) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var job: UUID?
    @State private var preset: UUID?
    @State private var client = ""
    @State private var title = ""
    @State private var date = Date()
    @State private var camera = ""
    @State private var contributor = ""

    var body: some View {
        NavigationStack {
            Form {
                Picker("Project", selection: $job) {
                    Text("New project").tag(nil as UUID?)
                    ForEach(state.jobs) { Text($0.name).tag(Optional($0.id)) }
                }
                if job == nil {
                    TextField("Client", text: $client)
                    TextField("Job name", text: $title)
                    DatePicker("Event date", selection: $date, displayedComponents: .date)
                }
                TextField("Contributor", text: $contributor)
                TextField("Camera", text: $camera)
                Picker("Folder preset", selection: $preset) {
                    ForEach(state.presets) { Text($0.name).tag(Optional($0.id)) }
                }
                Button("Prepare card on Mac") {
                    guard let preset else { return }
                    dismiss()
                    prepare(.prepare(job: job, client: client, title: title, date: date,
                                     contributor: contributor, camera: camera, preset: preset))
                }.disabled(preset == nil || contributor.isEmpty || camera.isEmpty || (job == nil && (client.isEmpty || title.isEmpty)))
            }
            .navigationTitle("Set up project card")
            .toolbar { Button("Cancel") { dismiss() } }
            .onAppear {
                job = state.activeJob
                preset = state.preset
                date = state.eventDate ?? Date()
                contributor = state.contributor
                camera = state.camera
            }
        }
    }
}
