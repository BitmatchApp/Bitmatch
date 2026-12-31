import SwiftUI
import BitMatchEngine

struct SetupConnectedVolume: Identifiable, Equatable {
    enum Kind: Equatable {
        case card
        case drive
        case internalDrive
    }

    var id: URL { url }
    let url: URL
    let title: String
    let detail: String
    var kind: Kind = .drive
    var availableBytes: Int64? = nil
    var totalBytes: Int64? = nil
}

/// What differs per platform in the source and backup boxes: how a folder
/// is picked, how a backup is added and removed, and how a refusal is shown.
///
/// `addBackup` is retained for the synchronous compatibility API. Production
/// selection checks run through the drive worker and commit prepared URLs;
/// `didApproveBackup` updates platform discovery bookkeeping afterward.
struct SetupLocationsPlatform {
    var pickSource: @MainActor () async -> URL?
    var pickBackups: @MainActor () async -> [URL]
    var addBackup: @MainActor (URL) -> String?
    /// Updates platform discovery bookkeeping after a worker-approved selection
    /// has already passed policy and been committed to coordinator state.
    var didApproveBackup: @MainActor ([URL], URL?) -> Void = { _, _ in }
    var removeBackup: @MainActor (URL) -> Void
    var connectedSources: [SetupConnectedVolume] = []
    var connectedDestinations: [SetupConnectedVolume] = []
    var stacksComposerVertically = false
    /// The Mac supplies its journal-backed session list below the composer.
    /// iPad and iPhone keep the compact staged list here.
    var showsStagedQueue = true
    var pickFolderOnDrive: @MainActor (URL) async -> URL? = { _ in nil }
    var ensureDriveAccess: @MainActor () async -> Bool = { true }
    /// Available and total capacity for a backup, or nil.
    var capacity: (URL) -> SetupLocationsPresentation.Capacity?
    /// Shows refusals of the user's own pick or drop (Mac: the toast; iOS:
    /// an alert). Never called for an empty list.
    var showRefusals: @MainActor ([String]) -> Void
    /// Folders may be dropped onto the boxes (the Mac).
    var acceptsDrops: Bool
}

/// Choosing a source or backups from a pick or a drop, the same on every
/// platform. Production selection policy runs on the drive worker and applies
/// only if the captured source and destination selection is still current. A
/// running one-time transfer owns an immutable snapshot, so these choices can
/// compose the next card while it runs. Project transfers retain their lock.
@MainActor
struct SetupLocationSelection {
    let coordinator: SharedAppCoordinator
    let addBackup: (URL) -> String?
    let removeBackup: (URL) -> Void
    var didApproveBackup: ([URL], URL?) -> Void = { _, _ in }
    var kind: (URL) -> DestinationSelectionPolicy.ItemKind = DestinationSelectionPolicy.itemKind
    var isSystemFolder: (URL) -> Bool = DestinationSelectionPolicy.isMacSystemFolder
    var backupRefusal: (URL, URL?) -> String? = DestinationSelectionPolicy.userChoiceRefusal

    func chooseSource(_ url: URL) -> [String] {
        guard !coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow else { return [] }
        let path = BackupTargetPolicy.canonicalPath(url)
        if coordinator.stagedSetupTransfers.contains(where: {
            $0.id != coordinator.editingSetupTransferID &&
            BackupTargetPolicy.canonicalPath($0.source.url) == path
        }) {
            return ["This card is already in the queue."]
        }
        let decision = DestinationSelectionPolicy.evaluateSource(
            url,
            backups: coordinator.destinationURLs,
            kind: kind,
            isSystemFolder: isSystemFolder
        )
        if let reason = decision.reason { return [reason] }
        coordinator.sourceURL = url
        return []
    }

    func addBackups(_ urls: [URL]) -> [String] {
        guard !coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow else { return [] }
        let coordinator = self.coordinator
        return DestinationSelectionPolicy.addBackups(
            urls,
            source: coordinator.sourceURL,
            existing: { coordinator.destinationURLs },
            kind: kind,
            isSystemFolder: isSystemFolder,
            backupRefusal: backupRefusal,
            add: { url in addBackup(url) }
        )
    }

    /// A folder dropped onto an existing backup takes its place. The new
    /// folder is added through `addBackup` like any other, then moved into
    /// the old one's slot, and the old one is removed (on the Mac that also
    /// keeps discovery from adding the old drive straight back).
    func replaceBackup(at index: Int, with url: URL) -> [String] {
        guard (!coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow),
              coordinator.destinationURLs.indices.contains(index) else { return [] }
        let old = coordinator.destinationURLs[index]
        let decision = DestinationSelectionPolicy.evaluateBackup(
            url,
            source: coordinator.sourceURL,
            existing: coordinator.destinationURLs,
            replacing: index,
            kind: kind,
            isSystemFolder: isSystemFolder,
            backupRefusal: backupRefusal
        )
        if let reason = decision.reason { return [reason] }
        // The same folder dropped on itself changes nothing.
        guard BackupTargetPolicy.canonicalPath(old) != BackupTargetPolicy.canonicalPath(url) else { return [] }
        if let refusal = addBackup(url) { return [refusal] }
        removeBackup(old)
        var urls = coordinator.destinationURLs
        if let added = urls.lastIndex(of: url), index < urls.count {
            urls.remove(at: added)
            urls.insert(url, at: min(index, urls.count))
            coordinator.destinationURLs = urls
        }
        return []
    }

    func chooseSourcePrepared(_ url: URL, worker: DriveAccessWorker, jobKey: String,
                              check: RemoteChoiceCheck? = nil) async throws -> [String] {
        guard !coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow else { return [] }
        let expectedSource = coordinator.sourceURL
        let expectedDestinations = coordinator.destinationURLs
        let editingID = coordinator.editingSetupTransferID
        let stagedSources = coordinator.stagedSetupTransfers
            .filter { $0.id != editingID }
            .map(\.source.url)
        let inUse = coordinator.cardsInUse(except: editingID)
        let mounts = Set(([url] + expectedDestinations + stagedSources).map(DriveAccessWorker.mountKey(for:)))
        let reason = try await worker.perform(
            mountKeys: mounts,
            jobKey: jobKey
        ) { () -> String? in
            let selectedPath = BackupTargetPolicy.canonicalPath(url)
            if stagedSources.contains(where: { BackupTargetPolicy.canonicalPath($0) == selectedPath }) {
                return "This card is already in the queue."
            }
            if let reason = DestinationSelectionPolicy.evaluateSource(url, backups: expectedDestinations).reason
                ?? inUse.sourceRefusal(url) { return reason }
            try check?.onDisk()
            return nil
        }
        try Task.checkCancellation()
        if let reason { return [reason] }
        try check?.beforeApplying()
        guard coordinator.applyPreparedSource(
            expectedSource: expectedSource,
            expectedDestinations: expectedDestinations,
            newSource: url
        ) else { throw CancellationError() }
        return []
    }

    func addBackupsPrepared(_ urls: [URL], worker: DriveAccessWorker, jobKey: String,
                            check: RemoteChoiceCheck? = nil) async throws -> [String] {
        guard !coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow else { return [] }
        guard !urls.isEmpty else { return [] }
        let source = coordinator.sourceURL
        let current = coordinator.destinationURLs
        let inUse = coordinator.cardsInUse(except: coordinator.editingSetupTransferID)
        let mounts = Set((urls + current + [source].compactMap { $0 }).map(DriveAccessWorker.mountKey(for:)))
        let result = try await worker.perform(
            mountKeys: mounts,
            jobKey: jobKey
        ) { () -> PreparedBackupSelection in
            var candidate = current
            var accepted: [URL] = []
            var refusals: [String] = []
            for url in urls {
                if let reason = DestinationSelectionPolicy.evaluateBackup(
                    url, source: source, existing: candidate
                ).reason ?? inUse.backupRefusal(url) {
                    refusals.append(reason)
                } else {
                    candidate.append(url)
                    accepted.append(url)
                }
            }
            if !accepted.isEmpty { try check?.onDisk() }
            return PreparedBackupSelection(candidate: candidate, accepted: accepted, refusals: refusals)
        }
        try Task.checkCancellation()
        if !result.accepted.isEmpty {
            try check?.beforeApplying()
            guard coordinator.applyPreparedDestinations(
                result.candidate, expectedCurrent: current, expectedSource: source
            ) else { throw CancellationError() }
            didApproveBackup(result.accepted, nil)
        }
        return result.refusals
    }

    func replaceBackupPrepared(
        at index: Int, with url: URL, worker: DriveAccessWorker, jobKey: String
    ) async throws -> [String] {
        guard (!coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow),
              coordinator.destinationURLs.indices.contains(index) else { return [] }
        let source = coordinator.sourceURL
        let current = coordinator.destinationURLs
        let old = current[index]
        let inUse = coordinator.cardsInUse(except: coordinator.editingSetupTransferID)
        let mounts = Set(([url, old] + current + [source].compactMap { $0 }).map(DriveAccessWorker.mountKey(for:)))
        let result = try await worker.perform(
            mountKeys: mounts,
            jobKey: jobKey
        ) { () -> PreparedBackupReplacement in
            let decision = DestinationSelectionPolicy.evaluateBackup(
                url, source: source, existing: current, replacing: index
            )
            if let refusal = decision.reason ?? inUse.backupRefusal(url) {
                return PreparedBackupReplacement(candidate: current, refusal: refusal, isNoOp: false)
            }
            guard BackupTargetPolicy.canonicalPath(old) != BackupTargetPolicy.canonicalPath(url) else {
                return PreparedBackupReplacement(candidate: current, refusal: nil, isNoOp: true)
            }
            var candidate = current
            candidate[index] = url
            return PreparedBackupReplacement(candidate: candidate, refusal: nil, isNoOp: false)
        }
        try Task.checkCancellation()
        guard result.refusal == nil, !result.isNoOp else { return result.refusal.map { [$0] } ?? [] }
        guard coordinator.applyPreparedDestinations(
            result.candidate, expectedCurrent: current, expectedSource: source
        ) else { throw CancellationError() }
        didApproveBackup([url], old)
        return []
    }

    // MARK: Setup's own choices

    /// Shown when a choice was checked twice and the selection changed under
    /// it both times, so it is never dropped without a word.
    static let selectionChangedReason = "The selection changed while that folder was being checked. Choose it again."
    static let selectionLockedReason = "A project card is waiting to start, so the card and backups can’t change yet."

    /// `chooseSourcePrepared`, checked once more when only the backups
    /// changed meanwhile. A newer card, or a queued card opened for editing,
    /// replaces this choice instead.
    func chooseSourceRechecking(_ url: URL, worker: DriveAccessWorker, jobKey: String) async throws -> [String] {
        let source = coordinator.sourceURL
        let editingID = coordinator.editingSetupTransferID
        return try await rechecking(
            editingID: editingID,
            stillWanted: { coordinator.sourceURL == source && coordinator.editingSetupTransferID == editingID }
        ) {
            try await chooseSourcePrepared(url, worker: worker, jobKey: jobKey)
        }
    }

    /// `addBackupsPrepared`, checked once more against the latest selection
    /// when the card or the other backups changed meanwhile. `editingID` is the
    /// queued card open for editing when the user made the choice.
    func addBackupsRechecking(
        _ urls: [URL], editingID: UUID?, worker: DriveAccessWorker, jobKey: String
    ) async throws -> [String] {
        try await rechecking(editingID: editingID) {
            try await addBackupsPrepared(urls, worker: worker, jobKey: jobKey)
        }
    }

    /// `replaceBackupPrepared` for the backup `old`, wherever it is in the
    /// list by the time the check runs.
    func replaceBackupRechecking(
        _ old: URL, with url: URL, editingID: UUID?, worker: DriveAccessWorker, jobKey: String
    ) async throws -> [String] {
        try await rechecking(editingID: editingID) {
            guard let index = coordinator.destinationURLs.firstIndex(of: old) else {
                return [Self.selectionChangedReason]
            }
            return try await replaceBackupPrepared(at: index, with: url, worker: worker, jobKey: jobKey)
        }
    }

    /// The prepared checks throw `CancellationError` when the selection they
    /// were made against is gone. Every attempt runs the full check again.
    private func rechecking(
        editingID: UUID?,
        stillWanted: @MainActor () -> Bool = { true },
        _ check: @MainActor () async throws -> [String]
    ) async throws -> [String] {
        for _ in 0..<2 {
            // Never carry a choice into or out of a queued card's edit.
            guard coordinator.editingSetupTransferID == editingID else {
                return [Self.selectionChangedReason]
            }
            do {
                return try await check()
            } catch is CancellationError {
                try Task.checkCancellation()
                if coordinator.isDestinationSelectionLocked { return [Self.selectionLockedReason] }
                guard stillWanted() else { throw CancellationError() }
            }
        }
        return [Self.selectionChangedReason]
    }

    // MARK: A backup choice in its turn

    /// Touches the same parts of a chosen drive that the full check reads.
    /// The answer is not used: only the full check can accept a backup.
    nonisolated static let readDrive: @Sendable (URL) -> Void = { url in
        _ = DestinationSelectionPolicy.evaluateBackup(url, source: nil, existing: [])
    }

    /// `addBackupsRechecking` once the drives have answered.
    func addBackupsInTurn(
        _ urls: [URL], editingID: UUID?, queue: BackupSelectionQueue,
        worker: DriveAccessWorker, jobKey: String,
        limit: Duration = .seconds(10), readDrive: @escaping @Sendable (URL) -> Void = SetupLocationSelection.readDrive
    ) async throws -> [String] {
        guard try await drivesAnswer(
            urls, queue: queue, worker: worker, jobKey: jobKey, limit: limit, readDrive: readDrive
        ) else { return [Self.noAnswerReason(urls)] }
        return try await addBackupsRechecking(urls, editingID: editingID, worker: worker, jobKey: jobKey)
    }

    /// `replaceBackupRechecking` once the new drive has answered.
    func replaceBackupInTurn(
        _ old: URL, with url: URL, editingID: UUID?, queue: BackupSelectionQueue,
        worker: DriveAccessWorker, jobKey: String,
        limit: Duration = .seconds(10), readDrive: @escaping @Sendable (URL) -> Void = SetupLocationSelection.readDrive
    ) async throws -> [String] {
        guard try await drivesAnswer(
            [url], queue: queue, worker: worker, jobKey: jobKey, limit: limit, readDrive: readDrive
        ) else { return [Self.noAnswerReason([url])] }
        return try await replaceBackupRechecking(old, with: url, editingID: editingID, worker: worker, jobKey: jobKey)
    }

    /// Reads the chosen drives before the full check. A read that hangs keeps
    /// its drives reserved in the worker, so this reserves only the chosen
    /// ones: the card and the other backups stay free for the next choice.
    /// Returns false when the read passed `limit` while another choice waited.
    /// With nothing waiting, a slow drive has all the time it needs.
    private func drivesAnswer(
        _ urls: [URL], queue: BackupSelectionQueue, worker: DriveAccessWorker, jobKey: String,
        limit: Duration, readDrive: @escaping @Sendable (URL) -> Void
    ) async throws -> Bool {
        let watchdog = Task { @MainActor () -> Bool in
            // Does not count time the computer spent asleep.
            let clock = SuspendingClock()
            let start = clock.now
            while !(queue.hasWaiting && start.duration(to: clock.now) >= limit) {
                try? await Task.sleep(for: .milliseconds(100))
                if Task.isCancelled { return false }
            }
            worker.cancel(jobKey: jobKey)
            return true
        }
        defer { watchdog.cancel() }
        do {
            try await worker.perform(
                mountKeys: Set(urls.map(DriveAccessWorker.mountKey(for:))), jobKey: jobKey
            ) {
                for url in urls { readDrive(url) }
            }
            return true
        } catch is CancellationError {
            watchdog.cancel()
            try Task.checkCancellation()
            guard await watchdog.value else { throw CancellationError() }
            return false
        }
    }

    /// Names the drive from its path alone: asking the drive could hang too.
    static func noAnswerReason(_ urls: [URL]) -> String {
        guard urls.count == 1, let url = urls.first else {
            return "BitMatch could not check those folders. A drive may be busy or not responding. Choose them again when it is ready."
        }
        let name = URL(fileURLWithPath: DriveAccessWorker.mountKey(for: url), isDirectory: true).lastPathComponent
        return "BitMatch could not check “\(name)”. The drive may be busy or not responding. Choose it again when it is ready."
    }
}

/// Runs backup choices one at a time, in the order they were made. Each one
/// gets its own check, and a later click never cancels an earlier one.
@MainActor
final class BackupSelectionQueue {
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var last: Task<Void, Never>?
    private var pendingPaths: Set<String> = []

    /// Whether another choice waits behind the one being checked.
    var hasWaiting: Bool { tasks.count > 1 }

    /// Adds folders. A second click on a drive still being checked is ignored.
    func add(_ urls: [URL], operation: @escaping @MainActor ([URL]) async -> Void) {
        let waiting = urls.filter { !pendingPaths.contains($0.standardizedFileURL.path) }
        guard !waiting.isEmpty else { return }
        let paths = Set(waiting.map { $0.standardizedFileURL.path })
        pendingPaths.formUnion(paths)
        run { [weak self] in
            await operation(waiting)
            self?.pendingPaths.subtract(paths)
        }
    }

    func run(_ operation: @escaping @MainActor () async -> Void) {
        let id = UUID()
        let previous = last
        let task = Task { @MainActor [weak self] in
            await previous?.value
            if !Task.isCancelled { await operation() }
            self?.tasks[id] = nil
        }
        tasks[id] = task
        last = task
    }

    func cancelAll() {
        tasks.values.forEach { $0.cancel() }
        tasks = [:]
        last = nil
        pendingPaths = []
    }
}

private struct PreparedBackupSelection: Sendable {
    let candidate: [URL]
    let accepted: [URL]
    let refusals: [String]
}

private struct PreparedBackupReplacement: Sendable {
    let candidate: [URL]
    let refusal: String?
    let isNoOp: Bool
}

/// The source and backup boxes wired to `SharedAppCoordinator`, for every
/// platform. Each platform passes only its pickers and how it shows a
/// refusal (`SetupLocationsPlatform`). Needs no environment objects.
@MainActor
struct CoordinatorSetupLocations: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    /// Observed directly so the detected camera name stays current.
    @ObservedObject private var cameraLabels: CameraLabelModel
    let context: SetupLocationsContext
    let advanced: AnyView
    let platform: SetupLocationsPlatform
    let transferTransitionContext: QueueTransferTransitionContext?
    @State private var sourceSelectionTask: Task<Void, Never>?
    @State private var backupSelectionQueue = BackupSelectionQueue()
    @State private var sourceSelectionGeneration = UUID()
    @State private var selectionJobNamespace = UUID().uuidString

    init(
        coordinator: SharedAppCoordinator,
        context: SetupLocationsContext,
        advanced: AnyView,
        platform: SetupLocationsPlatform,
        transferTransitionContext: QueueTransferTransitionContext? = nil
    ) {
        _coordinator = ObservedObject(wrappedValue: coordinator)
        _cameraLabels = ObservedObject(wrappedValue: coordinator.cameraLabels)
        self.context = context
        self.advanced = advanced
        self.platform = platform
        self.transferTransitionContext = transferTransitionContext
    }

    var body: some View {
        SetupLocationsView(
            presentation: presentation,
            actions: actions,
            verificationMode: $coordinator.verificationMode,
            connectedSources: eligibleConnectedSources,
            connectedDestinations: eligibleConnectedDestinations,
            editingID: coordinator.editingSetupTransferID,
            stacksVertically: platform.stacksComposerVertically,
            advanced: advanced,
            drops: platform.acceptsDrops ? drops : nil,
            transferTransitionContext: transferTransitionContext
        )
        .onDisappear {
            sourceSelectionTask?.cancel()
            backupSelectionQueue.cancelAll()
            coordinator.selectionWorker.cancel(jobKey: sourceSelectionJobKey)
            coordinator.selectionWorker.cancel(jobKey: backupSelectionJobKey)
        }
        if let info = coordinator.sourceFolderInfo, info.url == coordinator.sourceURL, !coordinator.isAnalysingSource,
           let warning = TransferOptionsPresentation.existingASCMHLWarning(
               problem: info.ascMHLProblem, generateASCMHL: coordinator.generateASCMHL,
               mode: coordinator.verificationMode, leftOut: coordinator.appleDoubleSelection.paths ?? []) {
            VStack(alignment: .leading, spacing: 4) {
                Label(info.ascMHLProblem?.cardConcern == nil ? "BitMatch can’t add to this card’s ASC MHL record"
                          : "This card doesn’t match its ASC MHL record", systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.bold()).foregroundStyle(.orange)
                Text(warning).font(.caption).fixedSize(horizontal: false, vertical: true)
            }.accessibilityElement(children: .combine)
        }
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        if let info = coordinator.sourceFolderInfo, info.url == coordinator.sourceURL,
           !coordinator.isAnalysingSource, info.emptyRecordings.count > 0 {
            let preview = info.emptyRecordings
            VStack(alignment: .leading, spacing: 4) {
                Label(preview.count == 1 ? "1 empty recording on the source" : "\(preview.count) empty recordings on the source",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.subheadline.bold()).foregroundStyle(.orange)
                Text(verbatim: preview.examples.joined(separator: "\n"))
                    .font(.callout).textSelection(.enabled)
                Text("These files contain no data. BitMatch will still copy them. Keep the card and check the originals.")
                    .font(.caption)
            }.accessibilityElement(children: .combine)
        }
        if let prompt = coordinator.coveragePrompt {
            switch prompt {
            case .unknownIdentity, .noLocalMatch:
                // Nothing to act on, and not a warning.
                EmptyView()
            case .previous(let selection):
                ReturningCardPanel(input: selection, check: coordinator.returningCardCheck,
                                   priorBackupLine: SetupPresentation.returningCardLine(coordinator: coordinator))
            }
        }
        #endif
        if let preview = coordinator.outputFolderPreview {
            LabeledContent("New backup folder", value: preview)
                .font(.subheadline)
        }
    }

    private var eligibleConnectedSources: [SetupConnectedVolume] {
        platform.connectedSources.filter { volume in
            let root = volume.url.standardizedFileURL.path
            if let source = coordinator.sourceURL {
                let sourcePath = source.standardizedFileURL.path
                if sourcePath == root || sourcePath.hasPrefix(root + "/") { return true }
            }
            return !coordinator.destinationURLs.contains { destination in
                let destinationPath = destination.standardizedFileURL.path
                return destinationPath == root || destinationPath.hasPrefix(root + "/")
            }
        }
    }

    private var eligibleConnectedDestinations: [SetupConnectedVolume] {
        // Show connected volumes; the worker enforces destination policy on choice.
        platform.connectedDestinations
    }

    private var presentation: SetupLocationsPresentation {
        let review = coordinator.appleDoubleSelection
        return .make(
            sourceURL: coordinator.sourceURL,
            sourceFileCount: SetupLocationsPresentation.selectedSourceFileCount(
                totalFileCount: coordinator.sourceFolderInfo?.fileCount,
                ignoresAppleDouble: review.enabled, reviewedPaths: review.paths),
            sourceBytes: coordinator.sourceFolderInfo?.totalSize,
            isAnalysingSource: coordinator.isAnalysingSource,
            cameraName: cameraLabels.detectedCameraName ?? coordinator.detectedCamera?.displayName,
            connectedSourceDetail: connectedSourceDetail,
            omitsSourceSize: review.enabled && review.paths?.isEmpty != true,
            stagedSources: platform.showsStagedQueue ? stagedPresentations : [],
            destinationURLs: coordinator.destinationURLs,
            destinationNames: Dictionary(
                zip(coordinator.destinationURLs, coordinator.destinationVolumeNames),
                uniquingKeysWith: { _, latest in latest }
            ),
            capacity: { coordinator.destinationCapacity(for: $0) },
            isOperationInProgress: coordinator.isOperationInProgress,
            keepsComposerEditableDuringOperation: !coordinator.usesProjectWorkflow,
            showsAddAnotherCard: !coordinator.isOperationInProgress
                && coordinator.sourceURL != nil
                && !coordinator.usesProjectWorkflow
                && !coordinator.photographerJobViewModel.hasPreparedIngestAwaitingStart,
            canAddAnotherCard: coordinator.canEnqueueSelection,
            addAnotherCardDisabledReason: addAnotherCardDisabledReason,
            nextStep: context.nextStep,
            layout: context.layout
        )
    }

    private var connectedSourceDetail: String? {
        guard let source = coordinator.sourceURL else { return nil }
        let sourcePath = source.standardizedFileURL.path
        return platform.connectedSources.first { volume in
            let root = volume.url.standardizedFileURL.path
            return sourcePath == root || sourcePath.hasPrefix(root + "/")
        }?.detail.replacingOccurrences(of: " card ·", with: " ·")
    }

    private var stagedPresentations: [SetupLocationsPresentation.StagedSource] {
        let records = coordinator.stagedSetupTransfers
        let first = records.first
        return records.map { record in
            let destinations = record.destinations.map { DestinationIdentityPresentation.title(for: $0.url) }
            let difference = first.map {
                SetupQueueDifferencePolicy.compare(
                    firstDestinations: $0.destinations.map(\.url),
                    firstMode: $0.verificationMode,
                    destinations: record.destinations.map(\.url),
                    mode: record.verificationMode
                )
            } ?? SetupQueueDifference(destinations: false, verificationMode: false)
            return SetupLocationsPresentation.StagedSource(
                id: record.id,
                title: record.title,
                path: record.source.url.path,
                detail: "\(record.destinations.count) destination\(record.destinations.count == 1 ? "" : "s") · Ready",
                destinationNames: destinations,
                verificationMode: record.verificationMode,
                destinationsDiffer: difference.destinations,
                modeDiffers: difference.verificationMode
            )
        }
    }

    private var addAnotherCardDisabledReason: String? {
        guard !coordinator.canEnqueueSelection else { return nil }
        if coordinator.isAnalysingSource { return "Analyzing source…" }
        if let blocker = coordinator.operationReadinessAssessment.blockingIssues.first { return blocker }
        if coordinator.destinationURLs.isEmpty { return "Choose at least one destination first." }
        return "This card is not ready to add."
    }

    private var selection: SetupLocationSelection {
        SetupLocationSelection(
            coordinator: coordinator,
            addBackup: { url in platform.addBackup(url) },
            removeBackup: { url in platform.removeBackup(url) },
            didApproveBackup: { urls, replaced in platform.didApproveBackup(urls, replaced) }
        )
    }

    private var sourceSelectionJobKey: String { "setup.selection.\(selectionJobNamespace).source" }
    private var backupSelectionJobKey: String { "setup.selection.\(selectionJobNamespace).backup" }

    private func chooseSourcePrepared(_ url: URL) {
        sourceSelectionTask?.cancel()
        coordinator.selectionWorker.cancel(jobKey: sourceSelectionJobKey)
        let request = UUID()
        sourceSelectionGeneration = request
        let selection = self.selection
        let platform = self.platform
        let worker = coordinator.selectionWorker
        sourceSelectionTask = Task { @MainActor in
            defer { if sourceSelectionGeneration == request { sourceSelectionTask = nil } }
            do {
                let refusals = try await selection.chooseSourceRechecking(
                    url, worker: worker, jobKey: sourceSelectionJobKey
                )
                guard !Task.isCancelled, sourceSelectionGeneration == request else { return }
                presentRefusals(refusals, platform: platform)
            } catch is CancellationError {
                return
            } catch {
                guard sourceSelectionGeneration == request else { return }
                presentRefusals([error.localizedDescription], platform: platform)
            }
        }
    }

    private func addBackupsPrepared(_ urls: [URL]) {
        let selection = self.selection
        let platform = self.platform
        let worker = coordinator.selectionWorker
        let jobKey = backupSelectionJobKey
        let queue = backupSelectionQueue
        // Read now, not when this choice's turn comes.
        let editingID = coordinator.editingSetupTransferID
        queue.add(urls) { waiting in
            await presentBackupSelection(platform: platform) {
                try await selection.addBackupsInTurn(
                    waiting, editingID: editingID, queue: queue, worker: worker, jobKey: jobKey)
            }
        }
    }

    private func replaceBackupPrepared(_ old: URL, with url: URL) {
        let selection = self.selection
        let platform = self.platform
        let worker = coordinator.selectionWorker
        let jobKey = backupSelectionJobKey
        let queue = backupSelectionQueue
        let editingID = coordinator.editingSetupTransferID
        queue.run {
            await presentBackupSelection(platform: platform) {
                try await selection.replaceBackupInTurn(
                    old, with: url, editingID: editingID, queue: queue, worker: worker, jobKey: jobKey)
            }
        }
    }

    private var actions: SetupLocationsActions {
        let coordinator = self.coordinator
        let platform = self.platform
        return SetupLocationsActions(
            pickSource: {
                Task { @MainActor in
                    // A cancelled picker keeps the current source.
                    guard let url = await platform.pickSource() else { return }
                    chooseSourcePrepared(url)
                }
            },
            clearSource: {
                guard !coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow else { return }
                coordinator.sourceURL = nil
            },
            addAnotherCard: {
                // Retain the synchronous bridge for existing presentations;
                // production SetupLocationsView prefers the async action.
                nil
            },
            addAnotherCardAsync: {
                guard coordinator.canEnqueueSelection else { return nil }
                do {
                    return try await coordinator.enqueueSelectionPrepared()
                } catch {
                    platform.showRefusals([error.localizedDescription])
                    return nil
                }
            },
            chooseConnectedSource: { url in
                Task { @MainActor in
                    guard await platform.ensureDriveAccess() else { return }
                    chooseSourcePrepared(url)
                }
            },
            chooseFolderOnSource: { oldURL in
                Task { @MainActor in
                    let startingAt = containingVolumeURL(for: oldURL, in: platform.connectedSources) ?? oldURL
                    guard await platform.ensureDriveAccess(),
                          let url = await platform.pickFolderOnDrive(startingAt) else { return }
                    chooseSourcePrepared(url)
                }
            },
            chooseConnectedBackup: { url in
                Task { @MainActor in
                    guard await platform.ensureDriveAccess() else { return }
                    addBackupsPrepared([url])
                }
            },
            chooseFolderOnBackup: { oldURL in
                Task { @MainActor in
                    let startingAt = containingVolumeURL(for: oldURL, in: platform.connectedDestinations) ?? oldURL
                    guard await platform.ensureDriveAccess(),
                          let url = await platform.pickFolderOnDrive(startingAt) else { return }
                    replaceBackupPrepared(oldURL, with: url)
                }
            },
            editStagedCard: { id in
                // Retain the synchronous bridge for existing presentations;
                // production SetupLocationsView prefers the async action.
                false
            },
            editStagedCardAsync: { id in
                do {
                    try await coordinator.editSetupTransferPrepared(id: id)
                    return id
                } catch {
                    platform.showRefusals([error.localizedDescription])
                    return nil
                }
            },
            cancelEdit: { coordinator.cancelSetupTransferEdit() },
            moveStagedCard: { id, index in
                do { try coordinator.moveQueuedTransfer(id: id, to: index) }
                catch { platform.showRefusals([error.localizedDescription]) }
            },
            removeStagedCard: { id in
                do { try coordinator.removeQueuedTransfer(id) }
                catch { platform.showRefusals([error.localizedDescription]) }
            },
            pickBackups: {
                Task { @MainActor in
                    let urls = await platform.pickBackups()
                    addBackupsPrepared(urls)
                }
            },
            removeBackup: { url in
                guard !coordinator.isOperationInProgress || !coordinator.usesProjectWorkflow else { return }
                platform.removeBackup(url)
            }
        )
    }

    private var drops: SetupLocationsDrops {
        let platform = self.platform
        return SetupLocationsDrops(
            source: { providers in
                guard providers.count == 1 else {
                    presentRefusals(["Drop one source folder at a time"], platform: platform)
                    return false
                }
                loadDroppedURLs(providers) { urls in
                    guard let url = urls.first else {
                        presentRefusals(["Could not read the dropped folder"], platform: platform)
                        return
                    }
                    chooseSourcePrepared(url)
                }
                return true
            },
            addBackups: { providers in
                loadDroppedURLs(providers) { urls in
                    guard !urls.isEmpty else {
                        presentRefusals(["Could not read the dropped folder"], platform: platform)
                        return
                    }
                    addBackupsPrepared(urls)
                }
                return true
            },
            replaceBackup: { index, providers in
                guard providers.count == 1 else {
                    presentRefusals(["Drop one folder onto a destination to replace it"], platform: platform)
                    return false
                }
                guard coordinator.destinationURLs.indices.contains(index) else { return false }
                let old = coordinator.destinationURLs[index]
                loadDroppedURLs(providers) { urls in
                    guard let url = urls.first else {
                        presentRefusals(["Could not read the dropped folder"], platform: platform)
                        return
                    }
                    replaceBackupPrepared(old, with: url)
                }
                return true
            }
        )
    }
}

private func containingVolumeURL(for selection: URL, in volumes: [SetupConnectedVolume]) -> URL? {
    let selectionPath = selection.standardizedFileURL.path
    return volumes.first { volume in
        let root = volume.url.standardizedFileURL.path
        return selectionPath == root || selectionPath.hasPrefix(root + "/")
    }?.url
}

/// Reads file URLs from dropped items, then calls back on the main actor
/// with those it could read, in drop order. Not actor-isolated: the item
/// providers call back on their own queues.
private func loadDroppedURLs(_ providers: [NSItemProvider], completion: @escaping @MainActor @Sendable ([URL]) -> Void) {
    let group = DispatchGroup()
    let loaded = DroppedURLs()
    for (offset, provider) in providers.enumerated() {
        group.enter()
        _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
            defer { group.leave() }
            guard let nsURL = object as? NSURL else { return }
            loaded.append(nsURL as URL, at: offset)
        }
    }
    group.notify(queue: .main) {
        let urls = loaded.inDropOrder
        Task { @MainActor in completion(urls) }
    }
}

/// URLs arriving from item providers on their own queues.
private final class DroppedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [(offset: Int, url: URL)] = []

    func append(_ url: URL, at offset: Int) {
        lock.lock()
        items.append((offset, url))
        lock.unlock()
    }

    var inDropOrder: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return items.sorted { $0.offset < $1.offset }.map(\.url)
    }
}

@MainActor
private func presentRefusals(_ refusals: [String], platform: SetupLocationsPlatform) {
    guard !refusals.isEmpty else { return }
    platform.showRefusals(refusals)
}

/// Runs one backup choice and shows why it was refused, if it was.
@MainActor
private func presentBackupSelection(
    platform: SetupLocationsPlatform,
    _ choose: @MainActor () async throws -> [String]
) async {
    do {
        let refusals = try await choose()
        guard !Task.isCancelled else { return }
        presentRefusals(refusals, platform: platform)
    } catch is CancellationError {
        return
    } catch {
        guard !Task.isCancelled else { return }
        presentRefusals([error.localizedDescription], platform: platform)
    }
}
