import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

@MainActor
struct PhotographerJobViewModelTests {
    private let eventDate = Date(timeIntervalSince1970: 100)
    private let now = Date(timeIntervalSince1970: 200)
    private let renderedPackage = "1970-01-01_Smith-Wedding/Originals/Mike/Sony-A7-IV/Card-001"

    @Test func selectingVideoWorkflowUsesVideoSafeFolderDefaults() {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())

        viewModel.selectWorkflow(.videoDIT)

        #expect(viewModel.selectedWorkflow == .videoDIT)
        #expect(viewModel.draftRecipe.name == "Video / DIT")
        #expect(!viewModel.draftRecipe.layers.contains { $0.kind == .photographer })
    }

    @Test func selectingWorkflowUpdatesAnEmptyActiveProjectBeforeItsFirstCard() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = makeViewModel(store: store)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Commercial", eventDate: eventDate)

        viewModel.selectWorkflow(.videoDIT)

        let job = try #require(viewModel.activeJob)
        #expect(job.workflow == .videoDIT)
        #expect(job.recipe.name == "Video / DIT")
        #expect(store.storedJobs.first?.workflow == .videoDIT)
    }

    @Test func workflowCannotChangeAfterFirstMediaPackageIsPrepared() throws {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Commercial", eventDate: eventDate)
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "FX6", analysis: analysis("one"))

        viewModel.selectWorkflow(.videoDIT)

        #expect(viewModel.selectedWorkflow == .photography)
        #expect(viewModel.activeJob?.workflow == .photography)
        #expect(viewModel.preparationError == "Project type is fixed after the first media package is prepared.")
    }

    @Test func weddingJobUsesWeddingDefaultsAndPersistsCreation() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = makeViewModel(store: store)

        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)

        let job = try #require(viewModel.activeJob)
        #expect(job.eventType == .wedding)
        #expect(job.recipe.name == FolderRecipe.wedding.name)
        #expect(job.requiredLocalCopyCount == 2)
        #expect(job.clientName == "Smith")
        #expect(store.saveCount == 1)
        #expect(viewModel.jobs == [job])
    }

    @Test func reloadsPersistedJobsWhenStoreBecomesAvailableAfterLaunch() throws {
        let job = PhotographerJob(
            id: UUID(),
            eventDate: eventDate,
            clientName: "Smith",
            jobName: "Recovered Wedding",
            eventType: .wedding,
            photographers: [],
            recipe: .wedding,
            requiredLocalCopyCount: 2,
            cardIngests: [],
            createdAt: eventDate,
            updatedAt: now
        )
        let store = DeferredPhotographerJobStore(storedJobs: [job])
        let viewModel = PhotographerJobViewModel(store: store, workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography))

        #expect(viewModel.jobs.isEmpty)
        store.becomeAvailable()

        #expect(viewModel.activeJob?.id == job.id)
        #expect(viewModel.jobs == [job])
    }

    /// The Mac's database can open after the window.
    /// Plant: work `hasServerUploadHistory` out once, in `init`.
    @Test func serverSetupIsFoundWhenTheStoreOpensLate() {
        let when = Date(timeIntervalSince1970: 1_000)
        let job = PhotographerJob(
            id: UUID(), eventDate: when, clientName: "Smith", jobName: "Old project", eventType: .wedding,
            photographers: [], recipe: .wedding, requiredLocalCopyCount: 2, cardIngests: [],
            remoteBackupConfiguration: RemoteBackupConfiguration(isEnabled: true), createdAt: when, updatedAt: when)
        let store = DeferredPhotographerJobStore(storedJobs: [job])
        let viewModel = PhotographerJobViewModel(store: store, workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography))

        #expect(!viewModel.hasServerUploadHistory)
        store.becomeAvailable()
        #expect(viewModel.hasServerUploadHistory)
    }

    @Test func draftLayerControlsToggleAndReorderTheWeddingRecipe() throws {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
        let photographerID = try #require(viewModel.draftRecipe.layers.first { $0.kind == .photographer }?.id)

        viewModel.setDraftLayer(photographerID, isEnabled: false)
        viewModel.moveDraftLayer(photographerID, direction: .up)

        let photographerIndex = try #require(viewModel.draftRecipe.layers.firstIndex { $0.id == photographerID })
        #expect(!viewModel.draftRecipe.layers[photographerIndex].isEnabled)
        #expect(photographerIndex == 1)
    }

    @Test func saveDraftAsPresetPersistsCurrentLayerConfiguration() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = makeViewModel(store: store)
        let cameraID = try #require(viewModel.draftRecipe.layers.first { $0.kind == .camera }?.id)
        viewModel.setDraftLayer(cameraID, isEnabled: false)

        viewModel.saveDraftAsPreset(name: "Wedding without camera")

        let preset = try #require(store.storedPresets.first)
        #expect(preset.name == "Wedding without camera")
        #expect(preset.recipe.layers.first { $0.kind == .camera }?.isEnabled == false)
        #expect(viewModel.presets.contains(preset))
        #expect(viewModel.draftRecipe == preset.recipe)
    }

    @Test func draftSetupCreatesCardWithCustomizedRecipeAndKeepsJobForNextCard() throws {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
        let photographerID = try #require(viewModel.draftRecipe.layers.first { $0.kind == .photographer }?.id)
        viewModel.setDraftLayer(photographerID, isEnabled: false)

        try viewModel.prepareDraftCard(
            clientName: "Smith",
            jobName: "Smith Wedding",
            eventDate: eventDate,
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            sourceDisplayName: "CARD1",
            entries: [FileEntry(url: URL(fileURLWithPath: "/card/A.ARW"), relativePath: "A.ARW", size: 100, modificationDate: eventDate)]
        )
        let firstJobID = try #require(viewModel.activeJob?.id)
        #expect(viewModel.renderedRecipe?.relativePath == "1970-01-01_Smith-Wedding/Originals/Sony-A7-IV/Card-001")

        viewModel.resetForNextCard()
        try viewModel.prepareDraftCard(
            clientName: "Smith",
            jobName: "Smith Wedding",
            eventDate: eventDate,
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            sourceDisplayName: "CARD2",
            entries: [FileEntry(url: URL(fileURLWithPath: "/card/B.ARW"), relativePath: "B.ARW", size: 100, modificationDate: eventDate)]
        )

        #expect(viewModel.activeJob?.id == firstJobID)
        #expect(viewModel.activeCard?.provenance.cardNumber == 2)
    }

    @Test func cardNumbersAdvanceIndependentlyForEachCamera() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = makeViewModel(store: store)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)

        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("one"))
        #expect(viewModel.activeCard?.provenance.cardNumber == 1)
        viewModel.resetForNextCard()
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Canon R5", analysis: analysis("two"))
        #expect(viewModel.activeCard?.provenance.cardNumber == 1)
        viewModel.resetForNextCard()
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("three"))

        #expect(viewModel.activeCard?.provenance.cardNumber == 2)
    }

    @Test func preparedCardPublishesRenderedPreviewAndPersistsNotStartedState() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = makeViewModel(store: store)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)

        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("preview"))

        #expect(viewModel.renderedRecipe?.components == [
            "1970-01-01_Smith-Wedding", "Originals", "Mike", "Sony-A7-IV", "Card-001"
        ])
        #expect(viewModel.activeCardDraft?.localState == .notStarted)
        #expect(viewModel.activeCardDraft?.renderedRelativePath == viewModel.renderedRecipe?.relativePath)
        #expect(store.saveCount == 2)
    }

    @Test func retryAndVerificationPreserveLeadingCombiningMarksInPackageNames() throws {
        let store = InMemoryPhotographerJobStore()
        let model = makeViewModel(store: store)
        model.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        let name = "\u{301}Mike"
        func prepare() throws {
            try model.prepareCard(photographerName: name, cameraName: "Sony A7 IV", analysis: analysis("preliminary"))
        }
        try prepare()
        let recipe = try #require(model.renderedRecipe)
        #expect(recipe.components.contains(name))
        let job = try #require(model.activeJob)
        let card = try #require(model.activeCard)
        model.cancelIngest()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var row = LocalTransferRecord(id: UUID(), createdAt: now, source: try LocalTransferResource(url: root),
            destinations: [], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(destinationPathComponents: recipe.components),
            reportSettings: ReportPrefs(), projectID: job.id, projectCardID: card.id)
        row.state = .cancelled
        let retry = try #require(row.projectRetry(in: [row]))
        try model.prepareProjectCardForRetry(jobID: job.id, cardID: card.id, retry: retry)
        #expect(model.renderedRecipe?.components == recipe.components)
        try prepare()
        #expect(model.renderedRecipe?.components == recipe.components)

        _ = model.beginIngest(destinationCount: 2)
        let rows = ["Primary", "Secondary"].map { (drive: String) in
            ResultRow(path: "/card/A.ARW", status: "✅ Verified", size: 100, checksum: "abc",
                      destination: drive, destinationPath: "/\(drive)/\(recipe.relativePath)/A.ARW")
        }
        try model.completeIngest(results: rows)
        #expect(model.activeCard?.localState == .locallySafe)
        #expect(model.activeCard?.verifiedDestinationCount == 2)
    }

    @Test func invalidStoredRouteCannotReopenACancelledProjectCard() throws {
        let store = InMemoryPhotographerJobStore()
        let model = preparedViewModel(store: store)
        model.cancelIngest()
        var job = try #require(model.activeJob)
        let id = job.cardIngests[0].id
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var row = LocalTransferRecord(id: UUID(), createdAt: now, source: try LocalTransferResource(url: root),
            destinations: [], verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(),
            projectID: job.id, projectCardID: id)
        row.state = .cancelled
        let retry = try #require(row.projectRetry(in: [row]))
        for path in ["/\u{301}abs", "Card/../\u{301}clip", "Card//\u{301}clip", "Card/\0bad"] {
            job.cardIngests[0].renderedRelativePath = path
            try store.save(job)
            let restored = makeViewModel(store: store)
            #expect(throws: PhotographerJobViewModelError.staleRetry) {
                try restored.prepareProjectCardForRetry(jobID: job.id, cardID: id, retry: retry)
            }
            #expect(restored.pendingProjectRetry == nil)
            #expect(store.storedJobs.first?.cardIngests.first?.localState == .cancelled)
        }
    }

    @Test func retryReusesTheOriginalPackageAndCannotFollowAnUnrelatedCard() throws {
        let model = preparedViewModel(store: InMemoryPhotographerJobStore())
        let job = try #require(model.activeJob)
        let card = try #require(model.activeCard)
        model.cancelIngest()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var row = LocalTransferRecord(id: UUID(), createdAt: now, source: try LocalTransferResource(url: root),
            destinations: [], verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), projectID: job.id, projectCardID: card.id)
        row.state = .cancelled
        let retry = try #require(row.projectRetry(in: [row]))
        #expect(throws: PhotographerJobViewModelError.staleRetry) {
            try model.prepareProjectCardForRetry(jobID: job.id, cardID: UUID(), retry: retry)
        }
        #expect(model.pendingProjectRetry == nil)
        try model.prepareProjectCardForRetry(jobID: job.id, cardID: card.id, retry: retry)
        #expect(throws: PhotographerJobViewModelError.staleRetry) {
            try model.prepareCard(photographerName: "Mike", cameraName: "Camera B", analysis: analysis("changed"))
        }
        #expect(throws: PhotographerJobViewModelError.changedRetrySource) {
            try model.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("new clips"))
        }
        #expect(model.activeCard?.provenance.preliminaryFingerprint == "preliminary")
        try model.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("preliminary"))
        #expect(model.renderedRecipe?.relativePath == card.renderedRelativePath)
        #expect(model.activeCard?.id == card.id)
        #expect(model.pendingProjectRetry?.id == row.id)
        model.cancelIngest()
        #expect(model.pendingProjectRetry == nil)
    }

    #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
    @Test func reviewProjectRetryRequiresAnIdleMacAndNeverStartsACopy() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let history = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: history, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        coordinator.usesProjectWorkflow = true
        let model = coordinator.photographerJobViewModel
        model.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try model.prepareCard(photographerName: "Sam", cameraName: "A", analysis: analysis("original"))
        let job = try #require(model.activeJob)
        let card = try #require(model.activeCard)
        model.cancelIngest()
        let first = try history.enqueue(sourceURL: folders.source, destinationURLs: [folders.primary, folders.secondary],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(destinationPathComponents: model.renderedRecipe?.components),
            reportSettings: ReportPrefs(), projectID: job.id, projectCardID: card.id)
        try history.fail(id: first, summary: "Reader stopped", reason: .sourceReadFailed)
        let row = try #require(coordinator.projectRetryCandidate(jobID: job.id, cardID: card.id))
        coordinator.isOperationInProgress = true
        #expect(!coordinator.reviewProjectRetry(row))
        #expect(model.pendingProjectRetry == nil)
        coordinator.isOperationInProgress = false
        var stale = row
        stale.revision = (row.revision ?? 0) + 1
        #expect(!coordinator.reviewProjectRetry(stale))
        #expect(model.pendingProjectRetry == nil)
        #expect(coordinator.reviewProjectRetry(row))
        #expect(model.pendingProjectRetry?.id == first)
        #expect(model.preliminaryAnalysis == nil)
        #expect(model.activeCard?.localState == .notStarted)
        #expect(!coordinator.canReviewProjectRetry)
        #expect(!coordinator.isOperationInProgress)
        #expect(history.records.map(\.id) == [first])
    }

    @Test func rollEditsInvalidateTheDraftEvenWhenTheNamesWouldCollide() throws {
        let first = ProductionRollDraft(day: 2, roll: "A\u{00c4}01")
        let second = ProductionRollDraft(day: 2, roll: "AA\u{0308}01")
        #expect(first != second)
        let original = try first.preview(job: "Night", camera: "A")
        let changed = try second.preview(job: "Night", camera: "A")
        #expect(try changed.firstConflict(in: [original.components]) == 0)
    }

    @Test func productionDraftFreezesTheReviewedSoundPathAndRejectsDuplicateRolls() throws {
        let model = makeViewModel(store: InMemoryPhotographerJobStore())
        model.selectWorkflow(.videoDIT)
        model.createWeddingJob(clientName: "Indie", jobName: "Night", eventDate: eventDate)
        var signature = PhotographerSetupSignature(clientName: "Indie", jobName: "Night", eventDate: eventDate,
            photographerName: "Chris", cameraName: "MixPre", cardNumber: 1, recipe: model.draftRecipe)
        signature.productionRoll = ProductionRollDraft(day: 3, sound: true, roll: "S003", layout: .unitFirst)
        let source = FileManager.default.temporaryDirectory.appendingPathComponent("S003")
        try model.prepareCard(photographerName: "Chris", cameraName: "MixPre", sourceURL: source,
                              setupSignature: signature, analysis: analysis("one"))
        #expect(model.activeCard?.renderedRelativePath == "Night/SOUND/DAY_03/S003")
        signature.productionRoll?.day = 4
        #expect(model.renderedRecipe?.relativePath == "Night/SOUND/DAY_03/S003")
        model.cancelIngest()
        model.resetForNextCard()
        signature.productionRoll?.day = 3
        signature.productionRoll?.roll = "s003"
        #expect(throws: PhotographerJobViewModelError.duplicatePackageRoute("Night/SOUND/DAY_03/s003")) {
            try model.prepareCard(photographerName: "Chris", cameraName: "MixPre", sourceURL: source,
                                  setupSignature: signature, analysis: analysis("two"))
        }
        #expect(model.activeJob?.cardIngests.count == 1)
    }
    #endif

    @Test func preparedCardUsesHumanReadableDefaultSourceName() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = makeViewModel(store: store)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)

        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("source"))

        #expect(viewModel.activeCard?.sourceDisplayName == "Card 1")
    }

    @Test func repeatedPreliminaryFingerprintPublishesPriorCardWarning() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = makeViewModel(store: store)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("same"))
        let priorJobID = try #require(viewModel.activeJob?.id)
        let priorCardID = try #require(viewModel.activeCard?.id)
        viewModel.resetForNextCard()

        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("same"))

        let warning = try #require(viewModel.duplicateWarning)
        #expect(warning.jobID == priorJobID)
        #expect(warning.cardIngestID == priorCardID)
        #expect(warning.fingerprint == "same")
        #expect(warning.message.contains("already"))
    }

    /// Plant: in `duplicateWarning(for:)`, use the "already been ingested"
    /// message for every state.
    @Test(arguments: [true, false])
    func anEarlierCardThatWasNotBackedUpIsNotCalledIngested(started: Bool) throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
        if started { viewModel.beginIngest(destinationCount: 2) }
        viewModel.cancelIngest()
        #expect(viewModel.activeCard?.localState == .cancelled)
        viewModel.resetForNextCard()

        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("preliminary"))

        let message = try #require(viewModel.duplicateWarning?.message)
        #expect(!message.contains("ingested"))
        #expect(message.contains("was not confirmed safe"))
    }

    /// Retrying clears the start time, although the first copy ran.
    /// Plant: in `duplicateWarning(for:)`, say "that copy did not start" when
    /// `startedAt` is nil.
    @Test func aCancelledRetryIsNotSaidToHaveNeverStarted() throws {
        let model = preparedViewModel(store: InMemoryPhotographerJobStore())
        let job = try #require(model.activeJob)
        let card = try #require(model.activeCard)
        model.beginIngest(destinationCount: 2)
        model.cancelIngest()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var row = LocalTransferRecord(id: UUID(), createdAt: now, source: try LocalTransferResource(url: root),
            destinations: [], verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), projectID: job.id, projectCardID: card.id)
        row.state = .cancelled
        let retry = try #require(row.projectRetry(in: [row]))
        try model.prepareProjectCardForRetry(jobID: job.id, cardID: card.id, retry: retry)
        model.cancelIngest()
        #expect(model.activeCard?.startedAt == nil)
        model.resetForNextCard()

        try model.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("preliminary"))

        let warning = try #require(model.duplicateWarning)
        #expect(warning.cardIngestID == card.id)
        #expect(!warning.message.contains("did not start"))
        #expect(warning.message.contains("was not confirmed safe"))
    }

    /// Plant: in `duplicateWarning(for:)`, use only `earlier.first`.
    @Test func aFinishedBackupIsNamedBeforeAFailedAttempt() throws {
        let store = InMemoryPhotographerJobStore()
        let safeID = UUID()
        var job = summaryJob(id: UUID(), cardID: safeID, updatedAt: now)
        let safe = job.cardIngests[0]
        job.cardIngests.insert(CardIngest(
            id: UUID(),
            provenance: CardProvenance(
                photographerID: UUID(), photographerName: "Photographer", cameraName: "Camera",
                cardNumber: 2, preliminaryFingerprint: "fingerprint", confirmedFingerprint: nil
            ),
            sourceDisplayName: safe.sourceDisplayName, renderedRelativePath: "Jobs/Failed",
            localState: .issues, startedAt: eventDate, locallySafeAt: nil,
            fileCount: safe.fileCount, totalBytes: safe.totalBytes
        ), at: 0)
        try store.save(job)
        let viewModel = makeViewModel(store: store)

        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("fingerprint"))

        let warning = try #require(viewModel.duplicateWarning)
        #expect(warning.cardIngestID == safeID)
        #expect(warning.message.contains("already been ingested"))
    }

    @Test func ingestTransitionsCopyingVerifyingLocallySafeAndPersistsEachTransition() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        #expect(store.saveCount == 2)

        viewModel.beginIngest(destinationCount: 2)
        #expect(viewModel.activeCard?.localState == .copying)
        #expect(store.saveCount == 3)

        viewModel.updateProgressStage(.verifying)
        #expect(viewModel.activeCard?.localState == .verifying)
        #expect(store.saveCount == 4)

        try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        #expect(viewModel.activeCard?.localState == .locallySafe)
        #expect(viewModel.activeCard?.locallySafeAt == now)
        #expect(store.saveCount == 5)
    }

    /// A project card is locally safe with a skipped Finder view file only when
    /// the executor hands over the proven set; otherwise the skip stays an
    /// unverified file and the card has issues.
    @Test(arguments: [true, false])
    func provenFinderViewFileSkipsLeaveTheCardsExpectedFiles(proven: Bool) throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store, sourcePaths: ["/card/.DS_Store", "/card/A.ARW"])
        viewModel.beginIngest(destinationCount: 2)
        let skipped = ["Primary", "Secondary"].map { destination in
            ResultRow(path: "/card/.DS_Store", status: ResultOutcome.skippedFinderMetadata.statusText,
                      size: 6, checksum: nil, destination: destination,
                      destinationPath: "/\(destination.lowercased())/\(renderedPackage)/.DS_Store")
        }
        let jobID = try #require(viewModel.activeJob?.id)
        let cardID = try #require(viewModel.activeCardDraft?.id)
        let analysis = try #require(viewModel.preliminaryAnalysis)
        try viewModel.completeIngest(
            jobID: jobID, cardID: cardID, analysis: analysis,
            results: verifiedRows(destinationNames: ["Primary", "Secondary"]) + skipped,
            provenSkippedSourcePaths: proven ? ["/card/.DS_Store"] : []
        )
        #expect(viewModel.activeCard?.localState == (proven ? .locallySafe : .issues))
        #expect((viewModel.activeCard?.verifiedDestinationCount ?? 0) == (proven ? 2 : 0))
        #expect(viewModel.activeCard?.skippedFinderMetadataPaths == (proven ? ["/card/.DS_Store"] : nil))
        #expect(viewModel.activeCard?.countedSkippedFinderMetadataCount == (proven ? 1 : nil))
    }

    /// Finder wrote the `.DS_Store` after the card was analysed: it was never
    /// in the card's file count, so the card records that no skip was counted.
    @Test func aSkipFinderWroteAfterTheAnalysisIsNotCounted() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store, sourcePaths: ["/card/A.ARW"])
        viewModel.beginIngest(destinationCount: 2)
        let skipped = ["Primary", "Secondary"].map { destination in
            ResultRow(path: "/card/.DS_Store", status: ResultOutcome.skippedFinderMetadata.statusText,
                      size: 6, checksum: nil, destination: destination,
                      destinationPath: "/\(destination.lowercased())/\(renderedPackage)/.DS_Store")
        }
        let jobID = try #require(viewModel.activeJob?.id)
        let cardID = try #require(viewModel.activeCardDraft?.id)
        let analysis = try #require(viewModel.preliminaryAnalysis)
        try viewModel.completeIngest(
            jobID: jobID, cardID: cardID, analysis: analysis,
            results: verifiedRows(destinationNames: ["Primary", "Secondary"]) + skipped,
            provenSkippedSourcePaths: ["/card/.DS_Store"]
        )
        #expect(viewModel.activeCard?.localState == .locallySafe)
        #expect(viewModel.activeCard?.skippedFinderMetadataPaths == ["/card/.DS_Store"])
        #expect(viewModel.activeCard?.countedSkippedFinderMetadataCount == 0)
    }

    @Test func handoffFailurePreservesPersistedLocalVerificationEvidence() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)
        try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        let verified = try #require(viewModel.activeCard)
        let savesBeforeHandoffResult = store.saveCount

        // Delayed copy progress and a failed ASC MHL/report handoff cannot erase the local verdict.
        viewModel.updateProgressStage(.verifying)
        viewModel.operationFailed()
        viewModel.operationFailed() // Shared + native shell may both observe completion.

        #expect(viewModel.activeCard?.localState == .locallySafe)
        #expect(viewModel.activeCard?.locallySafeAt == verified.locallySafeAt)
        #expect(viewModel.activeCard?.provenance.confirmedFingerprint == verified.provenance.confirmedFingerprint)
        #expect(viewModel.activeCard?.verifiedDestinationCount == verified.verifiedDestinationCount)
        #expect(store.saveCount == savesBeforeHandoffResult)
        #expect(store.storedJobs.first?.cardIngests.first?.localState == .locallySafe)
    }

    @Test func unsuccessfulCompletionBeforeLocalFinalizationStillFailsCard() {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
        viewModel.beginIngest(destinationCount: 2)
        viewModel.updateProgressStage(.verifying)

        viewModel.operationFailed()

        #expect(viewModel.activeCard?.localState == .issues)
        #expect(viewModel.activeCard?.locallySafeAt == nil)
        #expect(viewModel.activeCard?.verifiedDestinationCount == 0)
        #expect(viewModel.activeCard?.provenance.confirmedFingerprint == nil)
    }

    @Test func completionRequiresConfiguredVerifiedDestinationCount() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)

        try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))

        #expect(viewModel.activeCard?.localState == .locallySafe)
    }

    @Test func startingWithTooFewDestinationsReportsRequiredCount() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)

        let began = viewModel.beginIngest(destinationCount: 1)

        #expect(viewModel.lastError == "Add 1 more destination for this 2-copy job")
        #expect(!began)
        #expect(viewModel.activeCard?.localState == .notStarted)
    }

    @Test func startingProjectWithNoDestinationsFailsClosed() {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())

        let began = viewModel.beginIngest(destinationCount: 0)

        #expect(!began)
        #expect(viewModel.lastError == "Add 2 more destinations for this 2-copy job")
        #expect(viewModel.activeCard?.localState == .notStarted)
    }

    @Test func rereportReusesStoredIndependenceInsteadOfRecountingGroups() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)
        let rows = verifiedRows(destinationNames: ["Primary", "Secondary"])
        try viewModel.completeIngest(results: rows)
        let card = try #require(viewModel.activeCard)
        #expect(card.localState == .locallySafe)

        let jobID = try #require(viewModel.activeJob?.id)
        let analysis = try #require(viewModel.preliminaryAnalysis)
        let rereport = try viewModel.completeIngest(
            jobID: jobID, cardID: card.id, analysis: analysis, results: rows
        )

        #expect(rereport.context?.independentDestinationCount == card.verifiedDestinationCount)
        #expect(rereport.locallySafe)
    }

    @Test func preparedPhotographerCardBlocksQuickModeWithConcreteStartError() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())

        let presentation = viewModel.startPresentation(
            preflightReady: true,
            sourceURL: nil,
            destinationCount: 2,
            verificationMode: .quick
        )
        let began = viewModel.beginIngest(
            destinationCount: 2,
            verificationMode: .quick
        )

        #expect(!presentation.canStart)
        #expect(
            presentation.blocker ==
                "Photographer ingests require Standard, Thorough, or Paranoid verification; Quick mode cannot establish locally safe evidence."
        )
        #expect(!began)
        #expect(viewModel.activeCard?.localState == .notStarted)
        #expect(viewModel.lastError == presentation.blocker)
    }

    @Test func remoteQueueFailureDoesNotChangeCopyingLocalEvidence() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
        _ = viewModel.beginIngest(destinationCount: 2)
        let cardID = try #require(viewModel.activeCard?.id)

        #expect(throws: RemoteBackupError.localArtifactNotVerified) {
            try viewModel.queueRemoteBackup(for: cardID, results: [])
        }

        #expect(viewModel.activeCard?.localState == .copying)
        #expect(viewModel.activeCard?.locallySafeAt == nil)
        #expect(viewModel.activeCard?.provenance.confirmedFingerprint == nil)
    }

    @Test func remoteSummaryRefreshPersistsForBackgroundJobAndSeparatesDestinations() throws {
        let store = InMemoryPhotographerJobStore()
        let backgroundJobID = UUID()
        let backgroundCardID = UUID()
        let activeJobID = UUID()
        let backgroundJob = summaryJob(id: backgroundJobID, cardID: backgroundCardID, updatedAt: now.addingTimeInterval(-10))
        let activeJob = summaryJob(id: activeJobID, cardID: UUID(), updatedAt: now)
        try store.save(backgroundJob)
        try store.save(activeJob)

        let targetA = UUID()
        let targetB = UUID()
        let package = try RemoteRelativePath(components: ["Jobs", "Background"])
        let entryA = RemoteManifestEntry(
            id: UUID(),
            relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: 10,
            sha256: String(repeating: "a", count: 64)
        )
        let entryB = RemoteManifestEntry(
            id: UUID(),
            relativePath: try RemoteRelativePath(components: ["B.mov"]),
            byteCount: 20,
            sha256: String(repeating: "b", count: 64)
        )
        let manifestA = try RemoteManifest(
            id: UUID(), jobID: backgroundJobID, cardIngestID: backgroundCardID,
            destinationProfileID: targetA, packageRelativePath: package,
            entries: [entryA], createdAt: now
        )
        let manifestB = try RemoteManifest(
            id: UUID(), jobID: backgroundJobID, cardIngestID: backgroundCardID,
            destinationProfileID: targetB, packageRelativePath: package,
            entries: [entryB], createdAt: now
        )
        try store.save(manifestA)
        try store.save(manifestB)
        let itemA = summaryItem(
            jobID: backgroundJobID, cardID: backgroundCardID, targetID: targetA,
            manifest: manifestA, entry: entryA, state: .uploadedUnverified, uploadedBytes: 10
        )
        let itemB = summaryItem(
            jobID: backgroundJobID, cardID: backgroundCardID, targetID: targetB,
            manifest: manifestB, entry: entryB, state: .queued, uploadedBytes: 0
        )

        let viewModel = makeViewModel(store: store)
        viewModel.refreshRemoteBackupSummary(for: backgroundCardID, items: [itemA, itemB])

        let savedBackground = try #require(store.storedJobs.first { $0.id == backgroundJobID })
        let savedCard = try #require(savedBackground.cardIngests.first)
        #expect(savedCard.remoteBackupSummaries[targetA]?.state == .uploadedUnverified)
        #expect(savedCard.remoteBackupSummaries[targetB]?.state == .queued)
        #expect(savedCard.remoteBackupSummaries[targetA]?.totalByteCount == 10)
        #expect(savedCard.remoteBackupSummaries[targetB]?.totalByteCount == 20)
        #expect(viewModel.activeJob?.id == activeJobID)
    }

    @Test func verifiedRemoteSummaryKeepsCompletionTimeAndDoesNotOverstateMixedEvidence() throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let entryA = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: 10, sha256: String(repeating: "a", count: 64)
        )
        let entryB = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["B.mov"]),
            byteCount: 20, sha256: String(repeating: "b", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [entryA, entryB], createdAt: eventDate
        )
        try store.save(manifest)
        var itemA = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: entryA, state: .verified, uploadedBytes: 10
        )
        itemA.verificationEvidence = .readBackSHA256(entryA.sha256)
        itemA.updatedAt = eventDate.addingTimeInterval(40)
        var itemB = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: entryB, state: .verified, uploadedBytes: 20
        )
        itemB.verificationEvidence = .sha256(entryB.sha256)
        itemB.updatedAt = eventDate.addingTimeInterval(60)

        let viewModel = makeViewModel(store: store)
        viewModel.refreshRemoteBackupSummary(for: cardID, items: [itemA, itemB])
        let mixed = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(mixed.state == .verified)
        #expect(mixed.verificationEvidence == .sha256(entryB.sha256))
        #expect(RemoteBackupStatusPresentation.make(summary: mixed).title == "Remote checksum verified")
        #expect(mixed.updatedAt == itemB.updatedAt)

        let reopened = PhotographerJobViewModel(
            store: store, now: { self.now.addingTimeInterval(100) },
            workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography)
        )
        reopened.refreshRemoteBackupSummary(for: cardID, items: [itemA, itemB])
        let refreshed = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(refreshed.updatedAt == itemB.updatedAt)

        itemB.verificationEvidence = .readBackSHA256(entryB.sha256)
        itemB.updatedAt = eventDate.addingTimeInterval(80)
        reopened.refreshRemoteBackupSummary(for: cardID, items: [itemA, itemB])
        let readBack = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(readBack.verificationEvidence == .readBackSHA256(entryA.sha256))
        #expect(RemoteBackupStatusPresentation.make(summary: readBack).title == "Uploaded · Downloaded and checked")
        #expect(readBack.updatedAt == itemB.updatedAt)
    }

    @Test(arguments: [RemoteBackupState.queued, .uploading, .retrying, .paused, .verifying, .verified])
    func uploadedFileDoesNotHideAnotherFileStillPendingOrVerified(otherState: RemoteBackupState) throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let first = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: 10, sha256: String(repeating: "a", count: 64)
        )
        let second = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["B.mov"]),
            byteCount: 20, sha256: String(repeating: "b", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [first, second], createdAt: eventDate
        )
        try store.save(manifest)
        let uploaded = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: first, state: .uploadedUnverified, uploadedBytes: 10
        )
        var other = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: second, state: otherState,
            uploadedBytes: otherState == .verified ? 20 : 0
        )
        if otherState == .verified { other.verificationEvidence = .readBackSHA256(second.sha256) }

        let viewModel = makeViewModel(store: store)
        viewModel.refreshRemoteBackupSummary(for: cardID, items: [uploaded, other])

        let summary = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(summary.state == (otherState == .verified ? .uploadedUnverified : otherState))
        #expect(summary.verificationEvidence == .none)
        #expect(!RemoteBackupStatusPresentation.make(summary: summary).isFullyBackedUp)
        #expect(summary.uploadedFileCount < summary.totalFileCount || otherState == .verified)
    }

    @Test func verifiedQueueItemWithoutDigestShowsMissingEvidenceInsteadOfQueued() throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let entry = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: 10, sha256: String(repeating: "a", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [entry], createdAt: eventDate
        )
        try store.save(manifest)
        var item = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: entry, state: .verified, uploadedBytes: 10
        )

        let viewModel = makeViewModel(store: store)
        viewModel.refreshRemoteBackupSummary(for: cardID, items: [item])

        let summary = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        let presentation = RemoteBackupStatusPresentation.make(summary: summary)
        #expect(summary.state == .verified)
        #expect(summary.verificationEvidence == .none)
        #expect(presentation.title == "Verification Evidence Missing")
        #expect(!presentation.isFullyBackedUp)

        item.verificationEvidence = .readBackSHA256(String(repeating: "b", count: 64))
        viewModel.refreshRemoteBackupSummary(for: cardID, items: [item])
        let mismatch = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(mismatch.state == .failed)
        #expect(mismatch.verificationEvidence == .none)
        #expect(mismatch.errorSummary?.contains("does not match") == true)
        #expect(!RemoteBackupStatusPresentation.make(summary: mismatch).isFullyBackedUp)
    }

    @Test(arguments: [RemoteBackupState.uploadedUnverified, .verified])
    func partialManifestCannotClaimCompletedOffSiteBackup(terminalState: RemoteBackupState) throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let first = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: 10, sha256: String(repeating: "a", count: 64)
        )
        let second = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["B.mov"]),
            byteCount: 20, sha256: String(repeating: "b", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [first, second], createdAt: eventDate
        )
        try store.save(manifest)
        var itemA = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: first, state: terminalState, uploadedBytes: 10
        )
        if terminalState == .verified { itemA.verificationEvidence = .readBackSHA256(first.sha256) }
        let viewModel = makeViewModel(store: store)

        viewModel.refreshRemoteBackupSummary(for: cardID, items: [itemA])

        let partial = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(partial.state == .failed)
        #expect(partial.totalFileCount == 2)
        #expect(partial.uploadedFileCount == 1)
        #expect(partial.verificationEvidence == .none)
        #expect(partial.errorSummary?.contains("incomplete") == true)
        #expect(!RemoteBackupStatusPresentation.make(summary: partial).isFullyBackedUp)

        var itemB = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: second, state: terminalState, uploadedBytes: 20
        )
        if terminalState == .verified { itemB.verificationEvidence = .readBackSHA256(second.sha256) }
        viewModel.refreshRemoteBackupSummary(for: cardID, items: [itemA, itemB])

        let complete = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(complete.state == terminalState)
        #expect(complete.totalFileCount == 2)
        #expect(complete.uploadedFileCount == 2)
        #expect(complete.errorSummary == nil)
        #expect(RemoteBackupStatusPresentation.make(summary: complete).title ==
            (terminalState == .verified ? "Uploaded · Downloaded and checked" : "Uploaded · Unverified"))
        #expect(RemoteBackupStatusPresentation.make(summary: complete).isFullyBackedUp == (terminalState == .verified))
    }

    @Test(arguments: [RemoteBackupState.uploadedUnverified, .verified], [Int64(-1), 0, 9, 11])
    func terminalRemoteByteCountMustMatchManifest(terminalState: RemoteBackupState, recordedBytes: Int64) throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let entry = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: 10, sha256: String(repeating: "a", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [entry], createdAt: eventDate
        )
        try store.save(manifest)
        var item = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: entry, state: terminalState, uploadedBytes: recordedBytes
        )
        if terminalState == .verified { item.verificationEvidence = .readBackSHA256(entry.sha256) }
        let viewModel = makeViewModel(store: store)

        viewModel.refreshRemoteBackupSummary(for: cardID, items: [item])

        let inconsistent = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(inconsistent.state == .failed)
        #expect(inconsistent.uploadedFileCount == 0)
        #expect(inconsistent.verificationEvidence == .none)
        #expect(inconsistent.errorSummary?.contains("inconsistent") == true)
        #expect(!RemoteBackupStatusPresentation.make(summary: inconsistent).isFullyBackedUp)

        item.uploadedByteCount = entry.byteCount
        viewModel.refreshRemoteBackupSummary(for: cardID, items: [item])

        let consistent = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(consistent.state == terminalState)
        #expect(consistent.uploadedFileCount == 1)
        #expect(consistent.errorSummary == nil)
        #expect(RemoteBackupStatusPresentation.make(summary: consistent).isFullyBackedUp == (terminalState == .verified))
    }

    @Test func completedRemoteBackupStillShowsEarlierPartialCleanupPath() throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let entry = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: 10, sha256: String(repeating: "a", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [entry], createdAt: eventDate
        )
        try store.save(manifest)
        var item = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: entry, state: .verified, uploadedBytes: 10
        )
        item.verificationEvidence = .readBackSHA256(entry.sha256)
        let oldTemporary = try RemoteRelativePath(components: ["Jobs", ".bitmatch-upload-11111111-2222-3333-4444-555555555555"])
        item.abandonedTemporaryRemoteRelativePaths = [oldTemporary]

        makeViewModel(store: store).refreshRemoteBackupSummary(for: cardID, items: [item])

        let summary = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(summary.state == .verified)
        #expect(RemoteBackupStatusPresentation.make(summary: summary).isFullyBackedUp)
        #expect(summary.errorSummary?.contains(oldTemporary.description) == true)
        #expect(summary.errorSummary?.contains("restart from zero") == true)
    }

    @Test func zeroByteRemoteReadbackRemainsValid() throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let entry = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["empty.txt"]),
            byteCount: 0, sha256: String(repeating: "a", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [entry], createdAt: eventDate
        )
        try store.save(manifest)
        var item = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: entry, state: .verified, uploadedBytes: 0
        )
        item.verificationEvidence = .readBackSHA256(entry.sha256)

        makeViewModel(store: store).refreshRemoteBackupSummary(for: cardID, items: [item])

        let summary = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(summary.state == .verified)
        #expect(summary.totalByteCount == 0)
        #expect(RemoteBackupStatusPresentation.make(summary: summary).isFullyBackedUp)
    }

    @Test func overflowingPersistedRemoteTotalsFailClosedWithoutTrapping() throws {
        let store = InMemoryPhotographerJobStore()
        let jobID = UUID()
        let cardID = UUID()
        let targetID = UUID()
        try store.save(summaryJob(id: jobID, cardID: cardID, updatedAt: eventDate))
        let first = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["A.mov"]),
            byteCount: Int64.max, sha256: String(repeating: "a", count: 64)
        )
        let second = RemoteManifestEntry(
            id: UUID(), relativePath: try RemoteRelativePath(components: ["B.mov"]),
            byteCount: 1, sha256: String(repeating: "b", count: 64)
        )
        let manifest = try RemoteManifest(
            id: UUID(), jobID: jobID, cardIngestID: cardID,
            destinationProfileID: targetID,
            packageRelativePath: RemoteRelativePath(components: ["Jobs", "Background"]),
            entries: [first, second], createdAt: eventDate
        )
        try store.save(manifest)
        var itemA = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: first, state: .verified, uploadedBytes: Int64.max
        )
        itemA.verificationEvidence = .readBackSHA256(first.sha256)
        var itemB = summaryItem(
            jobID: jobID, cardID: cardID, targetID: targetID,
            manifest: manifest, entry: second, state: .verified, uploadedBytes: 1
        )
        itemB.verificationEvidence = .readBackSHA256(second.sha256)

        makeViewModel(store: store).refreshRemoteBackupSummary(for: cardID, items: [itemA, itemB])

        let summary = try #require(store.storedJobs.first?.cardIngests.first?.remoteBackupSummaries[targetID])
        #expect(summary.state == .failed)
        #expect(summary.totalByteCount == Int64.max)
        #expect(summary.uploadedByteCount == Int64.max)
        #expect(summary.errorSummary?.contains("inconsistent") == true)
        #expect(!RemoteBackupStatusPresentation.make(summary: summary).isFullyBackedUp)
    }

    @Test func terminalCardsCannotBeginAgainAndRequireNextCardSetup() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
        _ = viewModel.beginIngest(destinationCount: 2)
        try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))

        let began = viewModel.beginIngest(destinationCount: 2)

        #expect(!began)
        #expect(viewModel.activeCard?.localState == .locallySafe)
        #expect(viewModel.startPresentation(preflightReady: true, sourceURL: nil, destinationCount: 2).blocker == "Set up the next card before starting")
    }

    @Test func changedSourceInvalidatesPreparedCard() throws {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
        let source = URL(fileURLWithPath: "/Volumes/CARD1")
        let signature = setupSignature()
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", sourceURL: source, setupSignature: signature, analysis: analysis("source"))

        viewModel.sourceDidChange(to: URL(fileURLWithPath: "/Volumes/CARD2"))
        viewModel.sourceDidChange(to: source)

        #expect(!viewModel.isStartEligible(preflightReady: true, sourceURL: source, destinationCount: 2))
    }

    /// Plant: in `setupDuplicateWarning`, return `duplicateWarning` always.
    @Test func theEarlierCardWarningLeavesWithItsCard() throws {
        let source = URL(fileURLWithPath: "/Volumes/CARD1")
        func warned() throws -> PhotographerJobViewModel {
            let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
            viewModel.resetForNextCard()
            try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", sourceURL: source,
                                      setupSignature: setupSignature(), analysis: analysis("preliminary"))
            #expect(viewModel.setupDuplicateWarning != nil)
            return viewModel
        }

        let otherCard = try warned()
        otherCard.sourceDidChange(to: URL(fileURLWithPath: "/Volumes/CARD2"))
        #expect(otherCard.setupDuplicateWarning == nil)

        let cancelled = try warned()
        cancelled.cancelIngest()
        #expect(cancelled.setupDuplicateWarning == nil)
    }

    @Test func everySetupSignatureCategoryInvalidatesPreparation() throws {
        let original = setupSignature()
        let variants = [
            PhotographerSetupSignature(clientName: "Jones", jobName: original.jobName, eventDate: original.eventDate, photographerName: original.photographerName, cameraName: original.cameraName, cardNumber: original.cardNumber, recipe: original.recipe),
            PhotographerSetupSignature(clientName: original.clientName, jobName: "Other", eventDate: original.eventDate, photographerName: original.photographerName, cameraName: original.cameraName, cardNumber: original.cardNumber, recipe: original.recipe),
            PhotographerSetupSignature(clientName: original.clientName, jobName: original.jobName, eventDate: eventDate.addingTimeInterval(86_400), photographerName: original.photographerName, cameraName: original.cameraName, cardNumber: original.cardNumber, recipe: original.recipe),
            PhotographerSetupSignature(clientName: original.clientName, jobName: original.jobName, eventDate: original.eventDate, photographerName: "Sam", cameraName: original.cameraName, cardNumber: original.cardNumber, recipe: original.recipe),
            PhotographerSetupSignature(clientName: original.clientName, jobName: original.jobName, eventDate: original.eventDate, photographerName: original.photographerName, cameraName: "Canon", cardNumber: original.cardNumber, recipe: original.recipe),
            PhotographerSetupSignature(clientName: original.clientName, jobName: original.jobName, eventDate: original.eventDate, photographerName: original.photographerName, cameraName: original.cameraName, cardNumber: 2, recipe: original.recipe),
            PhotographerSetupSignature(clientName: original.clientName, jobName: original.jobName, eventDate: original.eventDate, photographerName: original.photographerName, cameraName: original.cameraName, cardNumber: original.cardNumber, recipe: FolderRecipe(id: UUID(), name: "Custom", layers: original.recipe.layers))
        ]
        for variant in variants {
            let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
            let source = URL(fileURLWithPath: "/Volumes/CARD1")
            viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
            try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", sourceURL: source, setupSignature: original, analysis: analysis("sig"))
            viewModel.updateSetupSignature(variant)
            viewModel.updateSetupSignature(original)
            #expect(!viewModel.isStartEligible(preflightReady: true, sourceURL: source, destinationCount: 2))
        }
    }

    @Test func editingAndRepreparingPendingCardPreservesIdentityAndCardNumber() async throws {
        let source = URL(fileURLWithPath: "/Volumes/CARD1")
        let viewModel = PhotographerJobViewModel(
            store: InMemoryPhotographerJobStore(),
            now: { self.now },
            entryEnumerator: { source, _ in
                [FileEntry(
                    url: source.appendingPathComponent("A.ARW"),
                    relativePath: "A.ARW",
                    size: 100
                )]
            },
            workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography)
        )
        let original = setupSignature()
        viewModel.startPreparingDraftCard(sourceURL: source, setupSignature: original)
        await viewModel.waitForSetupForTesting()
        let originalID = try #require(viewModel.activeCard?.id)
        #expect(viewModel.proposedCardNumber(cameraName: original.cameraName) == 1)
        var editedRecipe = original.recipe
        editedRecipe.name = "Edited Wedding"
        let edited = PhotographerSetupSignature(
            clientName: "Jones",
            jobName: "Jones Wedding",
            eventDate: eventDate.addingTimeInterval(86_400),
            photographerName: "Sam",
            cameraName: "Canon R5",
            cardNumber: 1,
            recipe: editedRecipe
        )

        viewModel.updateSetupSignature(edited)
        viewModel.startPreparingDraftCard(sourceURL: source, setupSignature: edited)
        await viewModel.waitForSetupForTesting()

        #expect(viewModel.activeJob?.clientName == "Jones")
        #expect(viewModel.activeJob?.jobName == "Jones Wedding")
        #expect(viewModel.activeCard?.id == originalID)
        #expect(viewModel.activeCard?.provenance.cardNumber == 1)
        #expect(viewModel.activeJob?.cardIngests.count == 1)
        #expect(viewModel.activeCard?.provenance.cameraName == "Canon R5")
    }

    @Test func exactVerifiedDestinationCountPersistsAndRestoresMostRecentSession() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        _ = viewModel.beginIngest(destinationCount: 3)
        try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary", "Archive"]))

        let restored = makeViewModel(store: store)

        #expect(restored.activeJob?.id == viewModel.activeJob?.id)
        #expect(restored.activeJob?.cardIngests.first?.verifiedDestinationCount == 3)
        #expect(PhotographerSessionPresentation.make(job: try #require(restored.activeJob)).rows.first?.verifiedCopyTitle == "3 of 2 verified")
    }

    @Test func activeRunFailureDowngradesAnAlreadyFinalizedCard() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        _ = viewModel.beginIngest(destinationCount: 2)
        try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        let job = try #require(viewModel.activeJob)
        let card = try #require(job.cardIngests.first)
        viewModel.operationFailed(jobID: job.id, cardID: card.id)
        let result = try #require(viewModel.activeJob?.cardIngests.first)
        #expect(result.localState == .issues)
        #expect(result.locallySafeAt == nil)
        #expect(result.provenance.confirmedFingerprint == nil)
        #expect(store.storedJobs.first?.cardIngests.first == result)
    }

    private func recoveryLocations(in root: URL) throws -> (source: URL, backups: [URL]) {
        let source = root.appendingPathComponent("Card", isDirectory: true)
        let backups = ["Primary", "Secondary"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in [source] + backups {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return (source, backups)
    }

    @Test func unconfirmedSafeCardWaitsForReadableHistoryAndThenSettles() throws {
        let store = InMemoryPhotographerJobStore()
        let original = preparedViewModel(store: store)
        _ = original.beginIngest(destinationCount: 2)
        try original.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        var job = try #require(original.activeJob)
        job.cardIngests[0].historySettled = false
        try store.save(job)
        let card = job.cardIngests[0]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("unconfirmed-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LocalTransferJournal(fileURL: root.appendingPathComponent("journal.json"))
        let folders = try recoveryLocations(in: root)
        try journal.enqueue(sourceURL: folders.source, destinationURLs: folders.backups, verificationMode: .standard,
                            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
                            projectID: job.id, projectCardID: card.id)
        var record = try #require(journal.records.first)
        record.state = .completed
        record.endedAt = now
        record.results = verifiedRows(destinationNames: ["Primary", "Secondary"])
        record.independentDestinationCount = 2
        record.runDestinationURLs = [URL(fileURLWithPath: "/primary"), URL(fileURLWithPath: "/secondary")]
        record.plannedFileCounts = [1, 1]
        let unreadableURL = root.appendingPathComponent("unreadable.json")
        try Data("not JSON".utf8).write(to: unreadableURL)
        let unreadable = LocalTransferJournal(fileURL: unreadableURL)
        #expect(!unreadable.historyAvailable)
        // The Mac factory must pass availability before the view model loads
        // its nonempty recovered records; otherwise construction persists a false issue.
        let failedRecoveryURL = root.appendingPathComponent("failed-recovery.json")
        var running = record
        running.state = .running
        try JSONEncoder().encode([running]).write(to: failedRecoveryURL)
        let failedRecovery = LocalTransferJournal(fileURL: failedRecoveryURL,
            beforeRecoveryPersist: { throw NSError(domain: "Recovery", code: 1) })
        #expect(!failedRecovery.historyAvailable)
        #expect(!failedRecovery.records.isEmpty)
        let restored = MacAppEnvironment.makeProjectViewModel(store: store,
            remoteBackupCoordinator: RemoteBackupCoordinator(store: store), journal: failedRecovery)
        let unconfirmed = try #require(restored.activeJob?.cardIngests.first)
        let row = PhotographerCardRowPresentation.make(card: unconfirmed, verifiedDestinationCount: 2)
        #expect(row.statusTitle == "Unconfirmed")
        #expect(row.status.tone == .neutral)
        restored.recoverIncompleteTransfers([record], historyAvailable: true)
        let confirmed = try #require(restored.activeJob?.cardIngests.first)
        #expect(confirmed.historySettled == true)
        #expect(PhotographerCardRowPresentation.make(card: confirmed, verifiedDestinationCount: 2).statusTitle == "Locally Safe")
        #expect(store.storedJobs.first?.cardIngests.first?.historySettled == true)
    }

    @Test func missingHistoryDowngradesUnconfirmedCardButOldCardStillDecodes() throws {
        let store = InMemoryPhotographerJobStore()
        let original = preparedViewModel(store: store)
        _ = original.beginIngest(destinationCount: 2)
        try original.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        var job = try #require(original.activeJob)
        var card = try #require(job.cardIngests.first)
        var legacy = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(card)) as? [String: Any])
        legacy.removeValue(forKey: "historySettled")
        let oldCard = try JSONDecoder().decode(CardIngest.self, from: JSONSerialization.data(withJSONObject: legacy))
        #expect(oldCard.historySettled == nil)
        #expect(PhotographerCardRowPresentation.make(card: oldCard, verifiedDestinationCount: 2).statusTitle == "Locally Safe")
        card.historySettled = false
        job.cardIngests[0] = card
        try store.save(job)
        let restored = makeViewModel(store: store)
        restored.recoverIncompleteTransfers([], historyAvailable: true)
        #expect(restored.activeJob?.cardIngests.first?.localState == .issues)
    }

    @Test func recoveryCommitsCompletedHistoryForAnUnsettledCard() throws {
        let store = InMemoryPhotographerJobStore()
        let original = preparedViewModel(store: store)
        _ = original.beginIngest(destinationCount: 2)
        let job = try #require(original.activeJob)
        let card = try #require(job.cardIngests.first)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LocalTransferJournal(fileURL: root.appendingPathComponent("journal.json"))
        let folders = try recoveryLocations(in: root)
        try journal.enqueue(sourceURL: folders.source, destinationURLs: folders.backups, verificationMode: .standard,
                            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
                            projectID: job.id, projectCardID: card.id)
        var record = try #require(journal.records.first)
        record.state = .completed
        record.endedAt = now
        record.results = verifiedRows(destinationNames: ["Primary", "Secondary"])
        record.independentDestinationCount = 2
        record.runDestinationURLs = [URL(fileURLWithPath: "/primary"), URL(fileURLWithPath: "/secondary")]
        record.plannedFileCounts = [1, 1]
        var prepared = card
        prepared.localState = .locallySafe
        prepared.locallySafeAt = now
        prepared.verifiedDestinationCount = 2
        prepared.provenance.confirmedFingerprint = "prepared-evidence"
        record.projectCardSnapshot = try JSONEncoder().encode(prepared)
        var oneDrive = record
        oneDrive.independentDestinationCount = 1
        var corrupt = record
        corrupt.projectCardSnapshot = Data("bad snapshot".utf8)
        var noSnapshot = record
        noSnapshot.projectCardSnapshot = nil
        for (candidate, available) in [(oneDrive, true), (corrupt, true), (noSnapshot, true), (record, false)] {
            try store.save(job)
            let reopened = PhotographerJobViewModel(store: store, now: { now },
                workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography),
                recoveryRecords: [candidate], historyAvailable: available)
            #expect(reopened.activeJob?.cardIngests.first?.localState != .locallySafe)
            #expect(store.storedJobs.first?.cardIngests.first?.localState != .locallySafe)
        }
        try store.save(job)
        var unsafe = record
        unsafe.state = .issues
        let interrupted = PhotographerJobViewModel(store: store, now: { now },
            workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography), recoveryRecords: [unsafe])
        #expect(interrupted.activeJob?.cardIngests.first?.localState == .issues)
        try store.save(job)
        original.recoverIncompleteTransfers([record])
        let result = try #require(original.activeJob?.cardIngests.first)
        #expect(result.localState == .locallySafe)
        #expect(result.locallySafeAt == now)
        #expect(result.verifiedDestinationCount == 2)
        #expect(result.provenance.confirmedFingerprint == "prepared-evidence")
        #expect(store.storedJobs.first?.cardIngests.first == result)
        try store.save(job)
        let reopened = PhotographerJobViewModel(store: store, now: { now },
            workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography), recoveryRecords: [record])
        #expect(reopened.activeJob?.cardIngests.first == result)
        #expect(store.storedJobs.first?.cardIngests.first == result)

        // The clock moved backwards between attempts. Check both startup with
        // History available and reconciliation after the store has loaded.
        func attempt(offset: TimeInterval) -> LocalTransferRecord {
            LocalTransferRecord(id: UUID(), createdAt: record.createdAt.addingTimeInterval(offset),
                source: record.source, destinations: record.destinations, verificationMode: .standard,
                cameraSettings: .init(), reportSettings: ReportPrefs(), projectID: job.id, projectCardID: card.id)
        }
        var previous = attempt(offset: 60)
        previous.state = .failed
        previous.failureReason = ResultFailureReason.outOfSpace.rawValue
        var interruptedRetry = attempt(offset: -60)
        interruptedRetry.state = .interrupted
        for (history, expected) in [([record, previous], PhotographerLocalState.locallySafe),
                                    ([interruptedRetry, record], .issues)] {
            for delayed in [false, true] {
                try store.save(job)
                let model = PhotographerJobViewModel(store: store, now: { now },
                    workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography),
                    recoveryRecords: delayed ? [] : history)
                if delayed { model.recoverIncompleteTransfers(history) }
                let restored = try #require(model.activeJob?.cardIngests.first)
                #expect(restored.localState == expected)
                #expect(store.storedJobs.first?.cardIngests.first == restored)
                if expected == .locallySafe {
                    #expect(restored.provenance.confirmedFingerprint == "prepared-evidence")
                    #expect(model.lastError == nil)
                } else {
                    #expect(restored.locallySafeAt == nil)
                    #expect(restored.verifiedDestinationCount == 0)
                }
            }
        }
    }

    @Test func projectRelaunchChecksExistingEvidenceAgainstReadableHistory() throws {
        let store = InMemoryPhotographerJobStore()
        let model = preparedViewModel(store: store)
        _ = model.beginIngest(destinationCount: 2)
        try model.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        var job = try #require(model.activeJob)
        let card = job.cardIngests[0]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let folders = try recoveryLocations(in: root)
        let journal = LocalTransferJournal(fileURL: root.appendingPathComponent("journal.json"))
        try journal.enqueue(sourceURL: folders.source, destinationURLs: folders.backups, verificationMode: .standard,
                            cameraSettings: .init(), reportSettings: .init(), projectID: job.id, projectCardID: card.id)
        var record = try #require(journal.records.first)
        record.state = .completed
        record.endedAt = now
        record.results = verifiedRows(destinationNames: ["Primary", "Secondary"])
        record.runDestinationURLs = [URL(fileURLWithPath: "/primary"), URL(fileURLWithPath: "/secondary")]
        record.plannedFileCounts = [1, 1]
        record.independentDestinationCount = 2
        record.projectCardSnapshot = try JSONEncoder().encode(card)
        var single = record
        single.independentDestinationCount = 1
        var stale = record
        var snapshot = card
        snapshot.provenance.confirmedFingerprint = "another-ingest"
        stale.projectCardSnapshot = try JSONEncoder().encode(snapshot)
        var mismatch = record
        var other = card
        other.verifiedDestinationCount = 3
        mismatch.projectCardSnapshot = try JSONEncoder().encode(other)
        var differentRoute = record
        other = card
        other.renderedRelativePath += "-02"
        differentRoute.projectCardSnapshot = try JSONEncoder().encode(other)
        var wrongTime = record
        other = card
        other.locallySafeAt = now.addingTimeInterval(-60)
        wrongTime.projectCardSnapshot = try JSONEncoder().encode(other)
        var corrupt = record
        corrupt.projectCardSnapshot = Data("bad snapshot".utf8)
        var legacy = record
        legacy.independentDestinationCount = nil
        legacy.projectCardSnapshot = nil
        var interrupted = record
        interrupted.state = .interrupted

        for settled: Bool? in [nil, true, false] {
            job.cardIngests[0].historySettled = settled
            for delayed in [false, true] {
                for (candidate, shouldVerify) in [(single, false), (stale, false), (mismatch, false), (corrupt, false),
                                                  (differentRoute, false), (wrongTime, false),
                                                  (legacy, settled != false), (record, true)] {
                    try store.save(job)
                    let restored = PhotographerJobViewModel(store: store, now: { now },
                        workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography),
                        recoveryRecords: delayed ? [interrupted] : [candidate], historyAvailable: !delayed)
                    if delayed {
                        #expect(store.storedJobs.first?.cardIngests.first == job.cardIngests.first)
                        restored.recoverIncompleteTransfers([candidate])
                    }
                    let result = try #require(restored.activeJob?.cardIngests.first)
                    #expect(result.localState == (shouldVerify ? .locallySafe : .issues))
                    #expect(result.verifiedDestinationCount == (shouldVerify ? 2 : 0))
                    #expect(result.provenance.confirmedFingerprint == (shouldVerify ? card.provenance.confirmedFingerprint : nil))
                    if shouldVerify { #expect(result.historySettled != false) }
                    #expect(store.storedJobs.first?.cardIngests.first == result)
                    let saves = store.saveCount
                    restored.recoverIncompleteTransfers([candidate])
                    #expect(store.saveCount == saves)
                }
            }
        }

        // History can arrive before the project store opens. Exercise the two
        // real date encodings as well as a contradictory disk count.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for fraction in [0.4, 0.6, 0.999] {
            job.cardIngests[0].locallySafeAt = now.addingTimeInterval(fraction)
            job.cardIngests[0].historySettled = true
            let stored = try decoder.decode(PhotographerJob.self, from: encoder.encode(job))
            var prepared = job.cardIngests[0]
            prepared.historySettled = nil
            record.projectCardSnapshot = try JSONEncoder().encode(prepared)
            for count in [1, 2] {
                record.independentDestinationCount = count
                let deferred = DeferredPhotographerJobStore(storedJobs: [stored])
                let restored = PhotographerJobViewModel(store: deferred, now: { now },
                    workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography))
                restored.recoverIncompleteTransfers([record])
                deferred.becomeAvailable()
                let result = try #require(restored.activeJob?.cardIngests.first)
                #expect(result.localState == (count == 2 ? .locallySafe : .issues))
                #expect(deferred.storedJobs.first?.cardIngests.first == result)
            }
        }
    }

    @Test func recoveryDowngradesSafeCardWhenItsLatestTransferDidNotComplete() throws {
        let store = InMemoryPhotographerJobStore()
        let original = preparedViewModel(store: store)
        _ = original.beginIngest(destinationCount: 2)
        try original.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        let job = try #require(original.activeJob)
        let card = try #require(job.cardIngests.first)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("project-recovery-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let journal = LocalTransferJournal(fileURL: root.appendingPathComponent("journal.json"))
        try journal.enqueue(sourceURL: root, destinationURLs: [root], verificationMode: .standard,
                            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
                            projectID: job.id, projectCardID: card.id)
        var record = try #require(journal.records.first)
        let recovered = makeViewModel(store: store)
        #expect(recovered.activeJob?.cardIngests.first?.localState == .locallySafe)
        record.state = .interrupted
        recovered.recoverIncompleteTransfers([record])
        let result = try #require(recovered.activeJob?.cardIngests.first)
        #expect(result.localState == .issues)
        #expect(result.locallySafeAt == nil)
        #expect(result.provenance.confirmedFingerprint == nil)
        #expect(result.verifiedDestinationCount == 0)
        #expect(store.storedJobs.first?.cardIngests.first == result)
    }

    @Test func loadingInterruptedCardDurablyDowngradesItAndClearsSafetyEvidence() throws {
        let store = InMemoryPhotographerJobStore()
        let original = preparedViewModel(store: store)
        var job = try #require(original.activeJob)
        var stale = try #require(job.cardIngests.first)
        stale.localState = .verifying
        stale.locallySafeAt = now
        stale.provenance.confirmedFingerprint = "stale-confirmed-fingerprint"
        stale.verifiedDestinationCount = 2
        job.cardIngests = [stale]
        try store.save(job)

        let recovered = makeViewModel(store: store)
        let recoveredCard = try #require(recovered.activeJob?.cardIngests.first)

        #expect(recoveredCard.localState == .issues)
        #expect(recoveredCard.locallySafeAt == nil)
        #expect(recoveredCard.provenance.confirmedFingerprint == nil)
        #expect(recoveredCard.verifiedDestinationCount == 0)
        #expect(store.storedJobs.first?.cardIngests.first == recoveredCard)
        #expect(recovered.activeCardDraft == nil)
        #expect(recovered.lastError?.contains("Recovered") == true)

        try recovered.prepareCard(
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            analysis: analysis("retry")
        )
        #expect(recovered.activeJob?.cardIngests.count == 2)
        #expect(recovered.activeCard?.localState == .notStarted)
    }

    @Test func staleAsyncSetupCompletionAfterSourceChangeIsIgnored() async throws {
        let gate = AsyncSetupGate()
        let viewModel = PhotographerJobViewModel(store: InMemoryPhotographerJobStore(), now: { self.now }, entryEnumerator: { url, _ in
            gate.wait()
            return [FileEntry(url: url.appendingPathComponent("A.ARW"), relativePath: "A.ARW", size: 100)]
        }, workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography))
        let first = URL(fileURLWithPath: "/Volumes/CARD1")
        viewModel.startPreparingDraftCard(sourceURL: first, setupSignature: setupSignature())
        await Task.yield()

        viewModel.sourceDidChange(to: URL(fileURLWithPath: "/Volumes/CARD2"))
        gate.open()
        await viewModel.waitForSetupForTesting()

        #expect(viewModel.activeCard == nil)
        #expect(!viewModel.isPreparing)
    }

    @Test func asyncSetupDoesNotBlockMainActorAndCancellationClearsPreparingState() async {
        let gate = AsyncSetupGate()
        let viewModel = PhotographerJobViewModel(store: InMemoryPhotographerJobStore(), entryEnumerator: { url, check in
            gate.wait()
            try check()
            return [FileEntry(url: url, relativePath: "A.ARW", size: 100)]
        }, workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography))

        viewModel.startPreparingDraftCard(sourceURL: URL(fileURLWithPath: "/Volumes/CARD1"), setupSignature: setupSignature())
        #expect(viewModel.isPreparing)
        var mainActorAdvanced = false
        await Task.yield()
        mainActorAdvanced = true
        viewModel.sourceDidChange(to: URL(fileURLWithPath: "/Volumes/CARD2"))
        gate.open()
        await viewModel.waitForSetupForTesting()

        #expect(mainActorAdvanced)
        #expect(!viewModel.isPreparing)
        #expect(viewModel.activeCard == nil)
    }

    @Test func userCancellationStopsPreparingDraftWithoutCreatingACard() async {
        let gate = AsyncSetupGate()
        let viewModel = PhotographerJobViewModel(store: InMemoryPhotographerJobStore(), entryEnumerator: { url, check in
            gate.wait()
            try check()
            return [FileEntry(url: url, relativePath: "A.ARW", size: 100)]
        }, workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography))

        viewModel.startPreparingDraftCard(sourceURL: URL(fileURLWithPath: "/Volumes/CARD1"), setupSignature: setupSignature())
        #expect(viewModel.isPreparing)

        viewModel.cancelPreparingDraftCard()
        #expect(!viewModel.isPreparing)
        gate.open()
        await viewModel.waitForSetupForTesting()

        #expect(viewModel.activeCard == nil)
        #expect(viewModel.preparationError == nil)
    }

    @Test func duplicateNavigationRevealsAndPublishesDashboardFocusTarget() throws {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony", analysis: analysis("same"))
        let earlierID = try #require(viewModel.activeCard?.id)
        viewModel.resetForNextCard()
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony", analysis: analysis("same"))

        viewModel.focusCardIngest(id: earlierID)

        #expect(viewModel.focusedCardIngestID == earlierID)
        #expect(viewModel.dashboardJob?.cardIngests.contains { $0.id == earlierID } == true)
    }

    /// Plant: in `createWeddingJob`, delete the `dashboardJobID` line.
    @Test func aNewProjectIsShownAfterARelaunch() throws {
        let store = InMemoryPhotographerJobStore()
        try store.save(summaryJob(id: UUID(), cardID: UUID(), updatedAt: now))
        let viewModel = makeViewModel(store: store)
        #expect(viewModel.dashboardJob?.jobName == "Background Job")

        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)

        #expect(viewModel.dashboardJob?.jobName == "Smith Wedding")
    }

    /// Plant: in `prepareCard`, delete the `dashboardJobID` line for the
    /// second check, or in `beginIngest` for the last one.
    @Test func theCurrentProjectReturnsAfterShowingAnEarlierCard() throws {
        let store = InMemoryPhotographerJobStore()
        let earlierID = UUID()
        try store.save(summaryJob(id: UUID(), cardID: earlierID, updatedAt: now))
        let viewModel = makeViewModel(store: store)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)

        viewModel.focusCardIngest(id: earlierID)
        #expect(viewModel.dashboardJob?.jobName == "Background Job")
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("fingerprint"))
        #expect(viewModel.dashboardJob?.jobName == "Smith Wedding")

        viewModel.focusCardIngest(id: earlierID)
        #expect(viewModel.beginIngest(destinationCount: 2))
        #expect(viewModel.dashboardJob?.jobName == "Smith Wedding")
    }

    @Test func duplicatePortablePackageRouteIsRejectedWhenCardLayerIsDisabled() throws {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
        let cardLayerID = try #require(
            viewModel.draftRecipe.layers.first { $0.kind == .cardNumber }?.id
        )
        viewModel.setDraftLayer(cardLayerID, isEnabled: false)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try viewModel.prepareCard(
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            analysis: analysis("first")
        )
        viewModel.resetForNextCard()

        do {
            try viewModel.prepareCard(
                photographerName: "Mike",
                cameraName: "Sony A7 IV",
                analysis: analysis("second")
            )
            Issue.record("Expected duplicate portable package route to be rejected")
        } catch PhotographerJobViewModelError.duplicatePackageRoute(let path) {
            #expect(path == "1970-01-01_Smith-Wedding/Originals/Mike/Sony-A7-IV")
        }

        #expect(viewModel.activeJob?.cardIngests.count == 1)
    }

    @Test func reconfiguringTheSamePendingCardMayKeepItsPortablePackageRoute() throws {
        let viewModel = makeViewModel(store: InMemoryPhotographerJobStore())
        let cardLayerID = try #require(
            viewModel.draftRecipe.layers.first { $0.kind == .cardNumber }?.id
        )
        viewModel.setDraftLayer(cardLayerID, isEnabled: false)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try viewModel.prepareCard(
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            analysis: analysis("first")
        )
        let originalID = try #require(viewModel.activeCard?.id)

        try viewModel.prepareCard(
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            analysis: analysis("reconfigured")
        )

        #expect(viewModel.activeCard?.id == originalID)
        #expect(viewModel.activeJob?.cardIngests.count == 1)
    }

    @Test func destinationPathsDistinguishVolumesWithTheSameDisplayName() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)
        let rows = [
            "/Volumes/One/\(renderedPackage)/A.ARW",
            "/Volumes/Two/\(renderedPackage)/A.ARW"
        ].map { path in
            ResultRow(
                path: "/card/A.ARW",
                status: "✅ Verified",
                size: 100,
                checksum: "abc",
                destination: "Backup",
                destinationPath: path
            )
        }

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.localState == .locallySafe)
    }

    @Test func failedOrUnverifiedDestinationLeavesCardInIssues() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)
        let rows = verifiedRows(destinationNames: ["Primary"]) + [
            ResultRow(
                path: "/card/A.ARW",
                status: "❌ Checksum mismatch",
                size: 100,
                checksum: "bad",
                destination: "Secondary",
                destinationPath: "/secondary/A.ARW"
            )
        ]

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.localState == .issues)
        #expect(viewModel.activeCard?.locallySafeAt == nil)
    }

    @Test func successWithoutChecksumIsUnverifiedAndLeavesCardInIssues() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)
        let rows = verifiedRows(destinationNames: ["Primary"]) + [
            ResultRow(
                path: "/card/A.ARW",
                status: "✅ Copied",
                size: 100,
                checksum: nil,
                destination: "Secondary",
                destinationPath: "/secondary/A.ARW"
            )
        ]

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.localState == .issues)
    }

    @Test func safeCompletionStoresCardFingerprintFromOneAuthoritativeCopyPerSource() throws {
        let store = InMemoryPhotographerJobStore()
        let rows = verifiedRows(destinationNames: ["Primary", "Secondary"])
        let expected = try PhotographerCardAnalyzer.confirmedFingerprint(results: [rows[0]])
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.provenance.confirmedFingerprint == expected)
    }

    @Test func cancellationPersistsCancelledState() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)

        viewModel.cancelIngest()

        #expect(viewModel.activeCard?.localState == .cancelled)
        #expect(store.saveCount == 4)
    }

    @Test func terminalStatesIgnoreDelayedProgressCancellationAndRepeatCompletion() throws {
        for terminalState in PhotographerLocalState.terminalStates {
            let store = InMemoryPhotographerJobStore()
            let viewModel = preparedViewModel(store: store)
            viewModel.beginIngest(destinationCount: 2)
            switch terminalState {
            case .locallySafe:
                try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
            case .issues:
                try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary"]))
            case .cancelled:
                viewModel.cancelIngest()
            default:
                Issue.record("Expected terminal state")
            }

            viewModel.updateProgressStage(.copying)
            viewModel.updateProgressStage(.verifying)
            viewModel.cancelIngest()
            try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))

            #expect(viewModel.activeCard?.localState == terminalState)
        }
    }

    @Test func equalDestinationCountsWithDifferentPathSetsAreIssues() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore(), sourcePaths: ["/card/A.ARW", "/card/B.JPG"])
        viewModel.beginIngest(destinationCount: 2)
        let rows = [
            verifiedRow(path: "/card/A.ARW", checksum: "aaa", destination: "Primary"),
            verifiedRow(path: "/card/B.JPG", checksum: "bbb", destination: "Primary"),
            verifiedRow(path: "/card/A.ARW", checksum: "aaa", destination: "Secondary"),
            verifiedRow(path: "/card/C.JPG", checksum: "ccc", destination: "Secondary")
        ]

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.localState == .issues)
    }

    @Test func preparedPathMissingFromEveryResultIsIssues() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore(), sourcePaths: ["/card/A.ARW", "/card/B.JPG"])
        viewModel.beginIngest(destinationCount: 2)
        let rows = ["Primary", "Secondary"].flatMap { destination in
            [verifiedRow(path: "/card/A.ARW", checksum: "aaa", destination: destination)]
        }

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.localState == .issues)
    }

    @Test func duplicateRowsForOneSourceAreIssues() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
        viewModel.beginIngest(destinationCount: 2)
        var rows = verifiedRows(destinationNames: ["Primary", "Secondary"])
        rows.append(verifiedRow(path: "/card/A.ARW", checksum: "abc", destination: "Secondary"))

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.localState == .issues)
    }

    @Test func crossDestinationChecksumDisagreementIsIssues() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
        viewModel.beginIngest(destinationCount: 2)
        let rows = [
            verifiedRow(path: "/card/A.ARW", checksum: "abc", destination: "Primary"),
            verifiedRow(path: "/card/A.ARW", checksum: "different", destination: "Secondary")
        ]

        try viewModel.completeIngest(results: rows)

        #expect(viewModel.activeCard?.localState == .issues)
    }

    @Test func blankSourceDestinationOrChecksumIsIssues() throws {
        let invalidRows = [
            verifiedRow(path: "   ", checksum: "abc", destination: "Primary"),
            ResultRow(path: "/card/A.ARW", status: "✅ Verified", size: 100, checksum: "abc", destination: "Primary", destinationPath: "  "),
            verifiedRow(path: "/card/A.ARW", checksum: " \t", destination: "Primary")
        ]

        for invalidRow in invalidRows {
            let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
            viewModel.beginIngest(destinationCount: 2)
            try viewModel.completeIngest(results: [invalidRow, verifiedRow(path: "/card/A.ARW", checksum: "abc", destination: "Secondary")])
            #expect(viewModel.activeCard?.localState == .issues)
        }
    }

    @Test func safeTransitionPublishesOnlyAfterDurableSave() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        viewModel.beginIngest(destinationCount: 2)
        viewModel.updateProgressStage(.verifying)
        store.errorOnSave = TestStoreError.saveFailed

        #expect(throws: TestStoreError.saveFailed) {
            try viewModel.completeIngest(results: verifiedRows(destinationNames: ["Primary", "Secondary"]))
        }

        #expect(viewModel.activeCard?.localState == .verifying)
        #expect(viewModel.activeCard?.locallySafeAt == nil)
        #expect(viewModel.lastError == TestStoreError.saveFailed.localizedDescription)
    }

    @Test func canonicalDestinationSelectionIsDeterministic() throws {
        let analyzedDestinationPaths = Locked<[[String]]>([])
        let store = InMemoryPhotographerJobStore()
        let viewModel = PhotographerJobViewModel(
            store: store,
            now: { now },
            confirmedAnalyzer: { rows in
                analyzedDestinationPaths.mutate { $0.append(rows.compactMap(\.destinationPath)) }
                return "confirmed"
            },
            workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography)
        )
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try viewModel.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", analysis: analysis("preliminary"))
        viewModel.beginIngest(destinationCount: 2)
        let secondary = verifiedRow(path: "/card/A.ARW", checksum: "abc", destination: "Secondary")
        let primary = verifiedRow(path: "/card/A.ARW", checksum: "abc", destination: "Primary")

        try viewModel.completeIngest(results: [secondary, primary])

        #expect(analyzedDestinationPaths.value == [["/primary/\(renderedPackage)/A.ARW"]])
    }

    @Test func resetClearsCardSpecificStateAndKeepsJobForNextCard() throws {
        let store = InMemoryPhotographerJobStore()
        let viewModel = preparedViewModel(store: store)
        let jobID = viewModel.activeJob?.id

        viewModel.resetForNextCard()

        #expect(viewModel.activeJob?.id == jobID)
        #expect(viewModel.activeCardDraft == nil)
        #expect(viewModel.renderedRecipe == nil)
        #expect(viewModel.preliminaryAnalysis == nil)
        #expect(viewModel.duplicateWarning == nil)
        #expect(viewModel.cameraName.isEmpty)
    }

    @Test func completionWithoutAnActivePreparedCardFailsClosed() throws {
        let viewModel = preparedViewModel(store: InMemoryPhotographerJobStore())
        viewModel.resetForNextCard()

        #expect(throws: PhotographerJobViewModelError.noActiveCard) {
            try viewModel.completeIngest(results: [])
        }
    }

    private func makeViewModel(store: InMemoryPhotographerJobStore) -> PhotographerJobViewModel {
        PhotographerJobViewModel(store: store, now: { now }, workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography))
    }

    private func summaryJob(id: UUID, cardID: UUID, updatedAt: Date) -> PhotographerJob {
        PhotographerJob(
            id: id,
            eventDate: eventDate,
            clientName: "Client",
            jobName: "Background Job",
            eventType: .wedding,
            photographers: [],
            recipe: .wedding,
            requiredLocalCopyCount: 2,
            cardIngests: [CardIngest(
                id: cardID,
                provenance: CardProvenance(
                    photographerID: UUID(), photographerName: "Photographer", cameraName: "Camera",
                    cardNumber: 1, preliminaryFingerprint: nil, confirmedFingerprint: "fingerprint"
                ),
                sourceDisplayName: "Card 1", renderedRelativePath: "Jobs/Background",
                localState: .locallySafe, startedAt: eventDate, locallySafeAt: eventDate,
                fileCount: 1, totalBytes: 10, verifiedDestinationCount: 2
            )],
            createdAt: eventDate,
            updatedAt: updatedAt
        )
    }

    private func summaryItem(
        jobID: UUID,
        cardID: UUID,
        targetID: UUID,
        manifest: RemoteManifest,
        entry: RemoteManifestEntry,
        state: RemoteBackupState,
        uploadedBytes: Int64
    ) -> RemoteQueueItem {
        let final = try! manifest.packageRelativePath.appending(path: entry.relativePath)
        let temporary = try! RemoteRelativePath(components: Array(final.components.dropLast()) + [".temporary"])
        return RemoteQueueItem(
            id: UUID(), jobID: jobID, cardIngestID: cardID, destinationProfileID: targetID,
            manifestID: manifest.id, manifestEntryID: entry.id,
            localArtifactBookmarkReference: "bookmark", localArtifactRelativePath: entry.relativePath,
            remoteRelativePath: final, temporaryRemoteRelativePath: temporary,
            state: state, uploadedByteCount: uploadedBytes, retryCount: 0, nextAttemptAt: nil,
            verificationEvidence: .none, errorSummary: nil, createdAt: now, updatedAt: now
        )
    }

    private func preparedViewModel(
        store: InMemoryPhotographerJobStore,
        sourcePaths: [String] = ["/card/A.ARW"]
    ) -> PhotographerJobViewModel {
        let viewModel = makeViewModel(store: store)
        viewModel.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate)
        try! viewModel.prepareCard(
            photographerName: "Mike",
            cameraName: "Sony A7 IV",
            analysis: analysis("preliminary", sourcePaths: sourcePaths)
        )
        return viewModel
    }

    private func analysis(_ fingerprint: String, sourcePaths: [String] = ["/card/A.ARW"]) -> CardAnalysis {
        CardAnalysis(fingerprint: fingerprint, fileCount: sourcePaths.count, totalBytes: 100, companionGroups: [], sourcePaths: sourcePaths)
    }

    private func setupSignature() -> PhotographerSetupSignature {
        PhotographerSetupSignature(clientName: "Smith", jobName: "Smith Wedding", eventDate: eventDate, photographerName: "Mike", cameraName: "Sony A7 IV", cardNumber: 1, recipe: .wedding)
    }

    private func verifiedRows(destinationNames: [String]) -> [ResultRow] {
        destinationNames.map { destination in
            ResultRow(
                path: "/card/A.ARW",
                status: "✅ Verified",
                size: 100,
                checksum: "abc",
                destination: destination,
                destinationPath: "/\(destination.lowercased())/\(renderedPackage)/A.ARW"
            )
        }
    }

    private func verifiedRow(path: String, checksum: String, destination: String) -> ResultRow {
        ResultRow(
            path: path,
            status: "✅ Verified",
            size: 100,
            checksum: checksum,
            destination: destination,
            destinationPath: "/\(destination.lowercased())/\(renderedPackage)/\((path as NSString).lastPathComponent)"
        )
    }
}

private final class AsyncSetupGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    func wait() { semaphore.wait() }
    func open() { semaphore.signal() }
}

private extension PhotographerLocalState {
    static let terminalStates: [PhotographerLocalState] = [.locallySafe, .issues, .cancelled]
}

private enum TestStoreError: LocalizedError {
    case saveFailed

    var errorDescription: String? { "The test store rejected the save." }
}

@MainActor
final class InMemoryPhotographerJobStore: PhotographerJobStore {
    private(set) var storedJobs: [PhotographerJob] = []
    private(set) var storedPresets: [PhotographerPreset] = []
    private(set) var storedManifests: [RemoteManifest] = []
    private(set) var saveCount = 0
    var errorOnSave: Error?

    func jobs() throws -> [PhotographerJob] { storedJobs }

    func save(_ job: PhotographerJob) throws {
        if let errorOnSave { throw errorOnSave }
        saveCount += 1
        if let index = storedJobs.firstIndex(where: { $0.id == job.id }) {
            storedJobs[index] = job
        } else {
            storedJobs.append(job)
        }
    }

    func deleteJob(id: UUID) throws {
        storedJobs.removeAll { $0.id == id }
    }

    func presets() throws -> [PhotographerPreset] { storedPresets }

    func addPresetsAtomically(_ additions: [PhotographerPreset]) throws {
        if let errorOnSave { throw errorOnSave }
        let ids = storedPresets.map(\.id) + additions.map(\.id)
        guard Set(ids).count == ids.count else { throw PortableRecipeImportError.duplicateID }
        storedPresets.append(contentsOf: additions)
    }

    func save(_ preset: PhotographerPreset) throws {
        if let index = storedPresets.firstIndex(where: { $0.id == preset.id }) {
            storedPresets[index] = preset
        } else {
            storedPresets.append(preset)
        }
    }

    func manifests() throws -> [RemoteManifest] { storedManifests }

    func save(_ manifest: RemoteManifest) throws {
        if let index = storedManifests.firstIndex(where: { $0.id == manifest.id }) {
            storedManifests[index] = manifest
        } else {
            storedManifests.append(manifest)
        }
    }
}

@MainActor
private final class DeferredPhotographerJobStore: PhotographerJobStore {
    private(set) var storedJobs: [PhotographerJob]
    private var observers: [() -> Void] = []
    private var available = false

    init(storedJobs: [PhotographerJob]) {
        self.storedJobs = storedJobs
    }

    var isAvailable: Bool { available }

    func whenAvailable(_ action: @escaping () -> Void) {
        if available {
            action()
        } else {
            observers.append(action)
        }
    }

    func becomeAvailable() {
        available = true
        let pendingObservers = observers
        observers.removeAll()
        pendingObservers.forEach { $0() }
    }

    func jobs() throws -> [PhotographerJob] {
        guard available else { throw PhotographerStoreError.persistentStoreUnavailable }
        return storedJobs
    }

    func save(_ job: PhotographerJob) throws {
        guard available else { throw PhotographerStoreError.persistentStoreUnavailable }
        if let index = storedJobs.firstIndex(where: { $0.id == job.id }) {
            storedJobs[index] = job
        } else {
            storedJobs.append(job)
        }
    }

    func deleteJob(id: UUID) throws {
        guard available else { throw PhotographerStoreError.persistentStoreUnavailable }
        storedJobs.removeAll { $0.id == id }
    }

    func presets() throws -> [PhotographerPreset] {
        guard available else { throw PhotographerStoreError.persistentStoreUnavailable }
        return []
    }

    func save(_: PhotographerPreset) throws {
        guard available else { throw PhotographerStoreError.persistentStoreUnavailable }
    }
}
