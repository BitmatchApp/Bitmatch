import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// The shared Setup screen's rules (UI plan step 4.8). Each plant names the
/// one-line production change that should make the test fail.
struct SetupPresentationTests {
    private let source = URL(fileURLWithPath: "/Volumes/CARD/DCIM")
    private let backup = URL(fileURLWithPath: "/Volumes/RAID_A/Shoot")

    @Test func readyLineKeepsSelectedCountWithoutInventingSelectedBytes() {
        let ready = plan(source: source, backups: [backup])
        let presentation = StartButtonPresentation.make(plan: ready, usesProjectWorkflow: false,
            hasPreparedCard: false, projectBlocker: nil, projectUnit: "Card",
            isOperationInProgress: false, hasComposerCard: true,
            sourceFileCount: 10, sourceBytes: nil, destinationCount: 1)
        #expect(presentation.readyLine == "Ready to copy 10 files to 1 backup. Card files stay in place.")
    }

    private struct SamePhysicalDisk: PhysicalDiskIdentityProviding {
        func physicalDiskIdentity(for url: URL) -> String? { "disk5" }
    }

    private func plan(
        source: URL?,
        backups: [URL],
        blockingIssues: [String] = []
    ) -> TransferPlanPresentation {
        TransferPlanPresentation.make(
            sourceURL: source,
            sourceInfo: nil,
            destinationURLs: backups,
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(),
            isAnalyzing: false,
            blockingIssues: blockingIssues,
            warnings: []
        )
    }

    private func start(
        _ plan: TransferPlanPresentation,
        project: Bool = false,
        prepared: Bool = false,
        projectBlocker: String? = nil,
        running: Bool = false,
        queuePaused: Bool = false
    ) -> StartButtonPresentation {
        StartButtonPresentation.make(
            plan: plan,
            usesProjectWorkflow: project,
            hasPreparedCard: prepared,
            projectBlocker: projectBlocker,
            projectUnit: "Card",
            isOperationInProgress: running,
            isQueuePaused: queuePaused,
            hasComposerCard: plan.nextStep == nil,
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: plan.destinationTitles.count
        )
    }

    /// Decision S-2: choosing Project blocks Start until a card is prepared,
    /// and the button names that step.
    /// Plant: in `StartButtonPresentation.make`, change
    /// `let isProject = usesProjectWorkflow || hasPreparedCard` to
    /// `let isProject = hasPreparedCard` (gate on a prepared card only).
    @Test func projectSelectedButUnpreparedCannotStartPlain() {
        let ready = plan(source: source, backups: [backup])
        #expect(ready.canStart)

        let presentation = start(ready, project: true)

        #expect(!presentation.canStart)
        #expect(presentation.nextStep == .prepareCard)
        #expect(presentation.title == "Set up the card to start")
        #expect(presentation.blocker == nil)
    }

    /// A choice not made yet is named by the button and the glow, never a
    /// reason line ("banners only for real problems").
    /// Plant: in the `plan.nextStep` branch of `StartButtonPresentation.make`,
    /// pass `blocker: TransferPlanStatusDisplay.make(plan.status).detail`.
    @Test func missingSourceIsNamedNotExplained() {
        let presentation = start(plan(source: nil, backups: []))

        #expect(!presentation.canStart)
        #expect(presentation.nextStep == .chooseSource)
        #expect(presentation.title == "Choose a card to start")
        #expect(presentation.blocker == nil)
    }

    @Test func incompleteSetupStillReservesTheStartArea() {
        let presentation = SetupPresentation.make(
            plan: plan(source: nil, backups: []),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: false,
            sourceFileCount: nil,
            sourceBytes: nil,
            destinationCount: 0,
            hasProjectEvidence: false
        )

        #expect(presentation.showsStartArea)
        #expect(!presentation.start.canStart)
    }

    @Test func priorBackupLineIsInformationalAndDoesNotBlockStart() {
        let line = "Backed up before to SHUTTLE A on Sep 24, 2025"
        let presentation = SetupPresentation.make(
            plan: plan(source: source, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            sourceFileCount: 1,
            sourceBytes: 4,
            destinationCount: 1,
            hasProjectEvidence: false,
            informationalLines: [line]
        )

        #expect(presentation.informationalLines == [line])
        #expect(presentation.start.canStart)
        #expect(presentation.start.blocker == nil)
    }

    @Test func unresolvedDriveSeparationAppearsBesideTheDestinationCountWithoutBlockingStart() {
        let first = URL(fileURLWithPath: "/Volumes/A")
        let second = URL(fileURLWithPath: "/Volumes/B")
        let ready = plan(source: source, backups: [first, second])
        let note = "Separate storage isn't confirmed."
        let presentation = StartButtonPresentation.make(
            plan: ready,
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: 2,
            physicalSeparationNote: note
        )

        #expect(presentation.canStart)
        #expect(presentation.blocker == nil)
        #expect(presentation.readyLine?.contains("to 2 folders") == true)
        #expect(presentation.readyLine?.hasSuffix(note) == true)
        #expect(presentation.storageNote == note)

        let preparedProject = StartButtonPresentation.make(
            plan: ready,
            usesProjectWorkflow: true,
            hasPreparedCard: true,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: 2,
            physicalSeparationNote: note
        )
        #expect(preparedProject.canStart)
        #expect(preparedProject.startsProject)
        #expect(preparedProject.readyLine?.hasSuffix(note) == true)
    }

    @MainActor
    @Test func priorBackupWordingIncludesYearForAnOlderTransfer() {
        let calendar = Calendar(identifier: .gregorian)
        let endedAt = calendar.date(from: DateComponents(year: 2025, month: 9, day: 24))!
        let now = calendar.date(from: DateComponents(year: 2026, month: 9, day: 27))!

        #expect(SharedAppCoordinator.priorBackupLine(
            destinationNames: ["SHUTTLE A"],
            endedAt: endedAt,
            now: now
        ) == "Backed up before to SHUTTLE A on Sep 24, 2025")
    }

    @MainActor
    @Test func choosingSourceAgainAfterVerifiedRunShowsPriorBackupLine() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let fingerprint = SourceFingerprint.make(try CardSource.enumerateRegularFiles(base: folders.source))
        let recordID = try journal.enqueue(
            sourceURL: folders.source,
            destinationURLs: [folders.primary],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(),
            generateASCMHL: false
        )
        try journal.markRunning(id: recordID)
        try journal.recordPlan(id: recordID, fileCounts: [1])
        try journal.finish(
            id: recordID,
            results: [ResultRow(
                path: folders.source.appendingPathComponent("A.ARW").path,
                status: ResultOutcome.verified.statusText,
                size: 4,
                checksum: "verified",
                destination: folders.primary.lastPathComponent,
                destinationPath: folders.primary.appendingPathComponent("A.ARW").path
            )],
            summary: "All files copied and verified",
            hadIssues: false,
            sourceFingerprint: fingerprint
        )
        // Finder may add these after a completed run. They must not make the
        // same physical card look like a new source on its next selection.
        try Data([0x00, 0x05, 0x16, 0x07]).write(
            to: folders.source.appendingPathComponent("._A.ARW")
        )
        try Data("finder view".utf8).write(
            to: folders.source.appendingPathComponent(".DS_Store")
        )
        let spotlight = folders.source.appendingPathComponent(".Spotlight-V100", isDirectory: true)
        try FileManager.default.createDirectory(at: spotlight, withIntermediateDirectories: true)
        try Data("index".utf8).write(to: spotlight.appendingPathComponent("store.db"))
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: journal,
            defaults: folders.defaults
        )

        coordinator.sourceURL = folders.source
        let matchedHistory = await waitUntil(timeout: .seconds(5)) {
            coordinator.alreadyBackedUpLine != nil
        }

        #expect(matchedHistory)
        let destinationTitle = DestinationIdentityPresentation.title(for: folders.primary)
        #expect(coordinator.alreadyBackedUpLine?.hasPrefix("Backed up before to \(destinationTitle) on ") == true)

        // A new clip, added from another app while the card stays chosen.
        // Its `._` file joins the list of files to leave out, or Start is refused.
        // Plants, each in `appCameToFront`: do not scan again; do not refresh
        // `appleDoubleSelection`.
        #expect(await waitUntil(timeout: .seconds(5)) { coordinator.appleDoubleSelection.paths == [] })
        let count = try #require(coordinator.sourceFolderInfo?.fileCount)
        try Data("new clip".utf8).write(to: folders.source.appendingPathComponent("B.ARW"))
        // AppleDouble version 2 with one empty resource fork entry.
        var companion: [UInt8] = [0, 5, 0x16, 7, 0, 2, 0, 0]
        companion.append(contentsOf: [UInt8](repeating: 0, count: 16))
        companion.append(contentsOf: [0, 1, 0, 0, 0, 2, 0, 0, 0, 38, 0, 0, 0, 0])
        try Data(companion).write(to: folders.source.appendingPathComponent("._B.ARW"))
        coordinator.appCameToFront()
        #expect(await waitUntil(timeout: .seconds(5)) { coordinator.sourceFolderInfo?.fileCount == count + 2 })
        #expect(coordinator.alreadyBackedUpLine == nil)
        #expect(await waitUntil(timeout: .seconds(5)) { coordinator.appleDoubleSelection.paths == ["._B.ARW"] })
    }

    /// The next card is already chosen while another one copies.
    /// Plant: in `appCameToFront`, return whenever an operation is running.
    @MainActor
    @Test func theNextCardIsCountedAgainWhileAnotherOneCopies() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        let next = fixture.folders.root.appendingPathComponent("next card", isDirectory: true)
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        try Data("next".utf8).write(to: next.appendingPathComponent("A.ARW"))
        let journal = coordinator.transferJournal
        let id = try journal.enqueue(
            sourceURL: next, destinationURLs: [fixture.folders.primary], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: false)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        try journal.finish(
            id: id,
            results: [ResultRow(
                path: next.appendingPathComponent("A.ARW").path, status: ResultOutcome.verified.statusText,
                size: 4, checksum: "verified", destination: fixture.folders.primary.lastPathComponent,
                destinationPath: fixture.folders.primary.appendingPathComponent("A.ARW").path)],
            summary: "All files copied and verified", hadIssues: false,
            sourceFingerprint: SourceFingerprint.make(try CardSource.enumerateRegularFiles(base: next)))

        let live = Task { await coordinator.startOperation() }
        #expect(await waitUntil(timeout: .seconds(10)) { await fixture.operations.starts.count == 1 })
        coordinator.sourceURL = next
        #expect(await waitUntil(timeout: .seconds(10)) { coordinator.alreadyBackedUpLine != nil })
        try Data("new clip".utf8).write(to: next.appendingPathComponent("B.ARW"))
        #expect(coordinator.isOperationInProgress)
        coordinator.appCameToFront()
        #expect(await waitUntil(timeout: .seconds(10)) { coordinator.sourceFolderInfo?.fileCount == 2 })
        #expect(coordinator.alreadyBackedUpLine == nil)

        coordinator.cancelOperation()
        await fixture.operations.gate.release()
        await live.value
    }

    /// Plant: drop the lineage check from `alreadyBackedUpLine`.
    @MainActor
    @Test func aCardWithAnEarlierReadFaultIsNotCalledBackedUp() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let fingerprint = SourceFingerprint.make(try CardSource.enumerateRegularFiles(base: folders.source))
        let first = try journal.enqueue(
            sourceURL: folders.source, destinationURLs: [folders.primary], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: false)
        try journal.markRunning(id: first)
        try journal.fail(id: first, summary: "The card could not be read", reason: .sourceReadFailed)
        let retry = try journal.requeue(id: first)
        try journal.markRunning(id: retry)
        try journal.recordPlan(id: retry, fileCounts: [1])
        try journal.finish(id: retry, results: [ResultRow(
            path: folders.source.appendingPathComponent("A.ARW").path,
            status: ResultOutcome.verified.statusText, size: 4, checksum: "verified",
            destination: folders.primary.lastPathComponent,
            destinationPath: folders.primary.appendingPathComponent("A.ARW").path
        )], summary: "All files copied and verified", hadIssues: false, sourceFingerprint: fingerprint)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: journal, defaults: folders.defaults)

        coordinator.sourceURL = folders.source
        try #require(await waitUntil(timeout: .seconds(5)) {
            coordinator.folderInfoService.sourceFingerprint == fingerprint
        })

        // The retry itself verified; only the attempt before it says to keep the card.
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: fingerprint)?.id == retry)
        #expect(coordinator.alreadyBackedUpLine == nil)
    }

    /// A check saw that the card or a backup changed after the transfer. The
    /// card must not pass as one that is already backed up.
    /// Plant: in `alreadyBackedUpLine`, leave out the `changedForGoodIDs` check.
    @MainActor
    @Test func aCardThatChangedSinceIsNotCalledBackedUp() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let fingerprint = SourceFingerprint.make(try CardSource.enumerateRegularFiles(base: folders.source))
        func finishACopy() throws -> UUID {
            let id = try journal.enqueue(sourceURL: folders.source, destinationURLs: [folders.primary],
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1])
            try journal.finish(id: id, results: [ResultRow(
                path: folders.source.appendingPathComponent("A.ARW").path,
                status: ResultOutcome.verified.statusText, size: 4, checksum: "verified",
                destination: folders.primary.lastPathComponent,
                destinationPath: folders.primary.appendingPathComponent("A.ARW").path
            )], summary: "Verified", hadIssues: false, sourceFingerprint: fingerprint)
            return id
        }
        let first = try finishACopy()
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: journal, defaults: folders.defaults
        )
        coordinator.sourceURL = folders.source
        try #require(await waitUntil(timeout: .seconds(15)) { coordinator.alreadyBackedUpLine != nil })

        journal.changedForGoodIDs.insert(first)
        let line = try #require(coordinator.alreadyBackedUpLine)
        #expect(line.hasPrefix("Copied "))
        #expect(line.hasSuffix(", but the card or a backup has changed since. Copy this card again."))

        // A newer clean copy is the one that counts.
        try await Task.sleep(for: .milliseconds(10))
        _ = try finishACopy()
        #expect(coordinator.alreadyBackedUpLine?.hasPrefix("Backed up before to ") == true)
    }

    @MainActor
    @Test func coordinatorFeedsSameDiskCountAndWarningIntoSetupReadiness() async {
        let coordinator = SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            defaults: .isolatedWorkflowDefaults(),
            physicalDiskIdentityProvider: SamePhysicalDisk()
        )
        coordinator.destinationURLs = [
            URL(fileURLWithPath: "/Volumes/SHUTTLE A"),
            URL(fileURLWithPath: "/Volumes/SHUTTLE B"),
        ]
        let expectedWarning = "SHUTTLE A and SHUTTLE B appear to be on the same drive — they count as one backup"
        let settled = await waitUntil(timeout: .seconds(5)) {
            coordinator.destinationIndependence.independentCopyCount == 1
                && coordinator.transferReadiness.warnings == [expectedWarning]
        }

        #expect(settled)
        #expect(coordinator.destinationIndependence.independentCopyCount == 1)
        #expect(coordinator.transferReadiness.warnings == [expectedWarning])
    }

    @MainActor
    @Test func setupCountsSelectedFoldersEvenWhenProjectPolicyCountsOneDrive() async throws {
        let fixture = try await SharedProjectFixture.make(
            prepareCard: false,
            physicalDiskIdentityProvider: SamePhysicalDisk()
        )
        defer { fixture.folders.cleanup() }
        let settled = await waitUntil(timeout: .seconds(5)) {
            fixture.coordinator.destinationIndependence.independentCopyCount == 1
        }
        #expect(settled)
        #expect(fixture.coordinator.destinationIndependence.selectedDestinationCount == 2)

        let presentation = SetupPresentation.make(coordinator: fixture.coordinator)
        #expect(presentation.start.canStart)
        #expect(presentation.start.readyLine?.contains("to 2 folders") == true)
        #expect(WorkflowActionBarPresentation.make(start: presentation.start).buttonTitle == "Start · 2 folders")
        #expect(presentation.start.readyLine?.contains(BackupIndependenceAssessment.unconfirmedStorageNote) == false)
    }

    @MainActor
    @Test func unknownDrivesCannotStartAProjectThatWillNeverVerify() async throws {
        struct Unknown: PhysicalDiskIdentityProviding {
            func physicalDiskIdentity(for url: URL) -> String? { nil }
        }
        let fixture = try await SharedProjectFixture.make(physicalDiskIdentityProvider: Unknown())
        defer { fixture.folders.cleanup() }
        let began = await fixture.coordinator.startProjectOperation()
        #expect(!began)
        #expect(await fixture.operations.starts.isEmpty)
        #expect(fixture.cardState == .notStarted)
        #expect(fixture.jobs.lastError?.contains("separate drives") == true)
        let presentation = SetupPresentation.make(coordinator: fixture.coordinator)
        #expect(!presentation.start.canStart)
        #expect(presentation.start.blocker == fixture.jobs.lastError)
    }

    @MainActor
    @Test func sameDiskPairCannotStartATwoCopyProject() async throws {
        let fixture = try await SharedProjectFixture.make(
            physicalDiskIdentityProvider: SamePhysicalDisk()
        )
        defer { fixture.folders.cleanup() }

        let began = await fixture.coordinator.startProjectOperation()

        #expect(!began)
        #expect(await fixture.operations.starts.isEmpty)
        #expect(fixture.cardState == .notStarted)
        #expect(fixture.jobs.lastError == "Add 1 more destination for this 2-copy job")
    }

    /// A real problem (from the one readiness rule) gets a line under Start.
    /// Plant: in `StartButtonPresentation.make`, change the `planBlocker`
    /// line to `let planBlocker: String? = nil`.
    @Test func realProblemGetsALine() {
        let blocked = plan(source: source, backups: [backup], blockingIssues: ["Insufficient space on RAID_A"])

        let presentation = start(blocked)

        #expect(!presentation.canStart)
        #expect(presentation.nextStep == nil)
        #expect(presentation.blocker == "Insufficient space on RAID_A")
    }

    /// A prepared card still obeys its own gate (for example the job's copy
    /// count), even when the ordinary preflight is ready.
    /// Plant: in the project branch, change
    /// `canStart = plan.canStart && projectBlocker == nil` to `canStart = plan.canStart`.
    @Test func preparedCardBlockerStopsStart() {
        let blocker = "Add 1 more destination for this 2-copy job"
        let presentation = start(
            plan(source: source, backups: [backup]),
            prepared: true,
            projectBlocker: blocker
        )

        #expect(!presentation.canStart)
        #expect(presentation.startsProject)
        #expect(presentation.blocker == blocker)
    }

    @Test func runningTransferChangesPrimaryActionToAddToQueue() {
        let presentation = start(plan(source: source, backups: [backup]), running: true)

        #expect(presentation.canStart)
        #expect(presentation.action == .addToQueue)
        #expect(presentation.title == "Add to queue")
        #expect(presentation.readyLine == "Runs after the current card finishes.")
    }

    @Test func addToQueueCaptionDescribesOnlyTheComposerCard() {
        let presentation = StartButtonPresentation.make(
            plan: plan(source: source, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: true,
            hasComposerCard: true,
            stagedCardCount: 1,
            stagedDestinationNames: [["A", "B"]],
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: 1
        )

        #expect(presentation.action == .addToQueue)
        #expect(presentation.readyLine == "Runs after the current card finishes.")
    }

    @Test func pausedQueueDisablesSetupStart() {
        let presentation = SetupPresentation.make(
            plan: plan(source: source, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            isQueuePaused: true,
            hasComposerCard: true,
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: 1,
            hasProjectEvidence: false
        )
        #expect(!presentation.start.canStart)
        #expect(presentation.start.title == "Start")
        #expect(presentation.start.blocker == "Review, skip, or remove the paused card first.")
        #expect(presentation.showsStartArea)
    }

    @Test func sourceAnalysisDoesNotShowAWarningOrImplyStartIsReady() {
        let analyzing = TransferPlanPresentation.make(
            sourceURL: source,
            sourceInfo: nil,
            destinationURLs: [backup],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(),
            isAnalyzing: true,
            blockingIssues: [],
            warnings: []
        )
        let presentation = start(analyzing)

        #expect(analyzing.sourceDetail == "Analyzing…")
        #expect(!analyzing.showsStatusBanner)
        #expect(presentation.blocker == nil)
        #expect(!presentation.canStart)
        #expect(presentation.title == "Preparing transfer…")
        #expect(presentation.symbol == "hourglass")
        let bar = WorkflowActionBarPresentation.make(start: presentation)
        #expect(!bar.isEnabled && bar.sentence == "Preparing transfer…")
    }

    @Test func severalReadyCardsUseOneBatchStartLabel() {
        let presentation = StartButtonPresentation.make(
            plan: plan(source: source, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            composerDestinationNames: ["RAID_A"],
            stagedCardCount: 2,
            stagedDestinationNames: [["RAID_A"], ["RAID_A"]],
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: 1
        )

        #expect(presentation.canStart)
        #expect(presentation.title == "Start 3 transfers")
        #expect(presentation.readyLine == "Ready to copy 3 cards to RAID_A. Card files stay in place.")
        #expect(presentation.accessibilityHint.contains("card unchanged"))
    }

    /// Plant: in `WaitingCardsSpace.note`, compare each card on its own.
    @Test func cardsThatFitAloneButNotTogetherGetAWarning() throws {
        let gb: Int64 = 1_000_000_000
        func note(_ sizes: [Int64?], free: Int64, folders: Int = 1) -> String? {
            WaitingCardsSpace.note(
                cards: sizes.map { .init(bytes: $0, drives: Array(repeating: "S", count: folders)) },
                drives: [.init(id: "S", name: "SHUTTLE", availableBytes: free)])
        }
        let warning = "There may not be enough space for all cards on SHUTTLE."
        #expect(note([400 * gb, 400 * gb, 400 * gb], free: 1_000 * gb) == warning)
        #expect(note([400 * gb, 400 * gb, 400 * gb], free: 1_300 * gb) == nil)
        #expect(note([400 * gb, 400 * gb], free: 1_000 * gb, folders: 2) == warning)
        // No guess about a card that was not measured, or about one alone.
        #expect(note([400 * gb, nil], free: 1_000 * gb) == nil)
        #expect(note([400 * gb], free: 100 * gb) == nil)
        // A card for another drive does not count.
        #expect(WaitingCardsSpace.note(
            cards: [.init(bytes: 400 * gb, drives: ["S"]), .init(bytes: 900 * gb, drives: ["R"]),
                    .init(bytes: 400 * gb, drives: ["S"])],
            drives: [.init(id: "S", name: "SHUTTLE", availableBytes: 1_000 * gb)]) == nil)

        let start = StartButtonPresentation.make(
            plan: plan(source: source, backups: [backup]), usesProjectWorkflow: false,
            hasPreparedCard: false, projectBlocker: nil, projectUnit: "Card",
            isOperationInProgress: false, hasComposerCard: true, composerDestinationNames: ["SHUTTLE"],
            stagedCardCount: 2, stagedDestinationNames: [["SHUTTLE"], ["SHUTTLE"]],
            sourceFileCount: 12, sourceBytes: 4_000, destinationCount: 1, spaceNote: warning)
        #expect(start.canStart)
        #expect(start.readyLine == "Ready to copy 3 cards to SHUTTLE. Card files stay in place.\n" + warning)
        // iPhone and iPad show only this line.
        #expect(start.storageNote == warning)
    }

    @Test func stagedCardsCanStartAfterTheNextPickerIsCancelled() {
        let presentation = StartButtonPresentation.make(
            plan: plan(source: nil, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: false,
            stagedCardCount: 2,
            stagedDestinationNames: [["SHUTTLE A", "SHUTTLE B"], ["SHUTTLE A", "SHUTTLE B"]],
            sourceFileCount: nil,
            sourceBytes: nil,
            destinationCount: 1
        )

        #expect(presentation.canStart)
        #expect(presentation.title == "Start 2 transfers")
        #expect(presentation.readyLine == "Ready to copy 2 cards to SHUTTLE A and SHUTTLE B. Card files stay in place.\n\(BackupIndependenceAssessment.unconfirmedStorageNote)")
    }

    @Test func composerUncertaintyRemainsVisibleBesideABatchStart() {
        let first = URL(fileURLWithPath: "/Volumes/A")
        let second = URL(fileURLWithPath: "/Volumes/B")
        let presentation = StartButtonPresentation.make(
            plan: plan(source: source, backups: [first, second]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            composerDestinationNames: ["A", "B"],
            stagedCardCount: 1,
            stagedDestinationNames: [["A"]],
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: 2,
            physicalSeparationNote: BackupIndependenceAssessment.unconfirmedStorageNote
        )

        #expect(presentation.canStart)
        #expect(presentation.readyLine?.hasSuffix(BackupIndependenceAssessment.unconfirmedStorageNote) == true)
        #expect(presentation.storageNote == BackupIndependenceAssessment.unconfirmedStorageNote)
    }

    @Test func unusedComposerUncertaintyDoesNotDescribeASingleDestinationStagedCard() {
        let presentation = StartButtonPresentation.make(
            plan: plan(source: nil, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: false,
            stagedCardCount: 1,
            stagedDestinationNames: [["A"]],
            sourceFileCount: nil,
            sourceBytes: nil,
            destinationCount: 1,
            physicalSeparationNote: BackupIndependenceAssessment.unconfirmedStorageNote
        )

        #expect(presentation.readyLine == "Ready to copy 1 card to A. Card files stay in place.")
    }

    @Test func batchCaptionCountsCardsWithDifferentDestinations() {
        let presentation = StartButtonPresentation.make(
            plan: plan(source: source, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            composerDestinationNames: ["SHUTTLE A"],
            composerDestinationIdentities: ["/Volumes/SHUTTLE A/Day 2"],
            stagedCardCount: 2,
            stagedDestinationNames: [["SHUTTLE A"], ["SHUTTLE A"]],
            stagedDestinationIdentities: [
                ["/Volumes/SHUTTLE A/Day 1"],
                ["/Volumes/SHUTTLE A/Day 1"]
            ],
            sourceFileCount: 12,
            sourceBytes: 4_000,
            destinationCount: 1
        )

        #expect(presentation.title == "Start 3 transfers")
        #expect(presentation.readyLine == "Ready to copy 3 cards; 1 goes to different backups.")
    }

    @Test func oneQueuedCardKeepsTheModeSpecificStartWording() {
        let presentation = StartButtonPresentation.make(
            plan: plan(source: nil, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: false,
            stagedCardCount: 1,
            stagedDestinationNames: [["SHUTTLE A"]],
            sourceFileCount: nil,
            sourceBytes: nil,
            destinationCount: 1
        )

        #expect(presentation.title == "Start verified copy")
        #expect(presentation.readyLine == "Ready to copy 1 card to SHUTTLE A. Card files stay in place.")
    }

    @Test func oneQuickQueuedCardKeepsTheQuickStartWording() {
        let presentation = StartButtonPresentation.make(
            plan: plan(source: nil, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: false,
            stagedCardCount: 1,
            stagedDestinationNames: [["SHUTTLE A"]],
            stagedVerificationModes: [.quick],
            sourceFileCount: nil,
            sourceBytes: nil,
            destinationCount: 1
        )

        #expect(presentation.title == "Start copy without checksum verification")
    }

    @Test func emptySourceDisablesStartWithAReason() {
        let ready = plan(source: source, backups: [backup])
        let presentation = StartButtonPresentation.make(
            plan: ready,
            usesProjectWorkflow: false,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            sourceFileCount: 0,
            sourceBytes: 0,
            destinationCount: 1
        )

        #expect(!presentation.canStart)
        #expect(presentation.title == "Card is empty")
        #expect(presentation.blocker == "Choose a card that contains files.")
    }

    /// A prepared card shows Project and locks One-time, whatever the
    /// remembered choice.
    /// Plant: in `SetupPresentation.make`, use
    /// `workflow: usesProjectWorkflow ? .project : .quick`.
    @Test func preparedCardLocksTheWorkflowOnProject() {
        let presentation = SetupPresentation.make(
            plan: plan(source: source, backups: [backup]),
            usesProjectWorkflow: false,
            hasPreparedCard: true,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: false,
            hasComposerCard: true,
            sourceFileCount: 1,
            sourceBytes: 4,
            destinationCount: 1,
            hasProjectEvidence: false
        )

        #expect(presentation.workflow == .project)
        #expect(presentation.isWorkflowLocked)
        #expect(presentation.showsProjectSetup)
    }

    /// Decision S-3: the Mac restores last-used backups only when all of
    /// them are mounted.
    /// Plant: in `LastBackupsRestorePolicy.backupsToRestore`, return
    /// `savedPaths.filter(exists).map { URL(fileURLWithPath: $0, isDirectory: true) }`
    /// (the old keep-whatever-exists rule).
    @Test func restoresNothingWhenABackupIsMissing() {
        let restored = LastBackupsRestorePolicy.backupsToRestore(
            savedPaths: ["/Volumes/RAID_A/Shoot", "/Volumes/RAID_B/Shoot"],
            exists: { $0.hasPrefix("/Volumes/RAID_A") }
        )

        #expect(restored.isEmpty)
    }

    /// Plant: replace the body of `LastBackupsRestorePolicy.backupsToRestore` with `return []`.
    @Test func restoresAllWhenEveryBackupIsMounted() {
        let restored = LastBackupsRestorePolicy.backupsToRestore(
            savedPaths: ["/Volumes/RAID_A/Shoot", "/Volumes/RAID_B/Shoot"],
            exists: { _ in true }
        )

        #expect(restored.map(\.path) == ["/Volumes/RAID_A/Shoot", "/Volumes/RAID_B/Shoot"])
    }
}

/// S-2 through the coordinator, so ⌘R and every platform's Start obey it.
@MainActor
@Suite(.serialized)
struct SetupProjectGateCoordinatorTests {

    /// Plant: in `SharedAppCoordinator.startCurrentMode`, delete the
    /// `else if usesProjectWorkflow { return }` branch.
    @Test func projectChosenWithoutACardStartsNothing() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        #expect(fixture.coordinator.operationReadinessAssessment.isReady)

        fixture.coordinator.usesProjectWorkflow = true
        await fixture.coordinator.startCurrentMode()
        await fixture.waitUntilIdle()
        #expect(await fixture.operations.starts.isEmpty)

        // The same selection starts once One-time is chosen again, so the
        // refusal above came from the project gate.
        fixture.coordinator.usesProjectWorkflow = false
        await fixture.coordinator.startCurrentMode()
        await fixture.waitUntilIdle()
        #expect(await fixture.operations.starts.count == 1)
    }

    /// The one adapter reads the choice from the coordinator.
    /// Plant: in `SetupPresentation.make(coordinator:)`, pass
    /// `usesProjectWorkflow: false`.
    @Test func adapterShowsTheCardSetupStep() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }

        fixture.coordinator.usesProjectWorkflow = true
        let presentation = SetupPresentation.make(coordinator: fixture.coordinator)

        #expect(presentation.workflow == .project)
        #expect(presentation.start.nextStep == .prepareCard)
        #expect(!presentation.start.canStart)
    }

    /// Plant: in `SetupPresentation.make(coordinator:)`, take `projectName`
    /// from `jobs.dashboardJob`.
    @Test func setupNamesTheProjectCardsGoToWhileAnEarlierOneIsShown() async throws {
        let fixture = try await SharedProjectFixture.make()
        defer { fixture.folders.cleanup() }
        let earlierID = try #require(fixture.jobs.activeCard?.id)
        fixture.jobs.createWeddingJob(clientName: "Jones", jobName: "Jones Wedding",
                                      eventDate: Date(timeIntervalSince1970: 100))
        fixture.jobs.focusCardIngest(id: earlierID)
        fixture.coordinator.usesProjectWorkflow = true

        let presentation = SetupPresentation.make(coordinator: fixture.coordinator)

        #expect(fixture.jobs.dashboardJob?.jobName == "Smith Wedding")
        #expect(presentation.modeDescription.contains("Jones Wedding"))
    }
}

@Suite struct ProjectRunSetupLockTests {
    /// Plant: in `SetupPresentation.make`, lock only on `hasPreparedCard`.
    @Test func runningProjectLocksWorkflowWithPlainHint() {
        let plan = TransferPlanPresentation.make(
            sourceURL: URL(fileURLWithPath: "/Volumes/CARD"),
            sourceInfo: nil,
            destinationURLs: [URL(fileURLWithPath: "/Volumes/BACKUP")],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(),
            isAnalyzing: false,
            blockingIssues: [],
            warnings: []
        )
        let presentation = SetupPresentation.make(
            plan: plan,
            usesProjectWorkflow: true,
            hasPreparedCard: false,
            projectBlocker: nil,
            projectUnit: "Card",
            isOperationInProgress: true,
            isProjectRunInProgress: true,
            hasComposerCard: false,
            sourceFileCount: 1,
            sourceBytes: 4,
            destinationCount: 2,
            hasProjectEvidence: true
        )

        #expect(presentation.isWorkflowLocked)
        #expect(presentation.workflowLockHint == "Available when this card finishes")
    }
}
