import SwiftUI
import BitMatchEngine
import UniformTypeIdentifiers

struct BackupHistoryTool: Identifiable {
    let record: LocalTransferRecord
    let sound: Bool
    var id: UUID { record.id }
}

struct BackupHistoryView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    let tool: BackupHistoryTool
    let journal: URL
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var selection: Int?
    @State private var target: LocalTransferResource?
    #if os(macOS) && DEBUG
    private struct RecoveryReview {
        let index: Int
        let backup: URL
        let target: LocalTransferResource
    }
    @State private var recoveryReview: RecoveryReview?
    #endif
    @State private var picking = false
    @State private var attempts: [BackupRecoveryReceipt] = []
    @State private var historyIssue: String?
    @State private var job: Task<Void, Never>?
    @State private var progress = ""
    @State private var message: String?
    @State private var issue: String?
    @State private var document: TransferHistoryDocument?
    @State private var exporting = false

    private var record: LocalTransferRecord { tool.record }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(record.title).font(.headline)
                    Text(record.createdAt, format: .dateTime).foregroundStyle(.secondary)
                }
                if tool.sound {
                    Section("Production sound") {
                        Text("Connect a verified backup. BitMatch rechecks the SHA-256 of each recording before reading its sound roll, scene, take and track names. Missing timecode stays blank.")
                        Button("Create sound report…") { start(.sound) }
                            .disabled(job != nil)
                    }
                } else {
                    backupOptions
                }
                if job != nil {
                    Section {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(progress).monospacedDigit()
                        }
                        Button("Cancel", role: .cancel) { job?.cancel() }
                    }
                }
                if let message { Section { Label(message, systemImage: "checkmark.circle") } }
                if let issue { Section { Label(issue, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) } }
                if let historyIssue { Section { Text(historyIssue) } }
                if !attempts.isEmpty {
                    Section("Recovery attempts") {
                        ForEach(attempts) { receipt in
                            VStack(alignment: .leading, spacing: 5) {
                                Text(receipt.startedAt, format: .dateTime).font(.headline)
                                Text(receipt.isComplete ? "Verified against the earlier record using a backup" :
                                        receipt.failure ?? "Interrupted. Keep all copies.")
                                Text(receipt.destination.path).font(.caption).textSelection(.enabled)
                                Text("From backup \(receipt.backupIndex + 1) · \(receipt.backupName)")
                                Text("\(receipt.files.count) recorded files · SHA-256 · Original card not checked")
                                    .font(.caption).foregroundStyle(.secondary)
                                Button("Export recovery record…") {
                                    do { try export(receipt.json()) } catch { issue = error.localizedDescription }
                                }.disabled(job != nil)
                            }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            #if os(macOS) && DEBUG
            .navigationTitle(tool.sound ? "Sound report" : "Backup recovery")
            #else
            .navigationTitle(tool.sound ? "Sound report" : "Check a backup")
            #endif
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }.disabled(job != nil)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 520, minHeight: 480, idealHeight: 575)
        #endif
        .interactiveDismissDisabled(job != nil)
        .task { if !tool.sound { await refresh() } }
        .onDisappear { job?.cancel() }
        #if os(iOS)
        .onChange(of: scenePhase) { _, phase in if phase == .background { job?.cancel() } }
        #endif
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            guard job == nil else { return }
            target = nil
            do {
                let url = try result.get()
                issue = nil
                message = nil
                progress = "Checking the destination…"
                job = Task {
                    defer { job = nil }
                    do {
                        let resource = try await coordinator.selectionWorker.perform(
                            mountKey: DriveAccessWorker.mountKey(for: url), jobKey: UUID().uuidString
                        ) { try LocalTransferResource(url: url) }
                        try Task.checkCancellation()
                        target = resource
                    } catch is CancellationError { return }
                    catch { issue = error.localizedDescription }
                }
            } catch { issue = error.localizedDescription }
        }
        .fileExporter(isPresented: $exporting, document: document,
                      contentType: tool.sound ? .commaSeparatedText : .json,
                      defaultFilename: tool.sound ? "BitMatch-sound" : "BitMatch-recovery") { result in
            if case .failure(let error) = result { issue = error.localizedDescription }
        }
    }

    @ViewBuilder private var backupOptions: some View {
        Section {
            Picker("Read from", selection: $selection) {
                Text("Choose a backup").tag(Int?.none)
                ForEach(record.destinations.indices, id: \.self) { i in
                    Text("Backup \(i + 1) · \(record.destinations[i].url.lastPathComponent)").tag(Optional(i))
                }
            }
            .onChange(of: selection) { _, _ in issue = nil; message = nil; target = nil }
            if let selection, record.destinations.indices.contains(selection) {
                Text(record.destinations[selection].url.path).font(.caption).textSelection(.enabled)
            }
            Button("Check recorded files") { if let selection { start(.check(selection)) } }
                .disabled(selection == nil)
        } header: {
            Text("Original backup")
        } footer: {
            Text("Check each recorded file against its saved SHA-256 without the card. Keep the card even if every file matches.")
        }
        .disabled(job != nil)
        #if os(macOS) && DEBUG
        // Keep physical publication in development builds until the hardware
        // fault matrix in SIBLING_REPAIR_DESIGN.md has passed.
        Section {
            Button("Choose folder on a separate drive…") { picking = true }
            if let target {
                Text(target.url.path).font(.caption).textSelection(.enabled)
                if let selection, let counts = record.plannedFileCounts, counts.indices.contains(selection) {
                    let count = counts[selection]
                    Text(count == 1 ? "1 recorded file" : "\(count) recorded files")
                        .font(.callout)
                }
                Button("Review recovery…") {
                    guard let selection, record.destinations.indices.contains(selection) else { return }
                    recoveryReview = .init(index: selection, backup: record.destinations[selection].url, target: target)
                }
                .disabled(selection == nil)
                .confirmationDialog("Recover from this backup?", isPresented: Binding(
                    get: { recoveryReview != nil }, set: { if !$0 { recoveryReview = nil } }
                ), presenting: recoveryReview) { review in
                    Button("Recover to a new folder") {
                        start(.recover(review.index, review.target))
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { review in
                    Text("Read backup \(review.index + 1) at \(review.backup.path) and create a new folder under \(review.target.url.path). Only recorded files are included. The original card won’t be checked.")
                }
            }
        } header: {
            Text("Recover recorded files")
        } footer: {
            Text("BitMatch rechecks the backup, copies the recorded files into a new folder and reads them back. Interrupted copies stay on disk. Keep both drives connected.")
        }
        .disabled(job != nil)
        #elseif os(iOS)
        Section { Text("Recovery needs two separate drives. This device can check files, but it can’t confirm which physical drive holds each folder.") }
        #endif
    }

    private enum Request: Sendable {
        case check(Int), recover(Int, LocalTransferResource), sound
    }

    private func start(_ request: Request) {
        guard job == nil else { return }
        if case .recover(let index, _) = request {
            guard record.destinations.indices.contains(index),
                  !coordinator.transferJournal.repairingHistory, coordinator.transferJournal.persistenceError == nil,
                  let latest = coordinator.transferJournal.records.first(where: { $0.id == record.id }),
                  latest.revision == record.revision, latest.state == record.state,
                  !latest.hasPendingReportRecovery, coordinator.transferJournal.historyAvailable else {
                issue = "This transfer changed. Close this window and review the latest attempt in History."
                return
            }
        }
        issue = nil
        message = nil
        guard coordinator.beginBackupInspection() else { issue = "Finish the current operation first."; return }
        let record = record, journal = journal
        progress = "Reading the transfer record…"
        job = Task {
            defer { coordinator.endBackupInspection(); job = nil }
            let (updates, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let reader = Task { for await text in updates { progress = text } }
            defer { sink.finish(); reader.cancel() }
            let worker = Task.detached(priority: .utility) { () throws -> Data? in
                let update: @Sendable (String, Int, Int) -> Void = { title, done, count in
                    if done == count || done % max(1, count / 1000) == 0 {
                        sink.yield("\(title) · \(done) of \(count) files")
                    }
                }
                switch request {
                case .sound:
                    return try ProductionSoundReport.csv(record: record) { update("Checking sound", $0, $1) }
                case .check(let index):
                    try BackupRecoveryPlan(record: record, index: index).check { update("Checking", $0, $1) }
                case .recover(let index, let target):
                    let plan = try BackupRecoveryPlan(record: record, index: index)
                    _ = try await plan.recover(to: target, journal: journal) { phase, done, count in
                        switch phase {
                        case .checking: update("Checking backup", done, count)
                        case .copying: update("Copying and reading back", done, count)
                        case .publishing: update("Checking final files", done, count)
                        }
                    }
                }
                return nil
            }
            do {
                let data = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                if let data { try Task.checkCancellation(); export(data) }
                else if case .check = request { message = "All recorded files matched their saved SHA-256 checksums." }
                else { message = "New copy verified against the earlier record using a backup. Keep the original card." }
            } catch is CancellationError { issue = "Cancelled. Keep all copies." }
            catch { issue = error.localizedDescription }
            if !tool.sound { await refresh() }
        }
        coordinator.trackBackupInspection(job)
    }

    private func export(_ data: Data) {
        document = TransferHistoryDocument(data: data)
        exporting = true
    }

    private func refresh() async {
        let journal = journal, id = record.id
        do {
            let history = try await Task.detached { try BackupRecoveryReceipt.loadHistory(journal: journal, transferID: id) }.value
            attempts = history.attempts
            historyIssue = history.unreadable == 0 ? nil : "Some recovery records couldn’t be read. History may be incomplete."
        } catch { historyIssue = "Couldn’t read recovery history. \(error.localizedDescription)" }
    }
}
