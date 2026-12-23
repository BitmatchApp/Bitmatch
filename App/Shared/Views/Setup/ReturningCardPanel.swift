#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import SwiftUI
import Combine
import BitMatchEngine
#if os(macOS)
import AppKit
#endif

/// One owner per coordinator. This optional check yields to real work. It
/// never takes the admission lock used by an explicit History inspection.
@MainActor
final class ReturningCardCheck: ObservableObject {
    struct Selection {
        struct Key: Equatable {
            let generation: Int
            let transfer: UUID
            let revision: UInt64?
        }
        let source: LocalTransferResource
        let record: LocalTransferRecord
        let generation: Int
        var priorConcern: String? = nil

        static func warning(for record: LocalTransferRecord, in history: [LocalTransferRecord]) -> String? {
            if let concern = TransferLibraryPresentation.recordingReviewMessage(for: record, in: history) { return concern }
            guard record.state == .completed,
                  SourceFaultLineage.assess(for: record, in: history).preventsSafeToEraseClaim else { return nil }
            return "An earlier attempt needs review in History. Keep the card."
        }

        // A recording warning and the transfer outcome are independent.
        var attemptIssue: String? {
            switch record.state {
            case .failed: "The last transfer failed. Keep the card and review History."
            case .cancelled: "The last transfer was cancelled. Keep the card."
            case .interrupted: "The last transfer was interrupted. Keep the card."
            case .issues: "The last transfer needs review in History. Keep the card."
            case .completed, .queued, .running: nil
            }
        }

        var eligible: Bool {
            !record.hasPendingReportRecovery && record.verificationMode != .quick
                && (record.state == .completed || record.state == .issues)
        }
        var key: Key { .init(generation: generation, transfer: record.id, revision: record.revision) }
    }

    enum Phase {
        case recognized, checking(CardCoverage.Progress?), finished(CardCoverage.Snapshot), stopped, stale, changed, unavailable, busy
    }

    @Published private(set) var phase = Phase.recognized
    private(set) var key: Selection.Key?
    private let worker: DriveAccessWorker
    private let jobKey = UUID().uuidString
    private var lastAutomatic: Selection.Key?
    private var stoppedByUser: Selection.Key?
    private(set) var isAutomatic = false

    init(worker: DriveAccessWorker) { self.worker = worker }

    func suspendForBackground() {
        guard key != nil else { return }
        stop(.stale)
    }

    func stopByUser() {
        stoppedByUser = key
        stop()
    }

    private var task: Task<Void, Never>?
    private var watcher: LiveCardObservation?
    private var generation = 0

    func stop(_ reason: Phase = .stopped) {
        generation &+= 1
        task?.cancel()
        if task != nil { worker.cancel(jobKey: jobKey) }
        task = nil
        watcher = nil
        key = nil
        isAutomatic = false
        phase = reason
    }

    static func failurePhase(_ error: Error) -> Phase {
        if case BackupRecoveryError.conflict = error { return .changed }
        return error is DriveAccessWorker.WorkerError ? .busy : .unavailable
    }

    func start(_ input: Selection, automatic: Bool, reconnected: Bool = false) {
        if automatic {
            guard stoppedByUser != input.key, reconnected || lastAutomatic != input.key else { return }
        } else {
            stoppedByUser = nil
        }
        lastAutomatic = input.key
        stop(.recognized)
        let current = generation
        key = input.key
        isAutomatic = automatic
        guard input.eligible else {
            phase = .unavailable
            return
        }
        let source = input.source
        let record = input.record
        let keys = Set(([source] + record.destinations).map { DriveAccessWorker.mountKey(for: $0.url) })
        task = Task(priority: .utility) { [weak self, worker, jobKey] in
            do {
                if automatic { try await Task.sleep(for: .seconds(1.5)) }
                #if os(macOS)
                // A manual Recheck can follow a Finder edit immediately.
                // Let coalesced events for that edit settle before starting
                // observation. Never ignore events once the read begins.
                if !automatic { try await Task.sleep(for: .milliseconds(350)) }
                #endif
                try Task.checkCancellation()
                guard self?.generation == current else { return }
                self?.phase = .checking(nil)
                #if os(macOS)
                // Observe before the first read. A change to an earlier
                // backup can arrive while we are checking a later one.
                // A fallback timer is not a change and must not abort a
                // long-running read. Restart it with the final snapshot.
                self?.watcher = LiveCardObservation(record: record) { [weak self] changed in
                    guard changed, self?.generation == current else { return }
                    self?.stop(.changed)
                }
                #endif
                let (updates, sink) = AsyncStream<CardCoverage.Progress>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let reader = Task { @MainActor [weak self] in
                    for await update in updates {
                        guard !Task.isCancelled, let self, self.generation == current,
                              case .checking = self.phase else { return }
                        self.phase = .checking(update)
                    }
                }
                defer { sink.finish(); reader.cancel() }
                let result = try await worker.performCancellable(mountKeys: keys, jobKey: jobKey) { check in
                    try CardCoverage.inspect(source: source, record: record, checkCancellation: check,
                                             progress: { sink.yield($0) })
                }
                sink.finish()
                reader.cancel()
                try Task.checkCancellation()
                guard self?.generation == current else { return }
                self?.phase = .finished(result)
                self?.watcher = LiveCardObservation(record: record) { [weak self] _ in
                    guard self?.generation == current else { return }
                    self?.stop(.stale)
                }
                // A snapshot is useful for this visit only. Never run a
                // timer-driven hashing loop against the crew's drives.
                try await Task.sleep(for: .seconds(120))
                if self?.generation == current { self?.stop(.stale) }
            } catch {
                guard !Task.isCancelled, self?.generation == current else { return }
                self?.stop(Self.failurePhase(error))
            }
        }
    }
}

struct ReturningCardPanel: View {
    let input: ReturningCardCheck.Selection
    @ObservedObject var check: ReturningCardCheck
    /// "Backed up before to … on …", when it describes this same transfer.
    var priorBackupLine: String? = nil
    @ObservedObject private var experiments = ExperimentPreferences.shared
    @Environment(\.scenePhase) private var scenePhase
    private struct Review: Identifiable {
        let id = UUID()
        let result: CardCoverage.Snapshot
        let record: LocalTransferRecord
    }

    @State private var review: Review?

    private var selection: ReturningCardCheck.Selection? {
        scenePhase == .background ? nil : input
    }

    var body: some View {
        let input = selection
        VStack(alignment: .leading, spacing: 9) {
            if let input {
                HStack {
                    Text("Backup coverage")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 4)
                    if input.eligible {
                        if check.key == input.key && checkInProgress {
                            Button("Stop") { check.stopByUser() }
                                .accessibilityLabel("Stop checking backup coverage")
                        } else {
                            Button(check.key == input.key ? "Recheck" : "Check backups") {
                                check.start(input, automatic: false)
                            }.accessibilityLabel("Check backup coverage")
                        }
                    }
                }
                if let warning = input.record.sourceMediaConcern ?? input.priorConcern {
                    BackupReviewWarning(message: warning)
                }
                if let issue = input.attemptIssue { Text(issue) }
                if let priorBackupLine { Text(priorBackupLine) }
                if !input.eligible {
                    Text(input.record.verificationMode == .quick
                         ? "The last transfer used Quick. Use Standard or Paranoid to record checksums."
                         : "No complete comparison is available from the last attempt.")
                } else if check.key == input.key {
                    status(for: input.record)
                } else {
                    switch check.phase {
                    case .busy: Text("Drives are busy. Recheck after other work finishes.")
                    case .stopped: Text("No current result. Choose Check backups when ready.")
                    case .stale: Text("The previous check is no longer current. Choose Check backups to run it again.")
                    case .changed: Text("Files may have changed. Recheck when the card and backups are idle.")
                    case .unavailable: Text("Couldn’t finish checking. Make sure the card and backup folders are available and idle, then recheck.")
                    default:
                        if priorBackupLine == nil { Text("Previous transfer found in History.") }
                    }
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.16)))
        .sheet(item: $review) { captured in
            differenceList(captured.result, record: captured.record)
        }
        .onChange(of: self.input.key, initial: true) { _, _ in
            review = nil
            if let input, experiments.enabled.contains(.returningCards) {
                check.start(input, automatic: true)
            } else {
                check.stop(.recognized)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            // Returning to the app must never start a fresh full-card read.
            if phase == .background { check.suspendForBackground() }
        }
        .onChange(of: experiments.enabled.contains(.returningCards)) { _, enabled in
            if !enabled && check.isAutomatic { check.stop() }
            if enabled, let input, check.key == nil {
                check.start(input, automatic: true, reconnected: true)
            }
        }
        .onDisappear { check.stop() }
        #if os(macOS)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willUnmountNotification)
            .merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification))) { event in
            guard let input, let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                  ([input.source] + input.record.destinations).contains(where: {
                      DriveAccessWorker.mountKey(for: $0.url) == volume.path
                  }) else { return }
            check.stop(.stale)
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { event in
            guard experiments.enabled.contains(.returningCards),
                  let input, let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                  input.record.destinations.contains(where: {
                      DriveAccessWorker.mountKey(for: $0.url) == volume.path
                  }) else { return }
            check.start(input, automatic: true, reconnected: true)
        }
        #endif
    }

    private var checkInProgress: Bool {
        switch check.phase {
        case .recognized, .checking: true
        default: false
        }
    }

    @ViewBuilder private func status(for record: LocalTransferRecord) -> some View {
        switch check.phase {
        case .recognized:
            Text("Previous transfer found. Checking connected backups shortly.")
        case .checking(let update):
            if let update, update.unrecordedCount > 0 {
                warning(Self.additions(update.unrecordedCount))
            }
            let stage = Self.stageTitle(update?.stage ?? .inventory)
            if let fraction = update?.fraction {
                ProgressView(value: fraction) {
                    HStack {
                        Text(verbatim: stage)
                        Spacer(minLength: 6)
                        Text("\(Int(fraction * 100))%").monospacedDigit()
                    }
                }
                .accessibilityLabel(Text(verbatim: stage))
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: stage)
                }
            }
        case .finished(let result):
            coverageHeadline(result)
            if let storage = result.storage {
                if !storage.onSourceDrive.isEmpty {
                    warning(Self.sourceDriveWarning(storage.onSourceDrive))
                }
                if !storage.sharingAnotherBackup.isEmpty {
                    warning(Self.sharedDriveWarning(storage.sharingAnotherBackup))
                }
                if storage.separationUnknown {
                    Text("BitMatch can’t confirm separate drives for every folder.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 7) {
                ForEach(result.backups, id: \.index) { backup in
                    if backup.index != 0 { Divider() }
                    let name = record.destinations[backup.index].url.lastPathComponent
                    let title = Text(verbatim: "\(backup.index + 1) · \(name)").fontWeight(.medium)
                    let value = Text(verbatim: Self.summary(backup, total: result.sourceCount))
                        .monospacedDigit().foregroundStyle(.secondary)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            title.fixedSize()
                            Spacer(minLength: 0)
                            value.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            title
                            value
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            if !result.sourceDifferences.isEmpty || result.backups.contains(where: { !$0.differences.isEmpty }) {
                Button("Review differences…") {
                    review = Review(result: result, record: record)
                }
            }
            if result.skippedFinderFiles > 0 {
                Text("Finder view files omitted · \(result.skippedFinderFiles)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            let time = result.checkedAt.formatted(date: .omitted, time: .standard)
            Text(result.withoutMatch == nil
                 ? "No files confirmed. Keep the original card."
                 : "Checked at \(time) · Selected files only. Keep the card.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .unavailable: Text("The latest transfer has no usable verification record.")
        case .stopped, .stale, .changed, .busy: EmptyView()
        }
    }

    static func stageTitle(_ stage: CardCoverage.Progress.Stage) -> String {
        switch stage {
        case .inventory: "Comparing file lists…"
        case .source: "Reading the source…"
        case .backup(let index): "Checking backup \(index + 1)…"
        case .confirming: "Checking for changes…"
        }
    }

    static func additions(_ added: Int) -> String {
        added == 1 ? "1 file wasn’t in the last transfer" : "\(added) files weren’t in the last transfer"
    }

    private static func folders(_ indexes: [Int]) -> String {
        let numbers = indexes.map { String($0 + 1) }.formatted(.list(type: .and))
        return indexes.count == 1 ? "Folder \(numbers)" : "Folders \(numbers)"
    }

    static func sourceDriveWarning(_ indexes: [Int]) -> String {
        let verb = indexes.count == 1 ? "appears" : "appear"
        return "\(folders(indexes)) \(verb) to be on the source drive. Keep a copy on another drive."
    }

    static func sharedDriveWarning(_ indexes: [Int]) -> String {
        if indexes.count == 2 {
            return "\(folders(indexes)) appear to share a drive. One drive failure could lose both."
        }
        return "Some backups appear to share storage. Check \(folders(indexes).lowercased()) before relying on separate copies."
    }

    private func warning(_ message: String) -> some View {
        Label {
            Text(verbatim: message).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    @ViewBuilder private func coverageHeadline(_ result: CardCoverage.Snapshot) -> some View {
        let added = result.sourceDifferences.lazy.filter { $0.reason == .unrecorded }.count
        if result.inventoryOnly {
            if added > 0 { warning(Self.additions(added)) }
            else if !result.sourceDifferences.isEmpty { warning("The source differs from the last transfer.") }
            Text("Compared names and sizes only. Reconnect a backup to check its contents.")
        } else if let total = result.sourceCount, let gaps = result.withoutMatch {
            if total == 0 {
                Text("No regular files found. Check the selected folder.")
            } else if !gaps.isEmpty {
                let label = added == gaps.count ? Self.additions(added)
                    : (gaps.count == 1 ? "1 file has no confirmed match" : "\(gaps.count) files have no confirmed match")
                warning(label)
            } else if !result.sourceDifferences.isEmpty {
                warning("The source differs from the last transfer. Review the differences.")
            } else if result.completeFolderCount == result.backups.count {
                let files = total == 1 ? "1 file" : "All \(total) files"
                let folders = result.backups.count == 1 ? "1 backup folder" : "\(result.backups.count) backup folders"
                Text("\(files) matched in \(folders).").fontWeight(.medium)
            } else {
                if result.completeFolderCount == 0 {
                    warning("Each file matched somewhere, but no single folder matched them all.")
                } else {
                    Text("\(result.completeFolderCount) of \(result.backups.count) folders matched every file.")
                        .fontWeight(.medium)
                }
            }
        } else {
            Text("No backup could be confirmed. Check the record and connected drives.")
        }
    }

    static func summary(_ backup: CardCoverage.Backup, total: Int?) -> String {
        switch backup.status {
        case .unavailable: return "Unavailable"
        case .changedDuringCheck: return "Changed during check"
        case .insufficientRecord: return "Incomplete record"
        case .checked, .partial:
            guard let total else { return "Not checked" }
            guard total > 0 else { return "No source files" }
            return "\(backup.matched) of \(total) matched"
        }
    }

    private func differenceList(_ result: CardCoverage.Snapshot, record: LocalTransferRecord) -> some View {
        NavigationStack {
            List {
                Section {
                    Label("Snapshot from \(result.checkedAt.formatted(date: .abbreviated, time: .standard))",
                          systemImage: "clock")
                    Text("Files may have changed. Recheck the card and backups for a current result.")
                        .foregroundStyle(.secondary)
                }
                if let gaps = result.withoutMatch, !gaps.isEmpty {
                    Section("No confirmed match on checked backups") {
                        ForEach(gaps.indices, id: \.self) { index in
                            Text(verbatim: gaps[index]).font(.callout.monospaced())
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                differences(result.sourceDifferences, location: "Source")
                ForEach(result.backups, id: \.index) { backup in
                    let name = record.destinations[backup.index].url.lastPathComponent
                    differences(backup.differences, location: "Backup \(backup.index + 1) · \(name)")
                }
            }
            .navigationTitle("Backup differences")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { review = nil }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, idealWidth: 530, minHeight: 360, idealHeight: 500)
        #endif
    }

    @ViewBuilder private func differences(_ items: [CardCoverage.Difference], location: String) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items.indices, id: \.self) { index in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: items[index].reason.rawValue).font(.subheadline.weight(.medium))
                        Text(verbatim: items[index].path).font(.callout.monospaced())
                            .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                }
            } header: { Text(verbatim: "\(location) · \(items.count)") }
        }
    }
}
#endif
