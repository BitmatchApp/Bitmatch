// SharedAppCoordinator.swift - Platform-agnostic app coordination
import Foundation
import BitMatchEngine

// Uses SharedLogger (shared file) for logging across platforms
import SwiftUI
import Combine

#if !os(macOS)
import UIKit
import UserNotifications
#if canImport(ActivityKit)
import ActivityKit
#endif
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif
#endif

#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
extension ExperimentPreferences {
    /// Inspect the queued record before reservation changes it to running.
    /// A retry may reuse an interrupted record or have its own parent ID.
    func buffering(for record: LocalTransferRecord?) -> OffloadBuffering {
        guard let record, record.state == .queued, record.startedAt == nil, record.retryOf == nil,
              record.verificationMode == .standard, record.destinations.count >= 2 else { return .ordinary }
        if enabled.contains(.adaptiveWrites) { return .adaptive }
        if enabled.contains(.readAhead) { return .readAhead }
        guard record.projectID == nil, record.projectCardID == nil else { return .ordinary }
        if enabled.contains(.independent) { return .independent }
        if enabled.contains(.cascade) { return .cascade }
        return .ordinary
    }
}
#endif

/// A withdrawal belongs to one export generation; a later export can recreate
/// the same directory name and must be tracked independently.
struct StagingWithdrawalTracker {
    private(set) var withdrawn: Set<String> = []
    private var seenGeneration = 0

    mutating func synchronize(generation: Int, intents: [String: Int]) {
        guard generation != seenGeneration else { return }
        withdrawn.subtract(intents.filter { $0.value > seenGeneration }.keys)
        seenGeneration = generation
    }

    mutating func recordWithdrawn(_ paths: [String]) { withdrawn.formUnion(paths) }
}

fileprivate struct ProjectRunIdentity: Sendable {
    let jobID: UUID
    let cardID: UUID
}

private struct UnresolvedPhysicalDiskIdentityProvider: PhysicalDiskIdentityProviding {
    func physicalDiskIdentity(for url: URL) -> String? { nil }
}

/// The immutable inputs and identity of one transfer attempt. Setup owns the
/// live composer; execution, evidence, and presentation own this snapshot.
struct TransferRunContext {
    let sourceURL: URL
    let destinationURLs: [URL]
    let verificationMode: VerificationMode
    let cameraLabelSettings: CameraLabelSettings
    let reportSettings: ReportPrefs
    let generateASCMHL: Bool
    let projectID: UUID?
    let projectCardID: UUID?
    let journalRecordID: UUID?
    let estimatedFiles: Int
    let estimatedBytes: Int64
    let plannedTotalBytes: Int64?
    let sourceIsKnownEmpty: Bool
    let independentDestinationCount: Int
    let photographerReportFinalizer: PhotographerReportFinalizer?

    fileprivate var projectIdentity: ProjectRunIdentity? {
        guard let projectID, let projectCardID else { return nil }
        return ProjectRunIdentity(jobID: projectID, cardID: projectCardID)
    }

    func recording(in journalRecordID: UUID, settings: CameraLabelSettings) -> Self {
        Self(
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            verificationMode: verificationMode,
            cameraLabelSettings: settings,
            reportSettings: reportSettings,
            generateASCMHL: generateASCMHL,
            projectID: projectID,
            projectCardID: projectCardID,
            journalRecordID: journalRecordID,
            estimatedFiles: estimatedFiles,
            estimatedBytes: estimatedBytes,
            plannedTotalBytes: plannedTotalBytes,
            sourceIsKnownEmpty: sourceIsKnownEmpty,
            independentDestinationCount: independentDestinationCount,
            photographerReportFinalizer: photographerReportFinalizer
        )
    }
}

@MainActor
final class TransferRunResults {
    private(set) var rows: [ResultRow] = []
    private struct Key: Hashable {
        let path: String
        let destinationPath: String?
    }
    private var indexByKey: [Key: Int] = [:]
    private var plan: (counts: [Int], sourceBytes: Int64?)?
    private var lastPlanSave: Date?
    private(set) var planSaveError: Error?

    /// Saves the first plan the run reports. A failed save, such as a full
    /// disk, is tried again now and then, and once more at the end (`force`).
    func savePlan(counts: [Int]? = nil, sourceBytes: Int64? = nil, force: Bool = false, now: Date = Date(),
                  _ save: ([Int], Int64?) throws -> Void) {
        if plan == nil, let counts { plan = (counts, sourceBytes) }
        guard let plan, lastPlanSave == nil || planSaveError != nil else { return }
        if !force, let lastPlanSave, now.timeIntervalSince(lastPlanSave) < 30 { return }
        lastPlanSave = now
        do {
            try save(plan.counts, plan.sourceBytes)
            planSaveError = nil
        } catch {
            planSaveError = error
            SharedLogger.warning("Could not save transfer plan: \(error)", category: .transfer)
        }
    }

    func upsert(_ row: ResultRow) {
        let key = Key(path: row.path, destinationPath: row.destinationPath)
        if let index = indexByKey[key] {
            rows[index] = row
        } else {
            indexByKey[key] = rows.count
            rows.append(row)
        }
    }

    func replace(with rows: [ResultRow]) {
        var index: [Key: Int] = [:]
        index.reserveCapacity(rows.count)
        for (offset, row) in rows.enumerated() {
            let key = Key(path: row.path, destinationPath: row.destinationPath)
            if index[key] == nil { index[key] = offset }
        }
        indexByKey = index
        self.rows = rows
    }
}

/// A report or project finalization must not claim complete selected-file
/// coverage when the plan for this attempt was never saved.
enum TransferPlanPersistenceError: LocalizedError {
    case missingSavedPlan

    var errorDescription: String? {
        "BitMatch couldn’t confirm that the saved plan matches every backup. Keep the card and review the results."
    }
}

enum SavedTransferPlanGate {
    static func requireSavedPlan(
        _ record: LocalTransferRecord?,
        destinationCount: Int,
        authoritativeRows: [ResultRow],
        skippedAtStartSourcePaths: Set<String> = [],
        priorWriteError: Error?
    ) throws {
        guard priorWriteError == nil,
              var record,
              record.state == .running,
              record.destinations.count == destinationCount else {
            throw TransferPlanPersistenceError.missingSavedPlan
        }
        // A Finder view file skipped at Start was never planned. If the final
        // gate failed it (it stopped being one mid-run), its failed row still
        // is not a planned file; the verdict reports the changed card.
        // Check the current evidence against the durable plan with the same
        // rules as history. Only the live Start snapshot can establish a
        // skipped file here. Never borrow skips or results from the journal.
        record.skippedFinderMetadataPaths = nil
        record.results = skippedAtStartSourcePaths.isEmpty ? authoritativeRows : authoritativeRows.filter {
            $0.isSuccessStatus || !skippedAtStartSourcePaths.contains($0.path)
        }
        guard TransferJournal.hasCompletePlannedResults(record) else {
            throw TransferPlanPersistenceError.missingSavedPlan
        }
    }
}

/// Only a frozen run whose saved identity agrees can propose queue scope.
/// This is not the final qualification; the executor still proves all gates.
enum SavedExpectedExclusionQueueIdentity {
    static func matching(projectID: UUID?, projectCardID: UUID?, record: LocalTransferRecord?) -> ExpectedExclusionQueueQualification? {
        guard let record, record.state == .running,
              record.projectID == projectID, record.projectCardID == projectCardID else { return nil }
        switch (projectID, projectCardID) {
        case (nil, nil): return .ordinaryTransfer
        case (.some(let project), .some(let card)): return .projectTransfer(projectID: project, cardID: card)
        default: return nil
        }
    }
}

@MainActor
class SharedAppCoordinator: ObservableObject {
    enum CancellationSettlementError: LocalizedError, Equatable {
        case journalRecordMissing
        case preparationPending
        /// A check the user stopped is still waiting for a drive.
        case checkPending
        case journalStillRunning(String)

        var errorDescription: String? {
            switch self {
            case .preparationPending:
                return "A drive is still responding to the cancelled transfer. BitMatch stayed open to protect your files. Wait for the drive, then try quitting again."
            case .checkPending:
                return "A drive hasn’t responded since you stopped the check. BitMatch is still open. Wait for the drive, then try quitting again."
            case .journalRecordMissing:
                return "The transfer stopped, but BitMatch could not confirm its saved history. Keep the app open and review Transfers."
            case .journalStillRunning(let detail):
                return "The transfer stopped, but BitMatch could not save it as interrupted. \(detail)"
            }
        }

        /// Nothing failed to save: a drive has not answered yet.
        var isWaitingForDrive: Bool { self == .preparationPending || self == .checkPending }
    }
    
    // MARK: - Platform Manager
    private let platformManager: PlatformManager
    private let physicalDiskIdentityProvider: any PhysicalDiskIdentityProviding
    private let connectionProvider: any DriveConnectionInfoProviding
    /// The single preference store used by the coordinator and the settings
    /// models it owns. The app uses `.standard`; tests inject isolated suites.
    let defaults: UserDefaults
    
    // MARK: - Services
    @Published var timingService = OperationTimingService()
    @Published var errorService = ErrorReportingService()
    @Published var stateService = OperationStateService()
    
    // MARK: - Published State
    @Published var currentMode: AppMode = .copyAndVerify
    @Published var verificationMode: VerificationMode = .standard {
        didSet {
            if oldValue != verificationMode { clearCompareOutcome() }
            scheduleReadinessAssessment()
        }
    }
    /// The camera label for the next transfer: suggested from the card,
    /// remembered per camera and saved across launches (thesis decision).
    let cameraLabels: CameraLabelModel
    let appleDoubleSelection: AppleDoubleReviewModel
    var cameraLabelSettings: CameraLabelSettings {
        get {
            var settings = cameraLabels.settings
            settings.excludedAppleDoublePaths = appleDoubleSelection.enabled ? (appleDoubleSelection.paths ?? []) : nil
            // The person's Settings choice, also while a queued card runs.
            // That card uses the choice in its own record.
            settings.skipFinderViewFiles = composerSkipFinderViewFiles
            settings.labelIsAutomatic = cameraLabels.labelIsAutomatic ? true : nil
            return settings
        }
        set {
            var labelOnly = newValue
            labelOnly.excludedAppleDoublePaths = nil
            // A project's folders belong to its own cards, never to the next one.
            labelOnly.destinationPathComponents = nil
            labelOnly.labelIsAutomatic = nil
            cameraLabels.settings = labelOnly
            let excludes = newValue.excludedAppleDoublePaths != nil
            if appleDoubleSelection.enabled != excludes { appleDoubleSelection.enabled = excludes }
        }
    }
    /// Camera settings for the next run only, used instead of
    /// `cameraLabelSettings` and cleared when that run starts. A prepared
    /// project card puts its job's folder recipe here, so the recipe never
    /// becomes the saved label.
    var projectRunCameraSettings: CameraLabelSettings?
    /// Saved across launches with the Mac's keys (decision: iPad and iPhone
    /// remember report settings too). A queued transfer uses its record's
    /// settings for that run only and never saves them.
    @Published var reportSettings = ReportPrefs() {
        didSet { if savesChoices { reportPrefsStore.save(reportSettings) } }
    }
    private let reportPrefsStore: ReportPrefsStore
    @Published var generateASCMHL: Bool {
        didSet {
            if savesChoices {
                defaults.set(generateASCMHL, forKey: "BitMatchGenerateASCMHL")
            }
        }
    }
    let transferJournal: LocalTransferJournal
    @Published private(set) var queueIsRunning = false {
        didSet { updateTransferKeepAwake() }
    }
    @Published private(set) var inspectingBackup = false
    private var inspectionWake: CheckKeepAwake?
    private var inspectionTask: Task<Void, Never>?
    private var inspectionID: UUID?
    private var comparisonID: UUID?
    var activeCheckID: UUID? { inspectionID ?? comparisonID }
    @Published private(set) var receiptNotices: [UUID: String] = [:]

    /// Checking history can read a whole drive. Hold the same admission gate
    /// for local and Remote starts until the worker releases its bookmarks.
    func beginBackupInspection() -> Bool {
        guard !inspectingBackup, !isOperationInProgress, !queueIsRunning, !isProcessingQueue,
              activeStartID == nil, pendingStart == nil, pendingRetryIDs.isEmpty else { return false }
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        returningCardCheck.stop()
        #endif
        inspectionID = UUID()
        inspectionWake = CheckKeepAwake(reason: "Checking recorded backups")
        inspectingBackup = true
        return true
    }

    /// Retain the task through its cleanup even if the initiating sheet goes away.
    func trackBackupInspection(_ task: Task<Void, Never>?) {
        guard inspectingBackup else { return }
        inspectionTask = task
    }

    func endBackupInspection() {
        inspectionTask = nil
        inspectionID = nil
        inspectionWake?.release()
        inspectionWake = nil
        inspectingBackup = false
        clearQueueMessage(Self.backupCheckBlocksQueue)
    }

    private static let backupCheckBlocksQueue = "Finish checking the backup first."
    private static let editBlocksQueue = "Finish editing the next card, then resume the queue."

    /// Clears a reason that no longer holds, and nothing else.
    private func clearQueueMessage(_ message: String) {
        if queueMessage == message { queueMessage = nil }
    }

    private var retryRefusal: (text: String, replaced: String?)?

    private func refuseRetry(_ text: String) {
        retryRefusal = (text, queueMessage)
        queueMessage = text
    }

    /// A refused retry is shown where it was asked for. It is not the reason
    /// the queue is stopped, so that reason comes back afterwards.
    func takeRetryRefusal() -> String? {
        guard let refusal = retryRefusal else { return nil }
        retryRefusal = nil
        if queueMessage == refusal.text { queueMessage = refusal.replaced }
        return refusal.text
    }

    @Published private(set) var queueMessage: String?
    @Published private(set) var activeOutputFolderMessage: String?
    /// Set when a portable-settings import could not be finished or its
    /// pending record could not be read, so the failure is visible in
    /// Settings instead of silently retrying or discarding on each launch.
    @Published var pendingTransferSettingsImportWarning: String?
    @Published private(set) var isReplayingQueuedTransfer = false
    /// Set while a record's values are being put into Setup.
    private var isLoadingRecordChoices = false {
        didSet { updateChoiceSaving() }
    }
    /// Setup shows the person's own choices, so a change is saved. This does
    /// not depend on whether a card is copying: every copy started from Setup
    /// runs as a queued card, with the choices in its own record.
    var savesChoices: Bool { !isLoadingRecordChoices && editingSetupTransferID == nil }

    private func updateChoiceSaving() {
        cameraLabels.suspendsSaving = !savesChoices
        appleDoubleSelection.suspendsSaving = !savesChoices
    }

    /// An edit that ends by choosing another card leaves its values in Setup.
    /// Save what is shown.
    private func saveShownChoices() {
        saveVerificationMode()
        defaults.set(generateASCMHL, forKey: "BitMatchGenerateASCMHL")
        reportPrefsStore.save(reportSettings)
        appleDoubleSelection.saveChoice()
        cameraLabels.saveChoice()
    }
    /// Only while a saved card is put into Setup, never for a whole queue run.
    private var isLoadingSavedSource = false
    @Published private(set) var queueSessionRecordIDs: Set<UUID> = [] {
        didSet { scheduleSourceAvailability() }
    }
    @Published private(set) var reviewedQueueAttentionIDs: Set<UUID> = []
    @Published private(set) var skippedQueueAttentionIDs: Set<UUID> = []
    @Published private(set) var ejectedQueueSourceIDs: Set<UUID> = [] {
        didSet { scheduleSourceAvailability() }
    }
    @Published private(set) var ejectingQueueSourceIDs: Set<UUID> = []
    /// Why the last automatic eject did not happen, until the queue shows it.
    @Published private(set) var autoEjectFailure: String?
    /// The card from Add card is being read. This outlives the Transfers
    /// sheet, which can close meanwhile.
    @Published private(set) var isAddingInlineCard = false
    /// Why that card was not added, until the queue shows it.
    @Published private(set) var addCardFailure: String?
    @Published private(set) var removedQueueSourceIDs: Set<UUID> = []
    @Published private(set) var standaloneAttentionRecordIDsSinceLaunch: Set<UUID> = []
    @Published private(set) var queuePausedRecordID: UUID?
    @Published private(set) var reviewedQueueRecordID: UUID?
    @Published private(set) var queueSessionEnded = false
    @Published private(set) var queueSessionStarted = false
    @Published private(set) var editingSetupTransferID: UUID? {
        didSet {
            updateChoiceSaving()
            guard editingSetupTransferID == nil else { return }
            editingSkipFinderViewFiles = nil
            clearQueueMessage(Self.editBlocksQueue)
        }
    }
    /// The Finder-file choice of the queued transfer being edited, kept
    /// until the edit ends so saving it never swaps in the current Settings
    /// value. Nil when not editing.
    private var editingSkipFinderViewFiles: Bool? {
        didSet { appleDoubleSelection.skipsFinderFiles = composerSkipFinderViewFiles }
    }
    private var isLoadingSetupTransfer = false
    /// Preserve the edited record's choice while saving that record.
    private var composerSkipFinderViewFiles: Bool {
        editingSkipFinderViewFiles ?? generalSettings.skipFinderViewFiles
    }
    /// Stands once above the reports page in Settings during an edit: all of
    /// it, not only the job details, is the queued card's then.
    var reportsEditNote: String? {
        editingSetupTransferID == nil ? nil : SettingsText.choicesDuringEdit
    }
    /// Stands below the job details in Settings. It isn't true during an edit.
    var jobDetailsNote: String? {
        editingSetupTransferID == nil ? SettingsText.jobDetailsHelp : nil
    }
    private(set) var queueSessionRecordOrder: [UUID] = []
    /// Retries the queue runs without going on to the waiting cards, because
    /// nobody started those. Cards added during such a run join it. Empty when
    /// the whole queue runs.
    private var retriesRunAlone: Set<UUID> = []
    /// Such a run copied all its cards. `queueSessionEnded` stays false then,
    /// because other cards still wait.
    private var retryRunEnded = false
    private var isProcessingQueue = false {
        didSet { updateTransferKeepAwake() }
    }
    // Retained through access.release(), not just until the engine starts.
    private var queueInvocationID: UUID?
    // Access resolution and scanning begin before the journal changes from
    // queued to running. Keep that exact card reserved across every await.
    private var reservedQueueRecordID: UUID?
    private var cancelledQueueInvocationID: UUID?
    private var queuedSourceScanTask: Task<[FileEntry], Error>?
    private var activeJournalRecordID: UUID? {
        didSet { scheduleSourceAvailability() }
    }
    private(set) var activeRunContext: TransferRunContext?
    private var queueFinishNotificationWasPosted = false
    /// Cards that already had their own finish notice this launch, or get one
    /// when a check of them ends.
    private var noticedRecordIDs: Set<UUID> = []
    /// Cards whose files automatic eject is still checking.
    private var ejectCheckIDs: Set<UUID> = []
    private var queueStopWasRequested = false
    private var queueSessionSourceVolumeIDs: Set<String> = []
    /// Screenshot seam (`-BitMatchDemoSlow`): journal record IDs enqueued by
    /// the DEBUG demo seeder. Only these runs copy with throttling hooks;
    /// every user run passes none. Always empty in Release: only the DEBUG
    /// seeder ever inserts.
    var demoSlowRecordIDs = Set<UUID>()
    /// Screenshot seam (`-BitMatchDemoOpenQueue`): the DEBUG seeder sets this
    /// after seeding to open the mobile queue sheet. Always false in Release.
    @Published var demoQueueAutoOpen = false
    private var isClearingSnapshottedComposerSource = false
    private struct SetupComposerSnapshot {
        let sourceIdentity: LocalTransferResource?
        let destinationIdentities: [URL: LocalTransferResource]
        let source: URL?
        let destinations: [URL]
        let verificationMode: VerificationMode
        let cameraSettings: CameraLabelSettings
        let cameraLabelIsAutomatic: Bool
        let unfinishedCameraRead: CameraLabelModel.UnfinishedRead?
        let reportSettings: ReportPrefs
        let generateASCMHL: Bool
    }
    private var composerBeforeEditing: SetupComposerSnapshot?
    private var editingOriginalAccess: LocalTransferAccess?
    private struct ReviewedSelectionSnapshot {
        let destinations: [URL]
        let verificationMode: VerificationMode
    }
    private var reviewedSelectionSnapshot: ReviewedSelectionSnapshot?
    /// What decides how a card is copied and reported, besides its folders.
    private struct SetupChoices {
        var verificationMode: VerificationMode
        var cameraSettings: CameraLabelSettings
        var cameraLabelIsAutomatic: Bool
        var reportSettings: ReportPrefs
        var generateASCMHL: Bool
    }
    private var shownChoices: SetupChoices {
        SetupChoices(verificationMode: verificationMode, cameraSettings: cameraLabelSettings,
                     cameraLabelIsAutomatic: cameraLabels.labelIsAutomatic,
                     reportSettings: reportSettings, generateASCMHL: generateASCMHL)
    }
    /// Set while Setup shows the choices of a project card that is copied
    /// again: the person's own choices, and what the card's record put there.
    private var choicesBeforeProjectRetry: (own: SetupChoices, loaded: SetupChoices)?

    /// The card has started, or won't. The next card gets the person's own
    /// choices back; anything they changed meanwhile stays changed.
    private func restoreChoicesAfterProjectRetry() {
        guard let (own, loaded) = choicesBeforeProjectRetry else { return }
        choicesBeforeProjectRetry = nil
        let shown = shownChoices
        if shown.verificationMode == loaded.verificationMode { verificationMode = own.verificationMode }
        if shown.generateASCMHL == loaded.generateASCMHL { generateASCMHL = own.generateASCMHL }
        reportSettings = own.reportSettings.keepingChanges(from: loaded.reportSettings, to: shown.reportSettings)
        // A label typed meanwhile stays, and so does the camera it was typed for.
        let labelReturns = shown.cameraSettings.label == loaded.cameraSettings.label
        if labelReturns { cameraLabels.clearDetectionPreservingSettings() }
        cameraLabelSettings = own.cameraSettings.keepingChanges(from: loaded.cameraSettings, to: shown.cameraSettings)
        if labelReturns { cameraLabels.restoreAutomaticLabel(own.cameraLabelIsAutomatic) }
    }
    @Published var photographerJobViewModel: PhotographerJobViewModel
    /// Setup's Quick/Project choice. Held here, not in a view, so every
    /// Start (button, ⌘R) obeys it: choosing Project blocks Start until a
    /// card is prepared (thesis decision S-2).
    @Published var usesProjectWorkflow = false {
        didSet {
            // Like Cancel. The waiting card must not stay in Setup as a new one.
            if oldValue != usesProjectWorkflow { cancelSetupTransferEdit() }
            if !usesProjectWorkflow { restoreChoicesAfterProjectRetry() }
        }
    }
    var photographerReportFinalizer: PhotographerReportFinalizer?

    // MARK: - Operation State
    @Published var isOperationInProgress = false
    /// Stored once, in `stateService` (Promise 2): the verdict on screen and
    /// pause/resume can never disagree. Writes are adopted as reported.
    var operationState: OperationState {
        get { stateService.currentState }
        set { stateService.adopt(newValue) }
    }
    /// Emits before each `operationState` change, as the stored property's
    /// `$operationState` publisher did.
    var operationStatePublisher: Published<OperationState>.Publisher { stateService.$currentState }
    /// The engine's latest progress. Stored in `liveProgress`, not published
    /// here: it changes about every 500 ms, and every shell observes this
    /// coordinator, so a published copy redrew each whole window per tick.
    /// Views that draw live progress observe `liveProgress` directly.
    var progress: OperationProgress? {
        get { liveProgress.progress }
        set { liveProgress.progress = newValue }
    }
    /// Deliberately not forwarded to this object's `objectWillChange`.
    let liveProgress = LiveProgressFeed()
    /// Smoothed progress for display (rolling speed, ETA, per-destination
    /// bars). Deliberately not forwarded to this object's `objectWillChange`:
    /// it ticks every 250 ms, so views observe it directly.
    let progressPresentation = ProgressPresentationModel()
    /// General workflow choices, shared by Mac, iPad and iPhone.
    let generalSettings: GeneralSettings
    #if os(macOS)
    var paraShoot: ParaShootHandoff?
    private var claimedParaShootStartID: UUID?

    /// Reserve this live attempt before suspending. A callback arriving
    /// during the card check cannot open a second receiver connection.
    func claimParaShootAttempt(_ id: UUID) -> Bool {
        guard let activeStartID, claimedParaShootStartID != activeStartID,
              isCurrentParaShootAttempt(id) else { return false }
        claimedParaShootStartID = activeStartID
        return true
    }

    func isCurrentParaShootAttempt(_ id: UUID) -> Bool {
        activeStartID != nil && !startCancellationRequested && activeJournalRecordID == id
            && queueSessionRecordIDs.contains(id) && generalSettings.verifiedCardAction == .paraShoot
    }
    @Published private(set) var paraShootNotices: [UUID: String] = [:]
    #endif
    /// Background transfer notifications, filtered by `generalSettings`.
    let transferNotifier: TransferNotifier
    let transferSignals = PassthroughSubject<TransferSignal, Never>()
    /// Read by the Mac transfer rows while the setting itself lives with the
    /// other General settings.
    var autoEjectWhenSafe: Bool {
        get { generalSettings.autoEjectWhenSafe }
        set { generalSettings.autoEjectWhenSafe = newValue }
    }
    static let autoEjectPreferenceKey = GeneralSettings.autoEjectKey
    @Published private(set) var showsNotificationPermissionPrompt = false
    private var lastPresentedBytes: Int64 = 0
    /// Backups in the run being presented, so a later change of selection
    /// cannot mismatch the per-destination bars.
    private var presentedDestinationCount: Int?
    /// The run's per-file results. Stored in `liveResults`, the one copy the
    /// finished row verdict, journal and export read. Writing the whole
    /// list here (clear, or the engine's authoritative list) announces the
    /// change on this coordinator as the published property did; a live
    /// per-file row goes through `receiveLiveResult(_:)` and does not, so
    /// the shells are not redrawn once per file per backup.
    var results: [ResultRow] {
        get { liveResults.rows }
        set {
            objectWillChange.send()
            liveResults.replace(with: newValue)
        }
    }
    /// Deliberately not forwarded to this object's `objectWillChange`.
    /// Views that list live results observe it directly.
    let liveResults = LiveResultsFeed()
    @Published var currentOperation: FileOperation?

    // MARK: - Sub-coordinators
    private let beforeFinalReportSettlement: (() throws -> Void)?
    private let beforeRecoveryReportSettlement: (() throws -> Void)?
    private let beforeRecoveryReportSettlementAsync: (() async -> Void)?
    private let beforeProjectCardCommit: (() throws -> Void)?
    private let beforeRecoveryReportPublish: (@Sendable (URL) throws -> Void)?
    private let beforeRecoveryReportRestore: (@Sendable (URL) throws -> Void)?
    private let afterFreshSettlementReportPublished: (([URL]) -> Void)?
    private let beforeReportWithdrawal: (() throws -> Void)?
    private var pendingProjectFinalization: (() throws -> Void)?
    private var pendingProjectCardSnapshot: Data?
    private lazy var copyVerifyExecutor: CopyVerifyExecutor = {
        CopyVerifyExecutor(
            platformManager: platformManager,
            timingService: timingService,
            errorService: errorService,
            stateService: stateService,
            backgroundTaskService: backgroundTaskService,
            beforeRecoveryReportPublish: beforeRecoveryReportPublish,
            beforeRecoveryReportRestore: beforeRecoveryReportRestore,
            afterFreshSettlementReportPublished: afterFreshSettlementReportPublished
        )
    }()
    private(set) lazy var comparisonCoordinator: ComparisonCoordinator = {
        ComparisonCoordinator(platformManager: platformManager, stagingRecords: { [weak self] in
            self?.transferJournal.records ?? []
        })
    }()

    enum CompletionExportError: LocalizedError {
        case noFinishedTransfer
        var errorDescription: String? {
            "No finished transfer to export. Run a transfer first; completed transfers stay available under History."
        }
    }
    
    // MARK: - File Selection State
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    let returningCardCheck: ReturningCardCheck
    private var coverageSourceGeneration = 0

    /// An optional invitation never takes precedence over a job or its recovery.
    var canOfferExperiments: Bool {
        guard currentMode == .copyAndVerify, sourceURL == nil, !usesProjectWorkflow,
              !isModeSwitchLocked, !isProcessingQueue, !isPreparingSelection,
              !isCommittingSelection, pendingRetryIDs.isEmpty,
              activeStartID == nil, pendingStart == nil, editingSetupTransferID == nil,
              ejectingQueueSourceIDs.isEmpty, !appleDoubleSelection.isReviewing,
              !showsNotificationPermissionPrompt, !demoQueueAutoOpen,
              transferJournal.historyAvailable, !transferJournal.repairingHistory,
              transferJournal.persistenceError == nil, transferJournal.busySourceIDs.isEmpty,
              queuePresentation.rows.isEmpty else { return false }
        return !transferJournal.records.contains {
            $0.state.showsInQueue || $0.state == .failed || $0.state == .interrupted || $0.hasPendingReportRecovery
        }
    }

    /// The same source selection drives auto-detection on Mac and Files on
    /// mobile. No discovery of unrelated volumes or automatic folder picking.
    enum CoveragePrompt {
        case unknownIdentity, noLocalMatch, previous(ReturningCardCheck.Selection)
    }

    var coveragePrompt: CoveragePrompt? {
        guard currentMode == .copyAndVerify, !isOperationInProgress, !queueIsRunning,
              !isProcessingQueue, !inspectingBackup, pendingRetryIDs.isEmpty,
              activeStartID == nil, pendingStart == nil, !isCommittingSelection,
              ejectingQueueSourceIDs.isEmpty, editingSetupTransferID == nil,
              !transferJournal.repairingHistory, transferJournal.historyAvailable,
              transferJournal.persistenceError == nil,
              let source = selectedSourceIdentity, source.url == sourceURL,
              !folderInfoService.isAwaitingSourceInfo(for: source.url),
              folderInfoService.sourceScanError == nil, sourceFolderInfo?.url == source.url,
              !appleDoubleSelection.isReviewing else { return nil }
        guard CardCoverage.canRecognize(source) else { return .unknownIdentity }
        guard let record = CardCoverage.latest(for: source, in: transferJournal.records) else {
            return .noLocalMatch
        }
        guard !record.state.showsInQueue, !transferJournal.busySourceIDs.contains(record.id) else { return nil }
        return .previous(.init(source: source, record: record, generation: coverageSourceGeneration,
                               priorConcern: ReturningCardCheck.Selection.warning(for: record, in: transferJournal.records)))
    }
    #endif
    private var selectedSourceIdentity: LocalTransferResource?
    private var selectedDestinationIdentities: [URL: LocalTransferResource] = [:]
    private let driveAccessWorker: DriveAccessWorker
    private let queuedSourceScanWorker = DriveAccessWorker(maxConcurrent: 2, maxQueued: 2, useBlockingThreads: true)
    private let driveJobNamespace = UUID().uuidString
    private let sourceAvailability: SourceAvailabilityModel
    /// Cards pulled mid-copy, watched until they are connected again. Any
    /// reader or folder counts, not only ones that can be ejected.
    private let returnedCards: SourceAvailabilityModel
    private var returnedCardsTask: Task<Void, Never>?
    /// Counts changes to the chosen folders. A new look at the same folders
    /// has its own count, so it never cancels a start that is under way.
    private var selectionGeneration = 0
    private var preparationGeneration = 0
    private var selectionTask: Task<Void, Never>?
    private var readinessGeneration = 0
    private var readinessTask: Task<Void, Never>?
    private var sourceAvailabilityTask: Task<Void, Never>?
    @Published private(set) var isPreparingSelection = false
    @Published private(set) var selectionPreparationError: String?
    @Published private(set) var isCommittingSelection = false
    /// Cards that are being read and have no row in the queue yet.
    private(set) var cardsBeingAdded: [UUID: URL] = [:]
    private var cachedReadiness = TransferReadiness(status: .needsSource, blockers: [], warnings: [])
    @Published var sourceURL: URL? {
        didSet {
            if oldValue != sourceURL && !isLoadingSetupTransfer { endSetupTransferEdit() }
            selectedSourceIdentity = nil
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            returningCardCheck.stop()
            coverageSourceGeneration &+= 1
            #endif
            if let sourceURL { transferJournal.refreshLiveChecks(for: sourceURL, using: driveAccessWorker) }
            scheduleSelectionPreparation()
        }
    }
    @Published var destinationURLs: [URL] = [] {
        didSet {
            // An unchanged pick retains its original identity, including when
            // another backup is added. Never rebaseline it at the same path.
            selectedDestinationIdentities = selectedDestinationIdentities.filter { destinationURLs.contains($0.key) }
            destinationVolumeNames = destinationURLs.map { DestinationVolumeLabel.name(for: $0) }
            destinationCapacities = [:]
            scheduleSelectionPreparation()
            scheduleDestinationIndependenceAssessment()
        }
    }

    private func scheduleSelectionPreparation(selectionChanged: Bool = true) {
        if selectionChanged { selectionGeneration &+= 1 }
        preparationGeneration &+= 1
        let generation = preparationGeneration
        selectionTask?.cancel()
        selectionPreparationError = nil
        // Capacities are measured claims. Drop them while re-probing so a
        // replaced or unmounted destination never shows its last-known free space.
        destinationCapacities = [:]
        let source = sourceURL
        let destinations = destinationURLs
        let sourceIdentity = selectedSourceIdentity
        let destinationIdentities = selectedDestinationIdentities
        let worker = driveAccessWorker
        let jobKey = driveJobNamespace + ".selection"
        isPreparingSelection = source != nil || !destinations.isEmpty
        scheduleReadinessAssessment()
        guard source != nil || !destinations.isEmpty else {
            selectionTask = nil
            return
        }
        selectionTask = Task { [weak self] in
            do {
                let prepared = try await worker.perform(mountKeys: Set(([source].compactMap { $0 } + destinations).map { DriveAccessWorker.mountKey(for: $0) }), jobKey: jobKey) {
                    try Task.checkCancellation()
                    return try TransferSelectionPreparation.prepare(
                        source: source, destinations: destinations,
                        sourceIdentity: sourceIdentity, destinationIdentities: destinationIdentities
                    )
                }
                guard let self, !Task.isCancelled, self.preparationGeneration == generation,
                      self.sourceURL == source, self.destinationURLs == destinations else { return }
                self.selectedSourceIdentity = prepared.sourceIdentity
                self.selectedDestinationIdentities = prepared.destinationIdentities
                self.destinationVolumeNames = prepared.destinationNames
                self.destinationCapacities = prepared.destinationCapacities
                self.isPreparingSelection = false
                self.selectionTask = nil
                self.scheduleReadinessAssessment()
            } catch {
                guard let self, !Task.isCancelled, self.preparationGeneration == generation else { return }
                self.isPreparingSelection = false
                self.selectionPreparationError = error.localizedDescription
                self.selectionTask = nil
                self.scheduleReadinessAssessment()
            }
        }
    }

    /// Rendering reads only a snapshot. The full readiness rule, including
    /// resolved paths, writability and free space, runs on the bounded worker.
    private var oneTimeFolderPreview: String?
    var outputFolderPreview: String? { usesProjectWorkflow ? nil : oneTimeFolderPreview }

    private func scheduleReadinessAssessment() {
        oneTimeFolderPreview = nil
        readinessGeneration &+= 1
        let generation = readinessGeneration
        readinessTask?.cancel()
        cachedReadiness = TransferReadiness(
            status: sourceURL == nil ? .needsSource : .analysing,
            blockers: [], warnings: destinationIndependence.warnings
        )
        let worker = driveAccessWorker
        let jobKey = driveJobNamespace + ".readiness"
        readinessTask = Task { [weak self] in
            // Combine announces before replacing its value. Read after that
            // synchronous publication, and coalesce the latest inputs.
            await Task.yield()
            guard let self, !Task.isCancelled, self.readinessGeneration == generation else { return }
            guard !self.isPreparingSelection else { return }
            let source = self.sourceURL
            let destinations = self.destinationURLs
            let count = self.sourceFolderInfo?.fileCount
            let bytes = self.sourceFolderInfo?.totalSize
            let analysing = self.isAnalysingSource
            let settings = self.cameraLabelSettings
            let mode = self.verificationMode
            let issue = self.selectionPreparationError ?? self.folderInfoService.sourceScanError ?? self.appleDoubleSelection.error
            let warnings = self.destinationIndependence.warnings
            let isRetry = self.photographerJobViewModel.pendingProjectRetry != nil
            do {
                let result = try await worker.perform(
                    mountKeys: Set(([source].compactMap { $0 } + destinations).map { DriveAccessWorker.mountKey(for: $0) }),
                    jobKey: jobKey
                ) {
                    try Task.checkCancellation()
                    let readiness = TransferReadiness.assess(
                        source: source, sourceFileCount: count, sourceBytes: bytes,
                        isAnalysingSource: analysing, destinations: destinations,
                        settings: settings, verificationMode: mode, sourceIssue: issue,
                        destinationWarnings: warnings, isRetry: isRetry,
                        availableBytes: Self.driveCapacity, isWritable: TransferReadiness.isWritableFolder
                    )
                    var preview: String?
                    if let source, readiness.isReady, !destinations.isEmpty,
                       let components = try? OffloadFolderReservation.preview(source: source, destinations: destinations, settings: settings),
                       components != SafetyValidator.destinationRootComponents(source: source, settings: settings) {
                        preview = components.joined(separator: "/")
                    }
                    return (readiness, preview)
                }
                guard !Task.isCancelled, self.readinessGeneration == generation else { return }
                self.objectWillChange.send()
                self.cachedReadiness = result.0
                self.oneTimeFolderPreview = result.1
                self.readinessTask = nil
            } catch {
                guard !Task.isCancelled, self.readinessGeneration == generation else { return }
                self.objectWillChange.send()
                self.cachedReadiness = TransferReadiness(status: .blocked, blockers: [error.localizedDescription], warnings: warnings)
                self.readinessTask = nil
            }
        }
    }

    private func validateComposerSelection(source: URL, destinations: [URL]) throws {
        guard let identity = selectedSourceIdentity else { throw LocalTransferJournalError.unavailable(source.lastPathComponent) }
        try TransferSelectionPreparation.validate(
            sourceIdentity: identity,
            destinationIdentities: try destinations.map { url in
                guard let resource = selectedDestinationIdentities[url] else {
                    throw LocalTransferJournalError.unavailable(url.lastPathComponent)
                }
                return resource
            }, settings: cameraLabelSettings, requireNonempty: false,
            inUse: cardsInUse(except: editingSetupTransferID)
        )
    }

    func cardsInUse(except id: UUID? = nil) -> CardsInUse {
        CardsInUse(records: transferJournal.records, except: id)
    }

    var selectionWorker: DriveAccessWorker { driveAccessWorker }

    @discardableResult
    func applyPreparedSource(expectedSource: URL?, expectedDestinations: [URL], newSource: URL) -> Bool {
        guard !isDestinationSelectionLocked, sourceURL == expectedSource,
              destinationURLs == expectedDestinations else { return false }
        sourceURL = newSource
        return true
    }

    @discardableResult
    func applyPreparedDestinations(_ urls: [URL], expectedCurrent: [URL], expectedSource: URL?) -> Bool {
        guard !isDestinationSelectionLocked, sourceURL == expectedSource,
              destinationURLs == expectedCurrent else { return false }
        destinationURLs = urls
        return true
    }

    /// Applies an all-or-nothing restore that already passed the worker's
    /// policies. Do not repeat those filesystem checks on the UI actor.
    @discardableResult
    func applyRestoredDestinations(_ urls: [URL], expectedCurrent: [URL]) -> Bool {
        guard !isDestinationSelectionLocked, destinationURLs == expectedCurrent else { return false }
        destinationURLs = urls
        return true
    }

    /// Mount events invalidate hints immediately. Reconciliation reads the
    /// latest journal only after its @Published change has finished.
    func refreshSourceAvailability() {
        recheckCheckedFolders()
        transferJournal.refreshLiveChecks(using: driveAccessWorker)
        sourceAvailability.invalidate()
        scheduleSourceAvailability()
        checkReturnedCards()
        // A mount change can replace or remove a selected destination. Re-prepare
        // the selection on the bounded worker so identities, names, capacities and
        // readiness are rechecked; the worker coalesces this with any
        // in-flight preparation instead of piling up work. The folders are
        // still the chosen ones: a start checks their identities itself.
        if sourceURL != nil || !destinationURLs.isEmpty {
            scheduleSelectionPreparation(selectionChanged: false)
        }
    }

    private var cardsToRetry: [UUID: LocalTransferResource] {
        let records = transferJournal.records
        return Dictionary(uniqueKeysWithValues: records.filter {
            queueSessionRecordIDs.contains($0.id)
                && QueueSessionPresentation.canRetryWhenCardReturns($0, in: records)
        }.map { ($0.id, $0.source) })
    }

    var isWaitingForPulledCard: Bool { !cardsToRetry.isEmpty }

    private func checkReturnedCards() { returnedCards.recheck(resources: cardsToRetry) }

    /// For iPhone and iPad, which have to keep looking.
    func pollReturnedCards() { returnedCards.recheckWhenIdle(resources: cardsToRetry) }

    private func scheduleSourceAvailability() {
        returnedCardsTask?.cancel()
        returnedCardsTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            self.returnedCards.recheckIfChanged(resources: self.cardsToRetry)
        }
        sourceAvailabilityTask?.cancel()
        sourceAvailabilityTask = Task { [weak self] in
            await Task.yield()
            guard let self, !Task.isCancelled else { return }
            let ids = self.queueSessionRecordIDs.union([self.activeJournalRecordID].compactMap { $0 })
            let eligible = self.transferJournal.queuePresentation(
                sessionIDs: ids, progress: nil, mountedSourceIDs: ids.subtracting(self.transferJournal.busySourceIDs),
                ejectedSourceIDs: self.ejectedQueueSourceIDs, requireLiveChecks: true
            ).ejectableCardIDs
            let eligibleIDs = Set(eligible)
            self.sourceAvailability.update(resources: Dictionary(uniqueKeysWithValues:
                self.transferJournal.records.filter { eligibleIDs.contains($0.id) }.map { ($0.id, $0.source) }
            ))
            self.sourceAvailabilityTask = nil
        }
    }

    /// A folder update or a drive event can supersede an in-flight check
    /// without changing the selected folders. Only follow replacements for
    /// the original selection.
    private func waitForReadiness(ofSelection generation: Int) async {
        while !Task.isCancelled, generation == selectionGeneration {
            let preparation = preparationGeneration
            let assessment = readinessGeneration
            await selectionTask?.value
            await readinessTask?.value
            if preparation == preparationGeneration, assessment == readinessGeneration { return }
        }
    }

    private func preparedComposer() async throws -> TransferSelectionPreparation.Prepared {
        let generation = selectionGeneration
        while generation == selectionGeneration, let task = selectionTask {
            let preparation = preparationGeneration
            await task.value
            try Task.checkCancellation()
            if preparation == preparationGeneration { break }
        }
        try Task.checkCancellation()
        guard generation == selectionGeneration, let source = selectedSourceIdentity,
              source.url == sourceURL else {
            throw FileOperationError.unsafeOperation(selectionPreparationError ?? "The selection changed. Review the folders and try again.")
        }
        let destinations = try destinationURLs.map { url in
            guard let resource = selectedDestinationIdentities[url] else {
                throw LocalTransferJournalError.unavailable(url.lastPathComponent)
            }
            return resource
        }
        return .init(sourceIdentity: source, destinationIdentities: selectedDestinationIdentities,
                     orderedDestinationIdentities: destinations, destinationNames: destinationVolumeNames)
    }

    @discardableResult
    func enqueueSelectionPrepared() async throws -> UUID {
        try await enqueueSelectionPrepared(for: nil)
    }

    private func enqueueSelectionPrepared(for start: StartPreparation?) async throws -> UUID {
        guard !isCommittingSelection else { throw LocalTransferJournalError.busy }
        isCommittingSelection = true
        defer { isCommittingSelection = false }
        let generation = selectionGeneration
        let joinsRun = isOperationInProgress || queueIsRunning
        let joinsRetries = queueIsRunning && !retriesRunAlone.isEmpty
        let prepared = try await preparedComposer()
        await waitForReadiness(ofSelection: generation)
        try Task.checkCancellation()
        if start?.cancelled == true { throw CancellationError() }
        guard generation == selectionGeneration else {
            throw FileOperationError.unsafeOperation("The selection changed. Review the folders and try again.")
        }
        guard cachedReadiness.isReady, !usesProjectWorkflow,
              !photographerJobViewModel.hasPreparedIngestAwaitingStart,
              let source = prepared.sourceIdentity else {
            throw FileOperationError.unsafeOperation("Choose a source and destinations for a one-time transfer first.")
        }
        let destinations = destinationURLs
        let settings = cameraLabelSettings
        let mode = verificationMode
        let reports = reportSettings
        let mhl = generateASCMHL
        let editingID = editingSetupTransferID
        let bytes = sourceFolderInfo?.totalSize
        let inUse = cardsInUse(except: editingID)
        let waiting = editingID == nil ? stagedSetupTransfers.map(\.source) : []
        let adding = editingID == nil ? Array(cardsBeingAdded.values) : []
        let addingID = UUID()
        if editingID == nil { cardsBeingAdded[addingID] = source.url }
        defer { cardsBeingAdded[addingID] = nil }
        try await driveAccessWorker.perform(
            mountKeys: Set(([source.url] + destinations).map { DriveAccessWorker.mountKey(for: $0) }), jobKey: driveJobNamespace + ".admission"
        ) {
            try Task.checkCancellation()
            try TransferSelectionPreparation.refuseWaitingCard(source, waiting: waiting, adding: adding)
            try TransferSelectionPreparation.validate(sourceIdentity: source,
                destinationIdentities: prepared.orderedDestinationIdentities,
                settings: settings, requireNonempty: true, inUse: inUse)
        }
        try Task.checkCancellation()
        if start?.cancelled == true { throw CancellationError() }
        guard !usesProjectWorkflow, !photographerJobViewModel.hasPreparedIngestAwaitingStart,
              selectionGeneration == generation, sourceURL == source.url,
              destinationURLs == destinations, editingSetupTransferID == editingID else {
            throw FileOperationError.unsafeOperation("The selection changed. Review the folders and try again.")
        }
        let id: UUID
        // The last card can finish while this one is being saved.
        var runEndedMeanwhile = false
        if let editingID {
            let repeated = transferJournal.records.first { $0.id == editingID }?.retryOf
            try await transferJournal.replaceQueuedPrepared(
                id: editingID, source: source, destinations: prepared.orderedDestinationIdentities,
                verificationMode: mode, cameraSettings: settings, reportSettings: reports,
                generateASCMHL: mhl, estimatedSourceBytes: bytes,
                using: driveAccessWorker, jobKey: driveJobNamespace + ".commit"
            )
            putBackAttemptAfterEdit(repeated, of: editingID)
            id = editingID
        } else {
            id = try await transferJournal.enqueuePrepared(
                source: source, destinations: prepared.orderedDestinationIdentities,
                verificationMode: mode, cameraSettings: settings, reportSettings: reports,
                generateASCMHL: mhl, estimatedSourceBytes: bytes,
                using: driveAccessWorker, jobKey: driveJobNamespace + ".commit"
            )
            if let running = runningOneTimeTransfer {
                addQueueSessionRecord(running.id)
                if let volumeID = running.source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
            }
            runEndedMeanwhile = joinsRun && (queueSessionEnded || joinsRetries && retryRunEnded)
                && operationState != .cancelled
            queueSessionEnded = false
            addQueueSessionRecord(id)
            if let volumeID = source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
            persistQueueSession()
        }
        // A committed immutable card is retained even if the user selected
        // the next card while the journal was being saved.
        if selectionGeneration == generation, sourceURL == source.url, destinationURLs == destinations,
           editingSetupTransferID == editingID {
            settleComposerAfterCommit()
        }
        if !Task.isCancelled && start?.cancelled != true && (isOperationInProgress || queueIsRunning || runEndedMeanwhile) {
            goOnWithQueue(id, joinsRetries: joinsRetries, wasWaiting: editingID != nil)
        }
        return id
    }

    @discardableResult
    func startSetupTransfersPrepared() async throws -> UUID? {
        guard !usesProjectWorkflow, !photographerJobViewModel.hasPreparedIngestAwaitingStart else {
            throw FileOperationError.unsafeOperation("Finish setting up the project card before starting.")
        }
        guard let start = beginStartPreparation() else { throw LocalTransferJournalError.busy }
        defer { endStartPreparation(start) }
        let id = sourceURL == nil ? nil : try await enqueueSelectionPrepared(for: start)
        // A commit already in progress can finish. Leave the row waiting.
        guard !start.cancelled else { throw CancellationError() }
        guard !stagedSetupTransfers.isEmpty else {
            throw FileOperationError.unsafeOperation("Choose a card and backups first.")
        }
        try Task.checkCancellation()
        endStartPreparation(start)
        startQueue()
        return id
    }

    func editSetupTransferPrepared(id: UUID) async throws {
        try requireUnreservedCard(id)
        guard editingSetupTransferID == nil,
              let record = stagedSetupTransfers.first(where: { $0.id == id }) else {
            throw FileOperationError.unsafeOperation("Only a waiting setup transfer can be edited.")
        }
        let generation = selectionGeneration
        let access = try await transferJournal.prepareToRun(id: id, using: driveAccessWorker,
                                                          jobKey: driveJobNamespace + ".edit")
        guard !Task.isCancelled, selectionGeneration == generation, editingSetupTransferID == nil,
              id != reservedQueueRecordID, stagedSetupTransfers.contains(where: { $0.id == id && $0.createdAt == record.createdAt }) else {
            access.release()
            throw CancellationError()
        }
        loadSetupTransfer(record, access: access)
    }

    private func loadSetupTransfer(_ record: LocalTransferRecord, access: LocalTransferAccess) {
        editingOriginalAccess = access
        if queueSessionEnded && showsOutcomeSummary {
            resetForNewOperation()
            sourceURL = nil
        }
        composerBeforeEditing = SetupComposerSnapshot(
            sourceIdentity: selectedSourceIdentity, destinationIdentities: selectedDestinationIdentities,
            source: sourceURL, destinations: destinationURLs, verificationMode: verificationMode,
            cameraSettings: cameraLabelSettings, cameraLabelIsAutomatic: cameraLabels.labelIsAutomatic,
            unfinishedCameraRead: cameraLabels.unfinishedRead,
            reportSettings: reportSettings, generateASCMHL: generateASCMHL
        )
        editingSetupTransferID = record.id
        cameraLabels.clearDetectionPreservingSettings()
        isLoadingSetupTransfer = true
        isReplayingQueuedTransfer = true
        isLoadingSavedSource = true
        sourceURL = access.sourceURL
        isLoadingSavedSource = false
        isReplayingQueuedTransfer = false
        isLoadingSetupTransfer = false
        destinationURLs = access.destinationURLs
        selectedSourceIdentity = record.source
        selectedDestinationIdentities = Dictionary(uniqueKeysWithValues: zip(access.destinationURLs, record.destinations))
        scheduleSelectionPreparation()
        verificationMode = record.verificationMode
        editingSkipFinderViewFiles = record.cameraSettings.skipFinderViewFiles
        cameraLabelSettings = record.cameraSettings
        cameraLabels.restoreAutomaticLabel(record.cameraSettings.labelIsAutomatic == true)
        reportSettings = record.reportSettings
        generateASCMHL = record.generateASCMHL
    }

    /// Resolved once per selection change, never once per progress tick.
    private(set) var destinationVolumeNames: [String] = []
    private var destinationCapacities: [URL: SetupLocationsPresentation.Capacity] = [:]
    func destinationCapacity(for url: URL) -> SetupLocationsPresentation.Capacity? {
        destinationCapacities[url]
    }

    /// Set when the cards Start would copy may not fit together on a chosen
    /// backup. Reads only what was measured already, never a drive.
    var waitingCardsSpaceNote: String? {
        // A project card starts on its own, without the waiting cards.
        guard editingSetupTransferID == nil, !usesProjectWorkflow,
              !photographerJobViewModel.hasPreparedIngestAwaitingStart else { return nil }
        func drive(_ backup: LocalTransferResource) -> String {
            backup.volumeID ?? backup.url.standardizedFileURL.path
        }
        let drives = destinationURLs.enumerated().compactMap { index, url -> WaitingCardsSpace.Drive? in
            guard let backup = selectedDestinationIdentities[url], let capacity = destinationCapacities[url] else { return nil }
            let name = destinationVolumeNames.indices.contains(index) ? destinationVolumeNames[index] : url.lastPathComponent
            return .init(id: drive(backup), name: name, availableBytes: capacity.availableBytes)
        }
        guard !drives.isEmpty else { return nil }
        var cards = stagedSetupTransfers.map {
            WaitingCardsSpace.Card(bytes: WaitingCardsSpace.bytesNeeded(by: $0), drives: $0.destinations.map { drive($0) })
        }
        if sourceURL != nil {
            cards.append(.init(bytes: sourceFolderInfo?.totalSize, drives: destinationURLs.compactMap {
                selectedDestinationIdentities[$0].map { drive($0) }
            }))
        }
        return WaitingCardsSpace.note(cards: cards, drives: drives)
    }

    /// Resolved off the main actor when selection changes and confirmed when
    /// Start snapshots a run. SwiftUI rendering never performs disk lookup.
    @Published private(set) var destinationIndependence = BackupIndependencePolicy.assess(destinations: [])
    private var destinationIndependenceGeneration = 0
    private var destinationIndependenceTask: Task<Void, Never>?

    /// Pending selection work, without querying a drive from the caller.
    var isPreparingTransferSetup: Bool {
        isPreparingSelection || readinessTask != nil || destinationIndependenceTask != nil
    }

    private func scheduleDestinationIndependenceAssessment() {
        destinationIndependenceTask?.cancel()
        destinationIndependenceGeneration &+= 1
        let generation = destinationIndependenceGeneration
        let destinations = destinationURLs
        let names = destinations.map { DestinationIdentityPresentation.title(for: $0) }
        let provider = physicalDiskIdentityProvider
        // Preserve the lead-approved behavior until macOS positively
        // identifies a shared physical disk.
        destinationIndependence = BackupIndependencePolicy.assess(
            destinations: destinations,
            names: names,
            provider: UnresolvedPhysicalDiskIdentityProvider()
        )
        destinationIndependenceTask = Task { [weak self] in
            guard let self else { return }
            let assessment = await self.resolveDestinationIndependence(
                destinations: destinations,
                names: names,
                provider: provider
            )
            guard !Task.isCancelled,
                  self.destinationIndependenceGeneration == generation,
                  self.destinationURLs == destinations else { return }
            self.destinationIndependence = assessment
            self.destinationIndependenceTask = nil
            self.scheduleReadinessAssessment()
        }
    }

    private func resolveDestinationIndependence(
        destinations: [URL],
        names: [String],
        provider: any PhysicalDiskIdentityProviding
    ) async -> BackupIndependenceAssessment {
        do {
            return try await resolveDestinationIndependenceUnlessBusy(
                destinations: destinations, names: names, provider: provider
            )
        } catch {
            return BackupIndependencePolicy.assess(destinations: destinations, names: names,
                provider: UnresolvedPhysicalDiskIdentityProvider())
        }
    }

    /// A queued card waits for a free slot instead of recording that its
    /// drives could not be told apart. Only a busy worker is thrown.
    private func resolveDestinationIndependenceUnlessBusy(
        destinations: [URL],
        names: [String],
        provider: any PhysicalDiskIdentityProviding
    ) async throws -> BackupIndependenceAssessment {
        do {
            return try await driveAccessWorker.perform(
                mountKeys: Set(destinations.map { DriveAccessWorker.mountKey(for: $0) }),
                jobKey: driveJobNamespace + ".independence." + UUID().uuidString
            ) {
                try Task.checkCancellation()
                return BackupIndependencePolicy.assess(destinations: destinations, names: names, provider: provider)
            }
        } catch let error as DriveAccessWorker.WorkerError {
            throw error
        } catch {
            return BackupIndependencePolicy.assess(destinations: destinations, names: names,
                provider: UnresolvedPhysicalDiskIdentityProvider())
        }
    }

    var presentedSourceURL: URL? {
        // With no run at all, both IDs are nil and compare equal; only a
        // real run context may stand in for the composer.
        if let context = activeRunContext, context.journalRecordID == activeJournalRecordID {
            return context.sourceURL
        }
        return outcomeRecord.map { $0.runSourceURL ?? $0.source.url } ?? sourceURL
    }
    var presentedDestinationURLs: [URL] {
        if let context = activeRunContext, context.journalRecordID == activeJournalRecordID {
            return context.destinationURLs
        }
        return outcomeRecord?.resultDestinationURLs ?? destinationURLs
    }
    private var runDestinationNames: [URL: String] = [:]
    var presentedDestinationNames: [String] {
        let urls = presentedDestinationURLs
        if urls == destinationURLs { return destinationVolumeNames }
        return urls.map { runDestinationNames[$0] ?? DestinationVolumeLabel.name(for: $0) }
    }
    @Published var leftURL: URL? { // For folder comparison
        didSet {
            // Choosing the same folder again is how an operator refreshes
            // evidence that changed after discovery. Drop the old verdict too.
            if oldValue != leftURL || (leftURL != nil && !isOperationInProgress) {
                clearCompareOutcome()
                beginSavedChecksumDiscovery(at: leftURL)
            }
        }
    }
    @Published var rightURL: URL? { // For folder comparison
        // The same rule as the first folder: choosing it again is a refresh.
        didSet { if oldValue != rightURL || (rightURL != nil && !isOperationInProgress) { clearCompareOutcome() } }
    }
    
    // MARK: - Camera Detection State
    @Published var detectedCamera: CameraCard?
    @Published var cameraDetectionInProgress = false
    private var cameraDetectionTask: Task<Void, Never>?
    private var cameraDetectionGeneration = 0
    /// Set for the run in progress; read by the project-card finalizer.
    private var activeRunLineagePreventsSafeClaim = false
    
    // MARK: - Folder Info State (delegated to FolderInfoService)
    // One per coordinator (the app has one); a shared singleton let parallel
    // tests change each other's source analysis.
    @Published var folderInfoService = FolderInfoService()
    @Published var lastCompareStats: CompareStats?
    /// How the last compare for the current folders and mode ended. Compare
    /// reads this, not `operationState`, which transfers also write.
    @Published private(set) var lastCompareEnd: CompareRunEnd?
    @Published var checkAgainst: CheckAgainstChoice = .anotherFolder {
        didSet { if oldValue != checkAgainst { clearCompareOutcome() } }
    }
    @Published private(set) var savedChecksumAvailability: SavedChecksumAvailability = .notFound
    @Published private(set) var lastSavedChecksumResult: SavedChecksumCheck.Result?
    /// When the last check of either kind finished.
    @Published private(set) var lastCheckedAt: Date?
    var lastSavedChecksumCheckedAt: Date? { lastSavedChecksumResult == nil ? nil : lastCheckedAt }
    private var checkedFolders: [CheckedFolder] = []
    private var savedChecksumDiscovery: SavedChecksumCheck.Discovery?
    private var savedChecksumDiscoveryTask: Task<Void, Never>?
    /// True when the most recent operation was a compare, so the shared
    /// `operationState` it left behind is not shown as a transfer outcome.
    @Published private(set) var lastOperationWasCompare = false

    private func clearCompareOutcome() {
        lastCompareStats = nil
        lastSavedChecksumResult = nil
        lastCheckedAt = nil
        checkedFolders = []
        lastCompareEnd = nil
    }

    private func identifyCheckedFolders(_ urls: [URL]) async -> [CheckedFolder] {
        let found = try? await driveAccessWorker.perform(
            mountKeys: Set(urls.map { DriveAccessWorker.mountKey(for: $0) }), jobKey: driveJobNamespace + ".check.identify"
        ) { urls.map { CheckedFolder(url: $0) } }
        return found ?? urls.map { CheckedFolder(url: $0, readsIdentity: false) }
    }

    /// Identifies the folders before a check reads them, so that a card that
    /// takes their place meanwhile is not mistaken for the checked one.
    private func beginCheckedFolders(_ urls: [URL]) async throws -> [CheckedFolder] {
        comparisonCoordinator.prepare()
        let folders = await identifyCheckedFolders(urls)
        if Task.isCancelled || comparisonCoordinator.isCancellationRequested { throw CancellationError() }
        return folders
    }

    /// A drive can leave after its last file was read. The result would be
    /// about a card that is no longer there.
    private func requireStillThere(_ folders: [CheckedFolder]) async throws {
        let gone = try? await driveAccessWorker.perform(
            mountKeys: Set(folders.map { DriveAccessWorker.mountKey(for: $0.url) }), jobKey: driveJobNamespace + ".check.identify"
        ) { folders.first { !$0.isStillThere }?.url.lastPathComponent }
        if let name = gone {
            throw FileOperationError.unsafeOperation("“\(name)” was removed or replaced during the check. Check again.")
        }
    }

    /// A result is about the folders that were read. Drop it when one is gone
    /// or another card has taken its place.
    private func recheckCheckedFolders() {
        guard let checkedAt = lastCheckedAt, !checkedFolders.isEmpty else { return }
        let folders = checkedFolders
        Task { @MainActor [weak self] in
            guard let self,
                  let gone = try? await self.driveAccessWorker.perform(
                    mountKeys: Set(folders.map { DriveAccessWorker.mountKey(for: $0.url) }),
                    jobKey: self.driveJobNamespace + ".check.recheck",
                    operation: { folders.filter { !$0.isStillThere }.map(\.url) }),
                  !gone.isEmpty, self.lastCheckedAt == checkedAt else { return }
            self.clearCompareOutcome()
            // Choosing a folder again reads what is there now.
            if let left = self.leftURL, gone.contains(left) { self.leftURL = left }
            if let right = self.rightURL, gone.contains(right) { self.rightURL = right }
        }
    }

    /// A transfer is about to write to these folders.
    private func dropCheckResult(writingTo destinations: [URL]) {
        guard checkedFolders.contains(where: { folder in
            destinations.contains {
                PathContainment.isWithin($0.path, root: folder.url.path)
                    || PathContainment.isWithin(folder.url.path, root: $0.path)
            }
        }) else { return }
        clearCompareOutcome()
    }

    @Published private(set) var checksumSource: ComparisonCoordinator.ChecksumSource = .automatic
    var selectedChecksumList: URL? {
        if case .list(let url) = checksumSource { return url }
        return nil
    }


    func selectChecksumList(_ list: URL?, for root: URL) {
        guard !isOperationInProgress, leftURL == root else { return }
        clearCompareOutcome()
        beginSavedChecksumDiscovery(at: root, source: list.map(ComparisonCoordinator.ChecksumSource.list) ?? .automatic)
    }

    private func beginSavedChecksumDiscovery(at url: URL?, source: ComparisonCoordinator.ChecksumSource = .automatic) {
        checksumSource = source
        savedChecksumDiscoveryTask?.cancel()
        savedChecksumDiscovery = nil
        savedChecksumAvailability = url == nil ? .notFound : .checking
        checkAgainst = .defaultChoice(for: savedChecksumAvailability)
        guard let url else { return }
        savedChecksumDiscoveryTask = Task { [weak self] in
            guard let self else { return }
            do {
                let discovery = try await comparisonCoordinator.discoverSavedChecksums(at: url, source: source)
                guard !Task.isCancelled, leftURL == url else { return }
                savedChecksumDiscovery = discovery
                savedChecksumAvailability = .found(fileCount: discovery.expectedFiles.count)
                checkAgainst = .defaultChoice(for: savedChecksumAvailability)
            } catch is CancellationError {
                return
            } catch SavedChecksumCheck.CheckError.notFound {
                guard !Task.isCancelled, leftURL == url else { return }
                savedChecksumAvailability = .notFound
                checkAgainst = .defaultChoice(for: savedChecksumAvailability)
            } catch {
                guard !Task.isCancelled, leftURL == url else { return }
                SharedLogger.warning("Could not read saved checksums at \(url.path): \(error)", category: .transfer)
                savedChecksumAvailability = .unreadable(message: error is SavedChecksumCheck.CheckError
                    ? error.localizedDescription
                    : "Saved checksums could not be read. Compare with another folder instead.")
                checkAgainst = .defaultChoice(for: savedChecksumAvailability)
            }
        }
    }

    // Convenience accessors for folder info (delegated to service)
    var sourceFolderInfo: EnhancedFolderInfo? { folderInfoService.sourceFolderInfo }
    var leftFolderInfo: EnhancedFolderInfo? { folderInfoService.leftFolderInfo }
    var rightFolderInfo: EnhancedFolderInfo? { folderInfoService.rightFolderInfo }
    var destinationFolderInfos: [URL: EnhancedFolderInfo] { folderInfoService.destinationFolderInfos }
    var folderInfoLoadingState: [URL: Bool] { folderInfoService.folderInfoLoadingState }
    
    private var cancellables = Set<AnyCancellable>()
    private let sourceEjectability: (@Sendable (URL) -> Bool)?
    // A Start can be checking disks before either the queue or the copy
    // executor owns it. Quit must invalidate that exact request and await it.
    private final class StartPreparation {
        var cancelled = false
    }
    @Published private var pendingStart: StartPreparation?
    var isPreparingTransferStart: Bool { pendingStart != nil }

    private func beginStartPreparation() -> StartPreparation? {
        guard pendingStart == nil, !inspectingBackup else { return nil }
        let preparation = StartPreparation()
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        returningCardCheck.stop()
        #endif
        pendingStart = preparation
        return preparation
    }

    private func endStartPreparation(_ preparation: StartPreparation) {
        if pendingStart === preparation { pendingStart = nil }
    }

    private var activeStartID: UUID? {
        didSet { updateTransferKeepAwake() }
    }
    private let sleepPreventer: any TransferSleepPreventing
    private var transferKeepAwake: TransferKeepAwake?

    /// The copy itself keeps the device awake. This also covers what surrounds
    /// it: saving results, the final checks and preparing the next card.
    private func updateTransferKeepAwake() {
        guard queueIsRunning || isProcessingQueue || activeStartID != nil else {
            transferKeepAwake?.release()
            transferKeepAwake = nil
            return
        }
        guard transferKeepAwake == nil else { return }
        transferKeepAwake = TransferKeepAwake(preventer: sleepPreventer, reason: "Copying and verifying cards")
    }

    /// A paired device's project start has not been answered yet.
    var startsForRemote = false
    /// Why the last start from a paired device did not begin.
    private(set) var remoteStartProblem: String?
    private var queueMessageBeforeRemoteStart: String?

    func remoteStartBegins() {
        startsForRemote = true
        remoteStartProblem = nil
        queueMessageBeforeRemoteStart = queueMessage
        queueMessage = nil
    }

    /// A message the Mac was already showing is not about this start, so it
    /// is not the reason and it stays on screen.
    func remoteStartFailed() {
        remoteStartProblem = remoteStartProblem ?? queueMessage
        queueMessage = queueMessageBeforeRemoteStart ?? queueMessage
    }

    private var pausedCopyID: UUID?
    // Receipt publication and handoff may continue after History has committed.
    private var settledStartID: UUID?
    private var startCancellationRequested = false
    private var cancellationOrigin: TransferCancelOrigin = .user
    private var activeProjectCardID: UUID?
    var isProjectRunInProgress: Bool {
        isOperationInProgress && (activeRunContext?.projectCardID ?? activeProjectCardID) != nil
    }

    // MARK: - iOS Background Task Service
    private let backgroundTaskService = IOSBackgroundTaskService.shared

    // Convenience accessors for iOS background state
    var backgroundTimeRemainingSeconds: Double? { backgroundTaskService.backgroundTimeRemainingSeconds }
    var isInBackground: Bool { backgroundTaskService.isInBackground }

    // MARK: - Initialization
    
    init(
        platformManager: PlatformManager,
        transferJournal: LocalTransferJournal? = nil,
        projectStore: (any PhotographerJobStore)? = nil,
        photographerJobViewModel: PhotographerJobViewModel? = nil,
        defaults: UserDefaults = .standard,
        physicalDiskIdentityProvider: any PhysicalDiskIdentityProviding = SystemPhysicalDiskIdentityProvider(),
        connectionProvider: any DriveConnectionInfoProviding = SystemDriveConnectionInfoProvider(),
        sourceEjectability: (@Sendable (URL) -> Bool)? = nil,
        driveAccessWorker: DriveAccessWorker? = nil,
        sleepPreventer: any TransferSleepPreventing = ProcessInfoSleepPreventer(),
        beforeFinalReportSettlement: (() throws -> Void)? = nil,
        beforeRecoveryReportSettlement: (() throws -> Void)? = nil,
        beforeRecoveryReportSettlementAsync: (() async -> Void)? = nil,
        beforeProjectCardCommit: (() throws -> Void)? = nil,
        beforeRecoveryReportPublish: (@Sendable (URL) throws -> Void)? = nil,
        beforeRecoveryReportRestore: (@Sendable (URL) throws -> Void)? = nil,
        beforeReportWithdrawal: (() throws -> Void)? = nil,
        afterFreshSettlementReportPublished: (([URL]) -> Void)? = nil
    ) {
        self.beforeRecoveryReportPublish = beforeRecoveryReportPublish
        self.beforeRecoveryReportRestore = beforeRecoveryReportRestore
        self.afterFreshSettlementReportPublished = afterFreshSettlementReportPublished
        self.beforeReportWithdrawal = beforeReportWithdrawal
        self.beforeProjectCardCommit = beforeProjectCardCommit
        self.beforeRecoveryReportSettlement = beforeRecoveryReportSettlement
        self.beforeRecoveryReportSettlementAsync = beforeRecoveryReportSettlementAsync
        self.beforeFinalReportSettlement = beforeFinalReportSettlement
        self.platformManager = platformManager
        self.sleepPreventer = sleepPreventer
        let worker = driveAccessWorker ?? DriveAccessWorker(useBlockingThreads: true)
        self.driveAccessWorker = worker
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        // A background read of a large card must never reserve the
        // foreground worker's mount slot and block picking a folder.
        self.returningCardCheck = ReturningCardCheck(worker: DriveAccessWorker(
            maxConcurrent: 1, maxQueued: 1, useBlockingThreads: true))
        #endif
        self.sourceAvailability = SourceAvailabilityModel(worker: worker, ejectabilityProbe: sourceEjectability)
        self.returnedCards = SourceAvailabilityModel(worker: worker, ejectabilityProbe: { _ in true })
        self.sourceEjectability = sourceEjectability
        self.physicalDiskIdentityProvider = physicalDiskIdentityProvider
        self.connectionProvider = connectionProvider
        self.defaults = defaults
        self.appleDoubleSelection = AppleDoubleReviewModel(defaults: defaults)
        let environment = ProcessInfo.processInfo.environment
        let isTesting = environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
        let testJournalURL = isTesting ? FileManager.default.temporaryDirectory
            .appendingPathComponent("BitMatchTestJournal-\(UUID().uuidString).json") : nil
        self.generateASCMHL = defaults.object(forKey: "BitMatchGenerateASCMHL") as? Bool ?? true
        self.reportPrefsStore = ReportPrefsStore(defaults: defaults)
        let generalSettings = GeneralSettings(defaults: defaults)
        self.generalSettings = generalSettings
        self.transferNotifier = TransferNotifier(settings: generalSettings)
        self.cameraLabels = CameraLabelModel(defaults: defaults)
        let selectedJournal = transferJournal ?? LocalTransferJournal(fileURL: testJournalURL)
        self.transferJournal = selectedJournal
        // A journal alone cannot say which finished cards the current queue
        // shows. A card that still waits always belongs to it.
        let restoredSession = selectedJournal.restoredQueueSession()
        let recoveredOrder = restoredSession?.recordIDs ?? []
        let recoveredSessionIDs = Set(recoveredOrder)
        let skippedIDs = restoredSession?.skippedRecordIDs ?? []
        let pausedID = restoredSession?.pausedRecordID
        let sessionEnded = restoredSession?.ended ?? false
        let sessionStarted = restoredSession?.started ?? false
        self.skippedQueueAttentionIDs = skippedIDs
        self.reviewedQueueAttentionIDs = restoredSession?.reviewedRecordIDs ?? []
        self.queuePausedRecordID = pausedID
        self.queueSessionEnded = sessionEnded
        self.queueSessionStarted = sessionStarted
        self.queueFinishNotificationWasPosted = sessionEnded
        self.queueSessionRecordOrder = recoveredOrder
        self.queueSessionRecordIDs = recoveredSessionIDs
        // A live check never survives a relaunch. That is no reason to warn
        // about a card that verified, unless it was already found changed.
        selectedJournal.changedForGoodIDs = selectedJournal.loadChangedCards()
        let changedIDs = selectedJournal.changedForGoodIDs.union(restoredSession?.changedRecordIDs ?? [])
        selectedJournal.changedIDs = changedIDs
        selectedJournal.notConnectedIDs = Set(selectedJournal.records.lazy.filter { $0.state == .completed }.map(\.id))
            .intersection(recoveredSessionIDs).subtracting(changedIDs)
        self.queueSessionSourceVolumeIDs = Set(selectedJournal.records.filter {
            recoveredSessionIDs.contains($0.id)
        }.compactMap { $0.source.volumeID })
        // The Mac passes its Core Data-backed view model so the
        // whole app has one; iPad and iPhone build a portable one here.
        if let photographerJobViewModel {
            self.photographerJobViewModel = photographerJobViewModel
        } else {
            let selectedProjectStore = projectStore ?? UserDefaultsPhotographerJobStore(defaults: defaults)
            self.photographerJobViewModel = PhotographerJobViewModel(
                store: selectedProjectStore,
                remoteBackupCoordinator: UnavailableRemoteProjectCoordinator(store: selectedProjectStore),
                workflowDefaults: defaults,
                recoveryRecords: selectedJournal.records,
                historyAvailable: selectedJournal.historyAvailable
            )
        }
        self.reportSettings = reportPrefsStore.load()
        // Default first launch to checksum verification; honor last-picked thereafter.
        if let saved = defaults.string(forKey: "lastVerificationMode"),
           let mode = VerificationMode.allCases.first(where: { $0.rawValue == saved }) {
            verificationMode = mode
        } else {
            verificationMode = .standard
        }
        self.photographerJobViewModel.recoverIncompleteTransfers(selectedJournal.records, historyAvailable: selectedJournal.historyAvailable)
        setupBindings()
        self.transferJournal.objectWillChange.sink { [weak self] _ in
            self?.objectWillChange.send()
            self?.sourceAvailability.invalidate()
            self?.scheduleSourceAvailability()
        }
            .store(in: &cancellables)
        // operationState lives in stateService; views observing this
        // coordinator must still refresh when it changes.
        stateService.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        appleDoubleSelection.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send(); self?.scheduleReadinessAssessment() }.store(in: &cancellables)
        cameraLabels.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send(); self?.scheduleReadinessAssessment() }
            .store(in: &cancellables)
        generalSettings.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        generalSettings.$skipFinderViewFiles.sink { [weak self] skips in
            guard let self else { return }
            self.appleDoubleSelection.skipsFinderFiles = self.editingSkipFinderViewFiles ?? skips
        }
        .store(in: &cancellables)
        self.photographerJobViewModel.$pendingProjectRetry.sink { [weak self] retry in
            if retry == nil { self?.restoreChoicesAfterProjectRetry() }
        }.store(in: &cancellables)
        // Views read the job view model through this coordinator too.
        self.photographerJobViewModel.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        sourceAvailability.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        returnedCards.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        selectedJournal.onChangedCard = { [weak self] in self?.persistChangedCards() }
        recoverPendingTransferSettingsImport()
        scheduleSourceAvailability()
        scheduleReadinessAssessment()
        setupProgressPresentation()
        stateService.automaticPauseHandler = { [weak self] reason in
            Task { await self?.pauseOperation(reason: reason) }
        }
    }
    
    #if os(iOS)
    convenience init() {
        self.init(platformManager: IOSPlatformManager.shared)
    }
    #endif
    
    #if os(macOS)
    convenience init() {
        self.init(platformManager: MacOSPlatformManager.shared)
    }
    #endif
    
    /// Clips can be added to a chosen card while the person is in another app.
    /// Counting it again also hides "Backed up before" until the scan ends.
    func appCameToFront() {
        recheckCheckedFolders()
        guard let url = sourceURL, !isPreparingTransferStart, !isCommittingSelection else { return }
        // A running transfer keeps the count it began with. The next card,
        // already chosen in Setup, is still counted again.
        if activeStartID != nil {
            guard let running = activeRunContext, running.sourceURL != url else { return }
        }
        #if os(macOS)
        // People switch apps on a Mac all the time, and Start waits for the
        // scan. So only a card that Setup calls backed up is worth another look.
        guard alreadyBackedUpLine != nil else { return }
        #endif
        // A new clip can bring its own `._` file. With the old list, the copy
        // would be refused.
        appleDoubleSelection.refresh(source: url)
        Task { @MainActor [weak self] in
            guard let self, self.sourceURL == url else { return }
            await self.folderInfoService.updateSource(url)
        }
    }

    private func setupBindings() {
        #if os(macOS)
        let cameToFront = NSApplication.didBecomeActiveNotification
        #else
        let cameToFront = UIApplication.willEnterForegroundNotification
        #endif
        NotificationCenter.default.publisher(for: cameToFront)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in self?.appCameToFront() }
            }
            .store(in: &cancellables)

        // A prepared project card is tied to its source. `dropFirst()` skips
        // the replay Combine delivers on subscribing: without it every launch
        // reports "source changed to nil" and invalidates a card prepared
        // from the persisted store before anyone touched anything. Called
        // synchronously so a changed source is refused at once.
        $sourceURL
            .dropFirst()
            .sink { [weak self] url in
                guard let self else { return }
                self.photographerJobViewModel.sourceDidChange(to: url)
                // Suggest or clear the next card's label. Stored selections
                // loaded for review already carry their own label.
                // A card chosen while the queue runs is a new choice.
                guard !self.isLoadingSavedSource,
                      !self.isClearingSnapshottedComposerSource else { return }
                if let url {
                    self.cameraLabels.detectCameraWithMemory(at: url)
                } else {
                    self.cameraLabels.clearCameraLabel()
                }
            }
            .store(in: &cancellables)

        // Folder info for the source, and the detected camera card iPad shows.
        // Detection no longer delays the scan.
        $sourceURL
            .sink { [weak self] url in
                self?.appleDoubleSelection.refresh(source: url)
                Task { @MainActor [weak self] in
                    await self?.folderInfoService.updateSource(url)
                }
                self?.startCameraDetection(for: url)
            }
            .store(in: &cancellables)

        // Monitor left folder URL changes
        $leftURL
            .sink { [weak self] url in
                Task { @MainActor [weak self] in
                    await self?.folderInfoService.updateLeft(url)
                }
            }
            .store(in: &cancellables)

        // Monitor right folder URL changes
        $rightURL
            .sink { [weak self] url in
                Task { @MainActor [weak self] in
                    await self?.folderInfoService.updateRight(url)
                }
            }
            .store(in: &cancellables)

        // Monitor destination URLs changes
        $destinationURLs
            .sink { [weak self] urls in
                Task { @MainActor [weak self] in
                    await self?.folderInfoService.updateDestinations(urls)
                }
            }
            .store(in: &cancellables)

        // Forward folder info service changes to trigger UI updates
        folderInfoService.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
                self?.scheduleReadinessAssessment()
            }
            .store(in: &cancellables)

        // Persist verification mode across launches
        $verificationMode
            .sink { [weak self] mode in
                guard let self, self.savesChoices else { return }
                self.defaults.set(mode.rawValue, forKey: "lastVerificationMode")
            }
            .store(in: &cancellables)
    }

    // MARK: - Finish notification

    /// A card's row does not say "Safe to erase" while a check of it runs. Its
    /// notice and sound wait for that check too, and for the one before an
    /// automatic eject. Then they use what it found.
    private func afterRunningChecks(of ids: Set<UUID>, _ announce: @escaping @MainActor () -> Void) {
        guard isChecking(ids) else { return announce() }
        Task {
            // Clearing a row stops its check without an answer.
            while ids.isSubset(of: queueSessionRecordIDs) {
                guard isChecking(ids) else {
                    announce()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func isChecking(_ ids: Set<UUID>) -> Bool {
        ids.contains { transferJournal.pendingChecks[$0] != nil || ejectCheckIDs.contains($0) }
    }

    private func notifyIfTransferEnded(record: LocalTransferRecord) {
        guard currentMode == .copyAndVerify else { return }
        // Decided now, because the queue can end while the notice waits.
        // No queue summary follows a run of retries on their own, so every
        // card that ends during one gets its own notice.
        let isQueued = retriesRunAlone.isEmpty
        let kind = TransferNotificationDecision.kind(
            record: record,
            in: transferJournal.records,
            queueIsRunning: queueIsRunning && isQueued,
            isReplayingQueuedTransfer: isReplayingQueuedTransfer && isQueued,
            notifyAttention: generalSettings.notifyWhenCardNeedsAttention,
            notifyFinish: generalSettings.notifyWhenTransferOrQueueFinishes,
            notifyEachQueuedCard: generalSettings.notifyForEachCardInQueue
        )
        if kind != nil { noticedRecordIDs.insert(record.id) }
        afterRunningChecks(of: [record.id]) {
            if let kind {
                self.postFinishNotice(for: record, kind: kind)
            } else if self.transferJournal.claimWasWithdrawn(record.id),
                      self.generalSettings.notifyWhenCardNeedsAttention,
                      !self.noticedRecordIDs.contains(record.id) {
                // The choice above went by the saved verdict. A card that
                // lost it since then needs attention.
                self.postFinishNotice(for: record, kind: .attention)
            }
        }
    }

    private func postFinishNotice(for record: LocalTransferRecord, kind: TransferNotificationKind) {
        let lineageAssessment = SourceFaultLineage.assess(for: record, in: transferJournal.records)
        guard let notice = TransferFinishNotice.make(
            record: record, kind: kind,
            // A check after the verdict was saved can withdraw it.
            priorSourceFault: !lineageAssessment.faults.isEmpty || transferJournal.claimWasWithdrawn(record.id),
            lineageIncomplete: lineageAssessment.preventsSafeToEraseClaim && lineageAssessment.faults.isEmpty
        ) else { return }
        noticedRecordIDs.insert(record.id)
        // The notice can wait for a check. The card may be in use again by then.
        if notice.saysSafeToErase, let running = transferJournal.records.first(where: { $0.state == .running }),
           transferJournal.earlierTransfers(ofCardUsedBy: running).contains(record.id) { return }
        transferNotifier.post(notice)
    }

    func enableNotificationsFromPrompt() async {
        generalSettings.markNotificationPromptAnswered()
        showsNotificationPermissionPrompt = false
        _ = await transferNotifier.enable()
    }

    func declineNotificationsFromPrompt() {
        generalSettings.markNotificationPromptAnswered()
        showsNotificationPermissionPrompt = false
    }

    /// Said once to whoever set up a server upload, until OK.
    var showsServerUploadNotice: Bool {
        !generalSettings.serverNoticeWasAnswered && photographerJobViewModel.hasServerUploadHistory
    }

    func dismissServerUploadNotice() {
        generalSettings.markServerNoticeAnswered()
    }

    private func showNotificationPermissionPromptIfNeeded() {
        guard !showsNotificationPermissionPrompt else { return }
        showsNotificationPermissionPrompt = NotificationPermissionPromptPolicy.shouldShow(
            transferWillStart: true,
            promptWasAnswered: generalSettings.notificationPromptWasAnswered,
            notifyAttention: generalSettings.notifyWhenCardNeedsAttention,
            notifyFinish: generalSettings.notifyWhenTransferOrQueueFinishes,
            notifyEachQueuedCard: generalSettings.notifyForEachCardInQueue
        )
    }

    // MARK: - Progress presentation

    /// Feeds `progressPresentation`: engine progress at most every 120 ms,
    /// and the smoothing timer while an operation runs.
    private func setupProgressPresentation() {
        IOSBackgroundTaskService.shared.secondsRemainingProvider = { [weak self] in
            self?.progressPresentation.measuredSecondsRemaining
        }
        IOSBackgroundTaskService.shared.attentionNoticesEnabled = { [weak self] in
            self?.generalSettings.notifyWhenCardNeedsAttention ?? true
        }
        IOSBackgroundTaskService.shared.isCopyPaused = { [weak self] in
            self?.operationState.isPaused ?? false
        }
        IOSBackgroundTaskService.shared.pauseCopy = { [weak self] in
            await self?.pauseForEndedBackgroundTime()
        }
        liveProgress.$progress.compactMap { $0 }
            .throttle(for: .milliseconds(120), scheduler: RunLoop.main, latest: true)
            .sink { [weak self] prog in self?.presentProgress(prog) }
            .store(in: &cancellables)

        operationStatePublisher
            .sink { [weak self] state in
                guard let self else { return }
                let presentation = self.progressPresentation
                switch state {
                case .inProgress, .copying, .verifying, .resuming:
                    if case .resuming = state {
                        self.liveProgress.updateActivity(.resume)
                    }
                    // One run is tracked once. Resume (`.resuming` then
                    // `.inProgress`) and stage changes keep the byte totals
                    // and speed samples; a new run stops tracking first
                    // (`executeOperation`), so it starts from zero.
                    if presentation.isTracking {
                        presentation.noteResumed()
                    } else if state != .resuming {
                        presentation.startProgressTracking()
                    }
                    if presentation.progressMessage == "Ready" {
                        presentation.setProgressMessage("Preparing")
                    }
                case .paused:
                    self.pausedCopyID = self.activeStartID
                    // Paused time is left out of speed and time remaining.
                    presentation.notePaused()
                    self.liveProgress.updateActivity(.suspend)
                case .completed, .failed, .cancelled:
                    presentation.stopProgressTracking()
                    self.lastPresentedBytes = 0
                    self.liveProgress.updateActivity(.suspend)
                default:
                    break
                }
            }
            .store(in: &cancellables)
    }

    private func presentProgress(_ prog: OperationProgress) {
        let presentation = progressPresentation
        presentation.setFileCountTotal(prog.totalFiles)
        let destinationCount = presentedDestinationCount ?? activeRunContext?.destinationURLs.count ?? destinationURLs.count
        // Time left is measured against the copy work actually planned: the
        // scanned source once per backup. The engine's `totalBytes` is the
        // selected source manifest size, even when Setup had no scan yet.
        let plannedTotalBytes: Int64?
        if let context = activeRunContext {
            if context.cameraLabelSettings.excludedAppleDoublePaths?.isEmpty == false,
               prog.currentStage == .copying || prog.currentStage == .verifying {
                plannedTotalBytes = TransferByteCount.planned(sourceBytes: prog.totalBytes, destinations: context.destinationURLs.count)
            } else {
                plannedTotalBytes = context.plannedTotalBytes
                    ?? TransferByteCount.planned(sourceBytes: prog.totalBytes, destinations: context.destinationURLs.count)
            }
        } else {
            plannedTotalBytes = TransferByteCount.planned(sourceBytes: sourceFolderInfo?.totalSize, destinations: destinationURLs.count)
        }
        presentation.setPlannedTotalBytes(plannedTotalBytes)
        presentation.fileCountCompleted = prog.filesProcessed
        if let totals = prog.perDestinationTotals, let completed = prog.perDestinationCompleted,
           totals.count == destinationCount, completed.count == destinationCount {
            presentation.setPerDestinationProgress(totals: totals, completed: completed)
        }
        if let name = prog.currentFile, !name.isEmpty { presentation.setCurrentFile(name) }
        if let reused = prog.reusedCopies { presentation.setReusedFileCopies(reused) }
        if let bytes = prog.bytesProcessed {
            let delta = bytes - lastPresentedBytes
            if delta > 0 { presentation.updateBytesProcessed(delta) }
            lastPresentedBytes = bytes
        }
        var message = prog.currentStage.displayName
        if let name = prog.currentFile, !name.isEmpty { message += " — \(name)" }
        presentation.setProgressMessage(message)
    }

    // MARK: - UI Helpers
    
    func showAlert(title: String, message: String) async {
        await platformManager.presentAlert(title: title, message: message)
    }
    
    func showError(_ error: Error) async {
        await platformManager.presentError(error)
    }
    
    // MARK: - File Selection Methods
    
    func selectSourceFolder() async {
        // A cancelled picker returns nil: preserve the existing selection.
        if let url = await platformManager.fileSystem.selectSourceFolder() {
            sourceURL = url
        }
    }
    
    /// The platform's source picker, choosing nothing yet: the Setup boxes
    /// (`SetupLocationSelection`) check the pick first. Nil when cancelled.
    func pickFolderForSource() async -> URL? {
        await platformManager.fileSystem.selectSourceFolder()
    }

    /// The platform's backup picker, adding nothing yet: the Setup boxes
    /// run `DestinationSelectionPolicy`, then `addDestination`.
    func pickFoldersForBackups() async -> [URL] {
        await platformManager.fileSystem.selectDestinationFolders()
    }

    /// Adds a backup unless `BackupTargetPolicy` refuses it for `origin` or
    /// the same folder (by resolved path) is already chosen. Used by every
    /// platform's picker, Mac drag-and-drop, discovery and restore. Returns
    /// the refusal, which only a `.userChoice` caller shows; the automatic
    /// origins log it and move on.
    @discardableResult
    func addDestination(
        _ url: URL,
        origin: BackupTargetPolicy.Origin = .userChoice,
        facts: (URL) -> BackupTargetPolicy.VolumeFacts? = BackupTargetPolicy.VolumeFacts.read
    ) -> String? {
        guard !isDestinationSelectionLocked else {
            return Self.destinationSelectionLockedMessage
        }
        if let refusal = BackupTargetPolicy.refusal(for: url, origin: origin, source: sourceURL, facts: facts) {
            SharedLogger.info("Backup refused (\(origin)): \(url.path): \(refusal)", category: .transfer)
            return refusal
        }
        let path = Self.resolvedPath(url)
        guard !destinationURLs.contains(where: { Self.resolvedPath($0) == path }) else { return nil }
        destinationURLs.append(url)
        return nil
    }

    /// Replaces every backup at once (the debug tools), keeping only what
    /// `BackupTargetPolicy` allows for a user's own pick.
    func replaceDestinations(with urls: [URL]) {
        guard !isDestinationSelectionLocked else {
            SharedLogger.info(Self.destinationSelectionLockedMessage, category: .transfer)
            return
        }
        destinationURLs = urls.filter { url in
            guard let refusal = BackupTargetPolicy.refusal(for: url, origin: .userChoice, source: sourceURL) else {
                return true
            }
            SharedLogger.info("Backup refused: \(url.path): \(refusal)", category: .transfer)
            return false
        }
    }

    func removeDestinationFolder(_ url: URL) {
        guard !isDestinationSelectionLocked else {
            SharedLogger.info(Self.destinationSelectionLockedMessage, category: .transfer)
            return
        }
        destinationURLs.removeAll { $0 == url }
    }

    private static let destinationSelectionLockedMessage =
        "Destinations are locked while the prepared project card is waiting to start."

    /// A prepared project card has already derived its destination package
    /// from this selection, so changing it would invalidate that preparation.
    /// Ordinary running and finished transfers own immutable run snapshots and
    /// never lock the composer.
    var isDestinationSelectionLocked: Bool {
        photographerJobViewModel.hasPreparedIngestAwaitingStart
    }

    private static func resolvedPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksKeepingCase().path
    }

    /// True while the chosen source has not finished its folder scan. Start
    /// waits for it on every platform (the Mac's stricter rule, decided).
    var isAnalysingSource: Bool {
        guard let sourceURL else { return false }
        return isPreparingSelection || folderInfoService.isAwaitingSourceInfo(for: sourceURL) || appleDoubleSelection.isReviewing
    }

    var isSelectedSourceKnownEmpty: Bool {
        guard let sourceURL, !isAnalysingSource, let info = sourceFolderInfo else { return false }
        return info.url.standardizedFileURL == sourceURL.standardizedFileURL && info.fileCount == 0
    }

    /// True while the left compare folder has not finished its scan.
    var isAnalysingLeft: Bool {
        guard let leftURL else { return false }
        return folderInfoService.isAwaitingLeftInfo(for: leftURL)
    }

    /// True while the right compare folder has not finished its scan.
    var isAnalysingRight: Bool {
        guard let rightURL else { return false }
        return folderInfoService.isAwaitingRightInfo(for: rightURL)
    }
    
    func selectLeftFolder() async {
        // A cancelled picker returns nil: preserve the existing selection.
        if let url = await platformManager.fileSystem.selectLeftFolder() {
            leftURL = url
        }
    }

    func selectRightFolder() async {
        // A cancelled picker returns nil: preserve the existing selection.
        if let url = await platformManager.fileSystem.selectRightFolder() {
            rightURL = url
        }
    }
    
    /// Completed, failed, and cancelled operations keep their (possibly
    /// partial) results visible instead of dropping back to setup.
    /// A compare shows its outcome inside the Compare screen; it is never
    /// the transfer outcome summary.
    var showsOutcomeSummary: Bool {
        Self.shouldShowOutcomeSummary(
            state: operationState,
            recordState: outcomeRecord?.state,
            isOperationInProgress: isOperationInProgress,
            hasJournalPersistenceError: transferJournal.persistenceError != nil,
            lastOperationWasCompare: lastOperationWasCompare
        )
    }

    static func shouldShowOutcomeSummary(
        state: OperationState,
        recordState: LocalTransferState?,
        isOperationInProgress: Bool,
        hasJournalPersistenceError: Bool,
        lastOperationWasCompare: Bool
    ) -> Bool {
        guard !lastOperationWasCompare else { return false }
        switch state {
        case .completed:
            // The executor can finish before the durable journal settles.
            // Keep showing the active queue row until History has a terminal
            // record; otherwise a verified-looking Finish can flash early.
            guard let recordState else { return false }
            return recordState != .queued && recordState != .running
        case .failed, .cancelled:
            // Error handling also writes its journal outcome asynchronously.
            // Only a confirmed journal write failure may fall back to the
            // live failure state after the operation stops.
            if recordState == .running {
                return state == .failed && !isOperationInProgress && hasJournalPersistenceError
            }
            return true
        default:
            return false
        }
    }

    // MARK: - Operation Control

    var queuedCardCount: Int {
        transferJournal.records.filter {
            queueSessionRecordIDs.contains($0.id) && $0.state == .queued && $0.projectID == nil
        }.count
    }

    /// One-time composer snapshots, in the order they will run. Each record
    /// owns its source, destinations and settings independently.
    var stagedSetupTransfers: [LocalTransferRecord] {
        let recordsByID = Dictionary(uniqueKeysWithValues: transferJournal.records.map { ($0.id, $0) })
        return queueSessionRecordOrder.compactMap { recordsByID[$0] }.filter {
            $0.state == .queued && $0.projectID == nil
        }
    }

    var canEnqueueSelection: Bool {
        operationReadinessAssessment.isReady && !isCommittingSelection
            && !usesProjectWorkflow && !photographerJobViewModel.hasPreparedIngestAwaitingStart
    }

    /// One validation and bookmark path for setup, the sheet and connected cards.
    @discardableResult
    func enqueue(
        source: URL, destinations: [URL],
        verificationMode: VerificationMode? = nil,
        cameraSettings: CameraLabelSettings? = nil,
        generateASCMHL: Bool? = nil,
        reportSettings: ReportPrefs? = nil
    ) throws -> UUID {
        let scopedURLs = ([source] + destinations).filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
        let settings = cameraSettings ?? self.cameraLabelSettings
        if let refusal = destinations.lazy.compactMap({
            BackupTargetPolicy.refusal(for: $0, origin: .userChoice, source: source)
        }).first {
            throw FileOperationError.unsafeOperation(refusal)
        }
        try SafetyValidator.validateResolvedDestinationRoots(source: source, destinations: destinations, settings: settings)
        guard try CardSource.containsRegularFile(base: source) else {
            throw FileOperationError.unsafeOperation("Source folder is empty. Choose a source that contains files.")
        }
        let id = try transferJournal.enqueue(
            sourceURL: source, destinationURLs: destinations,
            verificationMode: verificationMode ?? self.verificationMode,
            cameraSettings: settings, reportSettings: reportSettings ?? self.reportSettings,
            generateASCMHL: generateASCMHL ?? self.generateASCMHL,
            estimatedSourceBytes: sourceFolderInfo.flatMap {
                $0.url.standardizedFileURL == source.standardizedFileURL ? $0.totalSize : nil
            }
        )
        queueSessionEnded = false
        addQueueSessionRecord(id)
        if let volumeID = transferJournal.records.first(where: { $0.id == id })?.source.volumeID {
            queueSessionSourceVolumeIDs.insert(volumeID)
        }
        persistQueueSession()
        return id
    }

    @discardableResult
    func enqueueSelection() throws -> UUID {
        guard canEnqueueSelection, let sourceURL else {
            throw FileOperationError.unsafeOperation("Choose a source and destinations for a one-time transfer first.")
        }
        try validateComposerSelection(source: sourceURL, destinations: destinationURLs)
        let committedID: UUID
        if let id = editingSetupTransferID {
            if let access = editingOriginalAccess,
               let original = transferJournal.records.first(where: { $0.id == id }) {
                if sourceURL == access.sourceURL { try original.source.validateIdentity(at: sourceURL) }
                for url in destinationURLs {
                    if let index = access.destinationURLs.firstIndex(of: url) {
                        try original.destinations[index].validateIdentity(at: url)
                    }
                }
            }
            let scopedURLs = ([sourceURL] + destinationURLs).filter { $0.startAccessingSecurityScopedResource() }
            defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }
            if let refusal = destinationURLs.lazy.compactMap({
                BackupTargetPolicy.refusal(for: $0, origin: .userChoice, source: sourceURL)
            }).first {
                throw FileOperationError.unsafeOperation(refusal)
            }
            try SafetyValidator.validateResolvedDestinationRoots(
                source: sourceURL, destinations: destinationURLs, settings: cameraLabelSettings
            )
            guard try CardSource.containsRegularFile(base: sourceURL) else {
                throw FileOperationError.unsafeOperation("Source folder is empty. Choose a source that contains files.")
            }
            let repeated = transferJournal.records.first { $0.id == id }?.retryOf
            try transferJournal.replaceQueued(
                id: id,
                sourceURL: sourceURL,
                destinationURLs: destinationURLs,
                verificationMode: verificationMode,
                cameraSettings: cameraLabelSettings,
                reportSettings: reportSettings,
                generateASCMHL: generateASCMHL,
                estimatedSourceBytes: sourceFolderInfo.flatMap {
                    $0.url.standardizedFileURL == sourceURL.standardizedFileURL ? $0.totalSize : nil
                }
            )
            putBackAttemptAfterEdit(repeated, of: id)
            committedID = id
        } else {
            if let running = runningOneTimeTransfer {
                addQueueSessionRecord(running.id)
                if let volumeID = running.source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
            }
            if let identity = selectedSourceIdentity {
                try TransferSelectionPreparation.refuseWaitingCard(identity, waiting: stagedSetupTransfers.map(\.source))
            }
            committedID = try enqueue(source: sourceURL, destinations: destinationURLs)
        }
        settleComposerAfterCommit()
        if isOperationInProgress || queueIsRunning { startQueue() }
        return committedID
    }

    func editSetupTransfer(_ id: UUID) throws {
        try requireUnreservedCard(id)
        guard editingSetupTransferID == nil,
              let record = stagedSetupTransfers.first(where: { $0.id == id }) else {
            throw FileOperationError.unsafeOperation("Only a waiting setup transfer can be edited.")
        }
        // Resolve before changing the composer. A new drive at the saved path
        // must never be silently adopted by Edit.
        let access = try transferJournal.prepareToRun(id: id)
        loadSetupTransfer(record, access: access)
    }

    /// The source changed during an edit. A newly chosen card uses what Setup
    /// shows; without a card, Setup goes back to the person's own choices.
    private func endSetupTransferEdit() {
        guard editingSetupTransferID != nil else { return }
        if let before = composerBeforeEditing {
            guard sourceURL != nil else {
                destinationURLs = before.destinations
                selectedDestinationIdentities = before.destinationIdentities
                restoreChoices(from: before)
                return
            }
            reportSettings.takeAppSwitches(from: before.reportSettings)
        }
        editingSetupTransferID = nil
        composerBeforeEditing = nil
        editingOriginalAccess = nil
        saveShownChoices()
    }

    /// Ends the edit too. Nothing is saved: the saved choices never changed.
    private func restoreChoices(from snapshot: SetupComposerSnapshot) {
        verificationMode = snapshot.verificationMode
        cameraLabelSettings = snapshot.cameraSettings
        cameraLabels.restoreAutomaticLabel(snapshot.cameraLabelIsAutomatic)
        reportSettings = snapshot.reportSettings
        generateASCMHL = snapshot.generateASCMHL
        editingSetupTransferID = nil
        composerBeforeEditing = nil
        editingOriginalAccess = nil
    }

    /// A saved edit puts back what Setup held before the edit, so a card that
    /// was chosen but not added yet is not lost. It is not queued: the user
    /// never added it. Any other saved card leaves Setup empty.
    private func settleComposerAfterCommit() {
        guard composerBeforeEditing == nil else {
            cancelSetupTransferEdit()
            return
        }
        endSetupTransferEdit()
        isClearingSnapshottedComposerSource = true
        cameraLabels.clearDetectionPreservingSettings()
        sourceURL = nil
        isClearingSnapshottedComposerSource = false
    }

    /// Ends the edit and restores what Setup held before it.
    func cancelSetupTransferEdit() {
        guard let snapshot = composerBeforeEditing else { return }
        cameraLabels.clearDetectionPreservingSettings()
        isLoadingSetupTransfer = true
        isReplayingQueuedTransfer = true
        isLoadingSavedSource = true
        sourceURL = snapshot.source
        isLoadingSavedSource = false
        isReplayingQueuedTransfer = false
        isLoadingSetupTransfer = false
        destinationURLs = snapshot.destinations
        selectedSourceIdentity = snapshot.sourceIdentity
        selectedDestinationIdentities = snapshot.destinationIdentities
        scheduleSelectionPreparation()
        restoreChoices(from: snapshot)
        // The edit stopped the read of this card's camera. Start it again,
        // or the card's folder has no camera name.
        if let read = snapshot.unfinishedCameraRead {
            cameraLabels.detectCameraWithMemory(at: read.card, labelAtStart: read.labelAtStart)
        }
    }

    /// Starts the cards assembled on Setup. If more than one card is ready,
    /// the current selection first enters the same validated journal path as
    /// every other queued card, then the existing serial queue runs them.
    @discardableResult
    func startSetupTransfers() throws -> UUID? {
        guard !inspectingBackup else { throw LocalTransferJournalError.busy }
        guard !usesProjectWorkflow, !photographerJobViewModel.hasPreparedIngestAwaitingStart else {
            throw FileOperationError.unsafeOperation("Finish setting up the project card before starting.")
        }
        var committedID: UUID?
        if sourceURL != nil {
            committedID = try enqueueSelection()
        }
        guard !stagedSetupTransfers.isEmpty else {
            throw FileOperationError.unsafeOperation("Choose a card and backups first.")
        }
        startQueue()
        return committedID
    }

    /// For connected-card and inline Queue actions. Template destinations
    /// retain their recorded identity; no changed disk is adopted at its path.
    private func enqueuePreparedSnapshot(
        source: URL, destinations: [URL], originalDestinations: [LocalTransferResource] = [],
        mode: VerificationMode, settings: CameraLabelSettings, reports: ReportPrefs, mhl: Bool
    ) async throws -> (id: UUID, queueHadEnded: Bool) {
        let adding = Array(cardsBeingAdded.values)
        let addingID = UUID()
        cardsBeingAdded[addingID] = source
        defer { cardsBeingAdded[addingID] = nil }
        let newCardSettings = await cameraLabels.settingsForAddedCard(at: source, like: settings)
        let key = driveJobNamespace + ".snapshot." + UUID().uuidString
        let originals = try TransferSelectionPreparation.indexDestinations(originalDestinations)
        let inUse = cardsInUse()
        let waiting = stagedSetupTransfers.map(\.source)
        let prepared = try await driveAccessWorker.perform(
            mountKeys: Set(([source] + destinations).map { DriveAccessWorker.mountKey(for: $0) }), jobKey: key
        ) {
            try Task.checkCancellation()
            let prepared = try TransferSelectionPreparation.prepare(source: source, destinations: destinations,
                sourceIdentity: nil, destinationIdentities: originals)
            guard let identity = prepared.sourceIdentity else { throw LocalTransferJournalError.invalidState }
            try TransferSelectionPreparation.refuseWaitingCard(identity, waiting: waiting, adding: adding)
            try TransferSelectionPreparation.validate(sourceIdentity: identity,
                destinationIdentities: prepared.orderedDestinationIdentities,
                settings: newCardSettings, requireNonempty: true, inUse: inUse)
            return prepared
        }
        // Lists the whole card, so it must not hold the backup drives, which
        // the queue needs for its next card.
        let cardSettings = try await driveAccessWorker.perform(
            mountKey: DriveAccessWorker.mountKey(for: source), jobKey: key + ".metadata"
        ) {
            newCardSettings.reviewingAppleDoubles(on: source)
        }
        try Task.checkCancellation()
        guard let identity = prepared.sourceIdentity else { throw LocalTransferJournalError.invalidState }
        let id = try await transferJournal.enqueuePrepared(source: identity,
            destinations: prepared.orderedDestinationIdentities, verificationMode: mode,
            cameraSettings: cardSettings, reportSettings: reports, generateASCMHL: mhl,
            using: driveAccessWorker, jobKey: key + ".commit")
        let queueHadEnded = queueSessionEnded
        queueSessionEnded = false
        addQueueSessionRecord(id)
        if let volumeID = identity.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
        persistQueueSession()
        return (id, queueHadEnded)
    }

    func enqueueAutomaticallyDetectedCardPrepared(source: URL) async throws {
        guard let record = queueTemplateRecord else {
            throw FileOperationError.unsafeOperation("A one-time queue must be running to add the card.")
        }
        let joinsRetries = queueIsRunning && !retriesRunAlone.isEmpty
        let added = try await enqueuePreparedSnapshot(source: source, destinations: record.destinations.map(\.url),
            originalDestinations: record.destinations, mode: record.verificationMode,
            settings: record.cameraSettings, reports: record.reportSettings, mhl: record.generateASCMHL)
        addQueueSessionRecord(record.id)
        if let volumeID = record.source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
        persistQueueSession()
        goOnWithQueue(added.id, joinsRetries: joinsRetries)
    }

    func addInlineCard(source: URL, destinations: [URL], verificationMode: VerificationMode, generateASCMHL: Bool) {
        guard !isAddingInlineCard else { return }
        isAddingInlineCard = true
        addCardFailure = nil
        Task {
            defer { isAddingInlineCard = false }
            do {
                try await enqueueInlineCardPrepared(source: source, destinations: destinations,
                    verificationMode: verificationMode, generateASCMHL: generateASCMHL)
            } catch is CancellationError {
                return
            } catch {
                addCardFailure = error.localizedDescription
            }
        }
    }

    func clearAddCardFailure() { addCardFailure = nil }

    func enqueueInlineCardPrepared(source: URL, destinations: [URL], verificationMode: VerificationMode,
                                   generateASCMHL: Bool) async throws {
        // The backups come from the queue, so the other choices do too. Setup
        // can already show those for another card.
        let template = runningOneTimeTransfer ?? transferJournal.records.first {
            queueSessionRecordIDs.contains($0.id) && $0.projectID == nil
        }
        let joinsRun = isOperationInProgress || queueIsRunning
        let joinsRetries = queueIsRunning && !retriesRunAlone.isEmpty
        // A copy started on its own is in the session too, so ask before the
        // wait whether the queue runs it.
        let ranAlone = queueIsRunning ? nil : runningOneTimeTransfer
        let added = try await enqueuePreparedSnapshot(source: source, destinations: destinations,
            mode: verificationMode, settings: template?.cameraSettings ?? cameraLabelSettings,
            reports: template?.reportSettings ?? reportSettings, mhl: generateASCMHL)
        // The last card can finish while this one is read. A run that was
        // stopped, or that ended with a problem, does not go on by itself.
        let endedWell = ranAlone.map { running in
            transferJournal.records.contains {
                $0.id == running.id && !$0.state.showsInQueue
                    && !QueueCommandPolicy.needsReview($0, in: transferJournal.records)
            }
        } ?? (added.queueHadEnded || joinsRetries && retryRunEnded)
        let runEndedMeanwhile = joinsRun && !isOperationInProgress && !queueIsRunning
            && operationState != .cancelled && endedWell
        if let running = runningOneTimeTransfer ?? (runEndedMeanwhile ? ranAlone : nil) {
            addQueueSessionRecord(running.id)
            if let volumeID = running.source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
            persistQueueSession()
        }
        if isOperationInProgress || queueIsRunning || runEndedMeanwhile {
            goOnWithQueue(added.id, joinsRetries: joinsRetries)
        }
    }

    var runningOneTimeTransfer: LocalTransferRecord? {
        guard isOperationInProgress, let record = outcomeRecord,
              record.state == .running, record.projectID == nil,
              !usesProjectWorkflow else { return nil }
        return record
    }

    func queueCandidates(volumes: [ConnectedDrivesPresentation.Volume]) -> [ConnectedDrivesPresentation.Row] {
        guard let record = queueTemplateRecord else { return [] }
        // Between two cards the template can itself be a finished card.
        let used = transferJournal.records.filter {
            $0.state == .queued || queueSessionRecordIDs.contains($0.id) || $0.id == record.id
        }
        return ConnectedDrivesPresentation.queueCandidates(
            volumes: volumes,
            sourceURL: record.state.showsInQueue ? record.source.url.standardizedFileURL : nil,
            destinationURLs: record.destinations.map { $0.url.standardizedFileURL },
            queuedSourceURLs: used.filter { $0.state.showsInQueue }.map { $0.source.url.standardizedFileURL },
            finishedSources: used.filter { !$0.state.showsInQueue }.map {
                (url: $0.source.url.standardizedFileURL, volumeID: $0.source.volumeID)
            }
        )
    }

    /// Only cards that were plugged in during this run, and never the card in
    /// Setup: the person left the others alone, or is choosing its backups.
    func autoQueueCandidates(
        volumes: [ConnectedDrivesPresentation.Volume], arrivedVolumeIDs: Set<String>
    ) -> [ConnectedDrivesPresentation.Row] {
        guard let record = queueTemplateRecord else { return [] }
        var seen = autoQueueSeenVolumeIDs
        if let volumeID = record.source.volumeID { seen.insert(volumeID) }
        return AutoQueuePolicy.candidates(
            eligibleRows: queueCandidates(volumes: volumes),
            seenVolumeIDs: seen,
            activeDestinationVolumeIDs: Set(record.destinations.compactMap { $0.volumeID })
        ).filter { row in
            guard let volumeID = row.volumeID, arrivedVolumeIDs.contains(volumeID) else { return false }
            guard let chosen = sourceURL else { return true }
            return !PathContainment.isWithin(chosen.standardizedFileURL.path, root: row.url.standardizedFileURL.path)
        }
    }

    var autoQueueSeenVolumeIDs: Set<String> { queueSessionSourceVolumeIDs }

    private var queueTemplateRecord: LocalTransferRecord? {
        if let runningOneTimeTransfer { return runningOneTimeTransfer }
        guard queueIsRunning else { return nil }
        return transferJournal.records.first {
            queueSessionRecordIDs.contains($0.id) && $0.projectID == nil
        }
    }

    func enqueueNext(source: URL) throws {
        guard let record = queueTemplateRecord else {
            throw FileOperationError.unsafeOperation("A one-time transfer or queue must be running to queue the next card.")
        }
        // The next card gets the running transfer's own settings, not
        // whatever the setup screen or Preferences hold now.
        addQueueSessionRecord(record.id)
        if let volumeID = record.source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
        try enqueue(
            source: source, destinations: record.destinations.map(\.url),
            verificationMode: record.verificationMode,
            cameraSettings: record.cameraSettings.reviewingAppleDoubles(on: source),
            generateASCMHL: record.generateASCMHL,
            reportSettings: record.reportSettings
        )
        persistQueueSession()
        // startQueue waits for executeOperation to unwind before advancing.
        startQueue()
    }

    /// Adds the inline Queue editor's draft through the same validated path
    /// as every other queued transfer. When a one-time transfer is already
    /// running, it becomes the first item in the queue session and the new
    /// card follows it automatically.
    func enqueueInlineCard(
        source: URL,
        destinations: [URL],
        verificationMode: VerificationMode,
        generateASCMHL: Bool
    ) throws {
        if let running = runningOneTimeTransfer {
            addQueueSessionRecord(running.id)
            if let volumeID = running.source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
        }
        try enqueue(
            source: source,
            destinations: destinations,
            verificationMode: verificationMode,
            cameraSettings: cameraLabelSettings.reviewingAppleDoubles(on: source),
            generateASCMHL: generateASCMHL
        )
        if isOperationInProgress || queueIsRunning { startQueue() }
    }

    func enqueueAutomaticallyDetectedCard(source: URL) throws {
        guard let record = queueTemplateRecord else {
            throw FileOperationError.unsafeOperation("A one-time queue must be running to add the card.")
        }
        addQueueSessionRecord(record.id)
        if let volumeID = record.source.volumeID { queueSessionSourceVolumeIDs.insert(volumeID) }
        try enqueue(
            source: source, destinations: record.destinations.map(\.url),
            verificationMode: record.verificationMode,
            cameraSettings: record.cameraSettings.reviewingAppleDoubles(on: source),
            generateASCMHL: record.generateASCMHL,
            reportSettings: record.reportSettings
        )
        persistQueueSession()
        startQueue()
    }

    func startQueue() { startQueue(only: nil) }

    /// Goes on with a card that was just added or edited. While retries run on
    /// their own, an added card joins them and the other cards keep waiting.
    private func goOnWithQueue(_ id: UUID, joinsRetries: Bool, wasWaiting: Bool = false) {
        guard !retriesRunAlone.isEmpty, queueIsRunning || joinsRetries else { return startQueue() }
        guard !wasWaiting || retriesRunAlone.contains(id) else { return }
        startQueue(only: id)
    }

    private var waitingRetryRunAlone: UUID? {
        waitingTransferOrder.first(where: retriesRunAlone.contains)
    }

    var canResumeQueue: Bool { queueSessionStarted || waitingRetryRunAlone != nil }

    /// Nobody started the other cards when only a retry was asked for.
    func resumeQueue() { startQueue(only: queueSessionStarted ? nil : waitingRetryRunAlone) }

    private func startQueue(only id: UUID?) {
        if let id {
            // Earlier retries that still run or wait stay in this run. Kept
            // also when the start is refused below, so Resume finds them.
            if !queueIsRunning && !isProcessingQueue { retriesRunAlone.formIntersection(waitingTransferOrder) }
            retriesRunAlone.insert(id)
        }
        guard !inspectingBackup else { queueMessage = Self.backupCheckBlocksQueue; return }
        guard pendingStart == nil else {
            queueMessage = "Wait for transfer setup to finish before starting the queue."
            return
        }
        if let invocationID = queueInvocationID, cancelledQueueInvocationID == invocationID {
            queueMessage = "Wait for the queue to stop, then try again."
            return
        }
        guard !(isOperationInProgress && currentMode == .compareFolders) else {
            queueIsRunning = false
            queueMessage = "Finish or cancel the folder comparison, then choose Resume Queue."
            return
        }
        guard !hasUnresolvedQueueRecords else {
            queueIsRunning = false
            return
        }
        if queueSessionEnded && !hasWaitingQueueSessionRecord {
            clearQueueSessionState()
        }
        let allWaiting = transferJournal.records.filter { $0.state == .queued && $0.projectID == nil }
        // Legacy/test callers can explicitly run a journal assembled before
        // the coordinator exists. Once a session has membership, never pull
        // unrelated old History records into it.
        if queueSessionRecordIDs.isEmpty {
            for id in allWaiting.reversed().map(\.id) { addQueueSessionRecord(id) }
        }
        let waiting = allWaiting.filter { queueSessionRecordIDs.contains($0.id) }
        guard !waiting.isEmpty else { return }
        if let paused = queuePausedRecordID, reviewedQueueAttentionIDs.contains(paused) {
            queuePausedRecordID = nil
        }
        queueFinishNotificationWasPosted = false
        queueSessionEnded = false
        queueStopWasRequested = false
        queueMessage = nil
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        returningCardCheck.stop()
        #endif
        retryRunEnded = false
        if id == nil {
            retriesRunAlone = []
            queueSessionStarted = true
        }
        queueIsRunning = true
        persistQueueSession()
        Task { await processNextQueuedTransfer() }
    }

    func stopQueueAfterCurrentTransfer() {
        queueStopWasRequested = true
        queueIsRunning = false
    }

    func skipPausedCardAndContinue(_ expectedID: UUID) {
        guard queuePausedRecordID == expectedID,
              let record = transferJournal.records.first(where: { $0.id == expectedID }),
              QueueCommandPolicy.needsReview(record, in: transferJournal.records) else { return }
        skippedQueueAttentionIDs.insert(expectedID)
        queuePausedRecordID = nil
        queueMessage = nil
        if transferJournal.records.contains(where: {
            queueSessionRecordIDs.contains($0.id) && $0.state == .queued && $0.projectID == nil
        }) {
            persistQueueSession()
            startQueue()
        } else {
            endQueueSession()
        }
    }

    private func requireUnreservedCard(_ id: UUID) throws {
        guard id != reservedQueueRecordID else {
            throw FileOperationError.unsafeOperation("BitMatch is already preparing this card. You can still change the cards after it.")
        }
    }

    func removeQueuedTransfer(_ id: UUID) throws {
        try requireUnreservedCard(id)
        if editingSetupTransferID == id { cancelSetupTransferEdit() }
        let repeated = transferJournal.records.first { $0.id == id }?.retryOf
        try transferJournal.removeQueued(id: id)
        queueSessionRecordIDs.remove(id)
        putBackAttempt(repeated, before: id)
        queueSessionRecordOrder.removeAll { $0 == id }
        persistQueueSession()
    }

    /// A retry took the place of the attempt it repeats. Without it, that
    /// attempt is the last word on the card and must be in the queue again.
    /// The person chose this, so it does not hold up the other cards.
    private func putBackAttempt(_ repeated: UUID?, before id: UUID) {
        guard let repeated, !queueSessionRecordIDs.contains(repeated),
              transferJournal.records.contains(where: { $0.id == repeated }),
              let index = queueSessionRecordOrder.firstIndex(of: id) else { return }
        queueSessionRecordOrder.insert(repeated, at: index)
        queueSessionRecordIDs.insert(repeated)
        reviewedQueueAttentionIDs.insert(repeated)
    }

    /// An edit that chose another card is no retry any more.
    private func putBackAttemptAfterEdit(_ repeated: UUID?, of id: UUID) {
        guard repeated != nil, transferJournal.records.first(where: { $0.id == id })?.retryOf == nil else { return }
        putBackAttempt(repeated, before: id)
        persistQueueSession()
    }

    /// Removes terminal cards from the visible session only. Their journal
    /// records—and therefore History and reports—remain untouched.
    func clearFinishedQueueRows() {
        // Clearing the displayed result also clears its grouped attempts
        // from the session. Otherwise the previous failure reappears and
        // can block the next queued card on relaunch.
        let finishedIDs = Set(queuePresentation.rows.filter(\.isFinished).flatMap { [$0.id] + $0.earlierAttemptIDs })
        guard !finishedIDs.isEmpty else { return }
        removeQueueSessionRows(finishedIDs)
    }

#if DEBUG
    /// Screenshot scenarios only (DEBUG demo seeder): drops the previous
    /// session's queue rows — finished, waiting, or paused — so a flagged
    /// demo launch counts from "1 of 3" instead of accumulating stale rows.
    /// Journal History records are untouched, matching `removeFinishedQueueRow`.
    func resetQueueSessionForDemo() {
        removeQueueSessionRows(queueSessionRecordIDs)
    }
#endif

    /// Screenshot seam (`-BitMatchDemoSlow`): throttling hooks for one of the
    /// demo seeder's own records, nil for every other run. The non-nil value
    /// is constructed in DEBUG-only code, so Release always returns nil here.
    func demoFanOutHooks(for recordID: UUID?) -> DestinationWriter.FanOutHooks? {
#if DEBUG
        guard let recordID,
              demoSlowRecordIDs.contains(recordID),
              DemoQueueSeeder.isSlowRequested else { return nil }
        return DemoQueueSeeder.slowCopyHooks
#else
        return nil
#endif
    }

    /// Removes one terminal row from this session list while leaving its
    /// journal record, report, copied files, and History entry untouched.
    func removeFinishedQueueRow(_ id: UUID) throws {
        guard queueSessionRecordIDs.contains(id),
              let row = queuePresentation.rows.first(where: { $0.id == id && $0.isFinished }) else {
            throw FileOperationError.unsafeOperation("Only finished transfers can be removed from this list.")
        }
        removeQueueSessionRows(Set([id] + row.earlierAttemptIDs))
    }

    private func removeQueueSessionRows(_ ids: Set<UUID>) {
        for id in ids {
            transferJournal.retireCheck(id)
            receiptNotices[id] = nil
        }
        // Nothing checks these cards any more, so nothing could take back
        // a "safe to erase" notice later. A warning stays.
        transferNotifier.withdrawSafeNotices(for: ids)
        queueSessionRecordIDs.subtract(ids)
        queueSessionRecordOrder.removeAll { ids.contains($0) }
        reviewedQueueAttentionIDs.subtract(ids)
        skippedQueueAttentionIDs.subtract(ids)
        ejectedQueueSourceIDs.subtract(ids)
        ejectingQueueSourceIDs.subtract(ids)
        removedQueueSourceIDs.subtract(ids)
        #if os(macOS)
        for id in ids { paraShootNotices[id] = nil }
        #endif
        if let paused = queuePausedRecordID, ids.contains(paused) {
            queuePausedRecordID = nil
            queueMessage = nil
        }
        if let reviewed = reviewedQueueRecordID, ids.contains(reviewed) {
            reviewedQueueRecordID = nil
        }
        if queueSessionRecordIDs.isEmpty {
            clearQueueSessionState()
        } else {
            queueSessionEnded = false
            persistQueueSession()
        }
    }

    /// Removes the card pausing this queue, whatever its journal state,
    /// without deleting its History record. Unlike Skip and Continue, this does not
    /// start waiting cards automatically.
    func removePausedCardFromQueue(_ expectedID: UUID) throws {
        guard queuePausedRecordID == expectedID,
              transferJournal.records.contains(where: { $0.id == expectedID }) else {
            throw FileOperationError.unsafeOperation("Only the card pausing this queue can be removed.")
        }
        let earlier = queuePresentation.rows.first { $0.id == expectedID }?.earlierAttemptIDs ?? []
        queueIsRunning = false
        reviewedQueueRecordID = nil
        if activeJournalRecordID == expectedID {
            let removed = transferJournal.records.first { $0.id == expectedID }?.source.url
            resetForNewOperation()
            // Setup can already hold the next card.
            if sourceURL?.standardizedFileURL == removed?.standardizedFileURL { sourceURL = nil }
        }
        removeQueueSessionRows(Set([expectedID] + earlier))
    }

    func moveQueuedTransferToTop(_ id: UUID) throws {
        if queueSessionRecordOrder.contains(id) {
            try moveQueuedTransfer(id: id, to: 0)
        } else {
            // Legacy queued History rows may predate durable session
            // membership. Preserve their existing journal-only action.
            try transferJournal.moveQueuedToTop(id: id)
        }
    }

    /// Moves one waiting card to a final index among the waiting rows. Active
    /// and finished records never enter `waitingIDs`, so they cannot move.
    func moveQueuedTransfer(id: UUID, to destinationIndex: Int) throws {
        var waitingIDs = waitingTransferOrder
        guard let sourceIndex = waitingIDs.firstIndex(of: id),
              waitingIDs.indices.contains(destinationIndex) else {
            throw FileOperationError.unsafeOperation("Only waiting cards can be reordered.")
        }
        guard sourceIndex != destinationIndex else { return }
        waitingIDs.remove(at: sourceIndex)
        waitingIDs.insert(id, at: destinationIndex)
        try reorderWaitingTransfers(waitingIDs)
    }

    private var waitingTransferOrder: [UUID] {
        let queued = Set(transferJournal.records.lazy.filter { $0.state == .queued }.map(\.id))
        return queueSessionRecordOrder.filter(queued.contains)
    }

    /// A Remote drag supplies a whole permutation. Never save a succession of
    /// individual moves that could leave the queue in an intermediate order.
    func reorderWaitingTransfers(_ order: [UUID]) throws {
        let previous = waitingTransferOrder
        let waiting = Set(previous)
        guard order.count == previous.count, Set(order) == waiting else {
            throw FileOperationError.unsafeOperation("The waiting cards changed. Review the queue and try again.")
        }
        guard order != previous else { return }
        if let reservedQueueRecordID, waiting.contains(reservedQueueRecordID),
           order.first != reservedQueueRecordID {
            throw FileOperationError.unsafeOperation("The first card is already being prepared. Move cards after it instead.")
        }
        try transferJournal.reorderQueued(idsInRunOrder: order)
        let originalSession = queueSessionRecordOrder
        var replacements = order.makeIterator()
        queueSessionRecordOrder = originalSession.map { id in
            waiting.contains(id) ? (replacements.next() ?? id) : id
        }
        do {
            try writeQueueSession()
        } catch {
            // The saved session is authoritative on relaunch. Keep this run
            // consistent with it even if the second file cannot be written.
            queueSessionRecordOrder = originalSession
            do {
                try transferJournal.reorderQueued(idsInRunOrder: previous)
            } catch {
                let message = "The queue kept its previous order, but History could not be restored. Check available space and review the queue."
                queueMessage = message
                throw FileOperationError.unsafeOperation(message)
            }
            throw FileOperationError.unsafeOperation(
                "Could not save the new order. The queue kept its previous order. \(error.localizedDescription)")
        }
    }

    func reviewQueuedTransfer(_ id: UUID) {
        guard !isOperationInProgress,
              let record = transferJournal.records.first(where: { $0.id == id }),
              let state = TransferOutcomePresentation.settledLiveState(for: record) else { return }
        cancelSetupTransferEdit()
        reviewedQueueAttentionIDs.insert(id)
        standaloneAttentionRecordIDsSinceLaunch.remove(id)
        if queueSessionRecordIDs.contains(id) { persistQueueSession() }
        reviewedQueueRecordID = id
        activeJournalRecordID = id
        if reviewedSelectionSnapshot == nil {
            reviewedSelectionSnapshot = ReviewedSelectionSnapshot(
                destinations: destinationURLs,
                verificationMode: verificationMode
            )
        }
        isReplayingQueuedTransfer = true
        isLoadingRecordChoices = true
        defer {
            isReplayingQueuedTransfer = false
            isLoadingRecordChoices = false
        }
        isLoadingSavedSource = true
        sourceURL = record.source.url
        isLoadingSavedSource = false
        destinationURLs = record.resultDestinationURLs
        verificationMode = record.verificationMode
        results = record.results
        operationState = state
    }

    /// Marks an inline row as reviewed without replacing the always-on
    /// composer with an old transfer's selection.
    func markQueueTransferReviewed(_ id: UUID) {
        guard queueSessionRecordIDs.contains(id) else { return }
        reviewedQueueAttentionIDs.insert(id)
        standaloneAttentionRecordIDsSinceLaunch.remove(id)
        persistQueueSession()
    }

    var queuePresentation: QueueSessionPresentation {
        return transferJournal.queuePresentation(
            sessionIDs: queueSessionRecordIDs,
            sessionRecordIDsInOrder: queueSessionRecordOrder,
            progress: progress,
            mountedSourceIDs: sourceAvailability.availableIDs.subtracting(transferJournal.busySourceIDs),
            ejectedSourceIDs: ejectedQueueSourceIDs,
            ejectingSourceIDs: ejectingQueueSourceIDs,
            removedSourceIDs: removedQueueSourceIDs,
            pausedRecordID: queuePausedRecordID,
            returnedCardIDs: returnedCards.availableIDs,
            requireLiveChecks: true
        )
    }

    var hasUnresolvedQueueRecords: Bool {
        // A problem the person has opened is no longer holding the queue:
        // the bar says "Review, skip, or remove", and review must count.
        guard let pausedID = queuePausedRecordID,
              !skippedQueueAttentionIDs.contains(pausedID),
              !reviewedQueueAttentionIDs.contains(pausedID) else { return false }
        return transferJournal.records.contains {
            $0.id == pausedID && QueueCommandPolicy.needsReview($0, in: transferJournal.records)
        }
    }

    private var hasWaitingQueueSessionRecord: Bool {
        transferJournal.records.contains {
            queueSessionRecordIDs.contains($0.id) && $0.state == .queued && $0.projectID == nil
        }
    }

    var queueRunCommandEnabled: Bool {
        QueueCommandPolicy.canRunQueue(
            isPausedOnProblem: hasUnresolvedQueueRecords,
            waitingCount: queuePresentation.rows.filter { $0.safetyState == .waiting }.count
        )
    }

    var currentTransferBelongsToQueueSession: Bool {
        activeJournalRecordID.map(queueSessionRecordIDs.contains) == true
            && (isReplayingQueuedTransfer || queueIsRunning || queueSessionRecordIDs.count >= 2)
    }

    #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
    /// A local project action only. Neither History nor Remote may enqueue a
    /// project card directly, and opening setup never starts a transfer.
    func projectRetryCandidate(jobID: UUID, cardID: UUID) -> LocalTransferRecord? {
        guard transferJournal.historyAvailable, transferJournal.persistenceError == nil,
              !transferJournal.repairingHistory, photographerJobViewModel.dashboardJob?.id == jobID,
              let state = photographerJobViewModel.projectCardState(jobID: jobID, cardID: cardID),
              state == .issues || state == .cancelled || state == .notStarted,
              let record = transferJournal.records.first(where: { $0.projectID == jobID && $0.projectCardID == cardID }),
              record.projectRetry(in: transferJournal.records) != nil else { return nil }
        return record
    }

    var canReviewProjectRetry: Bool {
        usesProjectWorkflow && projectRetryIsIdle()
    }

    @discardableResult
    func reviewProjectRetry(_ displayed: LocalTransferRecord) -> Bool {
        guard canReviewProjectRetry, let job = displayed.projectID, let card = displayed.projectCardID,
              let current = projectRetryCandidate(jobID: job, cardID: card),
              current.id == displayed.id, current.revision == displayed.revision else {
            queueMessage = "This project or transfer changed. Review the card in Project media again."
            return false
        }
        retryTransfer(current.id)
        return photographerJobViewModel.pendingProjectRetry?.id == current.id && queueMessage == nil
    }
    #endif

    private func projectRetryIsIdle(except requestID: UUID? = nil) -> Bool {
        !isOperationInProgress && !inspectingBackup && !queueIsRunning && !isProcessingQueue
            && activeStartID == nil && pendingStart == nil && pendingRetryIDs.allSatisfy { $0 == requestID }
            && editingSetupTransferID == nil && !isPreparingSelection
            && !photographerJobViewModel.isPreparing && !photographerJobViewModel.hasPreparedIngestAwaitingStart
            && currentMode == .copyAndVerify
    }

    func retryTransfer(_ id: UUID, generateASCMHL: Bool? = nil) {
        guard !inspectingBackup else { return }
        do {
            if let record = transferJournal.records.first(where: { $0.id == id }),
               let projectID = record.projectID,
               let projectCardID = record.projectCardID {
                guard projectRetryIsIdle(except: id) else {
                    queueMessage = "Finish or cancel the current setup or transfer before retrying this project card."
                    return
                }
                guard let retry = record.projectRetry(in: transferJournal.records) else {
                    throw PhotographerJobViewModelError.staleRetry
                }
                try photographerJobViewModel.prepareProjectCardForRetry(
                    jobID: projectID, cardID: projectCardID, retry: retry
                )
                usesProjectWorkflow = true
                restoreChoicesAfterProjectRetry()
                let own = shownChoices
                isReplayingQueuedTransfer = true
                isLoadingRecordChoices = true
                defer {
                    isReplayingQueuedTransfer = false
                    isLoadingRecordChoices = false
                }
                isLoadingSavedSource = true
                sourceURL = record.source.url
                isLoadingSavedSource = false
                destinationURLs = record.destinations.map(\.url)
                verificationMode = record.verificationMode
                cameraLabels.clearDetectionPreservingSettings()
                cameraLabelSettings = record.cameraSettings
                cameraLabels.restoreAutomaticLabel(record.cameraSettings.labelIsAutomatic == true)
                reportSettings = record.reportSettings
                self.generateASCMHL = generateASCMHL ?? record.generateASCMHL
                choicesBeforeProjectRetry = (own: own, loaded: shownChoices)
                reviewedQueueRecordID = nil
                queueMessage = nil
                return
            }
            standaloneAttentionRecordIDsSinceLaunch.remove(id)
            let retryID = try transferJournal.requeue(id: id, generateASCMHL: generateASCMHL)
            runRetry(retryID, of: id)
        } catch { queueMessage = error.localizedDescription }
    }

    /// Retrying a card of a queue that was started goes on with that queue. A
    /// retry from History, or beside cards nobody started, runs on its own.
    private func runRetry(_ retryID: UUID, of id: UUID) {
        let isOnItsOwn = queueIsRunning
            ? !retriesRunAlone.isEmpty
            : !queueSessionStarted || !queueSessionRecordIDs.contains(id) || retriesRunAlone.contains(id)
        let runsAlone = isOnItsOwn && hasWaitingQueueSessionRecord
        queueSessionRecordIDs.remove(id)
        queueSessionRecordIDs.insert(retryID)
        if let index = queueSessionRecordOrder.firstIndex(of: id) {
            queueSessionRecordOrder[index] = retryID
        } else if runsAlone, let next = waitingTransferOrder.first(where: { !retriesRunAlone.contains($0) }),
                  let index = queueSessionRecordOrder.firstIndex(of: next) {
            queueSessionRecordOrder.insert(retryID, at: index)
        } else {
            queueSessionRecordOrder.append(retryID)
        }
        skippedQueueAttentionIDs.remove(id)
        if queuePausedRecordID == id { queuePausedRecordID = nil }
        reviewedQueueRecordID = nil
        queueMessage = nil
        persistQueueSession()
        startQueue(only: runsAlone ? retryID : nil)
    }

    /// Indexes into `[source] + destinations` whose access expired. Empty means
    /// every location still resolves; unknown records report no stale locations.
    func reauthorizationStatus(id: UUID) -> [Int] {
        (try? transferJournal.staleResourceIndexes(id: id)) ?? []
    }

    /// Reconnects one expired location to the identical original folder.
    /// Throws when the pick is anything else, so another drive is never
    /// silently substituted. Earlier attempts and their evidence are kept.
    func reauthorizeTransfer(_ id: UUID, resourceIndex: Int, url: URL) throws {
        try transferJournal.reauthorize(id: id, resourceIndex: resourceIndex, newURL: url)
    }

    func reauthorizationStatusPrepared(id: UUID) async throws -> [Int] {
        try await transferJournal.staleResourceIndexes(id: id, using: driveAccessWorker,
                                                       jobKey: driveJobNamespace + ".reconnect.\(id)")
    }

    func reauthorizeTransferPrepared(_ id: UUID, resourceIndex: Int, url: URL) async throws {
        try await transferJournal.reauthorize(id: id, resourceIndex: resourceIndex, newURL: url,
            using: driveAccessWorker, jobKey: driveJobNamespace + ".reauthorize.\(id)")
    }

    private var pendingRetryIDs = Set<UUID>()
    /// Only an admitted retry has a new attempt ID. A refusal, cancellation
    /// or project setup must leave the caller on the current screen.
    @discardableResult
    func retryTransferPrepared(_ id: UUID, generateASCMHL: Bool? = nil) async -> UUID? {
        await retryTransferPrepared(id, generateASCMHL: generateASCMHL, reviewedRevision: nil)
    }

    /// Only the original-folder review can approve retrying a known conflict.
    /// A queued UI task may start after that record has changed.
    func retryTransferPrepared(_ id: UUID, generateASCMHL: Bool? = nil, reviewedRevision: UInt64?,
                               recoverInNewFolders: Bool = false) async -> UUID? {
        retryRefusal = nil
        if inspectingBackup { refuseRetry(Self.backupCheckBlocksQueue); return nil }
        guard pendingRetryIDs.insert(id).inserted else { return nil }
        defer { pendingRetryIDs.remove(id) }
        let history = transferJournal.records
        guard let record = history.first(where: { $0.id == id }),
              reviewedRevision == nil || reviewedRevision == (record.revision ?? 0) else {
            refuseRetry("This transfer changed. Check the folders again.")
            return nil
        }
        // Project retry prepares an in-memory card setup, then Start performs
        // its ordinary worker preflight. It does not enqueue a new attempt yet.
        if record.projectID != nil {
            let before = queueMessage
            retryTransfer(id, generateASCMHL: generateASCMHL)
            if let refusal = queueMessage, refusal != before { retryRefusal = (refusal, before) }
            return nil
        }
        if TransferLibraryPresentation.hasActiveRetry(id, in: history) {
            refuseRetry("A retry is already in the queue.")
            return nil
        }
        if reviewedRevision == nil, let conflict = TransferLibraryPresentation.actions(for: record).folderConflict {
            refuseRetry(conflict)
            return nil
        }
        do {
            // While it was failed, this card could be chosen as a backup.
            let inUse = cardsInUse()
            let card = record.source
            let refusal = try await driveAccessWorker.perform(
                mountKey: DriveAccessWorker.mountKey(for: card.url), jobKey: driveJobNamespace + ".retry-policy.\(id)"
            ) { () -> String? in
                // Without the card, `requeue` says so itself.
                guard let access = try? card.beginReadAccess() else { return nil }
                defer { access.release() }
                return inUse.sourceRefusal(access.url)
            }
            if let refusal {
                refuseRetry(refusal)
                return nil
            }
            let retryID = try await transferJournal.requeue(id: id, recoverInNewFolders: recoverInNewFolders, generateASCMHL: generateASCMHL,
                reviewedRevision: reviewedRevision, using: driveAccessWorker, jobKey: driveJobNamespace + ".retry.\(id)")
            standaloneAttentionRecordIDsSinceLaunch.remove(id)
            runRetry(retryID, of: id)
            return retryID
        } catch is CancellationError {
            // Nothing was admitted; a later durable save reports its actual
            // outcome through LocalTransferJournal's mutation wrapper.
        } catch { refuseRetry(error.localizedDescription) }
        return nil
    }

    private func processNextQueuedTransfer() async {
        guard queueIsRunning, !isProcessingQueue, !isOperationInProgress, activeStartID == nil else { return }
        let recordsByID = Dictionary(uniqueKeysWithValues: transferJournal.records.map { ($0.id, $0) })
        guard let record = queueSessionRecordOrder.lazy.compactMap({ recordsByID[$0] }).first(where: {
            $0.state == .queued && $0.projectID == nil
                && (retriesRunAlone.isEmpty || retriesRunAlone.contains($0.id))
        }) else {
            if !retriesRunAlone.isEmpty && hasWaitingQueueSessionRecord {
                retryRunEnded = true
                queueIsRunning = false
            } else {
                endQueueSession()
            }
            return
        }
        #if os(iOS)
        guard IOSBackgroundTaskService.queueCanStartNextCard(in: UIApplication.shared.applicationState) else {
            queueIsRunning = false
            queueMessage = "Queue paused. Choose Resume Queue to continue."
            backgroundTaskService.endForPausedQueue()
            transferNotifier.post(.queuePausedInBackground)
            return
        }
        #endif
        guard record.id != editingSetupTransferID else {
            stopQueueBeforeNextCard(Self.editBlocksQueue)
            return
        }
        guard !photographerJobViewModel.hasPreparedIngestAwaitingStart else {
            stopQueueBeforeNextCard("Finish or clear the prepared project card before running the queue.")
            return
        }
        let invocationID = UUID()
        queueInvocationID = invocationID
        reservedQueueRecordID = record.id
        // After a result that could not be saved, the same record runs again.
        // Its new result needs its own notice.
        noticedRecordIDs.remove(record.id)
        isProcessingQueue = true
        defer {
            // The inner access lease is released before this outer defer.
            if queueInvocationID == invocationID {
                queuedSourceScanTask = nil
                queueInvocationID = nil
                reservedQueueRecordID = nil
                if cancelledQueueInvocationID == invocationID { cancelledQueueInvocationID = nil }
            }
            isProcessingQueue = false
            isReplayingQueuedTransfer = false
            if queueIsRunning { Task { await self.processNextQueuedTransfer() } }
        }
        do {
            let stale = try await withQueueDriveSlot(invocationID) {
                try await transferJournal.staleResourceIndexes(
                    id: record.id, using: driveAccessWorker, jobKey: driveJobNamespace + ".replay-stale.\(invocationID)"
                )
            }
            try requireCurrentQueuePreparation(invocationID)
            if stale.contains(0) {
                let message = "\(record.title) is not connected"
                try transferJournal.fail(id: record.id, summary: message, reason: .sourceNotConnected)
                handleAttemptTerminal(recordID: record.id)
                return
            }
            let access: LocalTransferAccess
            do {
                access = try await withQueueDriveSlot(invocationID) {
                    try await transferJournal.prepareToRun(
                        id: record.id, using: driveAccessWorker, jobKey: driveJobNamespace + ".replay.\(invocationID)"
                    )
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as DriveAccessWorker.WorkerError {
                throw error
            } catch where !stale.isEmpty {
                // Look again: the card may have gone since the first look,
                // and the error alone does not say which drive is missing.
                let missing = try? await withQueueDriveSlot(invocationID) {
                    try await transferJournal.staleResourceIndexes(
                        id: record.id, using: driveAccessWorker, jobKey: driveJobNamespace + ".replay-stale.\(invocationID)"
                    )
                }
                try requireCurrentQueuePreparation(invocationID)
                guard let reason = Self.missingDriveReason(missing) else { throw error }
                throw Self.queuePreparationError(error.localizedDescription, reason: reason, underlying: error)
            }
            defer { access.release() }
            try requireCurrentQueuePreparation(invocationID)
            isReplayingQueuedTransfer = true
            // Queued backups were the user's picks; the rule still applies,
            // since a record can predate it.
            let destinationURLs = access.destinationURLs
            let queuedSource = access.sourceURL
            let inUse = cardsInUse(except: record.id)
            let sourceWaits = try await withQueueDriveSlot(invocationID) {
                try await driveAccessWorker.perform(mountKeys: Set(([queuedSource] + destinationURLs).map { DriveAccessWorker.mountKey(for: $0) }),
                                                    jobKey: driveJobNamespace + ".replay-policy.\(invocationID)") { () -> Bool in
                    for destination in destinationURLs {
                        try Task.checkCancellation()
                        if let refusal = BackupTargetPolicy.refusal(for: destination, origin: .userChoice, source: queuedSource)
                            ?? inUse.backupRefusal(destination) {
                            // Tagged at the source so the failure handler below
                            // never has to guess which step refused.
                            throw Self.queuePreparationError(refusal, reason: .backupRefused)
                        }
                    }
                    try Task.checkCancellation()
                    return inUse.sourceRefusal(queuedSource) != nil
                }
            }
            try requireCurrentQueuePreparation(invocationID)
            // Moved ahead of a card that still has to be copied onto it. Its
            // backup would lack that card. Nothing failed, so it keeps waiting.
            if sourceWaits {
                stopQueueBeforeNextCard("\(record.title) is on a backup drive that other waiting cards still need. Move those cards up, then choose Resume Queue.")
                return
            }
            currentMode = .copyAndVerify
            photographerReportFinalizer = nil
            activeProjectCardID = nil
            projectRunCameraSettings = nil
            let queuedSourceURL = access.sourceURL
            let scanWorker = queuedSourceScanWorker
            let scanKey = driveJobNamespace + ".source-scan.\(invocationID)"
            let sourceManifest: [FileEntry]
            do {
                sourceManifest = try await withQueueDriveSlot(invocationID) {
                    let sourceScan = Task {
                        try await scanWorker.performCancellable(
                            mountKeys: [DriveAccessWorker.mountKey(for: queuedSourceURL)], jobKey: scanKey
                        ) { check in
                            // Keep access for as long as the enumeration actually
                            // runs; the caller's lease can end before it returns.
                            let scoped = queuedSourceURL.startAccessingSecurityScopedResource()
                            defer { if scoped { queuedSourceURL.stopAccessingSecurityScopedResource() } }
                            return try CardSource.enumerateRegularFiles(base: queuedSourceURL, checkCancellation: check)
                        }
                    }
                    queuedSourceScanTask = sourceScan
                    return try await sourceScan.value
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch DriveAccessWorker.WorkerError.busy {
                throw DriveAccessWorker.WorkerError.busy
            } catch let error as HDEVolumeError {
                // The wrong view of the card, not a card that failed to read.
                throw error
            } catch {
                // The card could not be enumerated: a source read failure the
                // record must remember, so a later verified retry still warns.
                throw Self.queuePreparationError(error.localizedDescription, reason: .sourceReadFailed, underlying: error)
            }
            try requireCurrentQueuePreparation(invocationID)
            queuedSourceScanTask = nil
            // An empty queued card fails its own record and stops the queue
            // (caught below); returning quietly from executeOperation left
            // the queue running with nothing to run.
            guard !sourceManifest.isEmpty else {
                throw FileOperationError.unsafeOperation("Source folder is empty. Choose a source that contains files.")
            }
            let sourceBytes = try sourceManifest.reduce(Int64(0)) { try TransferByteCount.adding($1.size, to: $0) }
            let destinationNames = access.destinationURLs.map { DestinationIdentityPresentation.title(for: $0) }
            let independence = try await withQueueDriveSlot(invocationID) {
                try await resolveDestinationIndependenceUnlessBusy(
                    destinations: access.destinationURLs,
                    names: destinationNames,
                    provider: physicalDiskIdentityProvider
                )
            }
            try requireCurrentQueuePreparation(invocationID)
            let context = TransferRunContext(
                sourceURL: access.sourceURL,
                destinationURLs: access.destinationURLs,
                verificationMode: record.verificationMode,
                cameraLabelSettings: record.cameraSettings,
                reportSettings: record.reportSettings,
                generateASCMHL: record.generateASCMHL,
                projectID: record.projectID,
                projectCardID: nil,
                journalRecordID: record.id,
                estimatedFiles: sourceManifest.count,
                estimatedBytes: sourceBytes,
                plannedTotalBytes: TransferByteCount.planned(sourceBytes: sourceBytes, destinations: access.destinationURLs.count),
                sourceIsKnownEmpty: sourceManifest.isEmpty,
                independentDestinationCount: independence.independentCopyCount,
                photographerReportFinalizer: nil
            )
            await executeOperation(context, queuedInvocationID: invocationID)
        } catch DriveAccessWorker.WorkerError.busy {
            guard queueIsRunning, cancelledQueueInvocationID != invocationID else { return }
            stopQueueBeforeNextCard(Self.busyQueueMessage)
        } catch is CancellationError where cancelledQueueInvocationID == invocationID {
            // No engine attempt was admitted. Keep its record and bookmarks
            // queued; an intentional stop is not a failed transfer.
        } catch {
            queueIsRunning = false
            queueMessage = error.localizedDescription
            // Only a failure that tagged itself is classified. Anything else
            // (an empty card, an unexpected error) stays unexplained, and a
            // later retry cannot call the card safe on its own.
            let reason = ((error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String)
                .flatMap(ResultFailureReason.init(rawValue:))
            do {
                try transferJournal.fail(id: record.id, summary: error.localizedDescription, reason: reason)
                handleAttemptTerminal(recordID: record.id)
            } catch {
                reportUnsavedResult(
                    recordID: record.id, belongsToQueueSession: true,
                    message: "Queue stopped: \(error.localizedDescription)"
                )
            }
        }
    }


    /// The next card did not start and nobody stopped the queue. The cards
    /// may be left alone for hours, so say it as loudly as a failed card.
    private func stopQueueBeforeNextCard(_ message: String) {
        queueIsRunning = false
        queueMessage = message
        transferNotifier.post(.queueStopped(message))
        transferSignals.send(.attention)
    }

    /// Retry only the step refused admission. Restarting the whole preflight
    /// can starve a single-slot worker as its last operation releases its slot.
    private func withQueueDriveSlot<Value>(_ invocationID: UUID,
                                           _ work: @MainActor () async throws -> Value) async throws -> Value {
        let waiting = "Waiting for drive checks…"
        var delayed = false
        defer { if delayed && queueMessage == waiting { queueMessage = nil } }
        for attempt in 0...12 {
            try requireCurrentQueuePreparation(invocationID)
            do { return try await work() }
            catch DriveAccessWorker.WorkerError.busy {
                guard attempt < 12, queueIsRunning else { throw DriveAccessWorker.WorkerError.busy }
                delayed = true
                queueMessage = waiting
                try await Task.sleep(for: .milliseconds(min(500, 50 << attempt)))
            }
        }
        throw DriveAccessWorker.WorkerError.busy
    }

    static let busyStartSummary = "Drive checks were busy, so nothing was copied. Start it again."
    private static let busyQueueMessage = "Drive checks are busy. The card is still queued. Choose Resume Queue to try again."

    /// The same wait for a transfer started directly, until it is cancelled.
    private func withStartDriveSlot<Value>(_ startID: UUID,
                                           _ work: @MainActor () async throws -> Value) async throws -> Value {
        for attempt in 0..<12 {
            do { return try await work() }
            catch DriveAccessWorker.WorkerError.busy {
                try await Task.sleep(for: .milliseconds(min(500, 50 << attempt)))
                guard activeStartID == startID, !startCancellationRequested else { throw CancellationError() }
            }
        }
        return try await work()
    }

    private func requireCurrentQueuePreparation(_ invocationID: UUID) throws {
        guard queueInvocationID == invocationID, cancelledQueueInvocationID != invocationID else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    private func cancelPendingQueueWork() {
        guard let invocationID = queueInvocationID else { return }
        cancelledQueueInvocationID = invocationID
        queuedSourceScanTask?.cancel()
        for phase in ["replay-stale", "replay", "replay-policy"] {
            driveAccessWorker.cancel(jobKey: driveJobNamespace + ".\(phase).\(invocationID)")
        }
    }

    /// What History and the result say about a stopped transfer. The origin
    /// itself is already in the diagnostics log.
    nonisolated static func cancellationSummary(_ origin: TransferCancelOrigin) -> String {
        switch origin {
        case .user, .menu: "You cancelled this transfer."
        case .appQuit, .windowClose: "Stopped because BitMatch was closed."
        case .remote: "Cancelled from a paired device."
        }
    }

    /// The classification an error carried, if the code that threw it knew.
    nonisolated static func taggedFailureReason(of error: Error) -> ResultFailureReason? {
        // Reports are written after every file was checked. One that cannot be
        // settled is a problem of the backup that holds it, not of the card.
        if let report = error as? ReportExportError, !report.pendingWithdrawalPaths.isEmpty { return .destinationUnavailable }
        return ((error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String).flatMap(ResultFailureReason.init(rawValue:))
    }

    /// The folder check before copying refuses only backup locations. An
    /// error of another kind stays unexplained.
    nonisolated static func refusedBackupReason(_ error: Error) -> ResultFailureReason? {
        if case FileOperationError.unsafeOperation = error { return .backupRefused }
        return nil
    }

    /// Which drive kept a queued transfer from starting, from indexes into
    /// `[source] + destinations`. Nil when the look failed or found nothing
    /// missing: the attempt then stays unexplained.
    nonisolated static func missingDriveReason(_ missing: [Int]?) -> ResultFailureReason? {
        guard let missing, !missing.isEmpty else { return nil }
        return missing.contains(0) ? .sourceNotConnected : .destinationUnavailable
    }

    /// A queue-preparation failure that carries its classification.
    nonisolated private static func queuePreparationError(_ message: String, reason: ResultFailureReason, underlying: Error? = nil) -> NSError {
        var info: [String: Any] = [NSLocalizedDescriptionKey: message, ResultFailureReason.userInfoKey: reason.rawValue]
        if let underlying { info[NSUnderlyingErrorKey] = underlying as NSError }
        return NSError(domain: "SharedAppCoordinator.queuePreparation", code: 1, userInfo: info)
    }

    func startOperation(
        preResolvedIndependence: BackupIndependenceAssessment? = nil,
        onJournalStart: ((UUID) -> Void)? = nil
    ) async {
        guard let preparation = beginStartPreparation() else { return }
        defer { endStartPreparation(preparation) }
        await prepareAndStartOperation(preparation, preResolvedIndependence: preResolvedIndependence,
                                       onJournalStart: onJournalStart)
    }

    /// Whoever tapped Start hears why it did not run. For a paired device
    /// that is its reply, which must not wait for a click on the Mac.
    private func presentStartProblem(title: String, message: String) async {
        guard !startsForRemote else { queueMessage = message; return }
        await platformManager.presentAlert(title: title, message: message)
    }

    private func prepareAndStartOperation(
        _ preparation: StartPreparation,
        preResolvedIndependence: BackupIndependenceAssessment?,
        onJournalStart: ((UUID) -> Void)?
    ) async {
        // Capture every mutable composer input before execution can suspend.
        var runCameraSettings = projectRunCameraSettings ?? cameraLabelSettings
        if !isReplayingQueuedTransfer {
            runCameraSettings.excludedAppleDoublePaths = cameraLabelSettings.excludedAppleDoublePaths
            // A project run's folder recipe is built from an earlier
            // snapshot; the skip choice is the one in Settings now.
            runCameraSettings.skipFinderViewFiles = generalSettings.skipFinderViewFiles
        }
        let projectID = photographerReportFinalizer == nil ? nil : photographerJobViewModel.activeJob?.id
        let projectCardID = photographerReportFinalizer == nil ? nil : activeProjectCardID
        let projectIdentity = projectID.flatMap { jobID in
            projectCardID.map { ProjectRunIdentity(jobID: jobID, cardID: $0) }
        }
        let selectedVerificationMode = verificationMode
        let selectedReportSettings = reportSettings
        let selectedGenerateASCMHL = generateASCMHL
        let selectedReportFinalizer = photographerReportFinalizer
        projectRunCameraSettings = nil
        guard let sourceURL, !destinationURLs.isEmpty else {
            endStartPreparation(preparation)
            operationState = .failed
            updateProjectLifecycle(for: .failed, projectIdentity: projectIdentity)
            await presentStartProblem(
                title: "Invalid Selection",
                message: "Please select a source folder and at least one destination folder."
            )
            return
        }
        let selectedDestinations = destinationURLs
        let selectedGeneration = selectionGeneration
        let validationSettings = runCameraSettings
        let independence: BackupIndependenceAssessment
        if let preResolvedIndependence {
            independence = preResolvedIndependence
        } else {
            independence = await resolveDestinationIndependence(
                destinations: selectedDestinations,
                names: selectedDestinations.map { DestinationIdentityPresentation.title(for: $0) },
                provider: physicalDiskIdentityProvider
            )
        }
        guard !preparation.cancelled else { return }
        func requireSameSelection() throws {
            guard selectionGeneration == selectedGeneration, self.sourceURL == sourceURL,
                  destinationURLs == selectedDestinations,
                  verificationMode == selectedVerificationMode else {
                throw FileOperationError.unsafeOperation("The selection changed. Review the folders and try again.")
            }
        }
        do {
            try requireSameSelection()
            let prepared = try await preparedComposer()
            guard !preparation.cancelled else { return }
            guard let identity = prepared.sourceIdentity else { throw LocalTransferJournalError.invalidState }
            let inUse = cardsInUse()
            try await driveAccessWorker.perform(mountKeys: Set(([sourceURL] + selectedDestinations).map { DriveAccessWorker.mountKey(for: $0) }),
                                                jobKey: driveJobNamespace + ".start-validate") {
                try Task.checkCancellation()
                try TransferSelectionPreparation.validate(sourceIdentity: identity,
                    destinationIdentities: prepared.orderedDestinationIdentities,
                    settings: validationSettings, requireNonempty: true, inUse: inUse)
            }
            try Task.checkCancellation()
            guard !preparation.cancelled else { return }
            try requireSameSelection()
        }
        catch {
            guard !preparation.cancelled else { return }
            endStartPreparation(preparation)
            operationState = .failed
            queueMessage = error.localizedDescription
            updateProjectLifecycle(for: .failed, projectIdentity: projectIdentity)
            if !startsForRemote { await platformManager.presentError(error) }
            return
        }
        destinationIndependence = independence
        let sourceInfo = self.sourceFolderInfo.flatMap {
            $0.url.standardizedFileURL == sourceURL.standardizedFileURL ? $0 : nil
        }
        let context = TransferRunContext(
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            verificationMode: selectedVerificationMode,
            cameraLabelSettings: runCameraSettings,
            reportSettings: selectedReportSettings,
            generateASCMHL: selectedGenerateASCMHL,
            projectID: projectID,
            projectCardID: projectCardID,
            journalRecordID: nil,
            estimatedFiles: sourceInfo?.fileCount ?? 100,
            estimatedBytes: sourceInfo?.totalSize ?? 1_000_000_000,
            plannedTotalBytes: TransferByteCount.planned(sourceBytes: sourceInfo?.totalSize, destinations: destinationURLs.count),
            sourceIsKnownEmpty: sourceInfo?.fileCount == 0,
            independentDestinationCount: projectIdentity == nil
                ? independence.independentCopyCount : independence.resolvedIdentityCopyCount,
            photographerReportFinalizer: selectedReportFinalizer
        )
        endStartPreparation(preparation)
        await executeOperation(context, onJournalStart: onJournalStart)
    }

    /// One live row from the engine while a transfer runs: replaces the row
    /// for the same file and backup, or appends it. Only `liveResults`
    /// announces the change, so the shells observing this coordinator are
    /// not redrawn per file. The engine's authoritative list replaces these
    /// rows through `results` before the verdict is set.
    func receiveLiveResult(_ row: ResultRow) {
        liveResults.upsert(row)
    }

    private func executeOperation(_ initialContext: TransferRunContext, queuedInvocationID: UUID? = nil,
                                  onJournalStart: ((UUID) -> Void)? = nil) async {
        guard !Task.isCancelled, activeStartID == nil, !isOperationInProgress else { return }
        if let queuedInvocationID {
            guard queueInvocationID == queuedInvocationID,
                  cancelledQueueInvocationID != queuedInvocationID else { return }
        }
        lastOperationWasCompare = false
        // Quit, notices, pause and the menu bar go by the mode.
        if currentMode != .copyAndVerify { currentMode = .copyAndVerify }
        guard !initialContext.sourceIsKnownEmpty else {
            operationState = .failed
            updateProjectLifecycle(for: .failed, context: initialContext)
            await presentStartProblem(
                title: "Empty Source",
                message: "Choose a source that contains files."
            )
            return
        }

        let sourceURL = initialContext.sourceURL
        #if os(macOS)
        let handoff = generalSettings.verifiedCardAction == .paraShoot ? paraShoot : nil
        let originalCard = handoff?.card(at: sourceURL)
        #endif
        let destinationURLs = initialContext.destinationURLs
        dropCheckResult(writingTo: destinationURLs)
        let preparedSource = selectedSourceIdentity
        let preparedDestinations = destinationURLs.compactMap { selectedDestinationIdentities[$0] }
        runDestinationNames = Dictionary(uniqueKeysWithValues: destinationURLs.map { url in
            let name = self.destinationURLs.firstIndex(of: url).flatMap { index in
                self.destinationVolumeNames.indices.contains(index) ? self.destinationVolumeNames[index] : nil
            } ?? DestinationVolumeLabel.name(for: url)
            return (url, name)
        })

        let startID = UUID()
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        returningCardCheck.stop()
        #endif
        activeStartID = startID
        startCancellationRequested = false
        liveProgress.ioProgress = nil
        liveProgress.updateActivity(.begin)
        isOperationInProgress = true
        activeJournalRecordID = nil
        defer {
            if activeStartID == startID {
                activeOutputFolderMessage = nil
                activeRunContext = nil
                activeStartID = nil
                settledStartID = nil
                startCancellationRequested = false
                isOperationInProgress = false
                if queueIsRunning && !isProcessingQueue {
                    Task { await self.processNextQueuedTransfer() }
                } else if currentTransferBelongsToQueueSession && queueStopWasRequested {
                    endQueueSession()
                }
            }
        }

        // iOS: Acquire security-scoped access BEFORE any FileManager operations
        // This is required for document picker URLs to work with FileManager on iOS
        // On macOS, these methods return true/no-op, so this is safe cross-platform
        let didStartSourceScope = platformManager.fileSystem.startAccessing(url: sourceURL)
        var destinationScopes: [URL: Bool] = [:]
        for destinationURL in destinationURLs {
            destinationScopes[destinationURL] = platformManager.fileSystem.startAccessing(url: destinationURL)
        }
        defer {
            if didStartSourceScope { platformManager.fileSystem.stopAccessing(url: sourceURL) }
            for (url, didStart) in destinationScopes where didStart {
                platformManager.fileSystem.stopAccessing(url: url)
            }
        }

        // Commit the immutable selection before copying. Failed persistence must
        // never leave a transfer running without a recoverable record.
        let context: TransferRunContext
        let projectRetry = initialContext.projectCardID == nil ? nil : photographerJobViewModel.pendingProjectRetry
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        let buffering: OffloadBuffering
        let savePrefixes: Bool
        #endif
        var admittingID = initialContext.journalRecordID
        do {
            if let projectRetry, initialContext.journalRecordID != nil
                || projectRetry.jobID != initialContext.projectID || projectRetry.cardID != initialContext.projectCardID {
                throw PhotographerJobViewModelError.staleRetry
            }
            let recordID: UUID
            if let existingID = initialContext.journalRecordID {
                recordID = existingID
            } else {
                guard let preparedSource, preparedSource.url == sourceURL,
                      preparedDestinations.count == destinationURLs.count else {
                    throw LocalTransferJournalError.unavailable(sourceURL.lastPathComponent)
                }
                guard activeStartID == startID, !startCancellationRequested, !Task.isCancelled else {
                    throw CancellationError()
                }
                recordID = try await transferJournal.enqueuePrepared(
                    source: preparedSource, destinations: preparedDestinations,
                    verificationMode: initialContext.verificationMode,
                    cameraSettings: initialContext.cameraLabelSettings,
                    reportSettings: initialContext.reportSettings,
                    generateASCMHL: initialContext.generateASCMHL,
                    projectID: initialContext.projectID, projectCardID: initialContext.projectCardID,
                    retryingProject: projectRetry,
                    using: driveAccessWorker, jobKey: driveJobNamespace + ".start-commit"
                )
            }
            admittingID = recordID
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            buffering = ExperimentPreferences.shared.buffering(for: transferJournal.storedRecord(id: recordID))
            savePrefixes = buffering == .ordinary && ExperimentPreferences.shared.enabled.contains(.partialRecovery)
            #endif
            // Admission already superseded the parent. If reservation fails,
            // the catch below fails this child. Review it to try again.
            if let projectRetry { photographerJobViewModel.consumeProjectRetry(projectRetry) }
            // A busy worker refuses before History is touched, so asking
            // again is safe.
            let reserve: @MainActor () async throws -> LocalTransferRecord = {
                try await self.transferJournal.reserveAndStart(
                    id: recordID, independentDestinationCount: initialContext.independentDestinationCount,
                    source: sourceURL, destinations: destinationURLs, sessionIDs: Set(self.queueSessionRecordIDs),
                    operationID: startID, projectRetryID: projectRetry?.id, using: self.driveAccessWorker,
                    jobKey: self.driveJobNamespace + ".reserve-output"
                )
            }
            let admitted: LocalTransferRecord
            if let queuedInvocationID {
                admitted = try await withQueueDriveSlot(queuedInvocationID, reserve)
            } else {
                admitted = try await withStartDriveSlot(startID, reserve)
            }
            context = initialContext.recording(in: recordID, settings: admitted.runCameraSettings)
            if let components = admitted.outputReservation?.components,
               components != SafetyValidator.destinationRootComponents(source: sourceURL, settings: initialContext.cameraLabelSettings) {
                activeOutputFolderMessage = "Copying into " + components.joined(separator: "/")
            }
            activeJournalRecordID = recordID
            activeRunContext = context
            // An old "safe to erase" must not stand beside a card in use again.
            transferNotifier.withdrawSafeNotices(for: transferJournal.earlierTransfers(ofCardUsedBy: admitted))
            onJournalStart?(recordID)
            // Every directly started transfer is a row in the always-visible
            // transfer session. Project cards also keep their dashboard entry.
            if initialContext.journalRecordID == nil {
                queueSessionEnded = false
                addQueueSessionRecord(recordID)
                if let volumeID = transferJournal.records.first(where: { $0.id == recordID })?.source.volumeID {
                    queueSessionSourceVolumeIDs.insert(volumeID)
                }
                persistQueueSession()
            }
        } catch {
            let queueWasRunning = queueIsRunning
            queueIsRunning = false
            let startError = error
            let isBusy = startError is DriveAccessWorker.WorkerError
            if let id = admittingID, transferJournal.storedRecord(id: id)?.state == .queued {
                // Nothing was started. A failed attempt here would make every
                // later retry of this card look unsafe.
                if let queuedInvocationID {
                    let stopped = cancelledQueueInvocationID == queuedInvocationID
                    if isBusy || (stopped && startError is CancellationError) {
                        if isBusy, queueWasRunning, !stopped { stopQueueBeforeNextCard(Self.busyQueueMessage) }
                        liveProgress.updateActivity(.reset)
                        return
                    }
                } else if startCancellationRequested, isBusy || startError is CancellationError {
                    do {
                        try transferJournal.stopBeforeCopy(id: id, summary: Self.cancellationSummary(cancellationOrigin), cancelled: true)
                        handleAttemptTerminal(recordID: id, belongsToQueueSession: queueSessionRecordIDs.contains(id))
                    } catch {
                        queueMessage = "Could not save transfer results: \(error.localizedDescription)"
                    }
                    liveProgress.updateActivity(.reset)
                    operationState = .cancelled
                    updateProjectLifecycle(for: .cancelled, context: initialContext)
                    return
                } else if isBusy {
                    do {
                        try transferJournal.stopBeforeCopy(id: id, summary: Self.busyStartSummary, cancelled: true)
                        handleAttemptTerminal(recordID: id, belongsToQueueSession: queueSessionRecordIDs.contains(id))
                    } catch {
                        queueMessage = "Could not save transfer results: \(error.localizedDescription)"
                    }
                    liveProgress.updateActivity(.reset)
                    operationState = .cancelled
                    updateProjectLifecycle(for: .cancelled, context: initialContext)
                    presentTransferFailure(FileOperationError.unsafeOperation(Self.busyStartSummary))
                    return
                }
            }
            queueMessage = startError.localizedDescription
            if let journalRecordID = admittingID {
                do {
                    try transferJournal.fail(id: journalRecordID, summary: startError.localizedDescription,
                                             reason: Self.taggedFailureReason(of: startError))
                    handleAttemptTerminal(recordID: journalRecordID, belongsToQueueSession: queueSessionRecordIDs.contains(journalRecordID))
                } catch {
                    reportUnsavedResult(
                        recordID: journalRecordID, belongsToQueueSession: true,
                        message: "Queue stopped: \(error.localizedDescription)"
                    )
                }
            }
            operationState = .failed
            updateProjectLifecycle(for: .failed, context: initialContext)
            presentTransferFailure(startError)
            return
        }
        guard let recordID = context.journalRecordID else {
            operationState = .failed
            updateProjectLifecycle(for: .failed, context: context)
            return
        }

        // Validate resolved destination paths before starting. Source-tree and
        // capacity checks run in the file operation after its manifest is built.
        do {
            try SafetyValidator.validateResolvedDestinationRoots(
                source: sourceURL,
                destinations: destinationURLs,
                settings: context.cameraLabelSettings
            )
        } catch {
            let validationError = error
            let message = validationError.localizedDescription
            let belongsToQueueSession = currentTransferBelongsToQueueSession
            do {
                try transferJournal.stopBeforeCopy(id: recordID, summary: message, cancelled: false,
                                                   reason: Self.taggedFailureReason(of: validationError)
                                                       ?? Self.refusedBackupReason(validationError))
                handleAttemptTerminal(recordID: recordID, belongsToQueueSession: belongsToQueueSession)
            } catch {
                reportUnsavedResult(
                    recordID: recordID, belongsToQueueSession: belongsToQueueSession,
                    message: message + " Could not save transfer results: \(error.localizedDescription)")
            }
            operationState = .failed
            updateProjectLifecycle(for: .failed, context: context)
            presentTransferFailure(error)
            return
        }

        guard activeStartID == startID, !startCancellationRequested else {
            let belongsToQueueSession = currentTransferBelongsToQueueSession
            queueIsRunning = false
            do {
                let cancelled = startCancellationRequested
                let summary = cancelled ? Self.cancellationSummary(cancellationOrigin) : "Transfer interrupted before admission."
                try transferJournal.stopBeforeCopy(id: recordID, summary: summary, cancelled: cancelled)
                if cancelled {
                    SharedLogger.transferEvent(.journalCancelled, run: startID, explicit: true)
                } else {
                    SharedLogger.transferEvent(.journalInterrupted, run: startID)
                }
                handleAttemptTerminal(
                    recordID: recordID,
                    belongsToQueueSession: belongsToQueueSession
                )
            } catch {
                reportUnsavedResult(
                    recordID: recordID, belongsToQueueSession: belongsToQueueSession,
                    message: "Could not save transfer results: \(error.localizedDescription)")
                operationState = .failed
            }
            return
        }

        // A new run starts its smoothed progress from zero, even if the last
        // run never reached a terminal state.
        showNotificationPermissionPromptIfNeeded()
        progressPresentation.stopProgressTracking()
        lastPresentedBytes = 0
        operationState = .inProgress
        results = []
        progress = nil
        presentedDestinationCount = context.destinationURLs.count

        let runResults = TransferRunResults()
        // Read the actual queued selection, never Setup's next card. This
        // lookup is optional and never holds up copying, settlement or eject.
        let link = DriveConnectionDetailsModel(provider: connectionProvider)
        #if os(macOS)
        var lookup: Task<Void, Never>?
        if let record = transferJournal.storedRecord(id: recordID), record.retryOf == nil,
           record.verificationMode != .quick, destinationURLs.count == record.destinations.count {
            var expected: [URL: String] = [:]
            for (url, resource) in zip(destinationURLs, record.destinations) {
                if let id = resource.volumeID, UUID(uuidString: id) != nil { expected[url] = id }
            }
            if !expected.isEmpty {
                expected[sourceURL] = record.source.volumeID
                lookup = Task {
                    await link.refresh(destinations: destinationURLs + [sourceURL], expectedVolumes: expected)
                }
            }
        }
        defer { lookup?.cancel() }
        #endif
        let projectIdentity = context.projectIdentity
        let runBelongsToQueueSession = currentTransferBelongsToQueueSession
        let expectedExclusionQueueIdentity = SavedExpectedExclusionQueueIdentity.matching(
            projectID: context.projectID, projectCardID: context.projectCardID,
            record: transferJournal.records.first(where: { $0.id == recordID })
        )
        // The record being run may be a retry; its lineage must reach the
        // live report and the project card, which are written before History.
        let lineagePreventsSafeClaim = transferJournal.records.first(where: { $0.id == recordID })
            .map { SourceFaultLineage.assess(for: $0, in: transferJournal.records).preventsSafeToEraseClaim } ?? false
        activeRunLineagePreventsSafeClaim = lineagePreventsSafeClaim
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        var runSettings = transferJournal.reviewingSource(context.cameraLabelSettings, id: recordID, operationID: startID,
                                                           savePrefixes: savePrefixes)
        runSettings.offloadBuffering = buffering
        #else
        let runSettings = context.cameraLabelSettings
        #endif
        let config = CopyVerifyConfig(
            operationId: startID,
            sourceURL: context.sourceURL,
            destinationURLs: context.destinationURLs,
            verificationMode: context.verificationMode,
            cameraLabelSettings: runSettings,
            reportSettings: context.reportSettings,
            estimatedFiles: context.estimatedFiles,
            estimatedBytes: context.estimatedBytes,
            currentMode: .copyAndVerify,
            photographerReportFinalizer: context.photographerReportFinalizer,
            generateASCMHL: context.generateASCMHL,
            // Screenshot seam (`-BitMatchDemoSlow`): non-nil only for the
            // demo seeder's own records on a flagged DEBUG launch; nil
            // everywhere else, and always nil in Release.
            fanOutHooks: demoFanOutHooks(for: context.journalRecordID),
            expectedExclusionQueueIdentity: expectedExclusionQueueIdentity,
            priorSourceFaultPreventsSafeClaim: lineagePreventsSafeClaim,
            priorMediaConcern: transferJournal.records.first(where: { $0.id == recordID }).flatMap {
                SourceFaultLineage.mediaConcern(for: $0, in: transferJournal.records)
            },
            deferReportSafetyUntilHistory: true,
            reportJobID: recordID,
            recordReportPaths: transferJournal.reportPathRecorder(id: recordID),
            recordIntendedReportFacts: transferJournal.intendedReportFactRecorder(id: recordID),
            recordPublishedReportPaths: transferJournal.publishedReportPathRecorder(id: recordID),
            initialPublicationRecord: transferJournal.records.first(where: { $0.id == recordID })
        )

        let callbacks = CopyVerifyCallbacks(
            onProgress: { [weak self] progressUpdate in
                guard let self,
                      self.activeStartID == startID,
                      !self.startCancellationRequested else { return }
                self.progress = progressUpdate
                runResults.savePlan(counts: progressUpdate.perDestinationTotals, sourceBytes: progressUpdate.totalBytes) {
                    try self.transferJournal.recordPlan(id: recordID, fileCounts: $0, selectedSourceBytes: $1)
                }
                if let projectIdentity {
                    self.photographerJobViewModel.updateProgressStage(
                        progressUpdate.currentStage,
                        jobID: projectIdentity.jobID,
                        cardID: projectIdentity.cardID
                    )
                }
            },
            onResult: { [weak self] result in
                guard let self, self.activeStartID == startID else { return }
                // A cancelled re-copy can still deliver the mismatch that
                // triggered it. Keep that evidence even after the UI stops.
                runResults.upsert(result)
                guard !self.startCancellationRequested else { return }
                self.receiveLiveResult(result)
            },
            onStateChange: { [weak self] state in
                guard let self,
                      self.activeStartID == startID,
                      !self.startCancellationRequested else { return }
                self.operationState = state
                // A terminal engine verdict is provisional until reports and History settle.
                if case .completed = state, projectIdentity != nil {
                    // The settled branch below updates the card.
                } else {
                    self.updateProjectLifecycle(for: state, projectIdentity: projectIdentity)
                }
            },
            onAuthoritativeResultsAndSkips: { [weak self] allResults, skippedAtStart in
                guard let self else {
                    SharedLogger.transferEvent(.authoritativeRefused, run: startID, code: TransferInterruption.ownerReleased.rawValue)
                    throw TransferInterruption.ownerReleased
                }
                guard self.activeStartID == startID else {
                    SharedLogger.transferEvent(.authoritativeRefused, run: startID, code: TransferInterruption.runSuperseded.rawValue)
                    throw TransferInterruption.runSuperseded
                }
                guard !self.startCancellationRequested else {
                    SharedLogger.transferEvent(.authoritativeRefused, run: startID, code: 3, explicit: true)
                    throw CancellationError()
                }
                // This callback runs before MHL, the project finalizer, and
                // automatic reports. A failed plan write must stop all three
                // from presenting incomplete selected-file evidence as safe.
                runResults.savePlan(force: true) {
                    try self.transferJournal.recordPlan(id: recordID, fileCounts: $0, selectedSourceBytes: $1)
                }
                do {
                    try SavedTransferPlanGate.requireSavedPlan(
                        self.transferJournal.records.first(where: { $0.id == recordID }),
                        destinationCount: context.destinationURLs.count,
                        authoritativeRows: allResults,
                        skippedAtStartSourcePaths: skippedAtStart,
                        priorWriteError: runResults.planSaveError
                    )
                } catch {
                    SharedLogger.transferEvent(.authoritativeRefused, run: startID, code: 4)
                    throw error
                }
                // Whether an earlier attempt without a link read this same
                // card shows only now that the files are known.
                if !self.activeRunLineagePreventsSafeClaim,
                   var finished = self.transferJournal.records.first(where: { $0.id == recordID }) {
                    finished.results = allResults
                    self.activeRunLineagePreventsSafeClaim = SourceFaultLineage
                        .assess(for: finished, in: self.transferJournal.records).preventsSafeToEraseClaim
                }
                SharedLogger.transferEvent(.authoritativeAccepted, run: startID)
                runResults.replace(with: allResults)
                self.results = allResults
            },
            onIOProgress: { [weak self] update in
                guard let self,
                      self.activeStartID == startID,
                      !self.startCancellationRequested,
                      update.sequence > (self.liveProgress.ioProgress?.sequence ?? 0) else { return }
                self.liveProgress.ioProgress = update
            },
            onCardConcern: { [weak self] concern in
                guard let self, self.activeStartID == startID else { throw TransferInterruption.runSuperseded }
                try self.transferJournal.recordCardConcern(concern, id: recordID, operationID: startID)
            }
        )

        // The engine and journal now own immutable copies of the active
        // selection. Clear only the one-time source so Setup becomes the
        // composer for the next card while this operation continues. Keep
        // destinations as the convenient default for that next snapshot.
        if context.photographerReportFinalizer == nil && initialContext.journalRecordID == nil {
            isClearingSnapshottedComposerSource = true
            cameraLabels.clearDetectionPreservingSettings()
            self.sourceURL = nil
            isClearingSnapshottedComposerSource = false
        }

        pendingProjectFinalization = nil
        pendingProjectCardSnapshot = nil
        var attemptingJournalFinish = false
        var firstInterruptWriteFailure: String?
        var publicationFailure: String?
        var pendingWithdrawalReason: String?
        var withdrawalPaths: [String]?
        var stagingWithdrawals = StagingWithdrawalTracker()
        func syncStagingGeneration() {
            stagingWithdrawals.synchronize(generation: copyVerifyExecutor.stagingGeneration,
                                            intents: copyVerifyExecutor.stagingIntentVersions)
        }
        func removedStagingPaths() -> [String] {
            syncStagingGeneration()
            return Array(stagingWithdrawals.withdrawn.union(copyVerifyExecutor.removedStagingPaths))
        }
        var reportMatchedByPath = false
        func notePathMatchedReport() {
            guard let record = transferJournal.storedRecord(id: recordID) else { return }
            reportMatchedByPath = (record.relativeReportPaths ?? []).contains { mapping in
                record.destinations.indices.contains(mapping.destinationIndex)
                    && record.destinations[mapping.destinationIndex].volumeID == nil
            }
        }
        func withdrawPublishedReports(excluding: Set<String> = [], includeStaging: Bool = true) -> String {
            syncStagingGeneration()
            let stored = transferJournal.storedRecord(id: recordID)
            let paths = Set(copyVerifyExecutor.pendingPublishedReportPaths + (stored?.pendingReportPaths ?? [])
                + (includeStaging ? (stored?.reportStagingPaths ?? []) : []))
                .subtracting(copyVerifyExecutor.removedStagingPaths).subtracting(excluding).sorted()
            do { try beforeReportWithdrawal?() } catch {
                withdrawalPaths = Array(Set((withdrawalPaths ?? []) + paths)).sorted()
                pendingWithdrawalReason = error.localizedDescription
                return "Reports are unsettled and will be withdrawn: \(error.localizedDescription)."
            }
            guard let record = transferJournal.storedRecord(id: recordID) else {
                if !paths.isEmpty {
                    withdrawalPaths = Array(Set((withdrawalPaths ?? []) + paths)).sorted()
                    pendingWithdrawalReason = "The original destination identity is unavailable"
                }
                return paths.isEmpty ? "No published reports to withdraw." : "Published reports could not be checked."
            }
            let outcomes = copyVerifyExecutor.withdrawPendingReports(record: record, excluding: excluding, includeStaging: includeStaging)
            let pending = paths.filter { if case .pending = outcomes[$0] { return true }; return false }
            let withdrawn = paths.filter { outcomes[$0] == .withdrawn }
            let absent = paths.filter { outcomes[$0] == .absentOnVerifiedBackup }
            stagingWithdrawals.recordWithdrawn((withdrawn + absent).filter { (record.reportStagingPaths ?? []).contains($0) })
            if !pending.isEmpty {
                withdrawalPaths = Array(Set((withdrawalPaths ?? []) + pending)).sorted()
                pendingWithdrawalReason = pending.compactMap { path in
                    guard case .pending(let reason) = outcomes[path] else { return nil }
                    return "\(path): \(reason)"
                }.joined(separator: "; ")
            }
            var notes: [String] = []
            if !withdrawn.isEmpty {
                let locations = withdrawn.map { copyVerifyExecutor.withdrawnReportPaths[$0] ?? $0 }
                notes.append("Published reports were withdrawn: " + locations.joined(separator: ", ") + ".")
            }
            if !absent.isEmpty { notes.append("Reports found absent at the recorded destination: " + absent.joined(separator: ", ") + ".") }
            let roots = record.runDestinationURLs ?? record.destinations.map(\.url)
            if (withdrawn + absent).contains(where: { path in
                roots.indices.contains { index in
                    index < record.destinations.count && record.destinations[index].volumeID == nil
                        && PathContainment.isStrictlyWithin(URL(fileURLWithPath: path).resolvingSymlinksInPath().path,
                                                            root: roots[index].resolvingSymlinksInPath().path)
                }
            }) { notes.append("Destination identity unavailable; matched by path.") }
            if !pending.isEmpty { notes.append("Report withdrawal remains pending: " + pending.joined(separator: ", ") + ".") }
            return notes.isEmpty ? "No published reports to withdraw." : notes.joined(separator: " ")
        }
        func withdrawReportsNotReplacedByWarning() {
            let replaced = copyVerifyExecutor.unsafeSettledReportPaths
            let recorded = transferJournal.storedRecord(id: recordID)?.pendingReportPaths ?? []
            let remaining = Set(copyVerifyExecutor.pendingPublishedReportPaths + recorded).subtracting(replaced)
            if !remaining.isEmpty { _ = withdrawPublishedReports(excluding: replaced, includeStaging: false) }
        }
        func saveCancellation(_ summary: String) throws {
            pendingProjectFinalization = nil
            do {
                try transferJournal.cancel(id: recordID, summary: summary, results: runResults.rows,
                                           pendingWithdrawalReason: pendingWithdrawalReason,
                                           pendingWithdrawalPaths: withdrawalPaths, removedStagingPaths: removedStagingPaths())
            } catch {
                // Cancellation may have reached History before flushing its
                // directory failed. Do not settle reports twice or overwrite
                // that decision with a new interruption on the next refresh.
                guard transferJournal.storedRecord(id: recordID)?.state == .cancelled else { throw error }
                queueIsRunning = false
                let message = "Cancelled. Could not confirm the History save: \(error.localizedDescription)"
                if runBelongsToQueueSession {
                    pauseQueueAttempt(recordID: recordID, message: message)
                } else {
                    queueMessage = message
                }
            }
            SharedLogger.transferEvent(.journalCancelled, run: startID, explicit: true)
        }
        // The executor result is provisional. Keep background execution
        // through final evidence checks, publication and journal settlement.
        backgroundTaskService.beginOperation(estimatedFiles: config.estimatedFiles)
        var backgroundEnd = BackgroundCopyEnd.notFinished
        defer { backgroundTaskService.endOperation(backgroundEnd) }
        // A run that ended without a live check has nothing left to watch.
        defer { if transferJournal.liveChecks[recordID] == nil { transferJournal.stopWatchingFiles(recordID) } }
        do {
            currentOperation = try await copyVerifyExecutor.execute(config: config, callbacks: callbacks)
            let belongsToQueueSession = runBelongsToQueueSession
            if startCancellationRequested {
                try await copyVerifyExecutor.settleReportAfterHistory(failure: "Transfer cancelled", record: transferJournal.storedRecord(id: recordID))
                notePathMatchedReport()
                withdrawReportsNotReplacedByWarning()
                let summary = Self.cancellationSummary(cancellationOrigin) + (reportMatchedByPath ? " Destination identity unavailable; matched by path." : "")
                try saveCancellation(summary)
                handleAttemptTerminal(recordID: recordID, belongsToQueueSession: belongsToQueueSession)
            } else if case .completed(let info) = operationState {
                // Settle reports while History still describes a running transfer.
                // If publication fails, the first terminal journal write is issues.
                do {
                    let reportPaths = copyVerifyExecutor.pendingPublishedReportPaths
                    if !reportPaths.isEmpty { try transferJournal.recordPendingReportPaths(id: recordID, paths: reportPaths, publicationID: recordID) }
                    try beforeFinalReportSettlement?()
                    try await copyVerifyExecutor.settleReportAfterHistory(
                        failure: nil, record: transferJournal.storedRecord(id: recordID),
                        priorSourceFault: activeRunLineagePreventsSafeClaim)
                    let settledPaths = copyVerifyExecutor.pendingPublishedReportPaths
                    if !settledPaths.isEmpty {
                        try transferJournal.recordPendingReportPaths(id: recordID, paths: settledPaths, publicationID: recordID)
                    }
                    notePathMatchedReport()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if startCancellationRequested { throw CancellationError() }
                    let exportError = error
                    var recoveryError: String?
                    do {
                        try beforeRecoveryReportSettlement?()
                        try await copyVerifyExecutor.settleReportAfterHistory(failure: "Transfer report export failed: \(exportError.localizedDescription)", record: transferJournal.storedRecord(id: recordID))
                        notePathMatchedReport()
                        withdrawReportsNotReplacedByWarning()
                    } catch {
                        let deletion = withdrawPublishedReports()
                        recoveryError = "Could not replace the reports with a keep-card warning: \(error.localizedDescription). \(deletion)"
                    }
                    publicationFailure = (["Transfer report export failed: \(exportError.localizedDescription). Keep the card.", recoveryError]
                        .compactMap { $0 }).joined(separator: " ")
                    if let projectIdentity {
                        photographerJobViewModel.operationFailed(jobID: projectIdentity.jobID, cardID: projectIdentity.cardID)
                    }
                }
                if startCancellationRequested { throw CancellationError() }
                // Report and MHL generation may have taken minutes since
                // readback. Check the original identities before publishing
                // a terminal success or committing a project card.
                let liveCheck = currentOperation?.liveEvidence.map(LiveCardCheck.init)
                if publicationFailure == nil, info.success || info.expectedExclusionQueueQualification != nil, let liveCheck {
                    let stored = transferJournal.storedRecord(id: recordID)
                    if info.success, let stored { transferJournal.watchFiles(of: stored, using: driveAccessWorker) }
                    var finding: LiveCardCheck.Finding?
                    if let stored {
                        finding = try await liveCheck.validate(stored, using: driveAccessWorker,
                            jobKey: driveJobNamespace + ".settle.\(recordID)",
                            stillCurrent: { self.activeStartID == startID && !self.startCancellationRequested })
                    }
                    guard finding == .unchanged else {
                        // Say which side changed, or a later retry cannot tell.
                        var details: [String: Any] = [NSLocalizedDescriptionKey:
                            "The source or a backup changed after verification. Keep the card and verify again."]
                        details[ResultFailureReason.userInfoKey] = finding?.failureReason?.rawValue
                        throw NSError(domain: "SharedAppCoordinator.lastCheck", code: 1, userInfo: details)
                    }
                    if startCancellationRequested { throw CancellationError() }
                }
                if publicationFailure == nil, (info.success || info.expectedExclusionQueueQualification != nil),
                   let finalize = pendingProjectFinalization {
                    do {
                        try beforeProjectCardCommit?()
                        try finalize()
                    } catch {
                        if startCancellationRequested || error is CancellationError { throw CancellationError() }
                        let cardError = error
                        var recoveryError: String?
                        do {
                            try beforeRecoveryReportSettlement?()
                            try await copyVerifyExecutor.settleReportAfterHistory(failure: "Project card could not be saved: \(cardError.localizedDescription)", record: transferJournal.storedRecord(id: recordID))
                            notePathMatchedReport()
                            withdrawReportsNotReplacedByWarning()
                        } catch {
                            let deletion = withdrawPublishedReports()
                            recoveryError = "Could not replace the reports with a keep-card warning: \(error.localizedDescription). \(deletion)"
                        }
                        publicationFailure = (["Project card could not be saved: \(cardError.localizedDescription). Keep the card.", recoveryError].compactMap { $0 }).joined(separator: " ")
                        pendingProjectCardSnapshot = nil
                        if let projectIdentity {
                            photographerJobViewModel.operationFailed(jobID: projectIdentity.jobID, cardID: projectIdentity.cardID)
                        }
                    }
                }
                if startCancellationRequested { throw CancellationError() }
                let durations = copyVerifyExecutor.completedPhaseDurations
                attemptingJournalFinish = true
                try transferJournal.finish(
                    id: recordID,
                    results: runResults.rows,
                    summary: (publicationFailure ?? info.message)
                        + (copyVerifyExecutor.reportReplacementMismatch.map { " " + $0 } ?? "")
                        + (reportMatchedByPath ? " Destination identity unavailable; matched by path." : "")
                        + (copyVerifyExecutor.stagingCleanupNotes.isEmpty ? "" : " " + copyVerifyExecutor.stagingCleanupNotes.values.sorted().joined(separator: "; ") + "."),
                    hadIssues: publicationFailure != nil || !info.success,
                    quickOnlyUnverified: publicationFailure == nil && info.copiedNotVerified,
                    expectedExclusionQueueQualification: publicationFailure == nil ? info.expectedExclusionQueueQualification : nil,
                    copyDurationSeconds: durations.copySeconds,
                    verifyDurationSeconds: durations.verifySeconds,
                    performanceTelemetry: copyVerifyExecutor.completedPerformanceTelemetry,
                    copyUSBLinkRate: pausedCopyID == startID ? nil
                        : link.singleBackupRate(source: sourceURL, destinations: destinationURLs),
                    backupWrites: pausedCopyID == startID ? nil
                        : link.backupWrites(currentOperation, destinations: destinationURLs),
                    sourceFingerprint: currentOperation?.sourceFingerprint,
                    liveCheck: liveCheck,
                    skippedFinderMetadataPaths: currentOperation?.skippedFinderMetadataPaths,
                    projectCardSnapshot: pendingProjectCardSnapshot,
                    cleanupOnlyStagingPaths: publicationFailure == nil ? Array(copyVerifyExecutor.stagingCleanupNotes.keys) : [],
                    pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: withdrawalPaths, removedStagingPaths: removedStagingPaths()
                )
                settledStartID = startID
                attemptingJournalFinish = false
                if let saved = transferJournal.storedRecord(id: recordID) {
                    backgroundEnd = BackgroundCopyEnd.savedResult(saved, history: transferJournal.records)
                }
                // Hand over before the first suspension after commit.
                transferJournal.observeVerifiedFiles(recordID, using: driveAccessWorker)
                // An optional portable inventory must never precede the durable
                // verdict, change its meaning, or delay work until after eject.
                if publicationFailure == nil, let finished = transferJournal.storedRecord(id: recordID),
                   finished.reportSettings.makeReport, finished.verificationMode != .quick {
                    let unavailable = await Task.detached(priority: .utility) {
                        var missing: [String] = []
                        var oversized = false
                        for index in finished.destinations.indices {
                            if PortableBackup.exceedsFileLimit(record: finished, index: index) {
                                oversized = true
                                continue
                            }
                            do { try PortableBackup.publish(record: finished, index: index) }
                            catch {
                                missing.append(String(index + 1))
                                SharedLogger.warning("Portable inventory unavailable for backup \(index + 1): \(error.localizedDescription)", category: .transfer)
                            }
                        }
                        var notes: [String] = []
                        if oversized {
                            notes.append("Portable History receipts support up to \(PortableBackup.maximumFiles.formatted()) files per backup.")
                        }
                        if !missing.isEmpty {
                            notes.append("Couldn’t confirm a portable History receipt for backup \(missing.joined(separator: ", ")).")
                        }
                        return notes
                    }.value
                    if !unavailable.isEmpty {
                        receiptNotices[recordID] = (unavailable + ["Keep the local record."]).joined(separator: " ")
                    }
                }
                pendingProjectFinalization = nil
                if publicationFailure == nil, let projectIdentity,
                   let finished = transferJournal.records.first(where: { $0.id == recordID }),
                   TransferLibraryPresentation.safetyState(for: finished, in: transferJournal.records) == .safeToErase {
                    // A failed second card write leaves an unconfirmed card; History
                    // can confirm it on the next load without changing its verdict.
                    try? photographerJobViewModel.confirmHistorySettled(jobID: projectIdentity.jobID, cardID: projectIdentity.cardID)
                }
                updateProjectLifecycle(for: .completed(info), projectIdentity: projectIdentity)
                copyVerifyExecutor.forgetSettledReport()
                SharedLogger.transferEvent(.journalFinished, run: startID)
                #if os(macOS)
                // The handoff looks at the card once more. Do that before the
                // notice and the sound say anything about it.
                if publicationFailure == nil, !startCancellationRequested, let handoff {
                    let notice = await handoff.finish(recordID, original: originalCard, coordinator: self)
                    if let notice { paraShootNotices[recordID] = notice }
                }
                #endif
                handleAttemptTerminal(recordID: recordID, belongsToQueueSession: belongsToQueueSession)
            } else {
                try transferJournal.interrupt(id: recordID, summary: "Transfer did not reach verified completion.", results: runResults.rows, removedStagingPaths: removedStagingPaths())
                SharedLogger.transferEvent(.journalInterrupted, run: startID)
                handleAttemptTerminal(recordID: recordID, belongsToQueueSession: belongsToQueueSession)
            }
        } catch {
            let originalError = error
            pendingProjectFinalization = nil
            if let projectIdentity {
                photographerJobViewModel.operationFailed(jobID: projectIdentity.jobID, cardID: projectIdentity.cardID)
            }
            // An operator can cancel while we are replacing reports after
            // an engine failure. The cause of that failure still governs Retry.
            let interrupted = originalError is CancellationError || originalError is TransferInterruption
            let userCancelled = interrupted && startCancellationRequested
            if !userCancelled { operationState = .failed }
            var reportFailure: String?
            do {
                let reason = userCancelled ? "Transfer cancelled" :
                    originalError is CancellationError ? "Transfer interrupted unexpectedly" :
                    attemptingJournalFinish ? "Transfer history could not be saved: \(originalError.localizedDescription)" :
                    "Transfer did not finish: \(originalError.localizedDescription)"
                try beforeRecoveryReportSettlement?()
                await beforeRecoveryReportSettlementAsync?()
                try await copyVerifyExecutor.settleReportAfterHistory(failure: reason, record: transferJournal.storedRecord(id: recordID))
                notePathMatchedReport()
                withdrawReportsNotReplacedByWarning()
            } catch {
                let deletion = withdrawPublishedReports()
                reportFailure = "The reports could not be replaced: \(error.localizedDescription). \(deletion)"
            }
            let belongsToQueueSession = runBelongsToQueueSession
            queueIsRunning = false
            do {
                if userCancelled {
                    let summary = [Self.cancellationSummary(cancellationOrigin), reportFailure,
                                   reportMatchedByPath ? "Destination identity unavailable; matched by path." : nil].compactMap { $0 }.joined(separator: " ")
                    try saveCancellation(summary)
                } else {
                    let baseSummary = interrupted
                        ? "Transfer interrupted unexpectedly; partial results retained. Keep source media intact."
                        : attemptingJournalFinish
                            ? "Transfer history could not be saved: \(originalError.localizedDescription). Keep the card."
                            : originalError.localizedDescription
                    let summary = [baseSummary, publicationFailure, reportFailure,
                                   copyVerifyExecutor.reportReplacementMismatch,
                                   reportMatchedByPath ? "Destination identity unavailable; matched by path." : nil].compactMap { $0 }.joined(separator: " ")
                    if let record = transferJournal.records.first(where: { $0.id == recordID }),
                       record.state == .completed || record.state == .issues {
                        // A flush may fail after the new journal was published.
                        try transferJournal.recordReportPublicationFailure(id: recordID, summary: summary, pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: withdrawalPaths, removedStagingPaths: removedStagingPaths())
                    } else {
                        do {
                            try transferJournal.interrupt(id: recordID, summary: summary, results: runResults.rows,
                                                          reason: Self.taggedFailureReason(of: originalError), pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: withdrawalPaths, removedStagingPaths: removedStagingPaths())
                        } catch {
                            firstInterruptWriteFailure = error.localizedDescription
                            try transferJournal.interrupt(id: recordID, summary: summary, results: runResults.rows,
                                                          reason: Self.taggedFailureReason(of: originalError), pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: withdrawalPaths, removedStagingPaths: removedStagingPaths())
                        }
                    }
                    SharedLogger.transferEvent(.journalInterrupted, run: startID, code: (originalError as NSError).code,
                                               taskCancelled: Task.isCancelled)
                }
                handleAttemptTerminal(recordID: recordID, belongsToQueueSession: belongsToQueueSession)
            } catch {
                let firstFailure = firstInterruptWriteFailure.map { "First interrupted-history write failed: \($0)." }
                let message = (["Could not save transfer results: \(error.localizedDescription)", firstFailure, publicationFailure, reportFailure].compactMap { $0 }).joined(separator: " ")
                let cause = interrupted ? "Transfer interrupted." : originalError.localizedDescription
                transferJournal.retainInterruptedOverride(id: recordID, summary: cause + " " + message, results: runResults.rows,
                                                         reason: userCancelled ? nil : Self.taggedFailureReason(of: originalError),
                                                         pendingWithdrawalReason: pendingWithdrawalReason, pendingWithdrawalPaths: withdrawalPaths,
                                                         removedStagingPaths: removedStagingPaths(),
                                                         pendingCancellation: userCancelled)
                reportUnsavedResult(
                    recordID: recordID,
                    belongsToQueueSession: isReplayingQueuedTransfer || queueSessionRecordIDs.contains(recordID),
                    message: message)
                operationState = .failed
            }
            if !interrupted {
                operationState = .failed
                presentTransferFailure(originalError)
            }
        }
    }

    // A presenter can be unavailable or wait for user input. Neither
    // condition should keep the run, its scopes or the queue open.
    private func presentTransferFailure(_ error: Error) {
        // The paired device that asked gets the reason instead.
        guard !startsForRemote else { return }
        Task { @MainActor [platformManager] in
            await platformManager.presentError(error)
        }
    }

    /// A queue of one card has no queue summary to announce, and its card was
    /// treated as part of a queue when it finished. Send the notice a card
    /// started on its own would get. A problem was already announced.
    private func notifySingleCardQueueFinished() {
        guard queueSessionEnded, !queueFinishNotificationWasPosted,
              queueSessionRecordIDs.count == 1, let id = queueSessionRecordIDs.first,
              !noticedRecordIDs.contains(id),
              let record = transferJournal.records.first(where: { $0.id == id }),
              TransferNotificationDecision.kind(
                record: record,
                in: transferJournal.records,
                queueIsRunning: false,
                isReplayingQueuedTransfer: false,
                notifyAttention: generalSettings.notifyWhenCardNeedsAttention,
                notifyFinish: generalSettings.notifyWhenTransferOrQueueFinishes,
                notifyEachQueuedCard: generalSettings.notifyForEachCardInQueue
              ) == .standaloneFinish else { return }
        queueFinishNotificationWasPosted = true
        afterRunningChecks(of: [id]) {
            // A change found meanwhile may have had its own notice.
            guard !self.noticedRecordIDs.contains(id) else { return }
            self.postFinishNotice(for: record, kind: .standaloneFinish)
        }
    }

    private func finishQueueSessionIfNeeded() {
        let presentation = queuePresentation
        guard queueSessionEnded, presentation.isMultiCard, presentation.headerTitle == nil,
              !queueFinishNotificationWasPosted else { return }
        queueFinishNotificationWasPosted = true
        transferNotifier.post(.queueFinished(
            title: presentation.summaryTitle ?? "Queue",
            tally: presentation.tally.text,
            cards: queueSessionRecordOrder,
            saysSafeToErase: presentation.tally.safeToErase > 0
        ))
    }

    private func addQueueSessionRecord(_ id: UUID) {
        if queueSessionRecordIDs.insert(id).inserted {
            queueSessionRecordOrder.append(id)
        }
    }

    private func persistQueueSession() {
        do { try writeQueueSession() }
        catch { queueMessage = "Could not save queue session: \(error.localizedDescription)" }
    }

    private func persistChangedCards() {
        // The row asks to keep the card now. An old notice must not disagree.
        transferNotifier.withdrawSafeNotices(for: transferJournal.changedIDs.union(transferJournal.unansweredIDs))
        persistQueueSession()
        do { try transferJournal.saveChangedCards() }
        catch { queueMessage = "Could not save that a card changed: \(error.localizedDescription)" }
    }

    private func writeQueueSession() throws {
        guard !queueSessionRecordIDs.isEmpty else { return }
        let knownIDs = queueSessionRecordIDs
        let orderedIDs = queueSessionRecordOrder.filter(knownIDs.contains)
        // A journal write failure can leave the paused row running. If the
        // app exits it will become a new interruption requiring fresh review.
        let reviewed = reviewedQueueAttentionIDs.intersection(knownIDs)
        let settledReviews = reviewed.isEmpty ? reviewed : reviewed.intersection(
            transferJournal.records.lazy.filter { !$0.state.showsInQueue }.map(\.id)
        )
        try transferJournal.saveQueueSession(PersistedQueueSession(
            recordIDs: orderedIDs,
            skippedRecordIDs: skippedQueueAttentionIDs,
            pausedRecordID: queuePausedRecordID,
            ended: queueSessionEnded,
            started: queueSessionStarted,
            reviewedRecordIDs: settledReviews,
            changedRecordIDs: transferJournal.changedIDs.intersection(knownIDs)
        ))
    }

    private func clearQueueSessionState() {
        for id in queueSessionRecordIDs { transferJournal.retireCheck(id) }
        transferNotifier.withdrawSafeNotices(for: queueSessionRecordIDs)
        queueSessionRecordIDs.removeAll()
        queueSessionRecordOrder.removeAll()
        retriesRunAlone.removeAll()
        retryRunEnded = false
        reviewedQueueAttentionIDs.removeAll()
        skippedQueueAttentionIDs.removeAll()
        ejectedQueueSourceIDs.removeAll()
        ejectingQueueSourceIDs.removeAll()
        removedQueueSourceIDs.removeAll()
        #if os(macOS)
        paraShootNotices.removeAll()
        #endif
        queueSessionSourceVolumeIDs.removeAll()
        queuePausedRecordID = nil
        reviewedQueueRecordID = nil
        queueMessage = nil
        queueSessionEnded = false
        queueSessionStarted = false
        queueFinishNotificationWasPosted = false
        queueStopWasRequested = false
        do {
            try transferJournal.clearQueueSession()
        } catch {
            queueMessage = "Could not clear queue session: \(error.localizedDescription)"
        }
    }

    private func endQueueSession() {
        queueIsRunning = false
        queueSessionEnded = true
        queueStopWasRequested = false
        persistQueueSession()
        // The summary counts a card as safe while automatic eject checks it.
        afterRunningChecks(of: ejectCheckIDs.intersection(queueSessionRecordIDs)) {
            self.finishQueueSessionIfNeeded()
        }
        notifySingleCardQueueFinished()
    }

    private func handleAttemptTerminal(recordID: UUID, belongsToQueueSession: Bool? = nil) {
        guard let record = transferJournal.records.first(where: { $0.id == recordID }) else { return }
        if let settled = TransferOutcomePresentation.settledLiveState(for: record),
           operationState != settled {
            operationState = settled
        }
        let safety = TransferLibraryPresentation.safetyState(for: record, in: transferJournal.records)
        #if os(macOS)
        // First, so that the notice and the sound wait for its check.
        if safety == .safeToErase { autoEject(recordID) }
        #endif
        notifyIfTransferEnded(record: record)
        let belongs = belongsToQueueSession
            ?? (isReplayingQueuedTransfer || queueSessionRecordIDs.contains(recordID))
        switch safety {
        case .needsAttention, .failed, .interrupted:
            if TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: transferJournal.records) {
                // Every selected file and requested handoff verified; only
                // reviewed metadata was excluded. Keep whole-card safety
                // conservative without an attention signal or queue pause.
                break
            }
            if belongs {
                pauseQueueAttempt(recordID: recordID, message: record.summary)
            } else {
                standaloneAttentionRecordIDsSinceLaunch.insert(recordID)
                transferSignals.send(.attention)
            }
        case .safeToErase:
            // A check may have withdrawn the verdict since it was saved.
            afterRunningChecks(of: [recordID]) {
                self.transferSignals.send(self.transferJournal.claimWasWithdrawn(recordID) ? .attention : .safeToErase)
            }
        case .copiedNotVerified:
            // Quick mode completed exactly as requested. It remains amber,
            // but it neither pauses a queue nor requests critical attention.
            break
        default:
            break
        }
    }

    /// History could not take the result, so `handleAttemptTerminal` never
    /// saw it. The card needs the same attention as any other that went wrong.
    private func reportUnsavedResult(recordID: UUID, belongsToQueueSession: Bool, message: String) {
        if belongsToQueueSession {
            pauseQueueAttempt(recordID: recordID, message: message)
        } else {
            queueMessage = message
            standaloneAttentionRecordIDsSinceLaunch.insert(recordID)
            transferSignals.send(.attention)
        }
        guard noticedRecordIDs.insert(recordID).inserted else { return }
        let card = transferJournal.records.first { $0.id == recordID }?.title ?? ""
        transferNotifier.post(.resultNotSaved(id: recordID, card: card))
    }

    func pauseQueueAttempt(recordID: UUID, message: String) {
        queueIsRunning = false
        queuePausedRecordID = recordID
        queueMessage = message
        persistQueueSession()
        signalQueueAttentionIfNeeded(for: recordID)
    }

    private func signalQueueAttentionIfNeeded(for id: UUID) {
        guard !reviewedQueueAttentionIDs.contains(id) else { return }
        transferSignals.send(.attention)
    }

    func dismissAttention(for id: UUID) {
        standaloneAttentionRecordIDsSinceLaunch.remove(id)
        if queueSessionRecordIDs.contains(id) {
            reviewedQueueAttentionIDs.insert(id)
            persistQueueSession()
        }
    }

    func clearAutoEjectFailure() { autoEjectFailure = nil }

    func markQueueSourceEjected(_ id: UUID) {
        ejectedQueueSourceIDs.insert(id)
        transferJournal.retireCheck(id, notConnected: true)
    }

    /// The volume can disappear before the ejector returns. Remember that
    /// observation, but only a successful eject can confirm it as "Removed".
    func markQueueSourceRemoved(volumeID: String) {
        for record in transferJournal.records where record.source.volumeID == volumeID
            || record.destinations.contains(where: { $0.volumeID == volumeID }) {
            transferJournal.retireCheck(record.id, notConnected: true)
        }
        let matching = transferJournal.records.filter {
            $0.source.volumeID == volumeID
                && (ejectedQueueSourceIDs.contains($0.id) || ejectingQueueSourceIDs.contains($0.id))
        }.map(\.id)
        guard !matching.isEmpty else { return }
        removedQueueSourceIDs.formUnion(matching)
    }

    func liveVerdictHold(_ id: UUID) -> TransferOutcomePresentation.LiveHold? {
        if ejectedQueueSourceIDs.contains(id) { return .ejected }
        if transferJournal.pendingChecks[id] != nil && canRecheckCard(id) { return .rechecking }
        if transferJournal.notConnectedIDs.contains(id) { return .notConnected }
        return nil
    }

    func hasLiveCardCheck(_ id: UUID) -> Bool {
        transferJournal.hasLiveCheck(id) && !ejectedQueueSourceIDs.contains(id)
            && !removedQueueSourceIDs.contains(id) && !transferJournal.busySourceIDs.contains(id)
    }

    func canRecheckCard(_ id: UUID) -> Bool {
        transferJournal.canRecheck(id) && !ejectedQueueSourceIDs.contains(id)
            && !removedQueueSourceIDs.contains(id) && !transferJournal.busySourceIDs.contains(id)
    }

    func recheckCard(_ id: UUID) async -> Bool {
        // An event-triggered refresh temporarily hides the claim. Never use
        // the refresh itself to authorize an action. Perform a new check.
        while canRecheckCard(id), !Task.isCancelled {
            if transferJournal.pendingChecks[id] != nil {
                do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
                continue
            }
            let unchanged = await transferJournal.recheck(id, using: driveAccessWorker)
            if transferJournal.pendingChecks[id] != nil { continue }
            return unchanged && !Task.isCancelled && hasLiveCardCheck(id)
        }
        return false
    }

    #if os(macOS)
    /// Test seam for automatic eject; production uses the system eject.
    var autoEjector: @Sendable (URL) async -> String? = { await CardEjectService.eject($0) }

    /// Eject a card whose run just saved a safe verdict, whichever window is
    /// open. One try per finished run: a later reconnect or recheck never
    /// ejects. `ejectCheckedCard` rechecks the card and its files first.
    private func autoEject(_ id: UUID) {
        guard autoEjectWhenSafe, !transferJournal.busySourceIDs.contains(id),
              let source = transferJournal.records.first(where: { $0.id == id })?.source else { return }
        let probe = sourceEjectability ?? { CardEjectService.isEjectable($0) }
        ejectCheckIDs.insert(id)
        Task {
            defer { ejectCheckIDs.remove(id) }
            // An internal folder is not a card, so ask before its row says
            // "Ejecting…". A card that can't be opened goes on, because the
            // eject then says what is wrong.
            let isCard = await Task.detached { () -> Bool in
                guard let access = try? source.beginReadAccess() else { return true }
                defer { access.release() }
                return probe(access.url)
            }.value
            guard isCard, autoEjectWhenSafe, !transferJournal.busySourceIDs.contains(id),
                  !ejectedQueueSourceIDs.contains(id) else { return }
            let failure = await ejectCheckedCard(id, onlyIf: { [weak self] url in
                // The check passed, so the notice and the sound can go out.
                self?.ejectCheckIDs.remove(id)
                // Ask again. The choice can change in Settings while the
                // files are being checked.
                guard await Task.detached(operation: { probe(url) }).value else { return false }
                return self?.autoEjectWhenSafe == true
            }, using: autoEjector)
            // One card's success must not hide another card's failure.
            if let failure { autoEjectFailure = failure }
        }
    }

    func ejectQueueSource(
        _ id: UUID,
        using ejector: @Sendable (URL) async -> String? = { await CardEjectService.eject($0) }
    ) async -> String? {
        await ejectCheckedCard(id, onlyIf: { _ in true }, using: ejector)
    }

    /// `proceed` is asked last, just before the eject; false leaves the card
    /// mounted without an error.
    private func ejectCheckedCard(
        _ id: UUID,
        onlyIf proceed: @MainActor (URL) async -> Bool,
        using ejector: @Sendable (URL) async -> String?
    ) async -> String? {
        // An unmount for this card is already running; a second one would
        // clear its ejecting flag early.
        if ejectingQueueSourceIDs.contains(id) { return nil }
        guard let record = transferJournal.records.first(where: { $0.id == id }),
              TransferLibraryPresentation.safetyState(for: record, in: transferJournal.records) == .safeToErase else {
            return "Only a verified card that is safe to erase can be ejected."
        }
        let busyMessage = "Another transfer needs this volume. Wait for it to finish before ejecting."
        guard !transferJournal.busySourceIDs.contains(id) else { return busyMessage }
        let changed = "The card or a backup may have changed. Verify again before ejecting."
        guard canRecheckCard(id) else { return changed }
        // Claim the card before the first await so a second call arriving
        // during prepare is refused; every exit path clears the flag.
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        returningCardCheck.stop()
        #endif
        ejectingQueueSourceIDs.insert(id)
        defer {
            // This also covers a disconnect during bookmark resolution or recheck,
            // before the system eject request was even made.
            if !ejectedQueueSourceIDs.contains(id) { removedQueueSourceIDs.remove(id) }
            ejectingQueueSourceIDs.remove(id)
        }
        let access: LocalTransferAccess
        do {
            access = try await transferJournal.prepareSourceForEjection(
                id: id, using: driveAccessWorker, jobKey: driveJobNamespace + ".eject.\(id)"
            )
            try Task.checkCancellation()
            guard let current = transferJournal.records.first(where: { $0.id == id }),
                  current.source.bookmark == record.source.bookmark,
                  TransferLibraryPresentation.safetyState(for: current, in: transferJournal.records) == .safeToErase else {
                access.release()
                return "The saved transfer changed. Review its results before ejecting."
            }
        } catch {
            return error.localizedDescription
        }
        defer { access.release() }
        // Bookmark resolution may have waited behind another drive job.
        guard !transferJournal.busySourceIDs.contains(id) else { return busyMessage }
        guard await recheckCard(id),
              let latest = transferJournal.records.first(where: { $0.id == id }),
              latest.revision == record.revision,
              TransferLibraryPresentation.safetyState(for: latest, in: transferJournal.records) == .safeToErase
        else { return changed }
        guard await proceed(access.sourceURL) else { return nil }
        guard hasLiveCardCheck(id) else { return changed }
        if let error = await ejector(access.sourceURL) { return error }
        markQueueSourceEjected(id)
        return nil
    }

    /// Ejects only rows that the verified presentation currently marks as
    /// safe, mounted, and not already ejected. One failure never prevents the
    /// remaining safe cards from being attempted.
    func ejectAllSafeQueueSources(
        using ejector: @Sendable (URL) async -> String? = { await CardEjectService.eject($0) }
    ) async -> String? {
        let ids = queuePresentation.ejectableCardIDs
        var failures: [String] = []
        for id in ids {
            let name = transferJournal.records.first(where: { $0.id == id })?.title ?? "Card"
            if let error = await ejectQueueSource(id, using: ejector) {
                failures.append("\(name): \(error)")
            }
        }
        guard !failures.isEmpty else { return nil }
        return "Could not eject " + failures.joined(separator: "; ")
    }

    /// Ejects the source captured by the finished record, never the live
    /// Setup selection. The journal holds the original resource identity
    /// open for the duration of the eject request.
    func ejectOutcomeSource(
        using ejector: @Sendable (URL) async -> String? = { await CardEjectService.eject($0) }
    ) async -> String? {
        guard let id = outcomeRecord?.id else { return "No finished card is available to eject." }
        return await ejectQueueSource(id, using: ejector)
    }

    var outcomeSourceIsEjectable: Bool {
        guard let id = outcomeRecord?.id else { return false }
        return sourceAvailability.availableIDs.contains(id) && !ejectedQueueSourceIDs.contains(id)
            && hasLiveCardCheck(id)
    }
    #endif

    /// The one Start, for every platform's Start button and keyboard
    /// shortcut. A prepared project card starts through
    /// `startProjectOperation()`; with Project chosen and no card prepared
    /// nothing starts (S-2); any other transfer starts only when the
    /// readiness rule allows it; Compare runs the compare.
    func startCurrentMode() async {
        switch currentMode {
        case .copyAndVerify:
            if photographerJobViewModel.hasPreparedIngestAwaitingStart {
                await startProjectOperation()
            } else if usesProjectWorkflow {
                return
            } else if canStartOperation {
                await startOperation()
            }
        case .compareFolders:
            await compareFolders()
        case .masterReport:
            break
        }
    }

    /// Starts a prepared project ingest only after the ordinary transfer
    /// preflight is safe. The project finalizer remains attached through
    /// verification, so completion retains its local evidence on every
    /// platform, and the run uses the job's folder recipe.
    @discardableResult
    func startProjectOperation(onJournalStart: ((UUID) -> Void)? = nil) async -> Bool {
        guard !queueIsRunning, !isProcessingQueue, activeStartID == nil, !isOperationInProgress,
              let preparation = beginStartPreparation() else { return false }
        defer { endStartPreparation(preparation) }
        let generation = selectionGeneration
        let expectedCard = photographerJobViewModel.activeCard?.id
        let expectedMode = verificationMode
        let selectedDestinations = destinationURLs
        let independence = await resolveDestinationIndependence(
            destinations: selectedDestinations,
            names: selectedDestinations.map { DestinationIdentityPresentation.title(for: $0) },
            provider: physicalDiskIdentityProvider
        )
        guard !preparation.cancelled, destinationURLs == selectedDestinations else { return false }
        await waitForReadiness(ofSelection: generation)
        guard !preparation.cancelled, !Task.isCancelled, generation == selectionGeneration, expectedMode == verificationMode,
              expectedCard == photographerJobViewModel.activeCard?.id else { return false }
        destinationIndependence = independence
        guard activeStartID == nil, !isOperationInProgress,
              operationReadinessAssessment.isReady,
              photographerJobViewModel.hasPreparedIngestAwaitingStart,
              let jobID = photographerJobViewModel.activeJob?.id,
              let cardID = photographerJobViewModel.activeCard?.id,
              photographerJobViewModel.preliminaryAnalysis != nil else {
            return false
        }
        guard photographerJobViewModel.beginIngest(
            destinationCount: independence.resolvedIdentityCopyCount,
            storage: independence,
            sourceURL: sourceURL,
            verificationMode: verificationMode
        ) else {
            if startsForRemote { remoteStartProblem = photographerJobViewModel.lastError }
            return false
        }

        let analysis = photographerJobViewModel.preliminaryAnalysis
        // Safety gates count distinct resolved storage groups only. Unresolved
        // identity must not inflate the count, and a resolved group is not
        // proof of a physically separate device.
        let independentDestinationCount = independence.resolvedIdentityCopyCount
        photographerReportFinalizer = { [weak self, weak photographerJobViewModel, jobID, cardID, analysis, independentDestinationCount] results, provenSkippedSourcePaths in
            guard let photographerJobViewModel, let analysis,
                  let state = photographerJobViewModel.projectCardState(jobID: jobID, cardID: cardID),
                  state == .copying || state == .verifying else {
                throw PhotographerReportError.cardNotReady
            }
            // Fail closed if the coordinator is gone: never assume a clean lineage.
            let priorSourceFault = self?.activeRunLineagePreventsSafeClaim ?? true
            let prepared = try photographerJobViewModel.completeIngest(
                jobID: jobID, cardID: cardID, analysis: analysis, results: results,
                independentDestinationCount: independentDestinationCount,
                priorSourceFault: priorSourceFault, provenSkippedSourcePaths: provenSkippedSourcePaths,
                persist: false)
            guard let card = prepared.context?.job.cardIngests.first(where: { $0.id == cardID }) else {
                throw PhotographerReportError.cardNotReady
            }
            let snapshot = try JSONEncoder().encode(card)
            self?.pendingProjectCardSnapshot = snapshot
            self?.pendingProjectFinalization = { [weak photographerJobViewModel] in
                guard let photographerJobViewModel else { throw PhotographerReportError.cardNotReady }
                try photographerJobViewModel.commitPreparedIngest(prepared)
            }
            return prepared
        }
        activeProjectCardID = cardID
        // The job's folder recipe applies to this run only; the saved label
        // stays the user's. (Until now only the Mac applied it.)
        if let renderedRecipe = photographerJobViewModel.renderedRecipe {
            projectRunCameraSettings = PhotographerDestinationResolver.operationSettings(
                base: cameraLabelSettings,
                renderedRecipe: renderedRecipe
            )
        }
        await prepareAndStartOperation(preparation, preResolvedIndependence: independence, onJournalStart: onJournalStart)
        if preparation.cancelled {
            updateProjectLifecycle(for: .cancelled, projectIdentity: ProjectRunIdentity(jobID: jobID, cardID: cardID))
            return false
        }
        // Every terminal state clears `activeProjectCardID`. A start that
        // returned without one must not leave the card copying.
        if activeProjectCardID == cardID, !isOperationInProgress {
            photographerJobViewModel.operationFailed()
            activeProjectCardID = nil
            photographerReportFinalizer = nil
        }
        return true
    }

    /// Cancel was asked for and the transfer has not ended yet.
    var isStopping: Bool { startCancellationRequested && activeStartID != nil && settledStartID == nil }

    /// Identity captured when presenting a delayed cancellation confirmation.
    /// Preparation owns a start ID before the state service admits the run.
    var cancellationTargetID: UUID? {
        if settledStartID != nil { return nil }
        return activeStartID ?? stateService.currentOperationId
    }

    /// A confirmation for an earlier attempt must never cancel its replacement.
    /// The identity check and cancellation stay in one main-actor turn.
    @discardableResult
    func cancelOperation(ifCurrentTargetID targetID: UUID, origin: TransferCancelOrigin = .user) -> Bool {
        guard cancellationTargetID == targetID else { return false }
        cancelOperation(origin: origin)
        return true
    }

    func cancelOperation(origin: TransferCancelOrigin = .user) {
        pendingStart?.cancelled = true
        cancellationOrigin = origin
        SharedLogger.cancelEvent(origin, run: activeStartID ?? stateService.currentOperationId ?? queueInvocationID)
        queueIsRunning = false
        cancelPendingQueueWork()
        if activeStartID != nil {
            startCancellationRequested = true
        }
        // Stop future work (including a pending handoff), but do not cancel
        // the completed project card or overwrite its finished state.
        if settledStartID != nil { return }
        copyVerifyExecutor.cancel()
        if comparisonID != nil {
            comparisonCoordinator.requestCancellation()
        }

        // Report cancellation to error service
        let context = ErrorContext.general(operation: "File Operation", stage: "Cancelled")
        errorService.reportWarning("Operation cancelled by user", context: context)
        errorService.completeErrorTracking()
        stateService.cancelOperation()
        NotificationCenter.default.post(name: .operationCancelledByUser, object: nil)
        
        operationState = .cancelled
        if activeStartID != nil, let context = activeRunContext,
           let id = context.journalRecordID, id == activeJournalRecordID {
            updateProjectLifecycle(for: .cancelled, context: context)
        }
    }

    private func waitForStartPreparation(_ preparation: StartPreparation?, until deadline: ContinuousClock.Instant) async throws {
        guard let preparation else { return }
        while pendingStart === preparation {
            guard ContinuousClock.now < deadline else { throw CancellationSettlementError.preparationPending }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// A quit prompt can outlive the check it describes. Never stop another
    /// check or a newly admitted transfer in response to that prompt.
    func stopCheckForQuit(_ id: UUID, timeout: Duration = .seconds(15)) async throws {
        guard activeCheckID == id else { return }
        if inspectionID == id {
            inspectionTask?.cancel()
        } else {
            comparisonCoordinator.requestCancellation()
        }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while activeCheckID == id {
            guard ContinuousClock.now < deadline else { throw CancellationSettlementError.checkPending }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Requests cancellation, then waits until the running task has unwound,
    /// released its security scopes and durably moved its journal record out
    /// of `.running`. App termination and window closure must await this.
    func cancelOperationAndWaitForSettlement(origin: TransferCancelOrigin = .user,
                                             preparationTimeout: Duration = .seconds(15)) async throws {
        // If a drive is stuck in synchronous setup, decline Quit. Do not
        // release scopes early or put a deadline on a running journal write.
        let deadline = ContinuousClock.now.advanced(by: preparationTimeout)
        let startID = activeStartID
        let recordID = activeJournalRecordID
        let invocationID = queueInvocationID

        let preparation = pendingStart
        preparation?.cancelled = true
        guard startID != nil || isOperationInProgress || queueIsRunning || invocationID != nil || preparation != nil else { return }
        // Queued metadata preparation can own scopes before an engine run or
        // journal admission exists. Invalidate it and await the lease release.
        guard startID != nil || isOperationInProgress else {
            queueIsRunning = false
            if let invocationID {
                cancelPendingQueueWork()
                SharedLogger.cancelEvent(origin, run: invocationID)
                while queueInvocationID == invocationID {
                    guard ContinuousClock.now < deadline else { throw CancellationSettlementError.preparationPending }
                    try await Task.sleep(for: .milliseconds(10))
                }
            }
            try await waitForStartPreparation(preparation, until: deadline)
            return
        }
        cancelOperation(origin: origin)
        try await waitForStartPreparation(preparation, until: deadline)

        if let startID {
            while activeStartID == startID || isOperationInProgress {
                try await Task.sleep(for: .milliseconds(10))
            }
        } else {
            while isOperationInProgress {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        if let invocationID {
            while queueInvocationID == invocationID {
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        guard let recordID else {
            // A natural finish can win the race before cancellation observes
            // the active record. In that case there is no running record left.
            if !transferJournal.hasStoredRunningRecord { return }
            throw CancellationSettlementError.journalRecordMissing
        }
        guard let record = transferJournal.storedRecord(id: recordID) else {
            throw CancellationSettlementError.journalRecordMissing
        }
        guard record.state != .running else {
            throw CancellationSettlementError.journalStillRunning(
                transferJournal.persistenceError ?? queueMessage ?? "The journal still marks the transfer as running."
            )
        }
    }
    
    func pauseOperation(reason: PauseInfo.PauseReason = .userRequested) async {
        guard canPause, let operationID = stateService.currentOperationId else { return }
        
        // Pause the active engine operation.
        if comparisonID != nil {
            comparisonCoordinator.pause()
        } else {
            await platformManager.fileOperations.pauseOperation()
        }

        // Media work may have drained or a new queued attempt may have
        // started while the engine paused. Neither inherits this request.
        guard stateService.currentOperationId == operationID, canPause else { return }

        // Update state service with current progress
        stateService.pauseOperation(reason: reason, currentProgress: progress)
        
        // Update our operation state to match
        operationState = stateService.currentState
        
        // Update capabilities
        stateService.updateCapabilities(canPause: false, canResume: true)
        SharedLogger.info("Operation paused (\(reason))", category: .transfer)
    }
    
    /// iOS ended the background time, or the person pressed Stop on its
    /// banner. Returns what the banner should say, and tells the person,
    /// but not about a pause made earlier. ASC MHL records and reports cannot
    /// be paused; iOS may still suspend BitMatch while it writes them.
    /// The background time outlives a card by a few seconds, so a Check may
    /// be running by now. It is not paused.
    func pauseForEndedBackgroundTime() async -> BackgroundCopyEnd? {
        guard currentMode == .copyAndVerify else { return nil }
        let pausesNow = canPause
        if pausesNow { await pauseOperation(reason: .backgrounded) }
        if case .paused(let info) = operationState {
            if pausesNow, info.reason == .backgrounded { transferNotifier.post(.copyPausedInBackground) }
            return .copyPaused
        }
        // Still running, in a stage that cannot pause.
        guard operationState.canPause else { return nil }
        transferNotifier.post(.copyUnfinishedInBackground)
        return .notFinished
    }

    func resumeOperation() async {
        guard stateService.currentState.canResume else { return }
        
        // Resume the active engine operation.
        if comparisonID != nil {
            comparisonCoordinator.resume()
        } else {
            await platformManager.fileOperations.resumeOperation()
        }
        
        // Update state service
        if stateService.resumeOperation() {
            operationState = stateService.currentState
            
            // Update capabilities
            stateService.updateCapabilities(canPause: true, canResume: false)
            SharedLogger.info("Operation resumed", category: .transfer)
            if currentMode == .copyAndVerify {
                backgroundTaskService.copyDidResume(totalFiles: progress?.totalFiles ?? 0)
            }
        }
    }
    
    private func updateProjectLifecycle(for state: OperationState, context: TransferRunContext) {
        updateProjectLifecycle(for: state, projectIdentity: context.projectIdentity)
    }

    private func updateProjectLifecycle(for state: OperationState, projectIdentity: ProjectRunIdentity?) {
        guard let jobID = projectIdentity?.jobID, let cardID = projectIdentity?.cardID else { return }
        switch state {
        case .verifying:
            photographerJobViewModel.updateProgressStage(.verifying, jobID: jobID, cardID: cardID)
        case .completed(let info):
            if !info.success { photographerJobViewModel.operationFailed(jobID: jobID, cardID: cardID) }
            activeProjectCardID = nil
            photographerReportFinalizer = nil
        case .failed:
            photographerJobViewModel.operationFailed(jobID: jobID, cardID: cardID)
            activeProjectCardID = nil
            photographerReportFinalizer = nil
        case .cancelled:
            photographerJobViewModel.cancelIngest(jobID: jobID, cardID: cardID)
            activeProjectCardID = nil
            photographerReportFinalizer = nil
        default:
            break
        }
    }

    // MARK: - Camera Detection
    
    /// The camera card iPad shows next to the source. The label itself comes
    /// from `cameraLabels`, the same memory-aware path as the Mac.
    /// Only the newest detection may publish. Comparing the URL alone is
    /// not enough: choosing A, then B, then A again would let the first A
    /// scan publish over the later one and clear the in-progress flag early.
    private func startCameraDetection(for url: URL?) {
        cameraDetectionTask?.cancel()
        cameraDetectionGeneration += 1
        let generation = cameraDetectionGeneration
        cameraDetectionTask = Task { @MainActor [weak self] in
            await self?.detectCameraFromSource(url, generation: generation)
        }
    }

    private func detectCameraFromSource(_ url: URL?, generation: Int) async {
        guard let url else {
            detectedCamera = nil
            cameraDetectionInProgress = false
            return
        }
        cameraDetectionInProgress = true
        detectedCamera = nil

        let result = await platformManager.cameraDetection.detectCamera(from: url)

        guard generation == cameraDetectionGeneration, sourceURL == url else { return }
        detectedCamera = result.cameraCard
        cameraDetectionInProgress = false
    }
    
    // MARK: - Folder Comparison (delegated to ComparisonCoordinator)

    func compareFolders() async {
        guard !inspectingBackup, currentMode == .compareFolders else { return }
        // A queued card is still being prepared, before the copy counts as an
        // operation. A check started now would block it and could not be stopped.
        guard !queueIsRunning, !isProcessingQueue, pendingStart == nil, activeStartID == nil else {
            await platformManager.presentAlert(
                title: "A transfer is starting",
                message: "Check these folders when it has finished."
            )
            return
        }
        if checkAgainst == .savedChecksums {
            await checkSavedChecksums()
            return
        }
        guard let left = leftURL, let right = rightURL else {
            await platformManager.presentAlert(
                title: "Invalid Selection",
                message: "Please select both folders to compare."
            )
            return
        }

        // Every entry point (buttons, ⌘R, tests) gets the same block as the
        // screen: a folder compared with itself or its own parent or child
        // would report a false match.
        if let block = CompareBlock.check(left: left, right: right) {
            await platformManager.presentAlert(title: "Can't compare these folders", message: block.message)
            return
        }

        guard !isOperationInProgress else { return }
        let comparedMode = verificationMode
        let operationID = UUID()
        comparisonID = operationID
        defer { if comparisonID == operationID { comparisonID = nil } }
        isOperationInProgress = true
        lastOperationWasCompare = true
        stateService.startOperation(
            id: operationID,
            sourceURL: left,
            destinationURLs: [right],
            totalFiles: leftFolderInfo?.fileCount ?? 0,
            totalBytes: leftFolderInfo?.totalSize ?? 0,
            verificationMode: comparedMode.rawValue,
            mode: "check"
        )
        stateService.updateCapabilities(canPause: true, canResume: false)
        results = []
        clearCompareOutcome()
        errorService.clearCurrentErrors()
        progress = OperationProgress(
            overallProgress: 0.0,
            currentFile: nil,
            filesProcessed: 0,
            totalFiles: 0,
            currentStage: .preparing,
            speed: nil)

        do {
            let folders = try await beginCheckedFolders([left, right])
            let stats = try await TransferDiagnostics.$runID.withValue(operationID) {
                try await comparisonCoordinator.compareFolders(
                    left: left,
                    right: right,
                    verificationMode: comparedMode,
                    onProgress: { [weak self] prog in
                        self?.progress = prog
                    }
                )
            }
            try await requireStillThere(folders)
            if Task.isCancelled || comparisonCoordinator.isCancellationRequested {
                throw CancellationError()
            }
            guard leftURL == left, rightURL == right, verificationMode == comparedMode else {
                isOperationInProgress = false
                stateService.cancelOperation(operationId: operationID)
                operationState = .notStarted
                progress = nil
                return
            }
            self.lastCompareStats = stats
            checkedFolders = folders
            lastCheckedAt = Date()
            lastCompareEnd = .completed
            isOperationInProgress = false
            // Only a content match over at least one file is verified.
            // Use the screen's rules for empty, Quick and unsupported entries.
            let outcome = CompareOutcome.completed(stats: stats, mode: comparedMode)
            let verdict = CompareVerdictPresentation.make(
                outcome, leftName: "source", rightName: "destination", mode: comparedMode, stats: stats
            )
            stateService.completeOperation(
                operationId: operationID,
                info: OperationCompletionInfo(
                    success: outcome == .match,
                    message: outcome == .differ ? verdict.announcement : verdict.title
                )
            )
            return
        } catch is CancellationError {
            isOperationInProgress = false
            if comparisonCoordinator.isCancellationRequested {
                stateService.cancelOperation(operationId: operationID)
                lastCompareEnd = .cancelled
            } else {
                SharedLogger.transferEvent(.parentCancelled, run: operationID, taskCancelled: Task.isCancelled)
                stateService.failOperation(operationId: operationID)
                lastCompareEnd = .failed("Comparison interrupted unexpectedly.")
            }
            return
        } catch {
            isOperationInProgress = false
            stateService.failOperation(operationId: operationID)
            lastCompareEnd = .failed(error.localizedDescription)
            await platformManager.presentError(error)
            return
        }
    }

    private func checkSavedChecksums() async {
        guard let root = leftURL,
              let discovery = savedChecksumDiscovery,
              discovery.root.path == root.standardizedFileURL.resolvingSymlinksKeepingCase().path,
              !isOperationInProgress else { return }

        let operationID = UUID()
        comparisonID = operationID
        defer { if comparisonID == operationID { comparisonID = nil } }
        isOperationInProgress = true
        lastOperationWasCompare = true
        stateService.startOperation(
            id: operationID,
            sourceURL: root,
            destinationURLs: [],
            totalFiles: discovery.expectedFiles.count,
            totalBytes: 0,
            verificationMode: "saved-checksums",
            mode: "check"
        )
        stateService.updateCapabilities(canPause: true, canResume: false)
        results = []
        clearCompareOutcome()
        errorService.clearCurrentErrors()
        progress = OperationProgress(
            overallProgress: 0,
            currentFile: nil,
            filesProcessed: 0,
            totalFiles: discovery.expectedFiles.count,
            currentStage: .preparing,
            speed: nil
        )

        do {
            let folders = try await beginCheckedFolders([root])
            let result = try await comparisonCoordinator.checkSavedChecksums(
                discovery: discovery,
                onProgress: { [weak self] in self?.progress = $0 }
            )
            try await requireStillThere(folders)
            if Task.isCancelled || comparisonCoordinator.isCancellationRequested { throw CancellationError() }
            guard leftURL == root, checkAgainst == .savedChecksums else {
                isOperationInProgress = false
                stateService.cancelOperation(operationId: operationID)
                operationState = .notStarted
                progress = nil
                return
            }
            checkedFolders = folders
            lastCheckedAt = Date()
            lastSavedChecksumResult = result
            lastCompareEnd = .completed
            isOperationInProgress = false
            let message = CompareVerdictPresentation.makeSaved(result).title
            stateService.completeOperation(
                operationId: operationID,
                info: OperationCompletionInfo(success: result.isIntact, message: message)
            )
        } catch is CancellationError {
            isOperationInProgress = false
            if comparisonCoordinator.isCancellationRequested {
                stateService.cancelOperation(operationId: operationID)
                lastCompareEnd = .cancelled
            } else {
                SharedLogger.transferEvent(.parentCancelled, run: operationID, taskCancelled: Task.isCancelled)
                stateService.failOperation(operationId: operationID)
                lastCompareEnd = .failed("Comparison interrupted unexpectedly.")
            }
        } catch {
            isOperationInProgress = false
            stateService.failOperation(operationId: operationID)
            lastCompareEnd = .failed(error.localizedDescription)
            await platformManager.presentError(error)
        }
    }
    
    // MARK: - Completion Export (same record as history)

    /// Builds the completion export from the finished transfer's journal record:
    /// authoritative per-file results, verification mode, project provenance, and
    /// the ASC MHL request flag. Callers present real save/share UI and surface
    /// thrown errors instead of opening a temporary summary elsewhere.
    func completionExportDocument(asCSV: Bool) throws -> TransferHistoryDocument {
        guard let id = activeJournalRecordID,
              let record = transferJournal.records.first(where: { $0.id == id }),
              record.state != .queued, record.state != .running else {
            throw CompletionExportError.noFinishedTransfer
        }
        return try TransferHistoryDocument(record: record, history: transferJournal.records, asCSV: asCSV)
    }
    
    // MARK: - Mode Management

    /// Decision C-2: no mode switch while anything runs, on any platform.
    var isModeSwitchLocked: Bool {
        inspectingBackup || pendingStart != nil || ModeSwitchPolicy.isLocked(isOperationInProgress: isOperationInProgress, queueIsRunning: queueIsRunning)
    }

    func switchMode(to mode: AppMode) {
        guard !isModeSwitchLocked else { return }
        currentMode = mode
    }

    /// The active journal record used by transfer menu policy and presentation
    /// adapters. Nil after `resetForNewOperation()`.
    var outcomeRecord: LocalTransferRecord? {
        guard let id = activeJournalRecordID else { return nil }
        return transferJournal.records.first { $0.id == id }
    }

    /// "New transfer" on the outcome screen, on every platform (decision
    /// O-1): the next card usually goes to the same backups, and keeping the
    /// old source risks copying the same card again by accident.
    /// What Speed in Settings goes by: Setup, the choice an edit puts back
    /// when it ends, and the cards that wait.
    var speedMode: VerificationMode {
        let waiting = transferJournal.records.filter {
            queueSessionRecordIDs.contains($0.id) && $0.state == .queued
        }.map(\.verificationMode)
        let setup = [verificationMode, composerBeforeEditing?.verificationMode].compactMap { $0 }
        return SpeedChoice.mode(for: setup + waiting)
    }

    /// Whether cards of this queue are still waiting for their turn.
    var queueHasWaitingCards: Bool {
        transferJournal.records.contains {
            queueSessionRecordIDs.contains($0.id) && $0.state == .queued
        }
    }

    func startNewTransfer() {
        // A stopped queue with cards still waiting keeps its session, or
        // those cards would be stranded without a Resume Queue action.
        if !queueHasWaitingCards && (queueSessionEnded || !hasUnresolvedQueueRecords) {
            clearQueueSessionState()
        }
        let reviewedSetup = reviewedSelectionSnapshot
        reviewedSelectionSnapshot = nil
        reviewedQueueRecordID = nil
        resetForNewOperation()
        sourceURL = nil
        if let reviewedSetup {
            isReplayingQueuedTransfer = true
            isLoadingRecordChoices = true
            destinationURLs = reviewedSetup.destinations
            verificationMode = reviewedSetup.verificationMode
            isReplayingQueuedTransfer = false
            isLoadingRecordChoices = false
        }
        standaloneAttentionRecordIDsSinceLaunch.removeAll()
    }

    func resetForNewOperation() {
        results = []
        progress = nil
        liveProgress.ioProgress = nil
        liveProgress.updateActivity(.reset)
        progressPresentation.reset()
        lastPresentedBytes = 0
        presentedDestinationCount = nil
        operationState = .notStarted
        currentOperation = nil
        activeJournalRecordID = nil
        activeRunContext = nil
    }

    func saveVerificationMode() {
        guard savesChoices else { return }
        defaults.set(verificationMode.rawValue, forKey: "lastVerificationMode")
    }

    // MARK: - Computed Properties

    var canStartOperation: Bool {
        guard !inspectingBackup, !hasUnresolvedQueueRecords else { return false }
        switch currentMode {
        case .copyAndVerify:
            return operationReadinessAssessment.isReady && !isOperationInProgress
        case .compareFolders:
            guard let leftURL, !isOperationInProgress else { return false }
            if checkAgainst == .savedChecksums {
                return savedChecksumDiscovery != nil && savedChecksumAvailability.hasRecords
            }
            guard let rightURL else { return false }
            return CompareBlock.check(left: leftURL, right: rightURL) == nil
        case .masterReport:
            return currentOperation != nil && !isOperationInProgress
        }
    }
    
    // MARK: - Timing Computed Properties
    
    var operationDuration: String? {
        return timingService.currentTiming?.formattedDuration
    }
    
    // MARK: - Error Computed Properties
    
    var currentErrors: [ErrorReport] {
        return errorService.currentErrors
    }
    
    var errorSummary: ErrorSummary? {
        return errorService.errorSummary
    }
    
    var hasErrors: Bool {
        return !errorService.currentErrors.isEmpty
    }
    
    var hasCriticalErrors: Bool {
        return errorService.getCriticalErrors().count > 0
    }
    
    var errorCount: Int {
        return errorService.currentErrors.filter { $0.category != .warning }.count
    }
    
    var warningCount: Int {
        return errorService.currentErrors.filter { $0.category == .warning }.count
    }
    
    // MARK: - Pause/Resume Computed Properties
    
    var canPause: Bool {
        TransferProgressPresentation.canPause(
            state: stateService.currentState,
            stage: progress?.currentStage
        )
    }
    
    var canResume: Bool {
        return stateService.currentState.canResume
    }
    
    var isPaused: Bool {
        return stateService.currentState.isPaused
    }
    
    var pauseResumeCapabilities: PauseResumeCapabilities {
        return stateService.pauseResumeCapabilities
    }
    
    // MARK: - Folder Info Computed Properties

    func getFolderInfo(for url: URL) -> EnhancedFolderInfo? {
        return folderInfoService.getFolderInfo(for: url)
    }

    func isFolderInfoLoading(for url: URL) -> Bool {
        return folderInfoService.isFolderInfoLoading(for: url)
    }
    
    private nonisolated static func driveCapacity(for url: URL) -> Int64? {
        do {
            let values = try url.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeAvailableCapacityKey,
            ])
            guard values.volumeAvailableCapacityForImportantUsage != nil
                    || values.volumeAvailableCapacity != nil else { return nil }
            return SafetyValidator.resolvedAvailableSpace(
                importantUsage: values.volumeAvailableCapacityForImportantUsage,
                standardCapacity: values.volumeAvailableCapacity
            )
        } catch {
            return nil
        }
    }
    
    /// Whether a transfer may start, and why not. One rule on every platform
    /// (thesis decision): the Mac's stricter check, with the runtime's space
    /// margin. See `OperationReadinessAssessment.assess`.
    var operationReadinessAssessment: OperationReadinessAssessment {
        OperationReadinessAssessment(
            transferReadiness,
            hasDestinations: !destinationURLs.isEmpty
        )
    }

    /// The one readiness rule (`TransferReadiness`, UI plan step 4.5) for
    /// the current selection, with this disk's free space and writability.
    var transferReadiness: TransferReadiness {
        if isCommittingSelection {
            return TransferReadiness(status: .analysing, blockers: [], warnings: cachedReadiness.warnings)
        }
        return cachedReadiness
    }

    var alreadyBackedUpLine: String? {
        guard let fingerprint = folderInfoService.sourceFingerprint,
              let record = transferJournal.matchingVerifiedRecord(sourceFingerprint: fingerprint),
              let endedAt = record.endedAt else { return nil }
        guard !transferJournal.changedForGoodIDs.contains(record.id) else {
            return "Copied \(Self.priorBackupDate(endedAt)), but the card or a backup has changed since. Copy this card again."
        }
        // Say nothing reassuring about a card History says to keep.
        guard !transferJournal.changedIDs.contains(record.id),
              !SourceFaultLineage.assess(for: record, in: transferJournal.records).preventsSafeToEraseClaim
        else { return nil }
        let names = record.destinations.map { DestinationIdentityPresentation.title(for: $0.url) }
        return Self.priorBackupLine(destinationNames: names, endedAt: endedAt)
    }

    static func priorBackupLine(
        destinationNames names: [String],
        endedAt: Date,
        now: Date = Date()
    ) -> String {
        "Backed up before to \(Self.joinedNames(names)) on \(priorBackupDate(endedAt, now: now))"
    }

    private static func priorBackupDate(_ endedAt: Date, now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = Calendar.current.isDate(endedAt, equalTo: now, toGranularity: .year)
            ? "MMM d"
            : "MMM d, yyyy"
        return formatter.string(from: endedAt)
    }

    private static func joinedNames(_ names: [String]) -> String {
        switch names.count {
        case 0: return "a verified destination"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + ", and \(names.last ?? "")"
        }
    }
    
}

// MARK: - Supporting Types for Enhanced Folder Display

struct OperationReadinessAssessment {
    let isReady: Bool
    /// Everything in the way, including "not chosen yet".
    let issues: [String]
    let warnings: [String]
    /// Only real findings: `issues` without the two "not chosen yet" lines,
    /// which the setup screens show as the next step instead.
    var blockingIssues: [String] = []
    /// The source scan has not finished. Not an issue (nothing is wrong),
    /// but Start waits for it.
    var isAnalysing = false
    
    var hasIssues: Bool { !issues.isEmpty }
    var hasWarnings: Bool { !warnings.isEmpty }
    
    var statusIcon: String {
        if !isReady { return "exclamationmark.triangle.fill" }
        if hasWarnings { return "exclamationmark.triangle" }
        return "checkmark.circle.fill"
    }
    
    var statusColor: Color {
        if !isReady { return .red }
        if hasWarnings { return .orange }
        return .green
    }
    
    var statusMessage: String {
        if !isReady && issues.isEmpty && isAnalysing {
            return "Analyzing source…"
        }
        if !isReady {
            return "Cannot start: \(issues.joined(separator: ", "))"
        }
        if hasWarnings {
            return "Ready with warnings: \(warnings.joined(separator: ", "))"
        }
        return "Ready to start"
    }
}

extension OperationReadinessAssessment {
    static let noSourceIssue = TransferReadiness.noSourceIssue
    static let noDestinationIssue = TransferReadiness.noDestinationIssue

    /// The one readiness rule, `TransferReadiness.assess`, in the shape
    /// Start, ⌘R and the dev tools read. `isWritable` defaults to "yes" so
    /// callers that do not inspect the disk (tests with made-up paths) keep
    /// the rest of the rule.
    static func assess(
        source: URL?,
        sourceFileCount: Int? = nil,
        sourceBytes: Int64?,
        isAnalysingSource: Bool,
        destinations: [URL],
        settings: CameraLabelSettings,
        verificationMode: VerificationMode,
        availableBytes: (URL) -> Int64?,
        isWritable: (URL) -> Bool = { _ in true }
    ) -> OperationReadinessAssessment {
        let readiness = TransferReadiness.assess(
            source: source,
            sourceFileCount: sourceFileCount,
            sourceBytes: sourceBytes,
            isAnalysingSource: isAnalysingSource,
            destinations: destinations,
            settings: settings,
            verificationMode: verificationMode,
            availableBytes: availableBytes,
            isWritable: isWritable
        )
        return OperationReadinessAssessment(
            readiness,
            hasDestinations: !destinations.isEmpty
        )
    }

    /// "Not chosen yet" stays in `issues` (so `isReady` and the dev tools
    /// see it) but never in `blockingIssues`.
    init(_ readiness: TransferReadiness, hasDestinations: Bool) {
        let setupIssues: [String]
        switch readiness.status {
        case .needsSource:
            setupIssues = [TransferReadiness.noSourceIssue]
        default:
            setupIssues = hasDestinations ? [] : [TransferReadiness.noDestinationIssue]
        }
        let issues = setupIssues + readiness.blockers
        self.init(
            isReady: readiness.isReady,
            issues: issues,
            warnings: readiness.status == .needsSource ? [] : readiness.warnings,
            blockingIssues: readiness.blockers,
            isAnalysing: readiness.status == .analysing
        )
    }
}

extension SharedAppCoordinator: RemoteSurface {
    var projectStation: SharedAppCoordinator? { self }
    var remoteSelectionGeneration: Int { selectionGeneration }
    /// The Setup screen's prepared selection, so a remote choice gets the
    /// same staged check, policy, project lock and worker. Discovery
    /// bookkeeping is a platform view's concern and is not repeated here.
    private var remoteLocationSelection: SetupLocationSelection {
        SetupLocationSelection(
            coordinator: self,
            addBackup: { [weak self] in self?.addDestination($0) },
            removeBackup: { [weak self] in self?.removeDestinationFolder($0) }
        )
    }

    func chooseSourcePrepared(_ url: URL, worker: DriveAccessWorker, jobKey: String, check: RemoteChoiceCheck?) async throws -> [String] {
        try await remoteLocationSelection.chooseSourcePrepared(url, worker: worker, jobKey: jobKey, check: check)
    }

    func addBackupsPrepared(_ urls: [URL], worker: DriveAccessWorker, jobKey: String, check: RemoteChoiceCheck?) async throws -> [String] {
        try await remoteLocationSelection.addBackupsPrepared(urls, worker: worker, jobKey: jobKey, check: check)
    }
}
