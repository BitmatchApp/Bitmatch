import BitMatchEngine
import SwiftUI

/// What is chosen on the Mac. The selection revision also moves when a drive
/// comes or goes, which is no reason to warn someone choosing a source.
struct RemoteChosenPlaces: Equatable {
    let card: String?
    let source: String?
    let backups: Set<String>

    init?(_ snapshot: RemoteSnapshot?) {
        guard let snapshot else { return nil }
        card = snapshot.selectedCardID
        source = snapshot.controls?.selectedSourceName
        backups = Set(snapshot.selectedBackupIDs)
    }
}

/// The Mac's drives and shared folders, to choose a source or add a backup.
/// Nothing changes on the Mac until a folder is used.
struct RemoteFolderBrowserView: View {
    @ObservedObject var remote: RemoteCoordinatorView
    let use: RemoteFolderUse
    @Environment(\.dismiss) private var dismiss
    /// The open folders. Screen captures start inside one.
    @State var path: [RemoteFolderEntry] = []
    @State private var choosing = false
    /// The Mac's selection when the browser opened.
    @State private var seenSelection: RemoteChosenPlaces?

    var body: some View {
        NavigationStack(path: $path) {
            list([])
                .navigationTitle(use == .source ? "Choose Source" : "Add Backup")
                .navigationDestination(for: RemoteFolderEntry.self) { folder in
                    // The same page stays while deeper ones are open.
                    list(path.firstIndex(of: folder).map { Array(path.prefix($0 + 1)) } ?? path + [folder])
                        .navigationTitle(folder.name)
                }
        }
        // Stay for the answer to a choice already sent.
        .interactiveDismissDisabled(choosing)
        .onAppear { if seenSelection == nil { seenSelection = RemoteChosenPlaces(remote.snapshot) } }
        // Folder IDs end with the connection.
        .onChange(of: remote.connection) { _, state in if state != .live { dismiss() } }
        .onChange(of: remote.snapshot?.session) { _, _ in dismiss() }
    }

    private func list(_ trail: [RemoteFolderEntry]) -> some View {
        RemoteFolderList(remote: remote, use: use, trail: trail, choosing: $choosing,
                         seenSelection: seenSelection, close: { dismiss() })
    }
}

private struct RemoteFolderList: View {
    @ObservedObject var remote: RemoteCoordinatorView
    let use: RemoteFolderUse
    /// The opened folders down to this one; empty for the list of drives.
    let trail: [RemoteFolderEntry]
    @Binding var choosing: Bool
    let seenSelection: RemoteChosenPlaces?
    let close: () -> Void
    @State private var entries: [RemoteFolderEntry] = []
    @State private var page: RemoteFolderPage?
    @State private var loading = false
    /// The list changed on the Mac while it was being read.
    @State private var loadAgain = false
    /// The changed selection the person was told about for this folder.
    @State private var warnedSelection: RemoteChosenPlaces?
    @State private var problem = ""

    private var folder: RemoteFolderEntry? { trail.last }

    var body: some View {
        List {
            if trail.count > 1 {
                Text(trail.map(\.name).joined(separator: " › "))
                    .font(.footnote).foregroundStyle(.secondary)
                    .accessibilityLabel("Path: " + trail.map(\.name).joined(separator: ", "))
            }
            // Beside the button instead once there is one.
            if !problem.isEmpty, folder == nil || page == nil { problemLabel }
            if folder == nil {
                if page?.needsDriveAccess == true {
                    Text("Allow drive access on the Mac to see its drives: BitMatch Settings → Connections.")
                }
                section("Connected Drives", kind: .drive, empty: page?.needsDriveAccess == true ? nil : "No drives connected")
                section("Shared Folders", kind: .shared, empty: "None available. Add them on the Mac in BitMatch Settings → Connections.")
            } else {
                Section {
                    ForEach(entries) { row($0) }
                    if let page, entries.isEmpty { Text("No folders inside").foregroundStyle(.secondary).id(page.fileCount) }
                    if let cursor = page?.nextCursor {
                        Button("Show more folders") { Task { await load(after: cursor) } }.disabled(loading)
                    }
                } footer: {
                    if let files = page?.fileCount, files > 0 {
                        Text(files == 1 ? "1 file here" : "\(files) files here")
                    }
                }
            }
        }
        .overlay { if loading, page == nil { ProgressView() } }
        .disabled(choosing)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(choosing)
        .refreshable { await load() }
        // Again on return to the drives, which may have changed.
        .onAppear { if page == nil || folder == nil { Task { await load() } } }
        // Drive access was allowed, or a drive came or went.
        .onChange(of: remote.snapshot?.controls?.folderListRevision) { _, _ in
            guard folder == nil else { return }
            if loading { loadAgain = true } else { Task { await load() } }
        }
        // Opposite the back button, which would crowd the title.
        .toolbar { ToolbarItem(placement: folder == nil ? .cancellationAction : .topBarTrailing) { Button("Cancel", action: close).disabled(choosing) } }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let folder, let page { useButton(folder, page) }
        }
    }

    private var problemLabel: some View {
        Label(problem, systemImage: "exclamationmark.triangle").accessibilityIdentifier("remoteFolderProblem")
    }

    @ViewBuilder
    private func section(_ title: String, kind: RemoteFolderEntry.Kind, empty: String?) -> some View {
        let rows = entries.filter { $0.kind == kind }
        if page != nil, !rows.isEmpty || empty != nil {
            Section(title) {
                ForEach(rows) { row($0) }
                if rows.isEmpty, let empty { Text(empty).foregroundStyle(.secondary) }
            }
        }
    }

    private func row(_ entry: RemoteFolderEntry) -> some View {
        NavigationLink(value: entry) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                    if let detail = detail(entry) { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
            } icon: {
                Image(systemName: entry.isCard ? "sdcard" : entry.kind == .drive ? "externaldrive" : "folder")
            }
        }
        .frame(minHeight: 44)
    }

    private func detail(_ entry: RemoteFolderEntry) -> String? {
        func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
        switch (entry.freeBytes, entry.totalBytes) {
        case (let free?, let total?): return size(free) + " free of " + size(total)
        case (nil, let total?): return size(total)
        case (let free?, nil): return size(free) + " free"
        case (nil, nil): return nil
        }
    }

    private func useButton(_ folder: RemoteFolderEntry, _ page: RemoteFolderPage) -> some View {
        VStack(spacing: 6) {
            if !problem.isEmpty { problemLabel.font(.footnote).frame(maxWidth: .infinity, alignment: .leading) }
            Button { choose(folder, shown: remote.snapshot) } label: {
                Group {
                    if choosing { ProgressView() } else { Text(page.isWholeDrive ? "Use Whole Drive" : "Use This Folder") }
                }
                .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .disabled(choosing)
            .accessibilityIdentifier("remoteUseFolder")
            Text(folder.name).font(.footnote).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .padding(.horizontal).padding(.vertical, 10)
        .background(.bar)
    }

    private func load(after cursor: String? = nil) async {
        guard !loading else { return }
        loading = true
        defer {
            loading = false
            if loadAgain { loadAgain = false; Task { await load() } }
        }
        let outcome = await remote.browseFolders(folder?.id, cursor: cursor, from: remote.snapshot)
        guard case .done(let result) = outcome, let data = result.payload,
              let next = try? JSONDecoder().decode(RemoteFolderPage.self, from: data) else {
            say(outcome)
            return
        }
        problem = ""
        entries = cursor == nil ? next.entries : entries + next.entries
        page = next
    }

    private func choose(_ folder: RemoteFolderEntry, shown: RemoteSnapshot?) {
        guard !choosing else { return }
        // A new source replaces the Mac's. Say so when someone changed that
        // behind this sheet; a second tap goes ahead. A backup only adds.
        let current = RemoteChosenPlaces(shown)
        if use == .source, current != seenSelection, current != warnedSelection {
            warnedSelection = current
            return tell("The source or backups changed on the Mac. Tap again to use this folder anyway.")
        }
        choosing = true
        Task {
            defer { choosing = false }
            let outcome = await remote.chooseFolder(folder.id, use: use, from: shown)
            if case .done = outcome { close() } else { say(outcome) }
        }
    }

    private func say(_ outcome: RemoteCommandOutcome) {
        switch outcome {
        case .rejected(.staleRevision), .rejected(.mediaChanged): tell("The Mac’s setup changed. Try again.")
        default: tell(RemoteReplyFeedback.text(for: outcome) ?? "The Mac could not open this folder. Try again.")
        }
    }

    private func tell(_ text: String) {
        problem = text
        AccessibilityNotification.Announcement(problem).post()
    }
}
