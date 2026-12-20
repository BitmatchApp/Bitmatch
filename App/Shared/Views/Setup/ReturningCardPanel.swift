#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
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
        var eligible: Bool {
            !record.hasPendingReportRecovery && record.verificationMode != .quick
                && (record.state == .completed || record.state == .issues)
        }
        var key: Key { .init(generation: generation, transfer: record.id, revision: record.revision) }
    }

    enum Phase {
        case recognized, checking(Double), finished(CardCoverage.Snapshot), stopped, stale, unavailable, busy
    }

    @Published private(set) var phase = Phase.recognized
    private(set) var key: Selection.Key?
    private let worker: DriveAccessWorker
    private let jobKey = UUID().uuidString
    private var lastAutomatic: Selection.Key?
    private var stoppedByUser: Selection.Key?

    init(worker: DriveAccessWorker) { self.worker = worker }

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
        phase = reason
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
                try Task.checkCancellation()
                guard self?.generation == current else { return }
                self?.phase = .checking(0)
                let (updates, sink) = AsyncStream<Double>.makeStream(bufferingPolicy: .bufferingNewest(1))
                let reader = Task { @MainActor [weak self] in
                    for await fraction in updates {
                        guard !Task.isCancelled, let self, self.generation == current,
                              case .checking = self.phase else { return }
                        self.phase = .checking(fraction)
                    }
                }
                defer { sink.finish(); reader.cancel() }
                let result = try await worker.performCancellable(mountKeys: keys, jobKey: jobKey) { check in
                    try CardCoverage.inspect(source: source, record: record, checkCancellation: check,
                                             progress: { done, count in
                        if done % max(1, count / 200) == 0 {
                            sink.yield(Double(done) / Double(max(1, count)))
                        }
                    })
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
                self?.stop(error is DriveAccessWorker.WorkerError ? .busy : .unavailable)
            }
        }
    }
}

struct ReturningCardPanel: View {
    let input: ReturningCardCheck.Selection
    @ObservedObject var check: ReturningCardCheck
    @Environment(\.scenePhase) private var scenePhase
    @State private var reviewing = false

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
                        switch check.phase {
                        case .recognized, .checking:
                            Button("Stop") { check.stopByUser() }
                                .accessibilityLabel("Stop checking backup coverage")
                        default:
                            Button("Recheck") { check.start(input, automatic: false) }
                                .accessibilityLabel("Recheck backup coverage")
                        }
                    }
                }
                if let warning = input.record.sourceMediaConcern {
                    Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                } else if input.record.state != .completed {
                    Text("The last transfer needs review in History. Keep the card.")
                }
                if !input.eligible {
                    Text(input.record.verificationMode == .quick
                         ? "The last transfer used Quick. Use Standard or Paranoid to record checksums."
                         : "No complete comparison is available from the last attempt.")
                } else if check.key == input.key {
                    status(for: input.record)
                } else {
                    switch check.phase {
                    case .busy: Text("Drives are busy. Recheck after other work finishes.")
                    case .stopped: Text("No current result. Recheck when ready.")
                    case .stale: Text("Previous check expired. Recheck to compare again.")
                    case .unavailable: Text("Couldn’t check this selection. Confirm access to the original folders.")
                    default: Text("Previous transfer found in History.")
                    }
                }
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.secondary.opacity(0.16)))
        .onChange(of: input?.key, initial: true) { _, _ in
            reviewing = false
            if let input { check.start(input, automatic: true) }
            else { check.stop() }
        }
        .onChange(of: check.key) { _, _ in reviewing = false }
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
            guard let input, let volume = event.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL,
                  input.record.destinations.contains(where: {
                      DriveAccessWorker.mountKey(for: $0.url) == volume.path
                  }) else { return }
            check.start(input, automatic: true, reconnected: true)
        }
        #endif
    }

    @ViewBuilder private func status(for record: LocalTransferRecord) -> some View {
        switch check.phase {
        case .recognized:
            Text("Previous transfer found. Checking connected backups shortly.")
        case .checking(let fraction):
            ProgressView("Checking this selection against the last transfer…", value: fraction)
        case .finished(let result):
            coverageHeadline(result)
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
                Button("Review differences…") { reviewing = true }
                    .sheet(isPresented: $reviewing) {
                        differenceList(result, record: record)
                    }
            }
            let time = result.checkedAt.formatted(date: .omitted, time: .standard)
            Text(result.withoutMatch == nil
                 ? "No files confirmed. Keep the original card."
                 : "Checked at \(time) · Selected files only. Keep the card.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        case .unavailable: Text("The latest transfer has no usable verification record.")
        case .stopped, .stale, .busy: EmptyView()
        }
    }

    @ViewBuilder private func coverageHeadline(_ result: CardCoverage.Snapshot) -> some View {
        if let total = result.sourceCount, let gaps = result.withoutMatch {
            if total == 0 {
                Text("No regular files found. Check the selected folder.")
            } else if !gaps.isEmpty {
                let added = result.sourceDifferences.lazy.filter { $0.reason == .unrecorded }.count
                let label = added == gaps.count
                    ? (added == 1 ? "1 file wasn’t in the last transfer" : "\(added) files weren’t in the last transfer")
                    : (gaps.count == 1 ? "1 file has no confirmed match" : "\(gaps.count) files have no confirmed match")
                Label {
                    Text(verbatim: label).fontWeight(.medium)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
            } else if result.sourceDifferences.isEmpty && result.backups.allSatisfy({
                $0.status == .checked && $0.matched == total && $0.differences.isEmpty
            }) {
                Label {
                    let files = total == 1 ? "1 file" : "All \(total) files"
                    let folders = result.backups.count == 1 ? "1 backup" : "\(result.backups.count) backups"
                    Text("\(files) matched on \(folders).")
                } icon: {
                    Image(systemName: "checkmark.circle").foregroundStyle(.tint)
                }
            } else {
                Text("Each file matched at least once. Review the backup details.")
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
                    Button("Done") { reviewing = false }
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
