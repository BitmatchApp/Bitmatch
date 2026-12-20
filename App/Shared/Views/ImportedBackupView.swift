import SwiftUI
import BitMatchEngine
import UniformTypeIdentifiers

/// The imported library has no route into queue, retry, eject or ParaShoot.
struct ImportedBackupView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let journal: URL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var index: ImportedBackup.Index?
    @State private var loading = true
    @State private var picking = false
    @State private var recovering: ImportedBackup?
    #if os(macOS) && DEBUG
    private struct RecoveryReview {
        let item: ImportedBackup
        let destination: LocalTransferResource
    }
    @State private var recoveryReview: RecoveryReview?
    #endif
    @State private var worker: Task<Void, Never>?
    @State private var status = ""
    @State private var note: String?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button {
                        recovering = nil
                        picking = true
                    } label: { Label("Choose backup folder…", systemImage: "externaldrive") }
                    .disabled(loading || worker != nil)
                } footer: {
                    Text("Choose the destination folder that contains Reports. Imported records stay separate from transfers made here. A matching receipt alone can’t prove that a card is safe to clear.")
                }
                if worker != nil {
                    Section {
                        HStack { ProgressView().controlSize(.small); Text(status).monospacedDigit() }
                        Button("Cancel", role: .cancel) { worker?.cancel() }
                    }
                }
                if let problem { Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
                if let note { Section { Text(note) } }
                if let index {
                    if index.rejected > 0 {
                        Section { Text("\(index.rejected) saved records couldn’t be read. Reimport their backup folders.") }
                    }
                    ForEach(index.items) { item in
                        entry(item, conflict: index.conflicts.contains(item.transferID))
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("History from a backup")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(worker != nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 455, idealWidth: 520, minHeight: 410, idealHeight: 580)
        #endif
        .interactiveDismissDisabled(worker != nil)
        .onDisappear { worker?.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase == .background { worker?.cancel() } }
        .task { await refresh(); loading = false }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            defer { recovering = nil }
            guard worker == nil else { return }
            do {
                let url = try result.get()
                #if os(macOS) && DEBUG
                if let recovering {
                    status = "Checking the destination…"
                    note = nil
                    problem = nil
                    worker = Task {
                        defer { worker = nil }
                        do {
                            let destination = try await coordinator.selectionWorker.perform(
                                mountKey: DriveAccessWorker.mountKey(for: url), jobKey: UUID().uuidString
                            ) { try LocalTransferResource(url: url) }
                            try Task.checkCancellation()
                            recoveryReview = RecoveryReview(item: recovering, destination: destination)
                        } catch is CancellationError { return }
                        catch { problem = error.localizedDescription }
                    }
                    return
                }
                #endif
                run(.scan(url))
            } catch { problem = error.localizedDescription }
        }
        #if os(macOS) && DEBUG
        .confirmationDialog("Recover from an imported receipt?", isPresented: Binding(
            get: { recoveryReview != nil }, set: { if !$0 { recoveryReview = nil } }
        ), presenting: recoveryReview) { review in
            Button("Recover to a new folder") {
                run(.recover(review.item, review.destination))
            }
            Button("Cancel", role: .cancel) {}
        } message: { review in
            Text("Check \(review.item.fileCount) recorded files from \(review.item.folder) against the imported receipt and copy them under \(review.destination.url.path). Confirm the receipt’s origin. The original card won’t be checked.")
        }
        #endif
    }

    @ViewBuilder
    private func entry(_ item: ImportedBackup, conflict: Bool) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 5) {
                Text("\(item.folder) · Backup \(item.index + 1)").font(.headline)
                Text(item.finished, format: .dateTime).foregroundStyle(.secondary)
                Text(item.fileCount == 1 ? "1 recorded file · SHA-256" : "\(item.fileCount) recorded files · SHA-256")
                Text(item.firstFile).font(.caption).textSelection(.enabled)
                if item.hadIssues { Text("The transfer had issues or was a retry. Keep all copies.").foregroundStyle(.orange) }
                if item.omittedCount > 0 { Text("\(item.omittedCount) paths outside the recorded selection") }
            }
            if conflict {
                Label("Receipts disagree for this transfer. Keep both copies and compare folders.", systemImage: "exclamationmark.triangle")
            } else {
                Button("Check recorded files") { run(.check(item)) }
                #if os(macOS) && DEBUG
                if item.canIdentifySourceVolume {
                    Button("Recover to a new folder on another drive…") {
                        recovering = item
                        picking = true
                    }
                }
                #endif
            }
        } footer: {
            Text("Transfer \(item.transferID.uuidString.prefix(8)) · Receipt \(item.id.prefix(10))")
                .textSelection(.enabled)
        }
        .disabled(worker != nil)
    }

    private enum Request: Sendable {
        case scan(URL), check(ImportedBackup), recover(ImportedBackup, LocalTransferResource)
    }

    private func refresh() async {
        let file = journal
        do { index = try await Task.detached(priority: .utility) { try ImportedBackup.load(journal: file) }.value }
        catch { problem = error.localizedDescription }
    }

    private func run(_ request: Request) {
        guard worker == nil, coordinator.beginBackupInspection() else {
            problem = "Finish the current operation first."
            return
        }
        let file = journal
        note = nil
        problem = nil
        status = "Reading backup records…"
        worker = Task {
            defer { coordinator.endBackupInspection(); worker = nil }
            let (stream, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let updates = Task { for await value in stream { status = value } }
            defer { sink.finish(); updates.cancel() }
            let task = Task.detached(priority: .utility) { () throws -> String in
                let update: @Sendable (String, Int, Int) -> Void = { label, count, total in
                    if count == total || count % max(1, total / 500) == 0 {
                        sink.yield("\(label) · \(count) of \(total)")
                    }
                }
                switch request {
                case .scan(let root):
                    let result = try ImportedBackup.scan(root, journal: file)
                    if result.added == 0 && result.rejected == 0 {
                        return "No portable receipts here. Choose the folder above Reports. Older transfers may only have an MHL for Check."
                    }
                    let summary = result.added == 1 ? "1 receipt read." : "\(result.added) receipts read."
                    return result.rejected > 0 ? summary + " \(result.rejected) unreadable." : summary
                case .check(let item):
                    try item.plan().check { update("Checking", $0, $1) }
                    return "All recorded files in \(item.folder), backup \(item.index + 1), match the imported receipt. Keep the original card."
                case .recover(let item, let target):
                    let latest = try ImportedBackup.load(journal: file)
                    guard !latest.conflicts.contains(item.transferID),
                          latest.items.contains(where: { $0.id == item.id && $0.transferID == item.transferID }) else {
                        throw BackupRecoveryError.evidence
                    }
                    let attempts = ImportedBackup.directory(journal: file).appendingPathComponent("attempts.json")
                    let receipt = try await item.plan().recover(to: target, journal: attempts) { phase, count, total in
                        switch phase {
                        case .checking: update("Checking backup", count, total)
                        case .copying: update("Copying and reading back", count, total)
                        case .publishing: update("Checking final files", count, total)
                        }
                    }
                    return "Recovered from backup using the imported receipt. Checked the recorded files in \(receipt.destination.lastPathComponent). Keep the original card."
                }
            }
            do { note = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() } }
            catch is CancellationError { problem = "Cancelled. Keep all copies." }
            catch { problem = error.localizedDescription }
            await refresh()
        }
        coordinator.trackBackupInspection(worker)
    }
}
