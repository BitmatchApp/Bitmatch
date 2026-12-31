import Foundation
import Combine
import BitMatchEngine
#if os(macOS)
import AppKit
#elseif os(iOS)
import UIKit
#endif

struct PersistedQueueSession: Codable, Equatable, Sendable {
    var recordIDs: [UUID]
    var skippedRecordIDs: Set<UUID>
    var pausedRecordID: UUID?
    var ended: Bool
    /// Nil in queue-session files written before this field existed.
    var started: Bool? = nil
    /// An acknowledgement belongs to one settled attempt, never to a card
    /// name or to a later retry. Older session files have no acknowledgements.
    var reviewedRecordIDs: Set<UUID>? = nil
    /// Verified cards whose files changed afterwards. Reopening the app must
    /// not turn that warning into a quiet "not connected".
    var changedRecordIDs: Set<UUID>? = nil

    /// Restore only the saved session. A pause from another session has no
    /// visible row here, so it must never be allowed to block Start.
    func restored(against records: [LocalTransferRecord]) -> Self {
        let existing = Set(records.map(\.id))
        var members = Set<UUID>()
        let order = recordIDs.filter { existing.contains($0) && members.insert($0).inserted }
        let session = records.filter { members.contains($0.id) }
        let settled = Set(session.lazy.filter { !$0.state.showsInQueue }.map(\.id))
        let skipped = skippedRecordIDs.intersection(settled)
        let reviewed = (reviewedRecordIDs ?? []).intersection(settled)
        let hasStarted = started ?? session.contains { $0.state != .queued }
        let finished = ended && !session.contains { $0.state.showsInQueue }
        func needsReview(_ record: LocalTransferRecord) -> Bool {
            !skipped.contains(record.id) && !reviewed.contains(record.id)
                && QueueCommandPolicy.needsReview(record, in: records)
        }
        var pause = pausedRecordID.flatMap { id in
            session.first { $0.id == id && needsReview($0) }?.id
        }
        if pause == nil && !finished {
            pause = session.first(where: needsReview)?.id
        }
        return Self(recordIDs: order, skippedRecordIDs: skipped, pausedRecordID: pause,
                    ended: finished, started: hasStarted, reviewedRecordIDs: reviewed,
                    changedRecordIDs: (changedRecordIDs ?? []).intersection(settled))
    }
}

/// The app's observable view of the transfer journal. Every call goes to the
/// engine's `TransferJournal`, and `records` / `persistenceError` are
/// republished after it, whether it succeeded or threw.
@MainActor
final class LocalTransferJournal: ObservableObject {
    @Published private(set) var records: [LocalTransferRecord] = [] {
        didSet {
            // A cached row is valid for exactly one snapshot. Clearing it with
            // the records themselves means it can never outlive a verdict.
            completedQueueRows.removeAll(keepingCapacity: true)
            busySourceIDs = Self.sourcesOnBusyVolumes(in: records)
            guard !liveChecks.isEmpty || !notConnectedIDs.isEmpty else { return }
            let prior = Dictionary(oldValue.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
            for job in records where prior[job.id] != job.state && job.state != .queued {
                retireChecksUsed(by: job)
            }
        }
    }

    /// Eject and ParaShoot affect an entire mount. A verified row may share
    /// it with a waiting source or backup, even outside the visible session.
    /// Derive this once per journal snapshot, without touching the drives.
    private(set) var busySourceIDs: Set<UUID> = []
    var liveChecks: [UUID: LiveCardCheck] = [:]
    /// Checks that ended only because the card or a backup went away, or the
    /// app was reopened. It softens the wording and never permits an action.
    var notConnectedIDs: Set<UUID> = []
    /// Verified this session or restored, then found changed or unreadable.
    var changedIDs: Set<UUID> = []
    /// Those that a check saw changed. They stay marked after their row is gone.
    var changedForGoodIDs: Set<UUID> = []
    /// "Check a backup" could not read a file on a connected backup. That may
    /// pass, so it is not saved.
    var unreadableBackupIDs: Set<UUID> = []
    /// What History, the Master Report and a paired device warn about. Not all
    /// of `changedIDs`: erasing a safe card is no reason for a warning.
    func laterCheckFailed(_ id: UUID) -> Bool {
        changedForGoodIDs.contains(id) || unreadableBackupIDs.contains(id)
    }
    /// A card's claim "safe to erase" has ended: it changed, or a check got
    /// no answer. A card that was only unplugged keeps what was said.
    var onChangedCard: (() -> Void)?
    /// Checks that ended without an answer. Nothing is known to be wrong, but
    /// the row asks to keep the card.
    var unansweredIDs: Set<UUID> = []
    /// Is the volume holding this selection unmounted? Tests replace it.
    var isUnmounted: @Sendable (URL, LocalTransferResource) -> Bool = { VolumePresence.isUnmounted($0, resource: $1) }
    /// Has the server of a network share stopped answering? Tests replace it.
    var isShareGone: @Sendable ([URL]) -> Bool = { VolumePresence.isShareGone($0) }
    /// The waits before a failed check of a run on a share is tried again.
    var sharePauses: [Duration] = [.seconds(5), .seconds(15), .seconds(30)]
    var pendingChecks: [UUID: UUID] = [:]
    var observations: [UUID: LiveCardObservation] = [:]
    /// Runs whose files changed after watching began and before their verdict
    /// was saved. The last check may have passed those files already.
    var changedBeforeVerdictIDs: Set<UUID> = []

    private static func sourcesOnBusyVolumes(in records: [LocalTransferRecord]) -> Set<UUID> {
        var volumes = Set<String>()
        var mounts = Set<String>()
        func reserve(_ resource: LocalTransferResource) {
            if let id = resource.volumeID { volumes.insert(id) }
            mounts.insert(DriveAccessWorker.mountKey(for: resource.url))
        }
        for job in records where job.state.showsInQueue {
            reserve(job.source)
            job.destinations.forEach(reserve)
            if let url = job.runSourceURL { mounts.insert(DriveAccessWorker.mountKey(for: url)) }
            for url in job.runDestinationURLs ?? [] { mounts.insert(DriveAccessWorker.mountKey(for: url)) }
        }
        guard !mounts.isEmpty else { return [] }
        return Set(records.compactMap { record -> UUID? in
            if record.state.showsInQueue { return record.id }
            if let id = record.source.volumeID, volumes.contains(id) { return record.id }
            // A path match can veto an action, never authorize one. Include
            // both the saved selection and the mount used by the actual run.
            if mounts.contains(DriveAccessWorker.mountKey(for: record.source.url)) { return record.id }
            if let url = record.runSourceURL, mounts.contains(DriveAccessWorker.mountKey(for: url)) { return record.id }
            return nil
        })
    }

    @Published private(set) var persistenceError: String?
    private struct ReportHandlingKey: Equatable {
        let pending: [String]
        let reports: [String]
        let staging: [String]
        let destinations: [String]
        let publicationID: UUID?
        let revision: UInt64?
        let retryGeneration: UInt64
    }
    @Published private var reportHandlingEligibility: [UUID: TransferJournal.ReportHandlingEligibility] = [:]
    private var reportHandlingKeys: [UUID: ReportHandlingKey] = [:]
    private var reportHandlingRetryGeneration: [UUID: UInt64] = [:]
    private var recordsGeneration: UInt64 = 0
    private var reportHandlingTokens: [UUID: UUID] = [:]
    func canMarkReportsHandled(id: UUID) -> Bool {
        if case .eligible = reportHandlingEligibility[id] { return true }
        return false
    }
    func reportHandlingAccessUnavailable(id: UUID) -> Bool {
        if case .inaccessible = reportHandlingEligibility[id] { return true }
        return false
    }

    private func updateReportHandlingEligibility(_ records: [LocalTransferRecord]) {
        let pending = records.filter { !($0.pendingWithdrawalPaths ?? []).isEmpty }
        let ids = Set(pending.map(\.id))
        reportHandlingKeys = reportHandlingKeys.filter { ids.contains($0.key) }
        reportHandlingTokens = reportHandlingTokens.filter { ids.contains($0.key) }
        // Assigning a published value redraws every observer, changed or not.
        if reportHandlingEligibility.keys.contains(where: { !ids.contains($0) }) {
            reportHandlingEligibility = reportHandlingEligibility.filter { ids.contains($0.key) }
        }
        for record in pending {
            let key = ReportHandlingKey(pending: record.pendingWithdrawalPaths ?? [], reports: record.pendingReportPaths ?? [],
                staging: record.reportStagingPaths ?? [],
                destinations: (record.runDestinationURLs ?? record.destinations.map(\.url)).map(\.path) + record.destinations.map { $0.volumeID ?? "" },
                publicationID: record.reportPublicationID, revision: record.revision,
                retryGeneration: reportHandlingRetryGeneration[record.id, default: 0])
            guard reportHandlingKeys[record.id] != key else { continue }
            reportHandlingKeys[record.id] = key
            if reportHandlingEligibility[record.id] != nil { reportHandlingEligibility.removeValue(forKey: record.id) }
            let token = UUID()
            reportHandlingTokens[record.id] = token
            let beforeCheck = beforeReportHandlingCheck
            Task { [weak self] in
                let allowed = await Task.detached(priority: .utility) {
                    beforeCheck?()
                    return TransferJournal.reportHandlingEligibility(record)
                }.value
                guard let self, self.reportHandlingTokens[record.id] == token else { return }
                self.reportHandlingEligibility[record.id] = allowed
            }
        }
    }

    private let store: TransferJournal

    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    func reviewingSource(_ settings: CameraLabelSettings, id: UUID, operationID: UUID,
                         savePrefixes: Bool = false) -> CameraLabelSettings {
        store.reviewingSource(settings, id: id, operationID: operationID, savePrefixes: savePrefixes)
    }
    #endif
    func recordCardConcern(_ concern: String, id: UUID, operationID: UUID) throws {
        try store.recordCardConcern(concern, id: id, operationID: operationID)
    }
    var historyAvailable: Bool { store.historyAvailable }
    var repairPlan: JournalRepairPlan? { store.repairPlan }
    @Published private(set) var repairingHistory = false

    func repairUnreadableResults(_ plan: JournalRepairPlan) async {
        guard !repairingHistory, plan == store.repairPlan else { return }
        repairingHistory = true
        defer { repairingHistory = false }
        let journal = store
        do {
            _ = try await Task.detached(priority: .userInitiated) {
                try journal.repairUnreadableResults(plan)
            }.value
            persistenceError = journal.persistenceError
        } catch {
            if journal.repairPlan == nil {
                persistenceError = journal.persistenceError
            } else {
                persistenceError = "Couldn’t confirm History recovery. Keep the cards and reopen BitMatch. \(error.localizedDescription)"
            }
        }
    }
    let fileURL: URL
    let queueSessionFileURL: URL
    /// `changedForGoodIDs` have their own file. The queue's file goes when its
    /// rows are cleared, and a card is no less changed then.
    let changedCardsFileURL: URL
    private let beforeMarkRunning: ((UUID) throws -> Void)?
    private let beforeCancel: ((UUID) throws -> Void)?
    private let beforeRecordPlan: ((UUID) throws -> Void)?
    private let beforeRecordReportPaths: ((UUID) throws -> Void)?
    private let beforeFinish: ((UUID) throws -> Void)?
    private let beforeInterrupt: ((UUID) throws -> Void)?
    private let beforeWithdrawalRetry: ((UUID) -> Void)?
    private let beforeWithdrawalIO: (@Sendable () -> Void)?
    private let beforeReportHandlingCheck: (@Sendable () -> Void)?
    private let beforeReportFactsPromotion: (@Sendable (UUID) throws -> Void)?
    /// Cache only derived finish fields, with a stable newest-first admission
    /// window. Older rows bypass it instead of evicting every other row on a
    /// large queue's next render.
    static let completedQueueRowLimit = 64
    private var completedQueueRows: [UUID: QueueSessionRow] = [:]
    private var interruptedOverrides: [UUID: LocalTransferRecord] = [:]
    private var persistencePending: Set<UUID> = []
    private var overrideRevisions: [UUID: UInt64] = [:]
    private var isRefreshingRecords = false
    @Published private var withdrawalRetriesInFlight: Set<UUID> = []
    private var withdrawalRetriesRequested: Set<UUID> = []
    private var withdrawalViewLastAttempt: [UUID: Date] = [:]
    private var mountObserver: AnyCancellable?
    private var foregroundObserver: AnyCancellable?
    private var activeObserver: AnyCancellable?
    /// Counts expensive derivations, so performance tests need no timing limit.
    private(set) var completedQueueRowBuildCount = 0
    var completedQueueRowCacheCount: Int { completedQueueRows.count }

    init(
        fileURL: URL? = nil,
        beforeMarkRunning: ((UUID) throws -> Void)? = nil,
        beforeCancel: ((UUID) throws -> Void)? = nil,
        beforeRecordPlan: ((UUID) throws -> Void)? = nil,
        beforeRecordReportPaths: ((UUID) throws -> Void)? = nil,
        beforeFinish: ((UUID) throws -> Void)? = nil,
        beforeInterrupt: ((UUID) throws -> Void)? = nil,
        beforeWithdrawalRetry: ((UUID) -> Void)? = nil,
        beforeWithdrawalIO: (@Sendable () -> Void)? = nil,
        beforeReportHandlingCheck: (@Sendable () -> Void)? = nil,
        beforeReportFactsPromotion: (@Sendable (UUID) throws -> Void)? = nil,
        afterJournalRename: (@Sendable () throws -> Void)? = nil,
        beforeRecoveryPersist: (@Sendable () throws -> Void)? = nil
    ) {
        let selectedURL = fileURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitMatch/transfer-history.json")
        self.fileURL = selectedURL
        self.queueSessionFileURL = selectedURL.deletingLastPathComponent()
            .appendingPathComponent("transfer-queue-session.json")
        self.changedCardsFileURL = selectedURL.deletingLastPathComponent()
            .appendingPathComponent("transfer-changed-cards.json")
        self.beforeMarkRunning = beforeMarkRunning
        self.beforeCancel = beforeCancel
        self.beforeRecordPlan = beforeRecordPlan
        self.beforeRecordReportPaths = beforeRecordReportPaths
        self.beforeFinish = beforeFinish
        self.beforeInterrupt = beforeInterrupt
        self.beforeWithdrawalRetry = beforeWithdrawalRetry
        self.beforeWithdrawalIO = beforeWithdrawalIO
        self.beforeReportHandlingCheck = beforeReportHandlingCheck
        self.beforeReportFactsPromotion = beforeReportFactsPromotion
        store = TransferJournal(fileURL: selectedURL, recoverReportsOnInit: false, afterJournalRename: afterJournalRename,
                                beforeRecoveryPersist: beforeRecoveryPersist)
        refresh()
        retryAllPendingReportWithdrawals()
        #if os(macOS)
        mountObserver = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.retryAllPendingReportWithdrawals() }
            }
        activeObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.observations.values.forEach { $0.appBecameActive() } }
            }
        #elseif os(iOS)
        foregroundObserver = NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.applicationWillEnterForeground() }
            }
        #endif
    }

    func loadQueueSession() -> PersistedQueueSession? {
        guard let data = try? Data(contentsOf: queueSessionFileURL) else { return nil }
        return try? JSONDecoder().decode(PersistedQueueSession.self, from: data)
    }

    /// The saved queue, plus any waiting card that is in History but was lost
    /// from the queue's own file, for example after a crash or a full disk.
    /// Hidden, such a card could not be removed and still blocked others.
    /// Project cards never wait in this queue.
    func restoredQueueSession() -> PersistedQueueSession? {
        let saved = loadQueueSession()
        let known = Set(saved?.recordIDs ?? [])
        let lost = records.reversed().filter {
            $0.state == .queued && $0.projectID == nil && !known.contains($0.id)
        }
        guard !lost.isEmpty else { return saved?.restored(against: records) }
        var session = saved ?? PersistedQueueSession(recordIDs: [], skippedRecordIDs: [], pausedRecordID: nil, ended: false)
        for record in lost {
            // A retry takes the place of the attempt it repeats.
            if let index = session.recordIDs.firstIndex(where: { $0 == record.retryOf }) {
                session.recordIDs[index] = record.id
            } else {
                session.recordIDs.append(record.id)
            }
        }
        return session.restored(against: records)
    }

    func saveQueueSession(_ session: PersistedQueueSession) throws {
        try FileManager.default.createDirectory(
            at: queueSessionFileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(session).write(to: queueSessionFileURL, options: .atomic)
    }

    func clearQueueSession() throws {
        guard FileManager.default.fileExists(atPath: queueSessionFileURL.path) else { return }
        try FileManager.default.removeItem(at: queueSessionFileURL)
    }

    /// Finished transfers of the card that `job` reads or writes to. The name
    /// counts too, because it is all that a notice says about the card.
    func earlierTransfers(ofCardUsedBy job: LocalTransferRecord) -> Set<UUID> {
        func mount(_ resource: LocalTransferResource) -> String { DriveAccessWorker.mountKey(for: resource.url) }
        func isOnVolume(_ resource: LocalTransferResource) -> Bool { mount(resource).hasPrefix("/Volumes/") }
        let used = [job.source] + job.destinations
        let mounts = Set(used.map(mount))
        // Folders on the Mac's own disk all share one volume ID.
        let volumes = Set(used.filter(isOnVolume).compactMap(\.volumeID))
        return Set(records.lazy.filter { record in
            record.id != job.id && record.state == .completed
                && (record.title == job.title || mounts.contains(mount(record.source))
                    || (isOnVolume(record.source) && record.source.volumeID.map(volumes.contains) == true))
        }.map(\.id))
    }

    func loadChangedCards() -> Set<UUID> {
        guard let data = try? Data(contentsOf: changedCardsFileURL) else { return [] }
        return (try? JSONDecoder().decode(Set<UUID>.self, from: data)) ?? []
    }

    func saveChangedCards() throws {
        try FileManager.default.createDirectory(
            at: changedCardsFileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try JSONEncoder().encode(changedForGoodIDs).write(to: changedCardsFileURL, options: .atomic)
    }

    private func refresh(persistOverrides: Bool = true) {
        if persistOverrides {
            for id in persistencePending {
                guard let record = interruptedOverrides[id] else { continue }
                do {
                    try store.persistInterruptedOverride(record, expectedRevision: overrideRevisions[id] ?? record.revision ?? 0)
                    overrideRevisions.removeValue(forKey: id)
                    interruptedOverrides.removeValue(forKey: id)
                    persistencePending.remove(id)
                } catch {
                    if let stored = store.records.first(where: { $0.id == id }),
                       stored.state == .interrupted, stored.summary == record.summary,
                       stored.endedAt == record.endedAt {
                        overrideRevisions[id] = stored.revision ?? 0
                    }
                    break
                }
            }
        }
        recordsGeneration &+= 1
        // All record mutation goes through this owner, including failed calls.
        // Invalidate without comparing/hashing potentially huge result arrays.
        completedQueueRows.removeAll(keepingCapacity: true)
        isRefreshingRecords = true
        defer { isRefreshingRecords = false }
        records = store.records.map { stored in
            interruptedOverrides[stored.id] ?? stored
        }
        persistenceError = store.persistenceError
        updateReportHandlingEligibility(records)
    }

    func queuePresentation(
        sessionIDs: Set<UUID>,
        sessionRecordIDsInOrder: [UUID]? = nil,
        progress: OperationProgress?,
        mountedSourceIDs: Set<UUID>,
        ejectedSourceIDs: Set<UUID> = [],
        ejectingSourceIDs: Set<UUID> = [],
        removedSourceIDs: Set<UUID> = [],
        pausedRecordID: UUID? = nil,
        returnedCardIDs: Set<UUID> = [],
        requireLiveChecks: Bool = false,
        now: Date = Date()
    ) -> QueueSessionPresentation {
        // @Published sends synchronously before replacing its value. A
        // subscriber may ask for the old presentation while refresh publishes;
        // it must not populate a cache that survives into the new snapshot.
        if !isRefreshingRecords {
            let admitted = records.lazy.filter {
                sessionIDs.contains($0.id) && $0.state != .queued && $0.state != .running
            }.prefix(Self.completedQueueRowLimit)
            let admittedIDs = Set(admitted.map(\.id))
            for id in completedQueueRows.keys where !admittedIDs.contains(id) {
                completedQueueRows.removeValue(forKey: id)
            }
            // The verdict also depends on earlier attempts, but those are in
            // the same `records`. Any change to them, including a pruned or
            // retried attempt, replaces `records` and empties this cache, so a
            // row found here needs no second look at its history. Keep that
            // full clear if this cache ever survives a refresh.
            for record in admitted where completedQueueRows[record.id] == nil {
                completedQueueRows[record.id] = QueueSessionPresentation.completedRow(for: record, in: records)
                completedQueueRowBuildCount += 1
            }
        }
        return QueueSessionPresentation.make(
            records: records,
            sessionIDs: sessionIDs,
            sessionRecordIDsInOrder: sessionRecordIDsInOrder,
            progress: progress,
            mountedSourceIDs: mountedSourceIDs,
            ejectedSourceIDs: ejectedSourceIDs,
            ejectingSourceIDs: ejectingSourceIDs,
            removedSourceIDs: removedSourceIDs,
            pausedRecordID: pausedRecordID,
            now: now,
            unconfirmedIDs: requireLiveChecks ? sessionIDs.filter { !hasLiveCheck($0) || busySourceIDs.contains($0) } : [],
            notConnectedIDs: requireLiveChecks ? notConnectedIDs : [],
            recheckingIDs: requireLiveChecks ? Set(pendingChecks.keys.filter { canRecheck($0) && !busySourceIDs.contains($0) }) : [],
            returnedCardIDs: returnedCardIDs,
            completedRows: isRefreshingRecords ? [:] : completedQueueRows,
            onCompletedRowBuilt: { self.completedQueueRowBuildCount += 1 }
        )
    }

    @discardableResult
    func enqueue(sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode,
                 cameraSettings: CameraLabelSettings, reportSettings: ReportPrefs, generateASCMHL: Bool = true,
                 projectID: UUID? = nil, projectCardID: UUID? = nil, estimatedSourceBytes: Int64? = nil) throws -> UUID {
        defer { refresh() }
        return try store.enqueue(sourceURL: sourceURL, destinationURLs: destinationURLs, verificationMode: verificationMode,
                                 cameraSettings: cameraSettings, reportSettings: reportSettings,
                                 generateASCMHL: generateASCMHL, projectID: projectID, projectCardID: projectCardID, estimatedSourceBytes: estimatedSourceBytes)
    }

    /// Commits the exact resources prepared and validated by the bounded
    /// selection worker. A fresh path lookup here could adopt a replacement
    /// folder, so the engine receives the original prepared identities.
    @discardableResult
    func enqueuePrepared(
        source: LocalTransferResource,
        destinations: [LocalTransferResource],
        verificationMode: VerificationMode,
        cameraSettings: CameraLabelSettings,
        reportSettings: ReportPrefs,
        generateASCMHL: Bool,
        estimatedSourceBytes: Int64? = nil,
        projectID: UUID? = nil,
        projectCardID: UUID? = nil,
        retryingProject: LocalTransferRecord.ProjectRetry? = nil,
        using worker: DriveAccessWorker,
        jobKey: String
    ) async throws -> UUID {
        defer { refresh() }
        try Task.checkCancellation()
        let store = self.store
        let mountKeys = Set(([source.url] + destinations.map(\.url)).map { DriveAccessWorker.mountKey(for: $0) })
        // Once admission starts, a cancellation cannot hide a journal commit
        // that may already be durable. This unstructured task owns the worker
        // result; callers receive the actual commit outcome.
        let mutationKey = jobKey + ".mutation." + UUID().uuidString
        let commitTask = Task { @MainActor in
            try await worker.perform(mountKeys: mountKeys, jobKey: mutationKey) {
                try store.enqueue(
                    source: source,
                    destinations: destinations,
                    verificationMode: verificationMode,
                    cameraSettings: cameraSettings,
                    reportSettings: reportSettings,
                    generateASCMHL: generateASCMHL,
                    projectID: projectID,
                    projectCardID: projectCardID,
                    estimatedSourceBytes: estimatedSourceBytes,
                    retryingProject: retryingProject
                )
            }
        }
        return try await commitTask.value
    }

    /// Revalidates and commits an edited queued card on the bounded worker.
    func replaceQueuedPrepared(
        id: UUID,
        source: LocalTransferResource,
        destinations: [LocalTransferResource],
        verificationMode: VerificationMode,
        cameraSettings: CameraLabelSettings,
        reportSettings: ReportPrefs,
        generateASCMHL: Bool,
        estimatedSourceBytes: Int64? = nil,
        using worker: DriveAccessWorker,
        jobKey: String
    ) async throws {
        defer { refresh() }
        try Task.checkCancellation()
        let store = self.store
        let mountKeys = Set(([source.url] + destinations.map(\.url)).map { DriveAccessWorker.mountKey(for: $0) })
        // As above, once the durable queued-record update is admitted, its
        // commit result must reach the coordinator even if its caller cancels.
        let mutationKey = jobKey + ".mutation." + UUID().uuidString
        let commitTask = Task { @MainActor in
            try await worker.perform(mountKeys: mountKeys, jobKey: mutationKey) {
                try store.replaceQueued(
                    id: id,
                    source: source,
                    destinations: destinations,
                    verificationMode: verificationMode,
                    cameraSettings: cameraSettings,
                    reportSettings: reportSettings,
                    generateASCMHL: generateASCMHL,
                    estimatedSourceBytes: estimatedSourceBytes
                )
            }
        }
        try await commitTask.value
    }

    /// A retry is a new attempt, preserving the previous attempt and its evidence.
    @discardableResult
    func requeue(id: UUID, generateASCMHL: Bool? = nil) throws -> UUID {
        defer { refresh() }
        return try store.requeue(id: id, generateASCMHL: generateASCMHL)
    }

    /// Validates and durably commits a retry on the bounded drive worker.
    /// Once admitted, the unstructured commit task owns the outcome even if
    /// its UI caller is cancelled.
    @discardableResult
    func requeue(
        id: UUID,
        recoverInNewFolders: Bool = false,
        generateASCMHL: Bool? = nil,
        reviewedRevision: UInt64? = nil,
        using worker: DriveAccessWorker,
        jobKey: String
    ) async throws -> UUID {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        defer { refresh() }
        try Task.checkCancellation()
        let store = self.store
        let resources = [record.source] + record.destinations
        let mountKeys = Set(resources.map { DriveAccessWorker.mountKey(for: $0.url) })
        let mutationKey = jobKey + ".mutation." + UUID().uuidString
        let commitTask = Task { @MainActor in
            try await worker.perform(mountKeys: mountKeys, jobKey: mutationKey) {
                try store.requeue(id: id, generateASCMHL: generateASCMHL, recoverInNewFolders: recoverInNewFolders,
                                  expectedResources: resources,
                                  expectedRevision: reviewedRevision ?? record.revision ?? 0)
            }
        }
        let retryID = try await commitTask.value
        return retryID
    }

    func prepareToRun(id: UUID) throws -> LocalTransferAccess {
        try store.prepareToRun(id: id)
    }

    func prepareToRun(id: UUID, using worker: DriveAccessWorker, jobKey: String) async throws -> LocalTransferAccess {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        let store = self.store
        let expectedResources = [record.source] + record.destinations
        let mountKeys = Set(([record.source.url] + record.destinations.map(\.url))
            .map { DriveAccessWorker.mountKey(for: $0) })
        return try await worker.perform(
            mountKeys: mountKeys,
            jobKey: jobKey
        ) {
            try store.prepareToRun(id: id, expectedResources: expectedResources)
        }
    }


    func prepareSourceForEjection(id: UUID) throws -> LocalTransferAccess {
        try store.prepareSourceForEjection(id: id)
    }

    func prepareSourceForEjection(
        id: UUID,
        using worker: DriveAccessWorker,
        jobKey: String
    ) async throws -> LocalTransferAccess {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        let store = self.store
        let expectedResources = [record.source] + record.destinations
        return try await worker.perform(
            mountKey: DriveAccessWorker.mountKey(for: record.source.url),
            jobKey: jobKey
        ) {
            try store.prepareSourceForEjection(id: id, expectedResources: expectedResources)
        }
    }

    /// Indexes into `[source] + destinations` whose stored access no longer
    /// resolves to the original folder (stale bookmark, unplugged drive).
    func staleResourceIndexes(id: UUID) throws -> [Int] {
        let stale = try store.staleResourceIndexes(id: id)
        if let record = records.first(where: { $0.id == id }),
           record.destinations.indices.contains(where: { !stale.contains($0 + 1) }) {
            retryPendingReportWithdrawals(id: id)
        }
        return stale
    }

    func staleResourceIndexes(id: UUID, using worker: DriveAccessWorker, jobKey: String) async throws -> [Int] {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        let store = self.store
        let expectedResources = [record.source] + record.destinations
        let mountKeys = Set(([record.source.url] + record.destinations.map(\.url))
            .map { DriveAccessWorker.mountKey(for: $0) })
        let stale = try await worker.perform(
            mountKeys: mountKeys,
            jobKey: jobKey
        ) {
            try store.staleResourceIndexes(id: id, expectedResources: expectedResources)
        }
        if record.destinations.indices.contains(where: { !stale.contains($0 + 1) }) {
            retryPendingReportWithdrawals(id: id)
        }
        return stale
    }

    /// Refreshes one stored location after access expired; see `TransferJournal.reauthorize`.
    func reauthorize(id: UUID, resourceIndex: Int, newURL: URL) throws {
        defer { refresh() }
        try store.reauthorize(id: id, resourceIndex: resourceIndex, newURL: newURL)
        if resourceIndex > 0 { retryPendingReportWithdrawals(id: id) }
    }

    /// Reconnects an original resource and durably stores its refreshed
    /// bookmark on the bounded worker. The original record and replacement
    /// URL mounts remain reserved until the commit finishes.
    func reauthorize(
        id: UUID,
        resourceIndex: Int,
        newURL: URL,
        using worker: DriveAccessWorker,
        jobKey: String
    ) async throws {
        guard let record = records.first(where: { $0.id == id }) else {
            throw LocalTransferJournalError.invalidState
        }
        let originalURLs = [record.source.url] + record.destinations.map(\.url)
        guard originalURLs.indices.contains(resourceIndex) else {
            throw LocalTransferJournalError.invalidState
        }
        defer { refresh() }
        try Task.checkCancellation()
        let store = self.store
        let mountKeys = Set((originalURLs + [newURL]).map { DriveAccessWorker.mountKey(for: $0) })
        let mutationKey = jobKey + ".mutation." + UUID().uuidString
        let commitTask = Task { @MainActor in
            try await worker.perform(mountKeys: mountKeys, jobKey: mutationKey) {
                try store.reauthorize(snapshot: record, resourceIndex: resourceIndex, newURL: newURL)
            }
        }
        try await commitTask.value
        if resourceIndex > 0 { retryPendingReportWithdrawals(id: id) }
    }

    func markRunning(id: UUID, independentDestinationCount: Int? = nil,
                     sourceURL: URL? = nil, destinationURLs: [URL]? = nil,
                     sessionRecordIDs: Set<UUID> = [], operationID: UUID? = nil) throws {
        defer { refresh() }
        try beforeMarkRunning?(id)
        try store.markRunning(id: id, independentDestinationCount: independentDestinationCount,
                              sourceURL: sourceURL, destinationURLs: destinationURLs, sessionRecordIDs: sessionRecordIDs, operationID: operationID)
    }

    func reserveAndStart(id: UUID, independentDestinationCount: Int, source: URL, destinations: [URL],
                         sessionIDs: Set<UUID>, operationID: UUID, projectRetryID: UUID?, using worker: DriveAccessWorker,
                         jobKey: String) async throws -> LocalTransferRecord {
        defer { refresh() }
        try Task.checkCancellation()
        try beforeMarkRunning?(id)
        let store = self.store
        let keys = Set(([source] + destinations).map { DriveAccessWorker.mountKey(for: $0) })
        let commit = Task {
            try await worker.perform(mountKeys: keys, jobKey: jobKey) {
                try store.markRunning(id: id, independentDestinationCount: independentDestinationCount,
                                      sourceURL: source, destinationURLs: destinations, sessionRecordIDs: sessionIDs,
                                      operationID: operationID, reserveOutputFolders: true, projectRetryID: projectRetryID)
                guard let admitted = store.records.first(where: { $0.id == id }) else {
                    throw LocalTransferJournalError.invalidState
                }
                return admitted
            }
        }
        return try await commit.value
    }

    func recordPlan(id: UUID, fileCounts: [Int], selectedSourceBytes: Int64? = nil) throws {
        defer { refresh() }
        try beforeRecordPlan?(id)
        try store.recordPlan(id: id, fileCounts: fileCounts, selectedSourceBytes: selectedSourceBytes)
    }

    func fail(id: UUID, summary: String, reason: ResultFailureReason? = nil) throws {
        defer { refresh() }
        do {
            try store.fail(id: id, summary: summary, reason: reason)
        } catch {
            // Admission can publish .running before reporting a flush error.
            // If even the follow-up failure cannot be written, no executor
            // will run to settle it. Retry when History can be saved again.
            retainUnwrittenStop(id: id, summary: summary, reason: reason)
            throw error
        }
    }

    func removeQueued(id: UUID) throws {
        defer { refresh() }
        try store.removeQueued(id: id)
    }

    func replaceQueued(
        id: UUID,
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        cameraSettings: CameraLabelSettings,
        reportSettings: ReportPrefs,
        generateASCMHL: Bool,
        estimatedSourceBytes: Int64? = nil
    ) throws {
        defer { refresh() }
        try store.replaceQueued(
            id: id,
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            verificationMode: verificationMode,
            cameraSettings: cameraSettings,
            reportSettings: reportSettings,
            generateASCMHL: generateASCMHL,
            estimatedSourceBytes: estimatedSourceBytes
        )
    }

    func moveQueuedToTop(id: UUID) throws {
        defer { refresh() }
        try store.moveQueuedToTop(id: id)
    }

    func reorderQueued(idsInRunOrder orderedIDs: [UUID]) throws {
        defer { refresh() }
        try store.reorderQueued(idsInRunOrder: orderedIDs)
    }

    func reportPathRecorder(id: UUID) -> @Sendable ([String]) throws -> Void {
        let store = self.store
        return { paths in try store.recordPendingReportPaths(id: id, paths: paths, publicationID: id) }
    }

    func intendedReportFactRecorder(id: UUID) -> @Sendable ([ReportFileFact]) throws -> Void {
        let store = self.store
        return { facts in try store.recordIntendedReportFacts(id: id, facts: facts, publicationID: id) }
    }

    func publishedReportPathRecorder(id: UUID) -> @Sendable ([String], [String]) throws -> Void {
        let store = self.store
        let beforePromotion = beforeReportFactsPromotion
        return { paths, staging in
            try beforePromotion?(id)
            try store.promoteIntendedReportFacts(id: id, paths: paths, stagingPaths: staging)
        }
    }

    enum ReportHandlingError: LocalizedError {
        case retrying, changed, inaccessible
        var errorDescription: String? {
            switch self {
            case .retrying: "Reports are being withdrawn automatically or the backup could not be checked. Try again when it is reachable."
            case .changed: "The pending reports changed. Review the current list before confirming."
            case .inaccessible: "BitMatch could not look at the backup; try again when it is reachable."
            }
        }
    }

    func markReportsHandled(id: UUID, displayedPaths: [String], displayedRevision: UInt64?) async throws {
        guard let record = records.first(where: { $0.id == id }) else { throw LocalTransferJournalError.invalidState }
        guard (record.pendingWithdrawalPaths ?? []) == displayedPaths, record.revision == displayedRevision else {
            throw ReportHandlingError.changed
        }
        if withdrawalRetriesInFlight.contains(id) {
            retryPendingReportWithdrawals(id: id)
            throw ReportHandlingError.retrying
        }
        let generation = recordsGeneration
        let retryGeneration = reportHandlingRetryGeneration[id, default: 0]
        let beforeCheck = beforeReportHandlingCheck
        let allowed = await Task.detached(priority: .utility) {
            beforeCheck?()
            return TransferJournal.reportHandlingEligibility(record)
        }.value
        guard let current = records.first(where: { $0.id == id }),
              (current.pendingWithdrawalPaths ?? []) == displayedPaths, current.revision == displayedRevision else {
            throw ReportHandlingError.changed
        }
        if case .inaccessible = allowed { throw ReportHandlingError.inaccessible }
        guard case .eligible = allowed else {
            retryPendingReportWithdrawals(id: id)
            throw ReportHandlingError.retrying
        }
        guard generation == recordsGeneration,
              retryGeneration == reportHandlingRetryGeneration[id, default: 0],
              !withdrawalRetriesInFlight.contains(id),
              (store.records.first(where: { $0.id == id })?.revision ?? 0) == (record.revision ?? 0) else {
            retryPendingReportWithdrawals(id: id)
            throw ReportHandlingError.retrying
        }
        do {
            if let override = interruptedOverrides[id] {
                let handled = TransferJournal.markingReportsHandled(override)
                guard try store.persistInterruptedOverride(handled, expectedRevision: overrideRevisions[id] ?? override.revision ?? 0) else {
                    throw LocalTransferJournalError.invalidState
                }
                interruptedOverrides.removeValue(forKey: id)
                overrideRevisions.removeValue(forKey: id)
                persistencePending.remove(id)
            } else {
                try store.markReportsHandled(id: id, expectedRevision: record.revision ?? 0)
            }
        } catch LocalTransferJournalError.invalidState {
            refresh()
            if let current = records.first(where: { $0.id == id }),
               (current.pendingWithdrawalPaths ?? []) != displayedPaths || current.revision != displayedRevision {
                throw ReportHandlingError.changed
            }
            retryPendingReportWithdrawals(id: id)
            throw ReportHandlingError.retrying
        } catch {
            refresh()
            throw error
        }
        refresh()
    }

    private func invalidateReportHandling(id: UUID) {
        reportHandlingRetryGeneration[id, default: 0] &+= 1
        reportHandlingKeys.removeValue(forKey: id)
        reportHandlingTokens.removeValue(forKey: id)
        if reportHandlingEligibility[id] != nil { reportHandlingEligibility.removeValue(forKey: id) }
    }

    func recordPendingReportPaths(id: UUID, paths: [String], publicationID: UUID? = nil) throws {
        defer { refresh() }
        try beforeRecordReportPaths?(id)
        try store.recordPendingReportPaths(id: id, paths: paths, publicationID: publicationID)
    }

    func historyAppeared() {
        refresh()
        for record in records where record.hasPendingReportRecovery {
            retryPendingReportWithdrawalsFromView(id: record.id)
        }
    }

    func applicationWillEnterForeground() {
        refreshLiveChecks(using: .shared)
        retryAllPendingReportWithdrawals()
    }

    func retryAllPendingReportWithdrawals() {
        if !persistencePending.isEmpty { refresh() }
        for record in records where record.hasPendingReportRecovery {
            retryPendingReportWithdrawals(id: record.id)
        }
    }

    func retryPendingReportWithdrawals(id: UUID) {
        guard records.contains(where: { $0.id == id && $0.hasPendingReportRecovery }) else { return }
        invalidateReportHandling(id: id)
        guard withdrawalRetriesInFlight.insert(id).inserted else {
            withdrawalRetriesRequested.insert(id)
            return
        }
        let store = self.store
        guard let snapshot = records.first(where: { $0.id == id }) else {
            withdrawalRetriesInFlight.remove(id)
            return
        }
        let beforeIO = beforeWithdrawalIO
        let previousError = persistenceError
        beforeWithdrawalRetry?(id)
        Task { [weak self] in
            let recovered = await TransferJournal.recoverPendingWithdrawals(snapshot, beforeIO: beforeIO)
            let changed = snapshot.pendingWithdrawalPaths != recovered.pendingWithdrawalPaths
                || snapshot.reportStagingPaths != recovered.reportStagingPaths
                || snapshot.cleanupOnlyStagingPaths != recovered.cleanupOnlyStagingPaths
                || snapshot.withdrawalReason != recovered.withdrawalReason || snapshot.summary != recovered.summary
            guard let self else { return }
            if changed, let current = self.interruptedOverrides[id] ?? store.records.first(where: { $0.id == id }) {
                let merged = TransferJournal.mergeWithdrawalRecovery(current: current, snapshot: snapshot, recovered: recovered)
                do {
                    if self.interruptedOverrides[id] != nil {
                        try store.persistInterruptedOverride(merged, expectedRevision: self.overrideRevisions[id] ?? snapshot.revision ?? 0)
                    } else {
                        try store.applyWithdrawalRecovery(id: id, snapshot: snapshot, recovered: recovered)
                    }
                    self.interruptedOverrides.removeValue(forKey: id)
                    self.overrideRevisions.removeValue(forKey: id)
                    self.persistencePending.remove(id)
                } catch {
                    if merged.state == .interrupted {
                        if self.overrideRevisions[id] == nil { self.overrideRevisions[id] = current.revision ?? 0 }
                        if let stored = store.records.first(where: { $0.id == id }),
                           stored.state == .interrupted, stored.summary == merged.summary, stored.endedAt == merged.endedAt {
                            self.overrideRevisions[id] = stored.revision ?? 0
                        }
                        self.interruptedOverrides[id] = merged
                        self.persistencePending.insert(id)
                    }
                }
            }
            self.withdrawalRetriesInFlight.remove(id)
            self.invalidateReportHandling(id: id)
            if changed {
                self.refresh()
            } else {
                self.updateReportHandlingEligibility(self.records)
                if previousError != store.persistenceError { self.persistenceError = store.persistenceError }
            }
            if self.withdrawalRetriesRequested.remove(id) != nil,
               self.records.contains(where: { $0.id == id && $0.hasPendingReportRecovery }) {
                self.retryPendingReportWithdrawals(id: id)
            }
        }
    }

    func retryPendingReportWithdrawalsFromView(id: UUID, now: Date = Date()) {
        // Most rows have nothing pending. Scrolling past them must not publish.
        guard records.contains(where: { $0.id == id && $0.hasPendingReportRecovery }) else { return }
        invalidateReportHandling(id: id)
        if let last = withdrawalViewLastAttempt[id], now.timeIntervalSince(last) < 30 { updateReportHandlingEligibility(records); return }
        withdrawalViewLastAttempt[id] = now
        guard !withdrawalRetriesInFlight.contains(id) else { return }
        retryPendingReportWithdrawals(id: id)
    }

    func withdrawalRetryIsInFlight(id: UUID) -> Bool { withdrawalRetriesInFlight.contains(id) }

    /// The journal is already running but the executor has not started. A failed
    /// history write here cannot rely on the executor's normal settlement path.
    func stopBeforeCopy(id: UUID, summary: String, cancelled: Bool, reason: ResultFailureReason? = nil) throws {
        do {
            if cancelled {
                try cancel(id: id, summary: summary)
            } else {
                try interrupt(id: id, summary: summary, reason: reason)
            }
        } catch {
            // A directory flush can fail after the terminal record was published.
            // Never replace a decision already present in the store.
            retainUnwrittenStop(id: id, summary: summary, reason: cancelled ? nil : reason)
            throw error
        }
    }

    private func retainUnwrittenStop(id: UUID, summary: String, reason: ResultFailureReason?) {
        guard let stored = storedRecord(id: id), stored.state == .running else { return }
        retainInterruptedOverride(id: id, summary: summary, results: stored.results, reason: reason,
                                  pendingWithdrawalReason: stored.withdrawalReason,
                                  pendingWithdrawalPaths: stored.pendingWithdrawalPaths)
    }

    func retainInterruptedOverride(id: UUID, summary: String, results: [ResultRow],
                                   reason: ResultFailureReason? = nil,
                                   pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil,
                                   removedStagingPaths: [String] = [],
                                   pendingCancellation: Bool = false) {
        guard var record = records.first(where: { $0.id == id }) else { return }
        record.state = .interrupted
        record.summary = summary
        if let reason, record.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.isSourceFault != true {
            record.failureReason = reason.rawValue
        }
        record.results = results
        record.endedAt = Date()
        record.expectedExclusionQueueQualification = nil
        let remainingStaging = (record.reportStagingPaths ?? []).filter { !removedStagingPaths.contains($0) }
        record.reportStagingPaths = remainingStaging.isEmpty ? nil : remainingStaging
        record.reportStagingPath = remainingStaging.last
        let pendingWithdrawalPaths = pendingWithdrawalPaths?.filter { !removedStagingPaths.contains($0) }
        record.pendingWithdrawalPaths = pendingWithdrawalPaths
        if let pendingWithdrawalPaths, !pendingWithdrawalPaths.isEmpty {
            record.pendingReportPaths = Array(Set((record.pendingReportPaths ?? []) + pendingWithdrawalPaths)).sorted()
            record.relativeReportPaths = nil
        }
        record.withdrawalReason = pendingWithdrawalReason
        if overrideRevisions[id] == nil { overrideRevisions[id] = store.records.first(where: { $0.id == id })?.revision ?? 0 }
        interruptedOverrides[id] = record
        invalidateReportHandling(id: id)
        persistencePending.insert(id)
        refresh(persistOverrides: false)
    }

    /// Exit settlement must check the stored record, not a presentation override.
    func storedRecord(id: UUID) -> LocalTransferRecord? {
        store.records.first { $0.id == id }
    }

    var hasStoredRunningRecord: Bool {
        store.records.contains { $0.state == .running }
    }

    func finish(
        id: UUID,
        results: [ResultRow],
        summary: String,
        hadIssues: Bool,
        quickOnlyUnverified: Bool? = nil,
        expectedExclusionQueueQualification: ExpectedExclusionQueueQualification? = nil,
        copyDurationSeconds: TimeInterval? = nil,
        verifyDurationSeconds: TimeInterval? = nil,
        performanceTelemetry: TransferPerformanceTelemetry? = nil,
        copyUSBLinkRate: UInt64? = nil,
        backupWrites: [BackupWriteMeasurement]? = nil,
        sourceFingerprint: String? = nil,
        liveCheck: LiveCardCheck? = nil,
        skippedFinderMetadataPaths: [String]? = nil,
        projectCardSnapshot: Data? = nil,
        cleanupOnlyStagingPaths: [String] = [],
        pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []
    ) throws {
        defer { refresh() }
        try beforeFinish?(id)
        try store.finish(
            id: id,
            results: results,
            summary: summary,
            hadIssues: hadIssues,
            quickOnlyUnverified: quickOnlyUnverified,
            expectedExclusionQueueQualification: expectedExclusionQueueQualification,
            copyDurationSeconds: copyDurationSeconds,
            verifyDurationSeconds: verifyDurationSeconds,
            performanceTelemetry: performanceTelemetry,
            copyUSBLinkRate: copyUSBLinkRate,
            backupWrites: backupWrites,
            sourceFingerprint: sourceFingerprint,
            skippedFinderMetadataPaths: skippedFinderMetadataPaths,
            projectCardSnapshot: projectCardSnapshot,
            cleanupOnlyStagingPaths: cleanupOnlyStagingPaths,
            pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths
        )
        if !hadIssues, let liveCheck { liveChecks[id] = liveCheck }
    }

    func recordReportPublicationFailure(id: UUID, summary: String, pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []) throws {
        defer { refresh() }
        try store.recordReportPublicationFailure(id: id, summary: summary, pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths)
    }

    func matchingVerifiedRecord(sourceFingerprint: String) -> LocalTransferRecord? {
        store.matchingVerifiedRecord(sourceFingerprint: sourceFingerprint)
    }

    func interrupt(id: UUID, summary: String, results: [ResultRow]? = nil, reason: ResultFailureReason? = nil, pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []) throws {
        defer { refresh() }
        try beforeInterrupt?(id)
        try store.interrupt(id: id, summary: summary, results: results, reason: reason, pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths)
    }

    func cancel(id: UUID, summary: String = "Cancelled", results: [ResultRow]? = nil, pendingWithdrawalReason: String? = nil, pendingWithdrawalPaths: [String]? = nil, removedStagingPaths: [String] = []) throws {
        defer { refresh() }
        try beforeCancel?(id)
        try store.cancel(id: id, summary: summary, results: results, pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: pendingWithdrawalPaths, removedStagingPaths: removedStagingPaths)
    }
}
