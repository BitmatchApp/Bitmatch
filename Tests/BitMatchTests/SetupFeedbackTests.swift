import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// What Setup says and marks while the user is choosing. Each plant names
/// the one-line production change that should make the test fail.
struct SetupFeedbackTests {
    private let source = URL(fileURLWithPath: "/Volumes/CARD", isDirectory: true)
    private let backup = URL(fileURLWithPath: "/Volumes/RAID_A/Shoot", isDirectory: true)

    private func start(
        source: URL?, backups: [URL], issues: [String] = [], analysing: Bool = false,
        project: Bool = false, running: Bool = true, editing: Bool = false, staged: Int = 0
    ) -> StartButtonPresentation {
        let plan = TransferPlanPresentation.make(
            sourceURL: source, sourceInfo: nil, destinationURLs: backups,
            verificationMode: .standard, cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
            isAnalyzing: analysing, blockingIssues: issues, warnings: []
        )
        return StartButtonPresentation.make(
            plan: plan, usesProjectWorkflow: project, hasPreparedCard: false, projectBlocker: nil,
            projectUnit: "Card", isOperationInProgress: running, isEditing: editing,
            hasComposerCard: !editing && source != nil && !backups.isEmpty,
            stagedCardCount: staged,
            sourceFileCount: 12, sourceBytes: 4_000, destinationCount: backups.count
        )
    }

    // MARK: Bottom bar

    /// Plant: in `addToQueueBlocker`, return the card sentence for every status.
    @Test func theBarNamesTheRealReasonWhileACopyRuns() {
        let readOnly = "Shoot is read-only. Choose a folder BitMatch can write to."
        #expect(start(source: source, backups: [backup], issues: [readOnly]).blocker == readOnly)
        #expect(start(source: source, backups: [backup], analysing: true).blocker
            == "Checking the card and backups…")
        #expect(start(source: source, backups: []).blocker == "Add a backup for the next transfer.")
        #expect(start(source: nil, backups: [backup]).blocker == "Choose a card for the next transfer.")
        #expect(start(source: source, backups: [backup], project: true).blocker
            == "Project cards can start when the current transfers finish.")
        #expect(start(source: source, backups: [backup]).blocker == nil)
        #expect(start(source: source, backups: [backup]).canStart)
    }

    /// Plant: delete the `if isEditing` branch in `StartButtonPresentation.make`.
    @Test(arguments: [false, true])
    func anOpenEditDisablesStartAndSaysHowToFinishIt(running: Bool) {
        let presentation = start(source: source, backups: [backup], running: running, editing: true, staged: 2)
        #expect(!presentation.canStart)
        #expect(presentation.blocker == "Update or cancel your edit first.")
        let bar = WorkflowActionBarPresentation.make(start: presentation)
        #expect(!bar.isEnabled)
        #expect(bar.sentence == "Update or cancel your edit first.")
        #expect(bar.buttonTitle == (running ? "Add to queue" : "Start"))
    }

    /// Plant: in `SetupPresentation.make(coordinator:)`, drop `isEditing:`.
    @MainActor
    @Test func theCoordinatorReportsAnOpenEdit() async throws {
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        _ = try await coordinator.enqueueSelectionPrepared()
        let id = try #require(coordinator.stagedSetupTransfers.first?.id)
        try await coordinator.editSetupTransferPrepared(id: id)
        #expect(await waitUntil(timeout: .seconds(5)) { coordinator.transferReadiness.isReady })

        let editing = SetupPresentation.make(coordinator: coordinator).start
        #expect(!editing.canStart)
        #expect(editing.blocker == "Update or cancel your edit first.")

        coordinator.cancelSetupTransferEdit()
        #expect(SetupPresentation.make(coordinator: coordinator).start.canStart)
    }

    // MARK: Drive picker

    /// Plant: in `SetupPickerRowState.make`, use `contains` for the source.
    @Test func theWholeCardCanBeChosenAfterAFolderOnIt() {
        let folder = source.appendingPathComponent("DCIM", isDirectory: true)
        let onFolder = SetupPickerRowState.make(purpose: .source, volume: source, selectedURLs: [folder])
        #expect(onFolder.activation == .select)
        #expect(!onFolder.isSelected)
        #expect(onFolder.containsSelection)

        let onCard = SetupPickerRowState.make(purpose: .source, volume: source, selectedURLs: [source])
        #expect(onCard.activation == .dismiss)
        #expect(onCard.isSelected)
    }

    @Test func aDriveHoldingAChosenBackupIsMarkedAndLeftAlone() {
        let drive = URL(fileURLWithPath: "/Volumes/RAID_A", isDirectory: true)
        let holding = SetupPickerRowState.make(purpose: .destinations, volume: drive, selectedURLs: [backup])
        #expect(holding.isSelected)
        #expect(holding.activation == .nothing)

        // A name that only starts the same is another drive.
        let other = URL(fileURLWithPath: "/Volumes/RAID", isDirectory: true)
        let unrelated = SetupPickerRowState.make(purpose: .destinations, volume: other, selectedURLs: [backup])
        #expect(!unrelated.isSelected)
        #expect(unrelated.activation == .select)
    }

    // MARK: Icons

    /// Plant: in `isConnectedVolumePath`, keep only the /Volumes rule.
    @Test func drivesOnIPhoneAndIPadAreNotCalledInternal() {
        for path in [
            "/Volumes/CARD", "/Volumes/CARD/DCIM",
            "/private/var/mobile/Library/LiveFiles/com.apple.filesystems.userfsd/T7/Backups",
            "/var/mobile/Library/LiveFiles/com.apple.filesystems.userfsd/A001",
        ] {
            #expect(SetupLocationsPresentation.isConnectedVolumePath(path), "\(path)")
        }
        for path in [
            "/Users/me/Movies", "/Volumes",
            "/private/var/mobile/Containers/Shared/AppGroup/1A2B/File Provider Storage/Backups",
            "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Backups",
        ] {
            #expect(!SetupLocationsPresentation.isConnectedVolumePath(path), "\(path)")
        }
    }

    // MARK: Refusals

    /// Plant: return `.seconds(2.5)` from `RefusalToastTiming.duration`.
    @Test func longRefusalsStayUpLonger() {
        let short = RefusalToastTiming.duration(for: "Drop one folder")
        let long = RefusalToastTiming.duration(for: """
            Shoot is already selected
            Destination is inside the source folder
            RAID_B is the source's own drive and cannot be its destination.
            """)
        #expect(short >= .seconds(2.5))
        #expect(long >= .seconds(8))
        #expect(RefusalToastTiming.duration(for: String(repeating: "word ", count: 500)) == .seconds(15))
    }

    /// Plant: delete the guard in `DriveAccessPolicy.requireVolumesFolder`.
    @Test func aWrongFolderInTheAccessPanelIsExplained() throws {
        try DriveAccessPolicy.requireVolumesFolder(URL(fileURLWithPath: "/Volumes", isDirectory: true))
        for path in ["/Users", "/Volumes/BitMatch no such drive"] {
            do {
                try DriveAccessPolicy.requireVolumesFolder(URL(fileURLWithPath: path, isDirectory: true))
                Issue.record("\(path) must not count as the Volumes folder")
            } catch {
                #expect(DriveAccessPolicy.grantFailureMessage(error)
                    == "Choose the Volumes folder itself, not a drive or another folder.")
            }
        }
        #expect(DriveAccessPolicy.grantFailureMessage(CancellationError()) == nil)
        #expect(DriveAccessPolicy.grantFailureMessage(CocoaError(.fileReadNoPermission))
            == DriveAccessPolicy.grantFailedMessage)
    }
}
