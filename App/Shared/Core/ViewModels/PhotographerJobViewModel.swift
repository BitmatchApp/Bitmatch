import Combine
import Foundation
import BitMatchEngine

struct DuplicateCardWarning: Equatable, Sendable {
    let jobID: UUID
    let cardIngestID: UUID
    let fingerprint: String
    let message: String

    var priorJobID: UUID { jobID }
    var priorCardIngestID: UUID { cardIngestID }
}

enum FolderLayerMoveDirection: Sendable {
    case up
    case down
}

@MainActor
final class PhotographerJobViewModel: ObservableObject {
    private static let preparationWorker = DriveAccessWorker(maxConcurrent: 2, maxQueued: 8, useBlockingThreads: true)
    typealias PreliminaryAnalyzer = @Sendable ([FileEntry]) throws -> CardAnalysis
    typealias ConfirmedAnalyzer = @Sendable ([ResultRow]) throws -> String
    typealias EntryEnumerator = @Sendable (URL, @Sendable () throws -> Void) throws -> [FileEntry]

    @Published private(set) var jobs: [PhotographerJob] = []
    @Published private(set) var presets: [PhotographerPreset] = []
    @Published private(set) var remoteProfiles: [RemoteDestinationProfile] = []
    @Published var activeJob: PhotographerJob?
    @Published var selectedPhotographerID: UUID?
    @Published var cameraName = ""
    /// The last camera name the setup form filled in by itself. Kept here
    /// because the form's own state is lost when its screen is replaced.
    private var automaticSetupCameraName: String?
    /// The name the person typed for the last card they set up here, if any.
    private var typedSetupCameraName: String?
    @Published private(set) var activeCardDraft: CardIngest?
    @Published private(set) var pendingProjectRetry: LocalTransferRecord.ProjectRetry?
    @Published private(set) var renderedRecipe: RenderedFolderRecipe?
    @Published private(set) var preliminaryAnalysis: CardAnalysis?
    @Published private(set) var duplicateWarning: DuplicateCardWarning?
    @Published private(set) var lastError: String?
    @Published var draftRecipe = FolderRecipe.wedding
    @Published private(set) var selectedWorkflow: ProjectWorkflow = .photography
    @Published var focusedCardIngestID: UUID?
    @Published private(set) var dashboardJobID: UUID?
    @Published private(set) var isPreparing = false
    @Published private(set) var preparationError: String?

    var activeCard: CardIngest? {
        guard let id = activeCardDraft?.id else { return nil }
        return activeJob?.cardIngests.first { $0.id == id }
    }

    func projectCardState(jobID: UUID, cardID: UUID) -> PhotographerLocalState? {
        jobForRun(jobID)?.cardIngests.first(where: { $0.id == cardID })?.localState
    }

    /// A photographer card changes the transfer contract only while it is
    /// deliberately prepared and waiting to begin. Completed or failed cards
    /// remain visible in the dashboard, but never block ordinary transfers.
    var hasPreparedIngestAwaitingStart: Bool {
        activeCard?.localState == .notStarted
    }

    /// The earlier-card warning for Setup. It is about the card that was
    /// prepared, so it is gone once that card was cancelled or started, or
    /// another card or project was chosen. The report keeps `duplicateWarning`.
    var setupDuplicateWarning: DuplicateCardWarning? {
        guard hasPreparedIngestAwaitingStart, !sourcePreparationInvalidated,
              preparedSourcePath == currentSourcePath else { return nil }
        return duplicateWarning
    }

    /// A project type describes the evidence already recorded for its media.
    /// It remains editable until the first package is prepared.
    var isWorkflowLocked: Bool {
        !(activeJob?.cardIngests.isEmpty ?? true)
    }

    var dashboardJob: PhotographerJob? {
        guard let dashboardJobID else { return activeJob }
        if activeJob?.id == dashboardJobID { return activeJob }
        return jobs.first { $0.id == dashboardJobID }
    }

    private var recoveryTransferRecords: [LocalTransferRecord] = []
    private var recoveryHistoryAvailable: Bool?
    // Initial loading can precede History injection. Retain the original card
    // until reconciliation has had a chance to apply its terminal record.
    private var unsettledCardsAtLoad: [UUID: CardIngest] = [:]
    private let store: any PhotographerJobStore
    private let now: () -> Date
    private let preliminaryAnalyzer: PreliminaryAnalyzer
    private let confirmedAnalyzer: ConfirmedAnalyzer
    private let entryEnumerator: EntryEnumerator
    private let remoteBackupCoordinator: any ProjectRemoteCoordinator
    private var preparedSourcePath: String?
    private var currentSourcePath: String?
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    var preparedRoll: ProductionRollDraft? { preparedSetupSignature?.productionRoll }
    #endif
    private var preparedSetupSignature: PhotographerSetupSignature?
    private var currentSetupSignature: PhotographerSetupSignature?
    private var sourcePreparationInvalidated = false
    private var setupPreparationInvalidated = false
    private var setupTask: Task<Void, Never>?
    private var setupGeneration = UUID()
    private let preparationWorkerKey = "project-preparation-\(UUID().uuidString)"

    init(
        store: any PhotographerJobStore,
        now: @escaping () -> Date = Date.init,
        preliminaryAnalyzer: @escaping PreliminaryAnalyzer = { try PhotographerCardAnalyzer.preliminaryAnalysis(entries: $0) },
        confirmedAnalyzer: @escaping ConfirmedAnalyzer = { try PhotographerCardAnalyzer.confirmedFingerprint(results: $0) },
        entryEnumerator: @escaping EntryEnumerator = { url, check in try CardSource.enumerateRegularFiles(base: url, checkCancellation: check) },
        remoteBackupCoordinator: (any ProjectRemoteCoordinator)? = nil,
        workflowDefaults: UserDefaults = .standard,
        recoveryRecords: [LocalTransferRecord] = [],
        historyAvailable: Bool? = nil
    ) {
        self.store = store
        self.workflowDefaults = workflowDefaults
        self.now = now
        self.preliminaryAnalyzer = preliminaryAnalyzer
        self.confirmedAnalyzer = confirmedAnalyzer
        self.entryEnumerator = entryEnumerator
        self.recoveryTransferRecords = recoveryRecords
        self.recoveryHistoryAvailable = historyAvailable ?? (recoveryRecords.isEmpty ? nil : true)
        #if os(macOS)
        self.remoteBackupCoordinator = remoteBackupCoordinator ?? RemoteBackupCoordinator(store: store)
        #else
        self.remoteBackupCoordinator = remoteBackupCoordinator ?? UnavailableRemoteProjectCoordinator(store: store)
        #endif
        loadJobs()
        loadPresets()
        loadRemoteProfiles()
        if !store.isAvailable {
            store.whenAvailable { [weak self] in
                guard let self else { return }
                self.loadJobs()
                self.loadPresets()
                self.loadRemoteProfiles()
            }
        }
    }

    func createWeddingJob(clientName: String, jobName: String, eventDate: Date) {
        let timestamp = now()
        let job = PhotographerJob(
            id: UUID(),
            eventDate: eventDate,
            clientName: clientName,
            jobName: jobName,
            eventType: .wedding,
            photographers: [],
            recipe: draftRecipe,
            requiredLocalCopyCount: 2,
            cardIngests: [],
            workflow: selectedWorkflow,
            createdAt: timestamp,
            updatedAt: timestamp
        )
        do {
            try persistThrowing(job)
            dashboardJobID = job.id
            clearCardPreparation()
        } catch {
            lastError = error.localizedDescription
        }
    }

    private let workflowDefaults: UserDefaults
    nonisolated static let lastWorkflowKey = "BitMatchLastProjectWorkflow"

    /// Most people use one project type: the last one chosen, or the first
    /// option on a first launch. An open project's own workflow still wins.
    private var rememberedWorkflow: ProjectWorkflow {
        workflowDefaults.string(forKey: Self.lastWorkflowKey)
            .flatMap(ProjectWorkflow.init(rawValue:)) ?? ProjectWorkflow.allCases[0]
    }

    func selectWorkflow(_ workflow: ProjectWorkflow) {
        guard selectedWorkflow != workflow else { return }

        guard !isWorkflowLocked else {
            preparationError = "Project type is fixed after the first media package is prepared."
            return
        }
        selectedWorkflow = workflow
        workflowDefaults.set(workflow.rawValue, forKey: Self.lastWorkflowKey)
        draftRecipe = workflow.defaultRecipe
        setupPreparationInvalidated = true
        setupTask?.cancel()
        setupTask = nil
        isPreparing = false
        pendingProjectRetry = nil
        activeCardDraft = nil
        renderedRecipe = nil
        preliminaryAnalysis = nil
        preparationError = nil

        if var job = activeJob {
            job.workflow = workflow
            job.recipe = draftRecipe
            do {
                try persistThrowing(job)
            } catch {
                lastError = error.localizedDescription
            }
        }
    }

    func prepareCard(
        photographerName: String,
        cameraName: String,
        sourceDisplayName: String? = nil,
        analysis: CardAnalysis,
        draftSignature: PhotographerSetupSignature? = nil
    ) throws {
        guard var job = activeJob else {
            throw PhotographerJobViewModelError.noActiveJob
        }

        let photographer = identity(named: photographerName, in: job)
        if !job.photographers.contains(where: { $0.id == photographer.id }) {
            job.photographers.append(photographer)
        }

        let pendingIndex = activeCardDraft.flatMap { draft in
            job.cardIngests.firstIndex { $0.id == draft.id && $0.localState == .notStarted }
        }
        let pendingCard = pendingIndex.map { job.cardIngests[$0] }
        let cardNumber = pendingCard?.provenance.cardNumber
            ?? nextCardNumber(cameraName: cameraName, in: job)
        let rendered: RenderedFolderRecipe
        if let retry = pendingProjectRetry, let pendingCard {
            guard job.id == retry.jobID, pendingCard.id == retry.cardID,
                  pendingCard.provenance.photographerID == photographer.id,
                  pendingCard.provenance.cameraName == cameraName else {
                throw PhotographerJobViewModelError.staleRetry
            }
            // Identity alone cannot distinguish a reused card. The preliminary
            // inventory is a drift check, never proof of matching file bytes.
            guard let fingerprint = pendingCard.provenance.preliminaryFingerprint,
                  !fingerprint.isEmpty, fingerprint == analysis.fingerprint else {
                throw PhotographerJobViewModelError.changedRetrySource
            }
            guard let components = PathContainment.validatedRelativeComponents(pendingCard.renderedRelativePath) else {
                throw PhotographerJobViewModelError.staleRetry
            }
            rendered = RenderedFolderRecipe(components: components)
        } else {
            func ordinaryRoute() throws -> RenderedFolderRecipe {
                try FolderRecipeRenderer.render(job.recipe, context: FolderRecipeContext(
                    eventDate: job.eventDate, jobName: job.jobName, photographer: photographer.name,
                    camera: cameraName, cardNumber: cardNumber))
            }
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            if let roll = draftSignature?.productionRoll {
                guard job.workflow == .videoDIT, let draftSignature,
                      draftSignature.jobName.utf8.elementsEqual(job.jobName.utf8),
                      draftSignature.cameraName.utf8.elementsEqual(cameraName.utf8) else { throw PhotographerJobViewModelError.invalidRoll }
                let route: ProductionFolderPreview
                let collision: Int?
                do {
                    route = try roll.preview(job: job.jobName, camera: cameraName)
                    let planned = try job.cardIngests.filter { $0.id != pendingCard?.id }.map { card in
                        guard let path = PathContainment.validatedRelativeComponents(card.renderedRelativePath) else {
                            throw PhotographerJobViewModelError.invalidRoll
                        }
                        return path
                    }
                    collision = try route.firstConflict(in: planned)
                } catch { throw PhotographerJobViewModelError.invalidRoll }
                rendered = RenderedFolderRecipe(components: route.components)
                if collision != nil { throw PhotographerJobViewModelError.duplicatePackageRoute(rendered.relativePath) }
            } else {
                rendered = try ordinaryRoute()
            }
            #else
            rendered = try ordinaryRoute()
            #endif
        }
        if job.cardIngests.contains(where: { card in
            card.id != pendingCard?.id
                && portablePackageRoute(card.renderedRelativePath)
                    == portablePackageRoute(rendered.relativePath)
        }) {
            throw PhotographerJobViewModelError.duplicatePackageRoute(rendered.relativePath)
        }
        let warning = duplicateWarning(
            for: analysis.fingerprint,
            excludingCardID: pendingCard?.id
        )
        let card = CardIngest(
            id: pendingCard?.id ?? UUID(),
            provenance: CardProvenance(
                photographerID: photographer.id,
                photographerName: photographer.name,
                cameraName: cameraName,
                cardNumber: cardNumber,
                preliminaryFingerprint: analysis.fingerprint,
                confirmedFingerprint: nil
            ),
            sourceDisplayName: sourceDisplayName ?? "Card " + String(cardNumber),
            renderedRelativePath: rendered.relativePath,
            localState: .notStarted,
            startedAt: nil,
            locallySafeAt: nil,
            fileCount: analysis.fileCount,
            totalBytes: analysis.totalBytes
        )

        if let pendingIndex {
            job.cardIngests[pendingIndex] = card
        } else {
            job.cardIngests.append(card)
        }
        try persistThrowing(job)
        dashboardJobID = job.id
        selectedPhotographerID = photographer.id
        self.cameraName = cameraName
        if pendingCard == nil { pendingProjectRetry = nil }
        activeCardDraft = card
        renderedRecipe = rendered
        preliminaryAnalysis = analysis
        duplicateWarning = warning
        var signature = PhotographerSetupSignature(
            clientName: job.clientName,
            jobName: job.jobName,
            eventDate: job.eventDate,
            photographerName: photographer.name,
            cameraName: cameraName,
            cardNumber: cardNumber,
            recipe: job.recipe
        )
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        signature.productionRoll = pendingProjectRetry == nil ? draftSignature?.productionRoll : nil
        #endif
        currentSetupSignature = signature
        preparedSetupSignature = signature
    }

    func prepareCard(
        photographerName: String,
        cameraName: String,
        sourceURL: URL,
        setupSignature: PhotographerSetupSignature,
        analysis: CardAnalysis
    ) throws {
        currentSetupSignature = setupSignature
        currentSourcePath = standardizedPath(sourceURL)
        try prepareCard(
            photographerName: photographerName,
            cameraName: cameraName,
            sourceDisplayName: VolumeRoute.cardName(for: sourceURL),
            analysis: analysis, draftSignature: setupSignature
        )
        preparedSourcePath = standardizedPath(sourceURL)
        let actualSignature = preparedSetupSignature ?? setupSignature
        preparedSetupSignature = actualSignature
        currentSetupSignature = actualSignature
        sourcePreparationInvalidated = false
        setupPreparationInvalidated = false
    }

    func prepareDraftCard(
        clientName: String,
        jobName: String,
        eventDate: Date,
        photographerName: String,
        cameraName: String,
        sourceDisplayName: String,
        entries: [FileEntry]
    ) throws {
        if var job = activeJob,
           job.clientName == clientName,
           job.jobName == jobName,
           job.eventDate == eventDate,
           job.eventType == .wedding {
            job.recipe = draftRecipe
            job.workflow = selectedWorkflow
            try persistThrowing(job)
        } else {
            createWeddingJob(clientName: clientName, jobName: jobName, eventDate: eventDate)
        }
        try prepareCard(
            photographerName: photographerName,
            cameraName: cameraName,
            sourceDisplayName: sourceDisplayName,
            entries: entries
        )
    }

    func startPreparingDraftCard(sourceURL: URL, setupSignature: PhotographerSetupSignature) {
        guard !isPreparing else { return }
        setupTask?.cancel()
        let generation = UUID()
        setupGeneration = generation
        isPreparing = true
        preparationError = nil
        currentSetupSignature = setupSignature
        let enumerator = entryEnumerator
        let analyzer = preliminaryAnalyzer
        let workerKey = preparationWorkerKey
        // The security scope belongs to the URL the person picked; a
        // standardized copy drops it on iOS.
        let scopeURL = sourceURL
        let standardizedSource = sourceURL.standardizedFileURL
        currentSourcePath = standardizedPath(standardizedSource)
        setupTask = Task { [weak self] in
            let result: Result<CardAnalysis, Error>
            do {
                let analysis = try await Self.preparationWorker.performCancellable(
                    mountKeys: [DriveAccessWorker.mountKey(for: standardizedSource)], jobKey: workerKey
                ) { check in
                    let scoped = scopeURL.startAccessingSecurityScopedResource()
                    defer { if scoped { scopeURL.stopAccessingSecurityScopedResource() } }
                    let entries = try enumerator(standardizedSource, check)
                    try check()
                    let analysis = try analyzer(entries)
                    try check()
                    return analysis
                }
                result = .success(analysis)
            } catch {
                result = .failure(error)
            }
            guard let self, self.setupGeneration == generation else { return }
            self.isPreparing = false
            self.setupTask = nil
            guard self.currentSetupSignature == setupSignature,
                  self.standardizedPath(standardizedSource) == self.currentSourcePath else { return }
            switch result {
            case .success(let analysis):
                do {
                    try self.prepareDraftCard(analysis: analysis, sourceURL: standardizedSource, setupSignature: setupSignature)
                    self.preparationError = nil
                } catch {
                    self.preparationError = error.localizedDescription
                }
            case .failure(let error):
                if !(error is CancellationError) { self.preparationError = error.localizedDescription }
            }
        }
    }

    /// Stops the current source enumeration/analysis without changing the
    /// photographer's setup fields. Any late worker result is ignored.
    func cancelPreparingDraftCard() {
        guard isPreparing else { return }

        setupGeneration = UUID()
        setupTask?.cancel()
        setupTask = nil
        isPreparing = false
        preparationError = nil
    }

    private func prepareDraftCard(
        analysis: CardAnalysis,
        sourceURL: URL,
        setupSignature: PhotographerSetupSignature
    ) throws {
        if let retry = pendingProjectRetry, activeCard?.localState == .notStarted {
            guard let job = activeJob, job.id == retry.jobID, activeCard?.id == retry.cardID,
                  job.clientName == setupSignature.clientName, job.jobName == setupSignature.jobName,
                  job.eventDate == setupSignature.eventDate, job.recipe == setupSignature.recipe,
                  job.workflow == selectedWorkflow else { throw PhotographerJobViewModelError.staleRetry }
        } else if var job = activeJob, activeCard?.localState == .notStarted {
            job.clientName = setupSignature.clientName
            job.jobName = setupSignature.jobName
            job.eventDate = setupSignature.eventDate
            job.eventType = .wedding
            job.recipe = setupSignature.recipe
            job.workflow = selectedWorkflow
            try persistThrowing(job)
        } else if var job = activeJob,
                  job.clientName == setupSignature.clientName,
                  job.jobName == setupSignature.jobName,
                  job.eventDate == setupSignature.eventDate,
                  job.eventType == .wedding {
            job.recipe = setupSignature.recipe
            job.workflow = selectedWorkflow
            try persistThrowing(job)
        } else {
            draftRecipe = setupSignature.recipe
            createWeddingJob(clientName: setupSignature.clientName, jobName: setupSignature.jobName, eventDate: setupSignature.eventDate)
        }
        try prepareCard(
            photographerName: setupSignature.photographerName,
            cameraName: setupSignature.cameraName,
            sourceURL: sourceURL,
            setupSignature: setupSignature,
            analysis: analysis
        )
    }

    func waitForSetupForTesting() async {
        let task = setupTask
        await task?.value
    }

    /// The setup form's Camera field once the current card's camera is known.
    /// A name filled in from an earlier card is replaced, or cleared when
    /// this camera is unknown. A typed name stays.
    func setupCameraName(current: String, detected: String?) -> String {
        guard current.isEmpty || current == automaticSetupCameraName else { return current }
        automaticSetupCameraName = detected
        return detected ?? ""
    }

    /// Called when the person sets up a card from the form, so a name they
    /// typed still counts as typed after the form is recreated.
    func noteSetupCameraName(_ name: String) {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        typedSetupCameraName = name == automaticSetupCameraName ? nil : name
    }

    /// The Camera field for the card the form is showing. A finished or
    /// retried card's name belongs to that card, so the next card replaces it
    /// unless the person typed it. A card still waiting to start keeps its name.
    func restoredSetupCameraName(for card: CardIngest) -> String {
        let name = card.provenance.cameraName
        if card.localState != .notStarted || pendingProjectRetry != nil, name != typedSetupCameraName {
            automaticSetupCameraName = name
        }
        return name
    }

    func proposedCardNumber(cameraName: String) -> Int {
        if let activeCardDraft {
            return activeCardDraft.provenance.cardNumber
        }
        guard let activeJob else { return 1 }
        return nextCardNumber(cameraName: cameraName, in: activeJob)
    }

    func prepareCard(
        photographerName: String,
        cameraName: String,
        sourceDisplayName: String? = nil,
        entries: [FileEntry]
    ) throws {
        try prepareCard(
            photographerName: photographerName,
            cameraName: cameraName,
            sourceDisplayName: sourceDisplayName,
            analysis: preliminaryAnalyzer(entries)
        )
    }

    // Start and completion must count the same evidence. Adding folders on
    // unidentified storage cannot satisfy a project's required copies.
    func projectStorageBlocker(_ storage: BackupIndependenceAssessment) -> String? {
        guard let job = activeJob, storage.unresolvedDestinationCount > 0,
              storage.resolvedIdentityCopyCount < job.requiredLocalCopyCount else { return nil }
        return "BitMatch can’t confirm separate drives for this project. Choose identifiable drives on a Mac or use One-time."
    }

    @discardableResult
    func beginIngest(
        destinationCount: Int,
        storage: BackupIndependenceAssessment? = nil,
        sourceURL: URL? = nil,
        verificationMode: VerificationMode = .standard
    ) -> Bool {
        guard activeJob != nil else { return false }
        if let storage, let blocker = projectStorageBlocker(storage) {
            lastError = blocker
            return false
        }
        let presentation = startPresentation(
            preflightReady: true,
            sourceURL: sourceURL,
            destinationCount: destinationCount,
            verificationMode: verificationMode
        )
        guard presentation.canStart else {
            lastError = presentation.blocker
            return false
        }
        // "Show earlier ingest" may have opened another project's cards.
        dashboardJobID = activeJob?.id
        transitionActiveCard(to: .copying) { card in
            if card.startedAt == nil { card.startedAt = self.now() }
            card.locallySafeAt = nil
        }
        lastError = nil
        return activeCard?.localState == .copying
    }

    func updateSetupSignature(_ signature: PhotographerSetupSignature) {
        if let preparedSetupSignature, preparedSetupSignature != signature {
            setupPreparationInvalidated = true
        }
        currentSetupSignature = signature
    }

    func sourceDidChange(to sourceURL: URL?) {
        let newPath = sourceURL.map(standardizedPath)
        currentSourcePath = newPath
        if let preparedSourcePath, preparedSourcePath != newPath {
            sourcePreparationInvalidated = true
        }
        if isPreparing || (preparedSourcePath != nil && preparedSourcePath != newPath) {
            setupGeneration = UUID()
            setupTask?.cancel()
            isPreparing = false
        }
    }

    func startPresentation(
        preflightReady: Bool,
        sourceURL: URL?,
        destinationCount: Int,
        verificationMode: VerificationMode = .standard
    ) -> PhotographerStartPresentation {
        let sourceMatches = !sourcePreparationInvalidated && (preparedSourcePath == sourceURL.map(standardizedPath)
            || (preparedSourcePath == nil && sourceURL == nil)
        )
        return PhotographerStartPresentation.make(context: PhotographerStartContext(
            preflightReady: preflightReady,
            isPreparing: isPreparing,
            activeCardState: activeCard?.localState,
            sourceMatches: sourceMatches,
            setupMatches: !setupPreparationInvalidated
                && preparedSetupSignature != nil
                && preparedSetupSignature == currentSetupSignature,
            destinationCount: destinationCount,
            requiredDestinationCount: activeJob?.requiredLocalCopyCount ?? 0,
            verificationMode: verificationMode
        ))
    }

    func isStartEligible(
        preflightReady: Bool,
        sourceURL: URL?,
        destinationCount: Int,
        verificationMode: VerificationMode = .standard
    ) -> Bool {
        startPresentation(
            preflightReady: preflightReady,
            sourceURL: sourceURL,
            destinationCount: destinationCount,
            verificationMode: verificationMode
        ).canStart
    }

    func updateProgressStage(_ stage: ProgressStage) {
        guard let jobID = activeJob?.id, let cardID = activeCardDraft?.id else { return }
        updateProgressStage(stage, jobID: jobID, cardID: cardID)
    }

    func updateProgressStage(_ stage: ProgressStage, jobID: UUID, cardID: UUID) {
        switch stage {
        case .copying:
            transitionCard(jobID: jobID, cardID: cardID, to: .copying) { card in
                if card.startedAt == nil { card.startedAt = self.now() }
            }
        case .verifying:
            transitionCard(jobID: jobID, cardID: cardID, to: .verifying)
        default:
            break
        }
    }

    func operationFailed() {
        guard let jobID = activeJob?.id, let cardID = activeCardDraft?.id,
              projectCardState(jobID: jobID, cardID: cardID) != .locallySafe else { return }
        operationFailed(jobID: jobID, cardID: cardID)
    }

    func operationFailed(jobID: UUID, cardID: UUID) {
        if let retry = pendingProjectRetry, retry.jobID == jobID, retry.cardID == cardID {
            consumeProjectRetry(retry)
        }
        do {
            try transitionCardThrowing(jobID: jobID, cardID: cardID, to: .issues) { card in
                card.locallySafeAt = nil
                card.provenance.confirmedFingerprint = nil
                card.verifiedDestinationCount = 0
            }
        } catch {
            forceCardIntoIssuesInMemory(jobID: jobID, cardID: cardID)
            lastError = error.localizedDescription
        }
    }

    /// Remote controls deliberately update only remote configuration and
    /// summaries. A remote error must never invalidate local copy evidence.
    func selectRemoteProfile(_ profileID: UUID?) {
        guard let jobID = activeJob?.id else {
            lastError = ProjectRemoteCoordinatorError.missingJob.errorDescription
            return
        }
        do {
            let updatedJob = try remoteBackupCoordinator.selectRemoteProfile(profileID, for: jobID)
            replaceLoadedJob(updatedJob)
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    func saveRemoteProfile(_ profile: RemoteDestinationProfile) {
        do {
            try store.save(profile)
            loadRemoteProfiles()
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    func deleteRemoteProfile(id: UUID) {
        do {
            try store.deleteProfile(id: id)
            if activeJob?.remoteBackupConfiguration?.destinationProfileID == id { selectRemoteProfile(nil) }
            loadRemoteProfiles()
            lastError = nil
        } catch { lastError = error.localizedDescription }
    }

    /// Worked out each time: the Mac's database can open after the window.
    var hasServerUploadHistory: Bool {
        ServerUploadRetirement.hasSavedSetup(profiles: remoteProfiles, jobs: jobs)
    }

    func setRemoteFeedback(_ message: String) { lastError = message }

    @discardableResult
    func queueRemoteBackup(for cardIngestID: UUID, results: [ResultRow]) throws -> [RemoteQueueItem] {
        guard let jobID = activeJob?.id else { throw PhotographerJobViewModelError.noActiveJob }
        do {
            let items = try remoteBackupCoordinator.queueRemoteBackup(
                for: cardIngestID,
                in: jobID,
                results: results
            )
            try updateRemoteSummary(for: cardIngestID, items: items)
            lastError = nil
            return items
        } catch {
            // Do not call operationFailed(): the local verdict was produced
            // by the authoritative local operation and remains unchanged.
            lastError = error.localizedDescription
            throw error
        }
    }

    /// Queue workers persist the authoritative remote state. Rebuild the card
    /// summary from those durable items after a run without touching local
    /// safety evidence.
    func refreshRemoteBackupSummary(for cardIngestID: UUID, items: [RemoteQueueItem]) {
        do {
            try updateRemoteSummary(for: cardIngestID, items: items)
        } catch {
            lastError = error.localizedDescription
        }
    }

    @discardableResult
    func completeIngest(results: [ResultRow]) throws -> PhotographerFinalizationResult {
        guard let jobID = activeJob?.id, let cardID = activeCardDraft?.id else {
            throw PhotographerJobViewModelError.noActiveCard
        }
        guard let preliminaryAnalysis else { throw PhotographerJobViewModelError.missingPreliminaryAnalysis }
        return try completeIngest(
            jobID: jobID,
            cardID: cardID,
            analysis: preliminaryAnalysis,
            results: results
        )
    }

    @discardableResult
    func completeIngest(
        jobID: UUID,
        cardID: UUID,
        analysis: CardAnalysis,
        results: [ResultRow],
        independentDestinationCount: Int? = nil,
        priorSourceFault: Bool = false,
        provenSkippedSourcePaths: Set<String> = [],
        persist: Bool = true
    ) throws -> PhotographerFinalizationResult {
        guard var job = jobForRun(jobID) else {
            throw PhotographerJobViewModelError.noActiveJob
        }
        guard let cardIndex = job.cardIngests.firstIndex(where: { $0.id == cardID }) else {
            throw PhotographerJobViewModelError.noActiveCard
        }
        let currentCard = job.cardIngests[cardIndex]
        guard currentCard.localState == .copying || currentCard.localState == .verifying else {
            return finalizationResult(job: job, cardID: cardID, analysis: analysis)
        }

        let context = PhotographerReportContext(
            job: job,
            cardIngestID: cardID,
            analysis: analysis,
            verifiedDestinationCount: currentCard.verifiedDestinationCount,
            warnings: duplicateWarning.map { [$0.message] } ?? [],
            independentDestinationCount: independentDestinationCount,
            priorSourceFault: priorSourceFault
        )
        // Compute before unsafe whole-card finalization clears the verified
        // destination count. The executor still has to prove these exclusions
        // exactly match the pipeline's reviewed selection and clean handoffs.
        let excludedSourcePaths = Set(results.filter {
            ResultOutcome(statusText: $0.status) == .excludedAppleDouble
        }.map(\.path))
        // Skipped Finder view files leave the card's expected files only when
        // the executor proved them for this run; they are never exclusions.
        let allowsExpectedExclusionQueueContinuation = PhotographerReportPayload.allowsQueueContinuationForExpectedExclusions(
            context: context, results: results, excludedSourcePaths: excludedSourcePaths,
            provenSkippedSourcePaths: provenSkippedSourcePaths
        )
        let finalized: PhotographerReportPayload.FinalizedCard
        do {
            finalized = try PhotographerReportPayload.finalizedCard(
                context: context,
                results: results,
                finishedAt: now(),
                confirmedFingerprint: confirmedAnalyzer,
                provenSkippedSourcePaths: provenSkippedSourcePaths
            )
        } catch {
            if !persist { throw error }
            var failedCard = currentCard
            failedCard.localState = .issues
            failedCard.locallySafeAt = nil
            failedCard.provenance.confirmedFingerprint = nil
            failedCard.verifiedDestinationCount = 0
            job.cardIngests[cardIndex] = failedCard
            do {
                try persistRunJobThrowing(job)
            } catch {
                lastError = error.localizedDescription
                throw error
            }
            if activeCardDraft?.id == cardID { activeCardDraft = failedCard }
            lastError = error.localizedDescription
            throw error
        }

        job.cardIngests[cardIndex] = finalized.card
        if !persist {
            return finalizationResult(job: job, cardID: cardID, analysis: analysis,
                allowsQueueContinuationForExpectedExclusions: allowsExpectedExclusionQueueContinuation)
        }
        do {
            try persistRunJobThrowing(job)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
        if activeCardDraft?.id == cardID { activeCardDraft = finalized.card }
        return finalizationResult(
            job: jobForRun(jobID) ?? job,
            cardID: cardID,
            analysis: analysis,
            allowsQueueContinuationForExpectedExclusions: allowsExpectedExclusionQueueContinuation
        )
    }

    /// Commit exactly the card used to create the settled report, retaining
    /// any unrelated job edits made while the report was being written.
    func commitPreparedIngest(_ prepared: PhotographerFinalizationResult) throws {
        guard let context = prepared.context, var job = jobForRun(context.job.id),
              let index = job.cardIngests.firstIndex(where: { $0.id == context.cardIngestID }),
              let card = context.job.cardIngests.first(where: { $0.id == context.cardIngestID }),
              job.cardIngests[index].localState == .copying || job.cardIngests[index].localState == .verifying else {
            throw PhotographerReportError.cardNotReady
        }
        var committedCard = card
        if committedCard.localState == .locallySafe { committedCard.historySettled = false }
        job.cardIngests[index] = committedCard
        try persistRunJobThrowing(job)
        if activeCardDraft?.id == committedCard.id { activeCardDraft = committedCard }
    }

    func confirmHistorySettled(jobID: UUID, cardID: UUID) throws {
        guard var job = jobForRun(jobID), let index = job.cardIngests.firstIndex(where: { $0.id == cardID }),
              job.cardIngests[index].localState == .locallySafe,
              job.cardIngests[index].historySettled == false else { return }
        job.cardIngests[index].historySettled = true
        try persistRunJobThrowing(job)
        if activeCardDraft?.id == cardID { activeCardDraft = job.cardIngests[index] }
    }

    func cancelIngest() {
        guard let jobID = activeJob?.id, let cardID = activeCardDraft?.id,
              projectCardState(jobID: jobID, cardID: cardID) != .locallySafe else { return }
        cancelIngest(jobID: jobID, cardID: cardID)
    }

    func consumeProjectRetry(_ claim: LocalTransferRecord.ProjectRetry) {
        guard pendingProjectRetry?.id == claim.id else { return }
        pendingProjectRetry = nil
    }

    func cancelIngest(jobID: UUID, cardID: UUID) {
        if let retry = pendingProjectRetry, retry.jobID == jobID, retry.cardID == cardID {
            consumeProjectRetry(retry)
        }
        transitionCard(jobID: jobID, cardID: cardID, to: .cancelled) { card in
            card.locallySafeAt = nil
            card.provenance.confirmedFingerprint = nil
            card.verifiedDestinationCount = 0
        }
    }

    private func updateRemoteSummary(for cardIngestID: UUID, items: [RemoteQueueItem]) throws {
        guard !items.isEmpty,
              items.allSatisfy({ $0.cardIngestID == cardIngestID }),
              let jobID = items.first?.jobID,
              items.allSatisfy({ $0.jobID == jobID }),
              var job = try store.jobs().first(where: { $0.id == jobID }),
              let cardIndex = job.cardIngests.firstIndex(where: { $0.id == cardIngestID }) else { return }

        var summaries: [UUID: RemoteBackupCardSummary] = [:]
        for (targetID, targetItems) in Dictionary(grouping: items, by: \.destinationProfileID) {
            summaries[targetID] = try remoteBackupSummary(targetID: targetID, items: targetItems)
        }
        for (targetID, summary) in summaries {
            job.cardIngests[cardIndex].remoteBackupSummaries[targetID] = summary
        }
        try persistBackgroundJobThrowing(job)
    }

    private func remoteBackupSummary(
        targetID: UUID,
        items: [RemoteQueueItem]
    ) throws -> RemoteBackupCardSummary {
        let orderedItems = items.sorted {
            if $0.remoteRelativePath.description != $1.remoteRelativePath.description {
                return $0.remoteRelativePath.description < $1.remoteRelativePath.description
            }
            return $0.id.uuidString < $1.id.uuidString
        }
        var totalBytes: Int64 = 0
        var hasValidUploadedCounts = true
        for item in orderedItems {
            guard item.uploadedByteCount >= 0 else {
                hasValidUploadedCounts = false
                continue
            }
            let (sum, overflow) = totalBytes.addingReportingOverflow(item.uploadedByteCount)
            if overflow { hasValidUploadedCounts = false; totalBytes = Int64.max }
            else { totalBytes = sum }
        }
        let savedManifests = try store.manifests()
        let itemsByManifest = Dictionary(grouping: orderedItems, by: \.manifestID)
        var expectedFileCount = 0
        var expectedBytes: Int64 = 0
        var expectedEntryByItemID: [UUID: RemoteManifestEntry] = [:]
        var hasCompleteManifestCoverage = hasValidUploadedCounts
        for (manifestID, manifestItems) in itemsByManifest {
            let matches = savedManifests.filter { $0.id == manifestID }
            guard matches.count == 1, let manifest = matches.first,
                  manifest.jobID == manifestItems[0].jobID,
                  manifest.cardIngestID == manifestItems[0].cardIngestID,
                  manifest.destinationProfileID == targetID,
                  manifest.pendingCleanupBookmarkReference == nil else {
                hasCompleteManifestCoverage = false
                expectedFileCount += manifestItems.count
                continue
            }
            expectedFileCount += manifest.entries.count
            for entry in manifest.entries {
                guard entry.byteCount >= 0 else {
                    hasCompleteManifestCoverage = false
                    continue
                }
                let (sum, overflow) = expectedBytes.addingReportingOverflow(entry.byteCount)
                if overflow { hasCompleteManifestCoverage = false; expectedBytes = Int64.max }
                else { expectedBytes = sum }
            }
            let entriesByID = Dictionary(manifest.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let itemEntryIDs = Set(manifestItems.map(\.manifestEntryID))
            if entriesByID.count != manifest.entries.count
                || Set(manifestItems.map(\.id)).count != manifestItems.count
                || manifestItems.count != manifest.entries.count
                || itemEntryIDs != Set(entriesByID.keys) {
                hasCompleteManifestCoverage = false
            }
            for item in manifestItems {
                guard let entry = entriesByID[item.manifestEntryID],
                      entry.relativePath == item.localArtifactRelativePath,
                      (try? manifest.packageRelativePath.appending(path: entry.relativePath)) == item.remoteRelativePath else {
                    hasCompleteManifestCoverage = false
                    continue
                }
                if (item.state == .verified || item.state == .uploadedUnverified)
                    && item.uploadedByteCount != entry.byteCount {
                    hasCompleteManifestCoverage = false
                }
                expectedEntryByItemID[item.id] = entry
            }
        }
        // A card is fully backed up only when every manifest entry has durable
        // verified evidence. Never let the first item conceal a later conflict,
        // failure, or upload-only terminal state.
        let state: RemoteBackupState
        let allVerified = hasCompleteManifestCoverage && orderedItems.allSatisfy { item in
            guard item.state == .verified,
                  let entry = expectedEntryByItemID[item.id],
                  item.uploadedByteCount == entry.byteCount,
                  let digest = item.verificationEvidence.digest else { return false }
            return digest.caseInsensitiveCompare(entry.sha256) == .orderedSame
        }
        let hasMismatchedDigest = orderedItems.contains { item in
            guard item.state == .verified,
                  let entry = expectedEntryByItemID[item.id],
                  let digest = item.verificationEvidence.digest else { return false }
            return digest.caseInsensitiveCompare(entry.sha256) != .orderedSame
        }
        if allVerified { state = .verified }
        else if orderedItems.contains(where: { $0.state == .conflict }) { state = .conflict }
        else if orderedItems.contains(where: { $0.state == .failed }) { state = .failed }
        else if orderedItems.contains(where: { $0.state == .cancelled }) { state = .cancelled }
        else if hasMismatchedDigest { state = .failed }
        else if !hasCompleteManifestCoverage { state = .failed }
        else if orderedItems.contains(where: { $0.state == .verifying }) { state = .verifying }
        else if orderedItems.contains(where: { $0.state == .paused }) { state = .paused }
        else if orderedItems.contains(where: { $0.state == .retrying }) { state = .retrying }
        else if orderedItems.contains(where: { $0.state == .uploading }) { state = .uploading }
        else if orderedItems.contains(where: { $0.state == .queued }) { state = .queued }
        // Only report an upload-only target as uploaded after every file has
        // reached a terminal upload state. A prior file must not hide pending
        // work on another file in the same target.
        else if orderedItems.contains(where: { $0.state == .uploadedUnverified }) { state = .uploadedUnverified }
        // A persisted verified state without matching digest evidence remains
        // visible as missing evidence, never as a successful backup or a new
        // queued transfer.
        else { state = .verified }
        let verificationEvidence: RemoteVerificationEvidence
        if allVerified {
            // A card-level readback claim requires readback evidence for every
            // file. Mixed older server checksums retain their actual evidence
            // and the weaker label, rather than inventing a summary digest.
            let serverChecksum = orderedItems.first {
                if case .sha256 = $0.verificationEvidence { return true }
                return false
            }?.verificationEvidence
            verificationEvidence = serverChecksum ?? orderedItems.first?.verificationEvidence ?? .none
        } else {
            verificationEvidence = .none
        }
        let abandonedPaths = orderedItems.flatMap(\.abandonedTemporaryRemoteRelativePaths)
        let abandonedNote: String? = abandonedPaths.isEmpty ? nil :
            "Remote temporary names may remain under the selected root: \(abandonedPaths.prefix(5).map(\.description).joined(separator: ", "))\(abandonedPaths.count > 5 ? " (and \(abandonedPaths.count - 5) more)" : ""). Completed uploads use hard links, not extra copies; interrupted uploads restart from zero. Review these names before removing them manually."
        let stateError = orderedItems.compactMap(\.errorSummary).first
            ?? (hasMismatchedDigest ? "Remote verification evidence does not match the saved manifest." : nil)
            ?? (hasCompleteManifestCoverage ? nil : "Off-site file evidence is incomplete or inconsistent. Queue a new backup.")
        let visibleNote = [stateError, abandonedNote].compactMap { $0 }.joined(separator: " ")
        return RemoteBackupCardSummary(
            targetID: targetID,
            state: state,
            totalFileCount: expectedFileCount,
            uploadedFileCount: Set(orderedItems.compactMap { item -> UUID? in
                guard item.state == .uploadedUnverified || item.state == .verified,
                      let entry = expectedEntryByItemID[item.id], entry.byteCount >= 0,
                      item.uploadedByteCount == entry.byteCount else { return nil }
                return item.manifestEntryID
            }).count,
            totalByteCount: expectedBytes,
            uploadedByteCount: totalBytes,
            verificationEvidence: verificationEvidence,
            remotePath: orderedItems.first?.remoteRelativePath,
            errorSummary: visibleNote.isEmpty ? nil : visibleNote,
            // Refreshing saved queue items (including on launch) is not a new
            // verification event. Keep the durable item's latest event time.
            updatedAt: orderedItems.map(\.updatedAt).max()
        )
    }

    private func replaceLoadedJob(_ updatedJob: PhotographerJob) {
        if let index = jobs.firstIndex(where: { $0.id == updatedJob.id }) {
            jobs[index] = updatedJob
        } else {
            jobs.append(updatedJob)
        }
        activeJob = updatedJob
        selectedWorkflow = updatedJob.workflow
    }

    /// Persists a queue-owned update without changing the active job or any
    /// current card/setup selection when the worker belongs to another job.
    private func persistBackgroundJobThrowing(_ job: PhotographerJob) throws {
        var updated = job
        updated.updatedAt = now()
        try store.save(updated)
        if let index = jobs.firstIndex(where: { $0.id == updated.id }) {
            jobs[index] = updated
        } else {
            jobs.append(updated)
        }
        if activeJob?.id == updated.id {
            activeJob = updated
        }
        jobs.sort { $0.updatedAt > $1.updatedAt }
        lastError = nil
    }

    func resetForNextCard() {
        clearCardPreparation()
    }

    /// Reopens the exact project card behind a failed transfer row. The old
    /// journal attempt keeps its evidence; setup re-analyzes the source before
    /// this card can start another attempt.
    func prepareProjectCardForRetry(jobID: UUID, cardID: UUID, retry: LocalTransferRecord.ProjectRetry) throws {
        guard !isPreparing, retry.jobID == jobID, retry.cardID == cardID else { throw PhotographerJobViewModelError.staleRetry }
        guard var job = jobForRun(jobID),
              let index = job.cardIngests.firstIndex(where: { $0.id == cardID }),
              job.cardIngests[index].localState == .issues
                || job.cardIngests[index].localState == .cancelled
                || job.cardIngests[index].localState == .notStarted else {
            throw PhotographerJobViewModelError.noActiveCard
        }
        var card = job.cardIngests[index]
        guard let components = PathContainment.validatedRelativeComponents(card.renderedRelativePath) else {
            throw PhotographerJobViewModelError.staleRetry
        }
        card.localState = .notStarted
        card.startedAt = nil
        card.locallySafeAt = nil
        card.provenance.confirmedFingerprint = nil
        card.verifiedDestinationCount = 0
        job.cardIngests[index] = card
        try persistRunJobThrowing(job)

        activeJob = jobForRun(jobID) ?? job
        selectedWorkflow = job.workflow
        draftRecipe = job.recipe
        selectedPhotographerID = card.provenance.photographerID
        cameraName = card.provenance.cameraName
        pendingProjectRetry = retry
        activeCardDraft = card
        renderedRecipe = RenderedFolderRecipe(components: components)
        preliminaryAnalysis = nil
        duplicateWarning = nil
        preparedSourcePath = nil
        preparedSetupSignature = nil
        sourcePreparationInvalidated = false
        setupPreparationInvalidated = false
        preparationError = nil
        lastError = nil
    }

    func setDraftLayer(_ id: UUID, isEnabled: Bool) {
        guard let index = draftRecipe.layers.firstIndex(where: { $0.id == id }) else { return }
        draftRecipe.layers[index].isEnabled = isEnabled
        invalidateSetupPreparationIfNeeded()
    }

    func moveDraftLayer(_ id: UUID, direction: FolderLayerMoveDirection) {
        guard let index = draftRecipe.layers.firstIndex(where: { $0.id == id }) else { return }
        let destination = direction == .up ? index - 1 : index + 1
        guard draftRecipe.layers.indices.contains(destination) else { return }
        draftRecipe.layers.swapAt(index, destination)
        invalidateSetupPreparationIfNeeded()
    }

    func saveDraftAsPreset(name: String) {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return }
        let presetID = UUID()
        var recipe = draftRecipe
        recipe.id = presetID
        recipe.name = cleanName
        let preset = PhotographerPreset(
            id: presetID,
            name: cleanName,
            eventType: .wedding,
            recipe: recipe,
            requiredLocalCopyCount: activeJob?.requiredLocalCopyCount ?? 2
        )
        do {
            try store.save(preset)
            presets.append(preset)
            presets.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            draftRecipe = recipe
            invalidateSetupPreparationIfNeeded()
            lastError = nil
        } catch {
            lastError = error.localizedDescription
        }
    }

    var portableFolderRecipes: [PortableTransferSettings.Recipe] {
        presets.map { preset in
            PortableTransferSettings.Recipe(layers: preset.recipe.layers.map {
                .init(kind: $0.kind, isEnabled: $0.isEnabled)
            })
        }
    }

    /// The saved presets, if they can be read and are the ones shown.
    func validatedPortableFolderRecipes() throws -> [PortableTransferSettings.Recipe] {
        guard let saved = try? store.presets() else { throw TransferSettingsImportError.presetsUnreadable }
        let stored = saved.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let recipes = stored.map { preset in
            PortableTransferSettings.Recipe(layers: preset.recipe.layers.map {
                .init(kind: $0.kind, isEnabled: $0.isEnabled)
            })
        }
        guard samePortableRecipes(recipes, portableFolderRecipes) else { throw TransferSettingsImportError.presetsUnreadable }
        return portableFolderRecipes
    }

    func importPortableFolderRecipes(_ recipes: [PortableTransferSettings.Recipe]) throws {
        guard recipes.count <= 32, recipes.allSatisfy(\.isValid) else { throw TransferSettingsImportError.invalidFile }
        let stored = try store.presets().sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        let storedRecipes = stored.map { preset in
            PortableTransferSettings.Recipe(layers: preset.recipe.layers.map {
                .init(kind: $0.kind, isEnabled: $0.isEnabled)
            })
        }
        guard samePortableRecipes(storedRecipes, portableFolderRecipes) else { throw TransferSettingsImportError.settingsChanged }
        var knownRecipes = storedRecipes
        var names = Set(stored.map { $0.name.lowercased() })
        var additions: [PhotographerPreset] = []
        var ordinal = 1
        for recipe in recipes where !knownRecipes.contains(recipe) {
            var name = SettingsText.importedPreset(ordinal)
            while names.contains(name.lowercased()) {
                ordinal += 1
                name = SettingsText.importedPreset(ordinal)
            }
            ordinal += 1
            names.insert(name.lowercased())
            knownRecipes.append(recipe)
            let id = UUID()
            let folderRecipe = FolderRecipe(id: id, name: name, layers: recipe.layers.map {
                FolderLayer(id: UUID(), kind: $0.kind, isEnabled: $0.isEnabled)
            })
            additions.append(PhotographerPreset(id: id, name: name, eventType: .wedding,
                recipe: folderRecipe, requiredLocalCopyCount: 2))
        }
        guard !additions.isEmpty else { return }
        try store.addPresetsAtomically(additions)
        presets = (stored + additions).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func samePortableRecipes(_ lhs: [PortableTransferSettings.Recipe], _ rhs: [PortableTransferSettings.Recipe]) -> Bool {
        var remaining = rhs
        for recipe in lhs {
            guard let index = remaining.firstIndex(of: recipe) else { return false }
            remaining.remove(at: index)
        }
        return remaining.isEmpty
    }

    func useSavedProject(_ job: PhotographerJob) {
        guard !isPreparing, !hasPreparedIngestAwaitingStart, activeJob?.id != job.id else { return }
        activeJob = job
        selectedWorkflow = job.workflow
        draftRecipe = job.recipe
        pendingProjectRetry = nil
        activeCardDraft = nil
        renderedRecipe = nil
        preliminaryAnalysis = nil
        selectedPhotographerID = nil
        dashboardJobID = job.id
    }

    func selectPreset(id: UUID) {
        if let builtInRecipe = FolderRecipe.builtInRecipe(id: id) {
            draftRecipe = builtInRecipe
        } else if let preset = presets.first(where: { $0.id == id }) {
            draftRecipe = preset.recipe
        }
        invalidateSetupPreparationIfNeeded()
    }

    func focusCardIngest(id: UUID) {
        dashboardJobID = jobs.first { job in
            job.cardIngests.contains { $0.id == id }
        }?.id ?? activeJob.flatMap { job in
            job.cardIngests.contains { $0.id == id } ? job.id : nil
        }
        focusedCardIngestID = id
    }

    /// Restore a historical project result only. The mounted card's live
    /// verdict and eject eligibility always require fresh, separate evidence.
    private func settledProjectCard(
        _ card: CardIngest, in job: PhotographerJob, record: LocalTransferRecord, history: [LocalTransferRecord]
    ) -> CardIngest? {
        guard record.projectID == job.id, record.projectCardID == card.id, job.requiredLocalCopyCount > 0,
              TransferLibraryPresentation.safetyState(for: record, in: history) == .safeToErase else { return nil }
        let alreadySettled = card.localState == .locallySafe && card.historySettled != false
        let folders = record.resultDestinationURLs.count
        // A missing disk count in legacy History can preserve an existing
        // result. It can never establish or confirm a new one.
        if let count = record.independentDestinationCount {
            guard count >= job.requiredLocalCopyCount, count <= folders else { return nil }
        } else if !alreadySettled {
            return nil
        }
        let limit = record.independentDestinationCount ?? folders
        if alreadySettled && record.projectCardSnapshot == nil {
            // Older projects can also predate the stored copy count and digest.
            // Keep their historical status unless the known counts conflict.
            let verified = card.verifiedDestinationCount
            if card.historySettled == nil && verified == 0 { return card }
            return verified >= job.requiredLocalCopyCount && verified <= limit ? card : nil
        }
        guard record.endedAt != nil else { return nil }
        // Without a snapshot only an already-verified job can be confirmed.
        // Never synthesize project evidence from the number of folders.
        var saved = card
        if let snapshot = record.projectCardSnapshot {
            guard let prepared = try? JSONDecoder().decode(CardIngest.self, from: snapshot),
                  prepared.id == card.id,
                  prepared.renderedRelativePath.utf8.elementsEqual(card.renderedRelativePath.utf8),
                  prepared.provenance.preliminaryFingerprint == card.provenance.preliminaryFingerprint,
                  prepared.fileCount == card.fileCount, prepared.totalBytes == card.totalBytes else { return nil }
            if card.localState == .locallySafe {
                // Only compare local proof. Remote progress and the settlement
                // flag can change independently after the snapshot is written.
                // The job store serializes dates at whole-second precision.
                guard let storedAt = card.locallySafeAt, let preparedAt = prepared.locallySafeAt,
                      storedAt.timeIntervalSince1970.rounded(.down) == preparedAt.timeIntervalSince1970.rounded(.down),
                      card.provenance.confirmedFingerprint == prepared.provenance.confirmedFingerprint,
                      card.verifiedDestinationCount == prepared.verifiedDestinationCount,
                      card.skippedFinderMetadataPaths == prepared.skippedFinderMetadataPaths,
                      card.countedSkippedFinderMetadataCount == prepared.countedSkippedFinderMetadataCount else { return nil }
            }
            saved = prepared
        }
        guard saved.localState == .locallySafe, saved.locallySafeAt != nil,
              saved.provenance.confirmedFingerprint?.isEmpty == false,
              saved.verifiedDestinationCount >= job.requiredLocalCopyCount,
              saved.verifiedDestinationCount <= limit else { return nil }
        if saved.historySettled == false { saved.historySettled = true }
        return saved
    }

    /// Reconcile only cards with a known journal attempt. Older cards with no
    /// journal entry keep their existing evidence. Use the journal's newest-first
    /// order throughout recovery, even if the clock moved back between attempts.
    func recoverIncompleteTransfers(_ records: [LocalTransferRecord], historyAvailable: Bool = true) {
        recoveryTransferRecords = records
        recoveryHistoryAvailable = historyAvailable
        guard historyAvailable else { return }
        // Reconcile loaded cards without resetting an injected view model's
        // current setup. Deferred stores are also checked in loadJobs().
        for job in jobs {
            for card in job.cardIngests {
                let latest = records.first { $0.projectID == job.id && $0.projectCardID == card.id }
                let unsettled = unsettledCardsAtLoad[card.id] ?? card
                if card.localState == .locallySafe {
                    guard let latest else {
                        if card.historySettled == false { operationFailed(jobID: job.id, cardID: card.id) }
                        continue
                    }
                    if settledProjectCard(card, in: job, record: latest, history: records) == nil {
                        operationFailed(jobID: job.id, cardID: card.id)
                    } else if card.historySettled == false {
                        do { try confirmHistorySettled(jobID: job.id, cardID: card.id) }
                        catch { lastError = error.localizedDescription }
                    }
                    continue
                }
                if let latest, [.notStarted, .copying, .verifying].contains(unsettled.localState) {
                    guard let recovered = settledProjectCard(unsettled, in: job, record: latest, history: records) else {
                        operationFailed(jobID: job.id, cardID: card.id)
                        continue
                    }
                    do {
                        var recoveredJob = jobForRun(job.id) ?? job
                        guard let index = recoveredJob.cardIngests.firstIndex(where: { $0.id == card.id }) else { continue }
                        recoveredJob.cardIngests[index] = recovered
                        try persistRunJobThrowing(recoveredJob)
                        if activeCardDraft?.id == card.id { activeCardDraft = recovered }
                    } catch { lastError = error.localizedDescription }
                }
            }
        }
        unsettledCardsAtLoad.removeAll()
    }

    private func loadJobs() {
        do {
            var recoveredCardCount = 0
            let loadedJobs = try store.jobs()
            let recoveredJobs = try loadedJobs.map { job -> PhotographerJob in
                var recovered = job
                var changed = false

                for index in recovered.cardIngests.indices {
                    let card = recovered.cardIngests[index]
                    // Reconcile saved results once in recoverIncompleteTransfers,
                    // only when the journal has loaded successfully.
                    guard [.notStarted, .copying, .verifying].contains(card.localState) else { continue }
                    unsettledCardsAtLoad[card.id] = card
                    let latest = recoveryTransferRecords.first {
                        $0.projectID == recovered.id && $0.projectCardID == card.id
                    }
                    if recoveryHistoryAvailable == true, let latest,
                       settledProjectCard(card, in: job, record: latest, history: recoveryTransferRecords) != nil { continue }
                    recovered.cardIngests[index].localState = .issues
                    recovered.cardIngests[index].locallySafeAt = nil
                    recovered.cardIngests[index].provenance.confirmedFingerprint = nil
                    recovered.cardIngests[index].verifiedDestinationCount = 0
                    recoveredCardCount += 1
                    changed = true
                }

                if changed {
                    recovered.updatedAt = now()
                    try store.save(recovered)
                }
                return recovered
            }

            jobs = recoveredJobs.sorted { $0.updatedAt > $1.updatedAt }
            activeJob = jobs.first
            dashboardJobID = activeJob?.id
            selectedWorkflow = activeJob?.workflow ?? rememberedWorkflow
            draftRecipe = activeJob?.recipe ?? selectedWorkflow.defaultRecipe
            if recoveredCardCount > 0 {
                lastError = "Recovered \(recoveredCardCount) interrupted photographer \(recoveredCardCount == 1 ? "card" : "cards") and marked them as issues. Set up a new card to retry."
            } else {
                lastError = nil
            }
            if let available = recoveryHistoryAvailable {
                recoverIncompleteTransfers(recoveryTransferRecords, historyAvailable: available)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func loadPresets() {
        do {
            presets = try store.presets().sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func loadRemoteProfiles() {
        do {
            remoteProfiles = try store.profiles().sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        } catch {
            remoteProfiles = []
        }
    }

    private func identity(named name: String, in job: PhotographerJob) -> PhotographerIdentity {
        if let existing = job.photographers.first(where: {
            $0.name.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }) {
            return existing
        }
        return PhotographerIdentity(id: UUID(), name: name)
    }

    private func nextCardNumber(cameraName: String, in job: PhotographerJob) -> Int {
        let priorNumbers = job.cardIngests.compactMap { card -> Int? in
            guard card.provenance.cameraName.compare(
                cameraName,
                options: [.caseInsensitive, .diacriticInsensitive]
            ) == .orderedSame else { return nil }
            return card.provenance.cardNumber
        }
        return (priorNumbers.max() ?? 0) + 1
    }

    private func portablePackageRoute(_ route: String) -> String {
        route.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).precomposedStringWithCanonicalMapping.lowercased(with: Locale(identifier: "en_US_POSIX")) }
            .joined(separator: "/")
    }

    private func duplicateWarning(
        for fingerprint: String,
        excludingCardID: UUID? = nil
    ) -> DuplicateCardWarning? {
        let currentJobID = activeJob?.id
        let allJobs = jobs.map { storedJob in
            storedJob.id == currentJobID ? (activeJob ?? storedJob) : storedJob
        }
        let earlier = allJobs.flatMap { job in
            job.cardIngests.filter {
                $0.id != excludingCardID
                    && ($0.provenance.preliminaryFingerprint == fingerprint
                        || $0.provenance.confirmedFingerprint == fingerprint)
            }.map { (job: job, card: $0) }
        }
        // A finished backup says the most about this card, then a started one.
        func isSafe(_ card: CardIngest) -> Bool {
            card.localState == .locallySafe && card.historySettled != false
        }
        guard let match = earlier.first(where: { isSafe($0.card) })
            ?? earlier.first(where: { $0.card.startedAt != nil })
            ?? earlier.first else { return nil }
        let message: String
        if isSafe(match.card) {
            message = "This card appears to have already been ingested for \(match.job.jobName)."
        } else if match.card.startedAt == nil {
            // A retry clears the start time, so a copy may still have run.
            message = "This card appears to have been set up already for \(match.job.jobName), but was not confirmed safe."
        } else {
            message = "An earlier copy of this card for \(match.job.jobName) was not confirmed safe."
        }
        return DuplicateCardWarning(
            jobID: match.job.id,
            cardIngestID: match.card.id,
            fingerprint: fingerprint,
            message: message
        )
    }

    private func finalizationResult(
        job: PhotographerJob,
        cardID: UUID,
        analysis: CardAnalysis,
        allowsQueueContinuationForExpectedExclusions: Bool = false
    ) -> PhotographerFinalizationResult {
        let card = job.cardIngests.first { $0.id == cardID }
        let context = PhotographerReportContext(
            job: job,
            cardIngestID: cardID,
            analysis: analysis,
            verifiedDestinationCount: card?.verifiedDestinationCount ?? 0,
            warnings: duplicateWarning.map { [$0.message] } ?? [],
            // The stored verified count was capped by the independence
            // assessment at finalization. Re-apply it so re-reports score
            // the same evidence instead of recounting raw groups, which
            // would flip a capped-safe card back to issues.
            independentDestinationCount: card?.verifiedDestinationCount
        )
        return PhotographerFinalizationResult(
            context: context,
            locallySafe: card?.localState == .locallySafe,
            allowsQueueContinuationForExpectedExclusions: allowsQueueContinuationForExpectedExclusions
        )
    }

    private func transitionActiveCard(
        to state: PhotographerLocalState,
        mutate: (inout CardIngest) -> Void = { _ in }
    ) {
        guard let jobID = activeJob?.id, let cardID = activeCardDraft?.id else { return }
        transitionCard(jobID: jobID, cardID: cardID, to: state, mutate: mutate)
    }

    private func transitionCard(
        jobID: UUID,
        cardID: UUID,
        to state: PhotographerLocalState,
        mutate: (inout CardIngest) -> Void = { _ in }
    ) {
        do {
            try transitionCardThrowing(jobID: jobID, cardID: cardID, to: state, mutate: mutate)
        } catch {
            lastError = error.localizedDescription
        }
    }

    private func transitionCardThrowing(
        jobID: UUID,
        cardID: UUID,
        to state: PhotographerLocalState,
        mutate: (inout CardIngest) -> Void = { _ in }
    ) throws {
        guard var job = jobForRun(jobID),
              let index = job.cardIngests.firstIndex(where: { $0.id == cardID }) else { return }
        let currentState = job.cardIngests[index].localState
        guard currentState != state, canTransition(from: currentState, to: state) else { return }

        job.cardIngests[index].localState = state
        mutate(&job.cardIngests[index])
        do {
            try persistRunJobThrowing(job)
        } catch {
            lastError = error.localizedDescription
            throw error
        }
        if activeCardDraft?.id == cardID { activeCardDraft = job.cardIngests[index] }
    }

    private func forceCardIntoIssuesInMemory(jobID: UUID, cardID: UUID) {
        guard var job = jobForRun(jobID),
              let index = job.cardIngests.firstIndex(where: { $0.id == cardID }) else { return }
        guard job.cardIngests[index].localState == .notStarted
                || job.cardIngests[index].localState == .locallySafe
                || job.cardIngests[index].localState == .copying
                || job.cardIngests[index].localState == .verifying else { return }

        job.cardIngests[index].localState = .issues
        job.cardIngests[index].locallySafeAt = nil
        job.cardIngests[index].provenance.confirmedFingerprint = nil
        job.cardIngests[index].verifiedDestinationCount = 0
        if activeJob?.id == jobID { activeJob = job }
        if let jobIndex = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[jobIndex] = job
        }
        if activeCardDraft?.id == cardID { activeCardDraft = job.cardIngests[index] }
    }

    private func persistThrowing(_ job: PhotographerJob) throws {
        var updated = job
        updated.updatedAt = now()
        try store.save(updated)
        activeJob = updated
        selectedWorkflow = updated.workflow
        if let index = jobs.firstIndex(where: { $0.id == updated.id }) {
            jobs[index] = updated
        } else {
            jobs.append(updated)
        }
        jobs.sort { $0.updatedAt > $1.updatedAt }
        lastError = nil
    }

    private func jobForRun(_ jobID: UUID) -> PhotographerJob? {
        if activeJob?.id == jobID { return activeJob }
        return jobs.first { $0.id == jobID }
    }

    /// Persists a snapshotted run's project without changing whichever job
    /// or draft the setup composer currently has selected.
    private func persistRunJobThrowing(_ job: PhotographerJob) throws {
        var updated = job
        updated.updatedAt = now()
        try store.save(updated)
        if activeJob?.id == updated.id {
            activeJob = updated
            selectedWorkflow = updated.workflow
        }
        if let index = jobs.firstIndex(where: { $0.id == updated.id }) {
            jobs[index] = updated
        } else {
            jobs.append(updated)
        }
        jobs.sort { $0.updatedAt > $1.updatedAt }
        lastError = nil
    }

    private func canTransition(from current: PhotographerLocalState, to next: PhotographerLocalState) -> Bool {
        switch current {
        case .locallySafe:
            return next == .issues || next == .cancelled
        case .issues, .cancelled:
            return false
        case .notStarted:
            return next == .copying || next == .issues || next == .cancelled
        case .copying:
            return next == .verifying || next == .locallySafe || next == .issues || next == .cancelled
        case .verifying:
            return next == .locallySafe || next == .issues || next == .cancelled
        }
    }

    private func clearCardPreparation() {
        selectedPhotographerID = nil
        cameraName = ""
        pendingProjectRetry = nil
        activeCardDraft = nil
        renderedRecipe = nil
        preliminaryAnalysis = nil
        duplicateWarning = nil
        preparedSourcePath = nil
        preparedSetupSignature = nil
        currentSetupSignature = nil
        currentSourcePath = nil
        sourcePreparationInvalidated = false
        setupPreparationInvalidated = false
        setupGeneration = UUID()
        setupTask?.cancel()
        setupTask = nil
        isPreparing = false
        preparationError = nil
        lastError = nil
    }

    private func standardizedPath(_ url: URL) -> String {
        url.standardizedFileURL.path
    }

    private func invalidateSetupPreparationIfNeeded() {
        if preparedSetupSignature != nil {
            setupPreparationInvalidated = true
        }
    }

}

enum PhotographerJobViewModelError: LocalizedError, Equatable {
    case noActiveJob
    case staleRetry
    case changedRetrySource
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    case invalidRoll
    #endif
    case noActiveCard
    case missingPreliminaryAnalysis
    case duplicatePackageRoute(String)

    var errorDescription: String? {
        switch self {
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        case .invalidRoll: return "Check the job, camera, roll and previous folder names. Use names that work on every backup drive."
        #endif
        case .changedRetrySource: return "The source inventory no longer matches this project card. Check the original card or cancel setup and use a new card."
        case .staleRetry: return "Review the latest project attempt with the original card and backup folders."
        case .noActiveJob: return "Create or select a photographer job first."
        case .noActiveCard: return "Prepare a photographer card before completing ingest."
        case .missingPreliminaryAnalysis: return "Card analysis is required before completing ingest."
        case .duplicatePackageRoute(let path):
            return "Another card in this job already uses the package route \(path). Change the folder layers before retrying."
        }
    }
}
