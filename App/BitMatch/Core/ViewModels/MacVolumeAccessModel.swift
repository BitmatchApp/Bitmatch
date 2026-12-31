// Core/ViewModels/MacVolumeAccessModel.swift
//
// The Mac-only half of the old file-selection view model: the volume
// monitor and backup-drive discovery, /Volumes bookmarks, and last-used
// backups. The selection itself (source, backups,
// compare folders and their folder info) lives in SharedAppCoordinator;
// this model reads it and writes changes through it.
import Foundation
import SwiftUI
import Combine
import BitMatchEngine

#if os(macOS)
import AppKit
#endif

/// A scope is started on the drive worker and transferred to the view model
/// only after the request is still current. Dropping a stale result releases it.
final class MacSecurityScopeLease: @unchecked Sendable {
    let url: URL
    let didStart: Bool
    let isVolumesDirectory: Bool

    init(startingAccessTo url: URL) {
        self.url = url
        didStart = url.startAccessingSecurityScopedResource()
        isVolumesDirectory = DriveAccessPolicy.isVolumesPath(url.path)
    }

    deinit {
        if didStart { url.stopAccessingSecurityScopedResource() }
    }
}

private struct MacBookmarkLoadResult: Sendable {
    let volumesLease: MacSecurityScopeLease?
    let legacyLeases: [MacSecurityScopeLease]
    let legacyURLsToAnalyze: [URL]
    let staleLegacyKeys: [String]
    /// The permission to save in place of one that macOS calls stale.
    let renewedVolumesBookmark: Data?
}

private struct MacVolumesGrantResult: Sendable {
    let bookmarkData: Data
    let lease: MacSecurityScopeLease?
    let isVolumesDirectory: Bool
}

/// What to do with the saved permission for all drives. It is never deleted: a
/// permission that does not open today can open again, and a new grant
/// replaces it.
enum VolumesBookmarkPolicy: Equatable {
    case use, useAndRenew, keepUnused

    static func decide(opened: Bool, isStale: Bool, folderIsThere: Bool) -> Self {
        guard opened, folderIsThere else { return .keepUnused }
        return isStale ? .useAndRenew : .use
    }
}

enum DriveAccessPolicy {
    static func needsDriveAccess(isSandboxed: Bool, hasActiveVolumesScope: Bool) -> Bool {
        isSandboxed && !hasActiveVolumesScope
    }

    static func grantsAccess(chosenPath: String?, hasActiveVolumesScope: Bool) -> Bool {
        guard let chosenPath else { return false }
        return grantsAccess(isVolumesDirectory: isVolumesPath(chosenPath),
                            hasActiveVolumesScope: hasActiveVolumesScope)
    }

    static func grantsAccess(isVolumesDirectory: Bool, hasActiveVolumesScope: Bool) -> Bool {
        isVolumesDirectory && hasActiveVolumesScope
    }

    static func isVolumesPath(_ path: String) -> Bool {
        let chosen = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
        let volumes = URL(fileURLWithPath: "/Volumes").standardizedFileURL.resolvingSymlinksInPath().path
        return chosen == volumes
    }

    enum GrantError: Error { case notVolumesFolder }

    /// Only the Volumes folder covers the next card too. Checked before
    /// anything is saved, so a wrong pick cannot replace a good grant.
    static func requireVolumesFolder(_ url: URL) throws {
        guard isVolumesPath(url.path) else { throw GrantError.notVolumesFolder }
    }

    static let grantFailedMessage = "BitMatch could not get access to your drives. Try again."

    /// What to tell the person after they clicked Allow and it did not work.
    /// Nil when the request was simply replaced or cancelled.
    static func grantFailureMessage(_ error: Error) -> String? {
        if error is CancellationError { return nil }
        if case GrantError.notVolumesFolder = error {
            return "Choose the Volumes folder itself, not a drive or another folder."
        }
        if let busy = error as? DriveAccessWorker.WorkerError { return busy.localizedDescription }
        return grantFailedMessage
    }

    @MainActor
    static func resolveMenuChoice(
        needsAccess: Bool,
        requestAccess: (@escaping (Bool) -> Void) -> Void,
        completion: @escaping (Bool) -> Void
    ) {
        guard needsAccess else { completion(true); return }
        requestAccess(completion)
    }
}

/// A plugged-in card that "Add it to the queue while copying" could not add.
struct AutoQueueFailure: Equatable {
    let volumeID: String
    let cardName: String
    let reason: String
    /// Transfers that existed then. A later one means the card was added.
    let earlierRecordIDs: Set<UUID>

    var message: String { "\(cardName) was not added to the queue. \(reason)" }
}

@MainActor
final class MacVolumeAccessModel: ObservableObject {
    // MARK: - Published Properties
    // Auto-detected volumes
    @Published var detectedCameraCards: [VolumeMonitorService.DetectedVolume] = []
    @Published var detectedBackupDrives: [VolumeMonitorService.DetectedVolume] = []
    @Published private(set) var needsDriveAccess: Bool
    private(set) var hasVolumeAccess = false

    // MARK: - Private Properties
    private weak var shared: SharedAppCoordinator?
    private let lastDestinationsKey = "lastUsedDestinations"
    private let maxRememberedDestinations = 5
    var volumeMonitor = VolumeMonitorService.shared
    private var cancellables = Set<AnyCancellable>()
    /// Retaining each lease keeps its access scope active; dropping a stale
    /// result releases the scope through the lease's deinitializer.
    private var activeSecurityScopes: [MacSecurityScopeLease] = []
    private let isSandboxed: Bool
    /// Destination paths the user explicitly removed. Discovery auto-add
    /// skips these until the drive disappears (unplug) or the user re-adds
    /// it, so rediscovery never undoes a deliberate removal.
    private var dismissedDestinationPaths = Set<String>()
    private var autoQueuedVolumeIDs = Set<String>()
    @Published private var autoQueueFailures: [AutoQueueFailure] = []
    /// Cards already announced as not queued, so each is announced once
    /// while it stays plugged in.
    private var announcedAutoQueueFailures = Set<String>()
    /// Volumes plugged in since the current copy or queue began.
    private(set) var arrivedDuringRunVolumeIDs = Set<String>()
    /// Volumes that were mounted but still being read when the run began.
    /// Their rows appear later, and that is no arrival.
    private var unreadMountPathsAtRunStart = Set<String>()
    private var runIsActive = false
    /// A plugged-in card is being read for the queue. The copy can end
    /// meanwhile, and the queue goes on once the card is added.
    private var isAddingArrivedCard = false
    private var selectedSourceMountIdentity: String?
    private var sourceIdentityGeneration: UInt64 = 0
    private var sourceIdentityTask: Task<Void, Never>?
    private var restoreGeneration: UInt64 = 0
    private var bookmarkLoadGeneration: UInt64 = 0
    private var accessRequestGeneration: UInt64 = 0
    private let workerNamespace = UUID().uuidString
    private var restoreTask: Task<Void, Never>?
    private var bookmarkLoadTask: Task<Void, Never>?
    #if os(macOS)
    private weak var accessPanel: NSOpenPanel?
    #endif
    private var grantTask: Task<Void, Never>?
    private var latestConnectedVolumes: [ConnectedDrivesPresentation.Volume] = []
    private var hasReceivedConnectedVolumesUpdate = false
    private var connectedVolumesGeneration: UInt64 = 0
    private var connectedVolumesTask: Task<Void, Never>?
    /// Tests replace this with deterministic mount identities; the app reads
    /// the mounted filesystem, not just the path under /Volumes.
    var sourceMountIdentity: @Sendable (URL) -> String? = VolumeMonitorService.selectionIdentity
    /// Volume facts for `BackupTargetPolicy`. Tests supply their own, since
    /// their drives are not mounted.
    var volumeFacts: @Sendable (URL) -> BackupTargetPolicy.VolumeFacts? = BackupTargetPolicy.VolumeFacts.read
    /// Existence seam lets restore tests use lexical synthetic mount paths
    /// without touching a mounted or user-owned volume.
    var restorePathExists: @Sendable (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    /// The coordinator's preference store. Tests inject a private suite so
    /// recents and last-used backups cannot race with another test process.
    private var defaults: UserDefaults
    private let driveAccessWorker: DriveAccessWorker
    var lastUsedDefaults: UserDefaults {
        get { defaults }
        set { defaults = newValue }
    }

    private var sourceURL: URL? { shared?.sourceURL }
    private var destinationURLs: [URL] { shared?.destinationURLs ?? [] }

    // MARK: - Initialization
    init(
        shared: SharedAppCoordinator,
        enableVolumeMonitoring: Bool = true,
        defaults: UserDefaults? = nil,
        driveAccessWorker: DriveAccessWorker? = nil,
        isSandboxed: Bool? = nil
    ) {
        let isSandboxed = isSandboxed ?? (ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil)
        self.isSandboxed = isSandboxed
        self.defaults = defaults ?? shared.defaults
        self.driveAccessWorker = driveAccessWorker ?? shared.selectionWorker
        self.hasVolumeAccess = self.defaults.data(forKey: "volumesDirectoryBookmark") != nil
        self.needsDriveAccess = DriveAccessPolicy.needsDriveAccess(
            isSandboxed: isSandboxed,
            hasActiveVolumesScope: false
        )
        self.shared = shared
        observeSelection(of: shared)
        if enableVolumeMonitoring {
            setupVolumeMonitoring()
            loadSavedBookmarks()
        }
    }

    /// Last-used backups follow the shared selection. `$destinationURLs`
    /// publishes the new value before it is stored, so the sink uses it.
    private func observeSelection(of shared: SharedAppCoordinator) {
        shared.$sourceURL
            .sink { [weak self] url in
                guard let self else { return }
                self.captureSelectedSourceIdentity(url)
            }
            .store(in: &cancellables)
        shared.$isOperationInProgress.combineLatest(shared.$queueIsRunning)
            .sink { [weak self] copying, queueRuns in
                self?.noteRun(active: copying || queueRuns)
            }
            .store(in: &cancellables)
        shared.$destinationURLs.dropFirst()
            .sink { [weak self] urls in
                guard let self else { return }
                self.restoreGeneration &+= 1
                self.restoreTask?.cancel()
                guard self.shared?.savesChoices != false else { return }
                if !urls.isEmpty { self.saveLastDestinations(urls) }
            }
            .store(in: &cancellables)
    }

    private func noteRun(active: Bool) {
        guard active != runIsActive else { return }
        runIsActive = active
        // The next card that was plugged in still waits for its turn.
        guard !isAddingArrivedCard else { return }
        arrivedDuringRunVolumeIDs.removeAll()
        unreadMountPathsAtRunStart = active
            ? volumeMonitor.currentlyListedMountPaths.subtracting(mountPaths(of: latestConnectedVolumes))
            : []
    }

    private func mountPaths(of volumes: [ConnectedDrivesPresentation.Volume]) -> Set<String> {
        Set(volumes.map { volumeMonitor.mountPath(forPublishedRowURL: $0.url) })
    }

    deinit {
        // Releasing retained leases stops their scopes from any thread.
        restoreTask?.cancel()
        bookmarkLoadTask?.cancel()
        grantTask?.cancel()
    }

    private func trackSecurityScope(_ lease: MacSecurityScopeLease) {
        guard lease.didStart else { return }
        activeSecurityScopes.append(lease)
        updateDriveAccessRequirement()
    }

    private var hasActiveVolumesScope: Bool {
        activeSecurityScopes.contains { $0.isVolumesDirectory }
    }

    private func updateDriveAccessRequirement() {
        let wasNeeded = needsDriveAccess
        needsDriveAccess = DriveAccessPolicy.needsDriveAccess(
            isSandboxed: isSandboxed,
            hasActiveVolumesScope: hasActiveVolumesScope
        )
        // Readiness ("SHUTTLE A is read-only") is computed from the disk
        // when Setup draws, and nothing it observes changes when access is
        // granted, so the blockers stayed until a destination was re-added.
        if wasNeeded && !needsDriveAccess {
            shared?.objectWillChange.send()
        }
    }
    
    // MARK: - Volume Monitoring Setup
    private func setupVolumeMonitoring() {
        // Monitor camera cards
        volumeMonitor.$availableCameraCards
            .receive(on: DispatchQueue.main)
            .sink { [weak self] cards in
                self?.detectedCameraCards = cards
                self?.handleCameraCardsUpdate(cards)
            }
            .store(in: &cancellables)
        
        // Monitor backup drives  
        volumeMonitor.$availableBackupDrives
            .receive(on: DispatchQueue.main)
            .sink { [weak self] drives in
                self?.detectedBackupDrives = drives
                self?.handleBackupDrivesUpdate(drives)
            }
            .store(in: &cancellables)

        volumeMonitor.$connectedVolumes
            .receive(on: DispatchQueue.main)
            .sink { [weak self] volumes in self?.handleConnectedVolumesUpdate(volumes) }
            .store(in: &cancellables)
    }

    /// A card at the same mount path is not necessarily the selected card.
    /// Clear the selection if its mounted filesystem changed while discovery
    /// was catching up; a transfer must never silently switch sources.
    private func invalidateReplacedSource() async -> Bool {
        guard let sourceURL else { return true }
        // A newly selected source has no baseline until its bounded probe
        // completes. Keep the user's selection visible while blocking
        // automatic actions; never compare a prior source's identity.
        guard sourceIdentityTask == nil else { return false }
        guard let selectedSourceMountIdentity else {
            captureSelectedSourceIdentity(sourceURL)
            return false
        }
        let generation = sourceIdentityGeneration
        let liveIdentity = await volumeMonitor.selectionIdentity(at: sourceURL, using: sourceMountIdentity)
        guard sourceIdentityGeneration == generation, self.sourceURL == sourceURL else { return false }
        guard let liveIdentity else {
            // A completed read can no longer identify the source we selected.
            // Keep pending initial captures visible, but retire a known source
            // after removal or access loss rather than leave a stale selection.
            shared?.sourceURL = nil
            return false
        }
        guard liveIdentity == selectedSourceMountIdentity else {
            SharedLogger.warning("Selected source volume changed while mounted; clearing selection", category: .transfer)
            shared?.sourceURL = nil
            return false
        }
        return true
    }

    private func captureSelectedSourceIdentity(_ url: URL?) {
        sourceIdentityGeneration &+= 1
        let generation = sourceIdentityGeneration
        // Never carry a prior source's identity across a reselection while
        // the new bounded probe is queued or running.
        selectedSourceMountIdentity = nil
        guard let url else {
            sourceIdentityTask = nil
            return
        }
        sourceIdentityTask = Task { [weak self] in
            guard let self else { return }
            guard self.sourceIdentityGeneration == generation, self.sourceURL == url else { return }
            let identity = await self.volumeMonitor.selectionIdentity(at: url, using: self.sourceMountIdentity)
            guard self.sourceIdentityGeneration == generation, self.sourceURL == url else { return }
            if let identity {
                self.selectedSourceMountIdentity = identity
                self.sourceIdentityTask = nil
                if self.hasReceivedConnectedVolumesUpdate {
                    self.handleConnectedVolumesUpdate(self.latestConnectedVolumes)
                }
            } else {
                // Keep the selection visible, but leave its identity absent.
                // Discovery/automatic actions remain blocked until a later
                // event can establish a trustworthy baseline.
                SharedLogger.warning("Selected source volume identity is unavailable; automatic actions remain blocked", category: .transfer)
            }
            self.sourceIdentityTask = nil
        }
    }

    /// Internal so a missed event gap can be driven without a real mount.
    func handleConnectedVolumesUpdate(_ volumes: [ConnectedDrivesPresentation.Volume]) {
        let earlierIDs = Set(latestConnectedVolumes.compactMap(\.volumeID))
        let currentIDs = Set(volumes.compactMap(\.volumeID))
        let goneIDs = earlierIDs.subtracting(currentIDs)
        arrivedDuringRunVolumeIDs.formIntersection(currentIDs)
        if hasReceivedConnectedVolumesUpdate, runIsActive || isAddingArrivedCard {
            let arrived = volumes.filter { volume in
                guard let id = volume.volumeID, !earlierIDs.contains(id) else { return false }
                return !unreadMountPathsAtRunStart.contains(volumeMonitor.mountPath(forPublishedRowURL: volume.url))
            }
            arrivedDuringRunVolumeIDs.formUnion(arrived.compactMap(\.volumeID))
        }
        // Once read, or gone, a volume that comes back has been plugged in.
        unreadMountPathsAtRunStart.subtract(mountPaths(of: volumes))
        unreadMountPathsAtRunStart.formIntersection(volumeMonitor.currentlyListedMountPaths)
        for volumeID in goneIDs { shared?.markQueueSourceRemoved(volumeID: volumeID) }
        latestConnectedVolumes = volumes
        hasReceivedConnectedVolumesUpdate = true
        connectedVolumesGeneration &+= 1
        shared?.refreshSourceAvailability()
        autoQueuedVolumeIDs.formIntersection(currentIDs)
        announcedAutoQueueFailures.formIntersection(currentIDs)
        if autoQueueFailures.contains(where: { !currentIDs.contains($0.volumeID) }) {
            autoQueueFailures.removeAll { !currentIDs.contains($0.volumeID) }
        }
        guard connectedVolumesTask == nil else { return }
        connectedVolumesTask = Task { [weak self] in
            await self?.reconcileConnectedVolumes()
        }
    }
    
    private func handleCameraCardsUpdate(_ cards: [VolumeMonitorService.DetectedVolume]) {
        // Volume discovery only updates the available-card list. Choosing a
        // source belongs to the explicit auto-source policy in
        // MacCameraAutoSourceController, which first proves the card is readable.
        // Source identity invalidation runs through the bounded live probe
        // from the connected-volume update; no filesystem lookup runs here.
        _ = cards
    }

    private func reconcileConnectedVolumes() async {
        while true {
            let generation = connectedVolumesGeneration
            let volumes = latestConnectedVolumes
            let sourceIsValidated = await invalidateReplacedSource()
            guard generation == connectedVolumesGeneration else { continue }
            if sourceIsValidated {
                await autoQueueNewCards(from: volumes, generation: generation)
            }
            guard generation != connectedVolumesGeneration else {
                connectedVolumesTask = nil
                return
            }
        }
    }

    private func autoQueueNewCards(
        from volumes: [ConnectedDrivesPresentation.Volume], generation: UInt64
    ) async {
        guard !needsDriveAccess, let shared, shared.generalSettings.queueNewCardsAutomatically,
              shared.runningOneTimeTransfer != nil || shared.queueIsRunning else { return }
        let candidates = AutoQueuePolicy.candidates(
            eligibleRows: shared.autoQueueCandidates(volumes: volumes, arrivedVolumeIDs: arrivedDuringRunVolumeIDs),
            seenVolumeIDs: autoQueuedVolumeIDs,
            activeDestinationVolumeIDs: []
        )
        for row in candidates {
            guard generation == connectedVolumesGeneration else { return }
            guard let volumeID = row.volumeID else { continue }
            guard await volumeMonitor.isCurrentDiscoveredVolume(row) else { continue }
            guard generation == connectedVolumesGeneration else { return }
            guard !needsDriveAccess, shared.generalSettings.queueNewCardsAutomatically,
                  shared.runningOneTimeTransfer != nil || shared.queueIsRunning else { return }
            let stillCandidate = AutoQueuePolicy.candidates(
                eligibleRows: shared.autoQueueCandidates(
                    volumes: latestConnectedVolumes, arrivedVolumeIDs: arrivedDuringRunVolumeIDs),
                seenVolumeIDs: autoQueuedVolumeIDs,
                activeDestinationVolumeIDs: []
            ).contains { $0.url == row.url }
            guard stillCandidate else { continue }
            isAddingArrivedCard = true
            let queued = await queueDetectedCard(
                named: row.displayName, volumeID: volumeID,
                isCurrent: {
                    generation == connectedVolumesGeneration && !needsDriveAccess
                        && shared.generalSettings.queueNewCardsAutomatically
                },
                enqueue: { try await shared.enqueueAutomaticallyDetectedCardPrepared(source: row.url) }
            )
            isAddingArrivedCard = false
            if !runIsActive {
                // Nothing went on, so the run is over after all.
                arrivedDuringRunVolumeIDs.removeAll()
                unreadMountPathsAtRunStart = []
            }
            guard queued else { continue }
            // The prepared enqueue may outlive this volume snapshot. Only
            // mark it seen while it remains part of the current discovery
            // generation, so a stale completion cannot suppress a later
            // arrival.
            guard generation == connectedVolumesGeneration,
                  await volumeMonitor.isCurrentDiscoveredVolume(row),
                  generation == connectedVolumesGeneration else { return }
            autoQueuedVolumeIDs.insert(volumeID)
        }
    }

    /// Adds one plugged-in card, waiting a few seconds while drive checks are
    /// busy. A card that cannot be added is shown and announced: the person
    /// may have walked away believing it is next.
    func queueDetectedCard(
        named name: String, volumeID: String,
        isCurrent: () -> Bool, enqueue: @MainActor () async throws -> Void
    ) async -> Bool {
        let earlierRecordIDs = Set(shared?.transferJournal.records.map(\.id) ?? [])
        var attempt = 0
        while true {
            do {
                try await enqueue()
                autoQueueFailures.removeAll { $0.volumeID == volumeID }
                return true
            } catch is TransferSelectionPreparation.CardAlreadyInQueue {
                // The person is adding it themselves, so nothing is left out.
                return false
            } catch {
                if case DriveAccessWorker.WorkerError.busy = error, attempt < 12 {
                    try? await Task.sleep(for: .milliseconds(min(500, 50 << attempt)))
                    attempt += 1
                    // The person may have added the card during the wait.
                    guard !wasAdded(volumeID: volumeID, since: earlierRecordIDs) else { return false }
                    if isCurrent() { continue }
                }
                SharedLogger.warning("Could not queue \(name): \(error.localizedDescription)", category: .transfer)
                guard isCurrent() || isLeftOutForGood(volumeID: volumeID),
                      !wasAdded(volumeID: volumeID, since: earlierRecordIDs) else { return false }
                if announcedAutoQueueFailures.insert(volumeID).inserted {
                    autoQueueFailures.append(AutoQueueFailure(
                        volumeID: volumeID, cardName: name, reason: error.localizedDescription,
                        earlierRecordIDs: earlierRecordIDs
                    ))
                    shared?.transferNotifier.post(.cardNotQueued(name))
                    shared?.transferSignals.send(.attention)
                }
                return false
            }
        }
    }

    /// A newer list of drives tries the card again, but only while a transfer
    /// runs. When the last card ends during the attempt, nothing does.
    private func isLeftOutForGood(volumeID: String) -> Bool {
        guard let shared, shared.generalSettings.queueNewCardsAutomatically,
              shared.runningOneTimeTransfer == nil, !shared.queueIsRunning else { return false }
        return latestConnectedVolumes.contains { $0.volumeID == volumeID }
    }

    private func wasAdded(volumeID: String, since earlierRecordIDs: Set<UUID>) -> Bool {
        shared?.transferJournal.records.contains {
            $0.source.volumeID == volumeID && !earlierRecordIDs.contains($0.id)
        } == true
    }

    /// The first card still left out. One the person has added themselves
    /// no longer counts.
    var shownAutoQueueFailure: AutoQueueFailure? {
        autoQueueFailures.first { !wasAdded(volumeID: $0.volumeID, since: $0.earlierRecordIDs) }
    }

    /// Dismisses the message on screen; another card's message follows it.
    func dismissAutoQueueFailure() {
        guard let shown = shownAutoQueueFailure else { return }
        autoQueueFailures.removeAll { $0.volumeID == shown.volumeID }
    }

    /// A deterministic wait hook for the view-model identity regression.
    func waitForVolumeIdentityReconciliation() async {
        while true {
            if let task = sourceIdentityTask {
                await task.value
            }
            if let task = connectedVolumesTask {
                await task.value
            }
            if sourceIdentityTask == nil && connectedVolumesTask == nil {
                return
            }
        }
    }

    func waitForConnectedVolumesReconciliation() async {
        while let task = connectedVolumesTask {
            await task.value
        }
    }
    
    /// Internal (not private) so tests can drive the discovery policy
    /// without fabricating volume-monitor notifications.
    func handleBackupDrivesUpdate(_ drives: [VolumeMonitorService.DetectedVolume]) {
        // Discovery reports availability only. Backup selection is always an
        // explicit user action, so drive arrival/removal cannot rewrite a
        // live setup or a finished run's evidence.
        let driveURLs = Set(drives.map { $0.url.path })
        // A dismissal expires when its drive disappears from discovery:
        // an unplug/replug cycle is a new arrival, not a resurrection.
        dismissedDestinationPaths = dismissedDestinationPaths.filter { driveURLs.contains($0) }
    }

    // MARK: - Public Methods
    /// The user's own add (picker, drop): through the shared coordinator,
    /// which applies `BackupTargetPolicy` and refuses the same folder twice,
    /// and forgets any earlier dismissal of it. Returns the refusal to show.
    @discardableResult
    func addDestination(_ url: URL) -> String? {
        guard !destinationURLs.contains(url) else { return nil }
        if let refusal = shared?.addDestination(url, origin: .userChoice, facts: volumeFacts) {
            return refusal
        }
        // An explicit add overrides any earlier dismissal.
        dismissedDestinationPaths.remove(url.path)
        return nil
    }

    /// Removes a backup and remembers the dismissal, so discovery does not
    /// add the same drive back while it stays plugged in.
    func removeDestination(_ url: URL) {
        recordDestinationDismissal(url)
        shared?.removeDestinationFolder(url)
    }

    /// Records an add that was already accepted by prepared selection work.
    /// This updates only discovery bookkeeping; policy and coordinator CAS
    /// have already completed at that point.
    func recordPreparedDestinationAdd(_ url: URL) {
        dismissedDestinationPaths.remove(url.path)
    }

    /// Records the replaced destination as dismissed without changing the
    /// coordinator selection a second time.
    func recordDestinationDismissal(_ url: URL) {
        dismissedDestinationPaths.insert(url.path)
    }

    /// Access allowed earlier is still being restored just after launch.
    /// Never ask for it again in that moment.
    func requestVolumeAccessIfStillNeeded(
        when wanted: @escaping @MainActor () -> Bool, explain: @escaping @MainActor (String) -> Void
    ) async {
        await bookmarkLoadTask?.value
        guard needsDriveAccess, wanted() else { return }
        requestVolumeAccess(explain: explain)
    }

    /// `explain` gets the reason when Allow was clicked but access was not
    /// granted. Cancelling the panel is the person's own choice: no message.
    @MainActor
    func requestVolumeAccess(
        explain: (@MainActor (String) -> Void)? = nil,
        completion: ((Bool) -> Void)? = nil
    ) {
        #if os(macOS)
        accessRequestGeneration &+= 1
        let generation = accessRequestGeneration
        grantTask?.cancel()
        // Only one at a time, however many buttons ask.
        accessPanel?.cancel(nil)
        let openPanel = NSOpenPanel()
        accessPanel = openPanel
        openPanel.allowsMultipleSelection = false
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.title = "Grant Access to All Volumes"
        openPanel.message = "BitMatch needs your permission once to read cards and write destinations on your drives. Select the Volumes folder and click Allow."
        openPanel.prompt = "Allow"
        
        // Pre-select the /Volumes directory
        let volumesURL = URL(fileURLWithPath: "/Volumes")
        openPanel.directoryURL = volumesURL
        
        openPanel.begin { [weak self] response in
            guard response == .OK, let selectedURL = openPanel.urls.first else {
                // Also when a newer request closed this panel: someone may be waiting.
                completion?(false)
                return
            }
            guard let self, self.accessRequestGeneration == generation else { completion?(false); return }
            let worker = self.driveAccessWorker
            let jobKey = "\(self.workerNamespace).volume-grant"
            let mountKey = DriveAccessWorker.mountKey(for: selectedURL)
            self.grantTask = Task { [weak self] in
                do {
                    let result = try await worker.perform(mountKey: mountKey, jobKey: jobKey) {
                        try DriveAccessPolicy.requireVolumesFolder(selectedURL)
                        let bookmarkData = try selectedURL.bookmarkData(
                            options: [.withSecurityScope],
                            includingResourceValuesForKeys: nil,
                            relativeTo: nil
                        )
                        let lease = MacSecurityScopeLease(startingAccessTo: selectedURL)
                        return MacVolumesGrantResult(bookmarkData: bookmarkData,
                            lease: lease.didStart ? lease : nil,
                            isVolumesDirectory: lease.isVolumesDirectory)
                    }
                    guard let self, !Task.isCancelled, self.accessRequestGeneration == generation else { completion?(false); return }
                    self.saveVolumesBookmark(result.bookmarkData, using: worker)
                    self.hasVolumeAccess = true
                    if let lease = result.lease {
                        self.trackSecurityScope(lease)
                        self.volumeMonitor.refreshVolumes()
                    }
                    SharedLogger.info("Saved volumes directory bookmark for selected folder", category: .transfer)
                    let granted = DriveAccessPolicy.grantsAccess(
                        isVolumesDirectory: result.isVolumesDirectory,
                        hasActiveVolumesScope: self.hasActiveVolumesScope)
                    if !granted { explain?(DriveAccessPolicy.grantFailedMessage) }
                    completion?(granted)
                } catch {
                    guard let self, self.accessRequestGeneration == generation else { completion?(false); return }
                    SharedLogger.error("Could not create volumes directory access bookmark", category: .transfer)
                    if let message = DriveAccessPolicy.grantFailureMessage(error) { explain?(message) }
                    completion?(false)
                }
            }
        }
        #else
        // iOS doesn't have NSOpenPanel - volume access is handled differently
        SharedLogger.warning("Volume access request not available on iOS", category: .transfer)
        completion?(false)
        #endif
    }
    
    /// Preferences first: saving to the keychain deletes the old entry before
    /// it writes the new one, and loading falls back to the preferences.
    private func saveVolumesBookmark(_ data: Data, using worker: DriveAccessWorker) {
        defaults.set(data, forKey: "volumesDirectoryBookmark")
        let jobKey = "\(workerNamespace).bookmark-save"
        let mountKey = DriveAccessWorker.mountKey(for: URL(fileURLWithPath: "/Volumes"))
        Task {
            _ = try? await worker.perform(mountKey: mountKey, jobKey: jobKey) {
                KeychainHelper.save(data, forKey: "volumesDirectoryBookmark")
            }
        }
    }

    func loadSavedBookmarks() {
        bookmarkLoadGeneration &+= 1
        let generation = bookmarkLoadGeneration
        bookmarkLoadTask?.cancel()
        let fallbackBookmark = defaults.data(forKey: "volumesDirectoryBookmark")
        let legacyBookmarks = defaults.dictionaryRepresentation().keys
            .filter { $0.hasPrefix("bookmark_") }
            .compactMap { key in defaults.data(forKey: key).map { (key, $0) } }
        let worker = driveAccessWorker
        let jobKey = "\(workerNamespace).bookmark-load"
        let mountKey = DriveAccessWorker.mountKey(for: URL(fileURLWithPath: "/Volumes"))
        bookmarkLoadTask = Task { [weak self] in
            do {
                let result = try await worker.perform(mountKey: mountKey, jobKey: jobKey) {
                    let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
                    var volumesLease: MacSecurityScopeLease?
                    var renewedBookmark: Data?
                    // An old one that no longer opens must not hide a newer one.
                    let stored = [KeychainHelper.load(forKey: "volumesDirectoryBookmark"), fallbackBookmark]
                    for data in stored.compactMap({ $0 }) where volumesLease == nil {
                        var isStale = false
                        if let url = try? URL(resolvingBookmarkData: data, options: options,
                                              relativeTo: nil, bookmarkDataIsStale: &isStale) {
                            let lease = MacSecurityScopeLease(startingAccessTo: url)
                            switch VolumesBookmarkPolicy.decide(
                                opened: lease.didStart, isStale: isStale,
                                folderIsThere: FileManager.default.fileExists(atPath: url.path)
                            ) {
                            case .use:
                                volumesLease = lease
                            case .useAndRenew:
                                volumesLease = lease
                                renewedBookmark = try? url.bookmarkData(options: [.withSecurityScope],
                                    includingResourceValuesForKeys: nil, relativeTo: nil)
                            case .keepUnused:
                                break
                            }
                        }
                    }

                    var legacyLeases: [MacSecurityScopeLease] = []
                    var legacyURLsToAnalyze: [URL] = []
                    var staleLegacyKeys: [String] = []
                    if volumesLease == nil {
                        for (key, data) in legacyBookmarks {
                            do {
                                var isStale = false
                                let url = try URL(resolvingBookmarkData: data, options: options,
                                                  relativeTo: nil, bookmarkDataIsStale: &isStale)
                                guard !isStale else {
                                    staleLegacyKeys.append(key)
                                    continue
                                }
                                let lease = MacSecurityScopeLease(startingAccessTo: url)
                                if lease.didStart && FileManager.default.fileExists(atPath: url.path) {
                                    legacyLeases.append(lease)
                                    legacyURLsToAnalyze.append(url)
                                } else if lease.didStart {
                                    staleLegacyKeys.append(key)
                                }
                            } catch {
                                staleLegacyKeys.append(key)
                            }
                        }
                    }
                    return MacBookmarkLoadResult(volumesLease: volumesLease,
                        legacyLeases: legacyLeases, legacyURLsToAnalyze: legacyURLsToAnalyze,
                        staleLegacyKeys: staleLegacyKeys,
                        renewedVolumesBookmark: renewedBookmark)
                }
                guard let self, !Task.isCancelled, self.bookmarkLoadGeneration == generation else { return }
                self.hasVolumeAccess = result.volumesLease != nil
                if let data = result.renewedVolumesBookmark { self.saveVolumesBookmark(data, using: worker) }
                for key in result.staleLegacyKeys { self.defaults.removeObject(forKey: key) }
                if let lease = result.volumesLease {
                    self.trackSecurityScope(lease)
                    self.volumeMonitor.refreshVolumes()
                    self.restoreLastDestinations()
                    return
                }
                for (lease, url) in zip(result.legacyLeases, result.legacyURLsToAnalyze) {
                    self.trackSecurityScope(lease)
                    self.volumeMonitor.forceAnalyzeVolume(at: url)
                }
                self.restoreLastDestinations()
            } catch {
                // A saturated worker is a temporary unavailable result. The
                // next volume event or explicit access request can retry.
                guard let self, !Task.isCancelled, self.bookmarkLoadGeneration == generation else { return }
                self.restoreLastDestinations()
            }
        }
    }
    
    // MARK: - Smart Defaults Methods
    /// Remembers `urls` as last-used backups. A list holding a debug stress
    /// test folder is not remembered at all, so the backups saved before the
    /// test are the ones restored at the next launch.
    func saveLastDestinations(_ urls: [URL]) {
        guard !urls.contains(where: { StressTestScratch.isScratch($0) }) else { return }
        let paths = urls.prefix(maxRememberedDestinations).map { $0.path }
        defaults.set(paths, forKey: lastDestinationsKey)
    }
    
    /// Called at launch after saved access bookmarks have been resolved. All
    /// filesystem and volume-policy work runs in the bounded worker.
    func restoreLastDestinations() {
        guard destinationURLs.isEmpty else { return }
        let savedPaths = defaults.stringArray(forKey: lastDestinationsKey) ?? []
        guard !savedPaths.isEmpty, savedPaths.count <= maxRememberedDestinations else { return }
        restoreGeneration &+= 1
        let generation = restoreGeneration
        restoreTask?.cancel()
        let worker = driveAccessWorker
        let facts = volumeFacts
        let pathExists = restorePathExists
        let namespace = workerNamespace
        restoreTask = Task { [weak self] in
            do {
                var restored: [URL] = []
                for (index, path) in savedPaths.enumerated() {
                    guard !Task.isCancelled else { return }
                    let url = URL(fileURLWithPath: path, isDirectory: true)
                    let one = try await worker.perform(
                        mountKey: DriveAccessWorker.mountKey(for: url),
                        jobKey: "\(namespace).last-destinations.\(generation).\(index)"
                    ) {
                        LastBackupsRestorePolicy.backupsToRestore(
                            savedPaths: [path],
                            exists: { pathExists(URL(fileURLWithPath: $0, isDirectory: true)) },
                            refusal: {
                                BackupTargetPolicy.refusal(
                                    for: $0, origin: .restored, source: nil, facts: facts
                                )
                            }
                        )
                    }
                    guard let accepted = one.first, !Task.isCancelled else { return }
                    restored.append(accepted)
                }
                guard let self, !Task.isCancelled, self.restoreGeneration == generation,
                      self.destinationURLs.isEmpty else { return }
                _ = self.shared?.applyRestoredDestinations(restored, expectedCurrent: [])
            } catch {
                // A busy or failed worker leaves the saved selection absent;
                // a later launch or explicit retry can attempt restoration.
            }
        }
    }

    func waitForRestoreForTesting() async {
        await restoreTask?.value
    }

}
