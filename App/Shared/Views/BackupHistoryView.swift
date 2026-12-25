import SwiftUI
import BitMatchEngine
import UniformTypeIdentifiers

/// Keep the text legible in light appearance and the symbol recognizable
/// without relying on color alone.
struct BackupReviewWarning: View {
    let message: String

    var body: some View {
        Label {
            Text(verbatim: message).foregroundStyle(.primary)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }
}

struct BackupHistoryTool: Identifiable {
    let record: LocalTransferRecord
    let sound: Bool
    var id: UUID { record.id }

    func isCurrent(in history: [LocalTransferRecord]) -> Bool {
        guard let index = history.firstIndex(where: { $0.id == id }),
              !history.dropFirst(index + 1).contains(where: { $0.id == id }) else { return false }
        let latest = history[index]
        return latest.revision == record.revision && latest.state == record.state
    }
}

/// These messages describe a single inspection, never a new card verdict.
enum BackupInspectionPresentation {
    static func fileCount(_ count: Int) -> String {
        count == 1 ? "1 recorded file" : "\(count) recorded files"
    }

    static func checked(_ plan: BackupRecoveryPlan, imported: ImportedBackup? = nil) -> String {
        let source = imported.map { " · \($0.folder) · Receipt \($0.id.prefix(10))" } ?? ""
        let reference = imported == nil ? "the saved transfer" : "the imported receipt"
        let size = ByteCountFormatter.string(fromByteCount: plan.totalBytes, countStyle: .file)
        return "Backup \(plan.index + 1)\(source)\n\(fileCount(plan.files.count)) (\(size)) matched the SHA-256 checksums in \(reference). The original card wasn’t checked. Keep it."
    }

    static func recovered(_ receipt: BackupRecoveryReceipt) throws -> String {
        guard receipt.isComplete, receipt.copiedFromBackup == true, let reference = receipt.checkedAgainst else {
            throw BackupRecoveryError.evidence
        }
        let evidence = reference == .importedReceipt ? "the imported receipt" : "the saved transfer"
        return "Recovered \(fileCount(receipt.files.count)) from backup \(receipt.backupIndex + 1) and verified the new copy against \(evidence). The original card wasn’t checked. Keep it.\n\(receipt.destination.path)"
    }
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
        let count: Int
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

    private func canUseRecord(for request: Request) -> Bool {
        let store = coordinator.transferJournal
        guard tool.isCurrent(in: store.records) else { return false }
        if case .recover = request {
            return store.historyAvailable && !store.repairingHistory && store.persistenceError == nil
                && !record.hasPendingReportRecovery
                && store.records.first(where: { $0.id == record.id })?.hasPendingReportRecovery == false
        }
        return true
    }

    private let changedRecord = "This transfer changed or History is unavailable. Close this window and review the latest attempt in History."

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(record.title).font(.headline)
                    Text(record.createdAt, format: .dateTime).foregroundStyle(.secondary)
                    if let concern = SourceFaultLineage.mediaConcern(for: record, in: coordinator.transferJournal.records) {
                        BackupReviewWarning(message: concern)
                    }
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
                if let message { Section { Label(message, systemImage: "checkmark.circle").textSelection(.enabled) } }
                if let issue { Section { BackupReviewWarning(message: issue) } }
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
            issue = nil
            message = nil
            do {
                let url = try result.get()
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
                if let selection, record.destinations.indices.contains(selection),
                   let counts = record.plannedFileCounts, counts.indices.contains(selection), counts[selection] > 0 {
                    Text(BackupInspectionPresentation.fileCount(counts[selection])).font(.callout)
                    Button("Review recovery…") {
                        recoveryReview = .init(index: selection, backup: record.destinations[selection].url,
                                               count: counts[selection], target: target)
                    }
                } else if selection != nil {
                    Text("A complete file plan is required for recovery. Keep all copies.").foregroundStyle(.orange)
                }
            }
        } header: {
            Text("Recover recorded files")
        } footer: {
            Text("BitMatch rechecks the backup, copies the recorded files into a new folder and reads them back. Interrupted copies stay on disk. Keep both drives connected.")
        }
        .disabled(job != nil)
        .confirmationDialog("Recover from this backup?", isPresented: Binding(
            get: { recoveryReview != nil }, set: { if !$0 { recoveryReview = nil } }
        ), presenting: recoveryReview) { review in
            Button("Recover to a new folder") {
                start(.recover(review.index, review.target))
            }
            Button("Cancel", role: .cancel) {}
        } message: { review in
            Text("Copy \(BackupInspectionPresentation.fileCount(review.count)) from backup \(review.index + 1) at \(review.backup.path) into a new folder under \(review.target.url.path). The original card won’t be checked.")
        }
        #elseif os(iOS)
        Section { Text("Recovery needs two separate drives. This device can check files, but it can’t confirm which physical drive holds each folder.") }
        #endif
    }

    private enum Request: Sendable {
        case check(Int), recover(Int, LocalTransferResource), sound
    }

    private enum Inspection: Sendable {
        case sound(Data), verified(String)
    }

    private func start(_ request: Request) {
        guard job == nil else { return }
        issue = nil
        message = nil
        guard canUseRecord(for: request) else { issue = changedRecord; return }
        guard coordinator.beginBackupInspection() else { issue = "Finish the current operation first."; return }
        let record = record, journal = journal
        progress = "Reading the transfer record…"
        job = Task {
            defer { coordinator.endBackupInspection(); job = nil }
            let (updates, sink) = AsyncStream<String>.makeStream(bufferingPolicy: .bufferingNewest(1))
            let reader = Task { for await text in updates { progress = text } }
            defer { sink.finish(); reader.cancel() }
            let worker = Task.detached(priority: .utility) { () throws -> Inspection in
                let update: @Sendable (String, Int, Int) -> Void = { title, done, count in
                    if done == count || done % max(1, count / 1000) == 0 {
                        sink.yield("\(title) · \(done) of \(count) files")
                    }
                }
                switch request {
                case .sound:
                    return .sound(try ProductionSoundReport.csv(record: record) { update("Checking sound", $0, $1) })
                case .check(let index):
                    let plan = try BackupRecoveryPlan(record: record, index: index)
                    try plan.check { update("Checking", $0, $1) }
                    return .verified(BackupInspectionPresentation.checked(plan))
                case .recover(let index, let target):
                    let plan = try BackupRecoveryPlan(record: record, index: index)
                    let receipt = try await plan.recover(to: target, journal: journal) { phase, done, count in
                        switch phase {
                        case .checking: update("Checking backup", done, count)
                        case .copying: update("Copying and reading back", done, count)
                        case .publishing: update("Checking final files", done, count)
                        }
                    }
                    return .verified(try BackupInspectionPresentation.recovered(receipt))
                }
            }
            do {
                let result = try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
                let current = canUseRecord(for: request)
                if !current { issue = changedRecord }
                switch result {
                case .sound(let data):
                    try Task.checkCancellation()
                    if current { export(data) }
                case .verified(let detail):
                    // A published folder and its receipt are durable even if
                    // the original History entry changed during recovery.
                    if case .recover = request { message = detail }
                    else if current { message = detail }
                }
            } catch is CancellationError { issue = "Cancelled. Keep all copies." }
            catch {
                issue = error.localizedDescription
                if case .check(let index) = request {
                    await coordinator.transferJournal.noteFailedBackupCheck(record.id, backup: index, error: error)
                }
            }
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
