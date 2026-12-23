import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// The Camera field in project setup follows the current card unless the
/// person typed a name.
@MainActor
struct ProjectSetupCameraNameTests {
    private func makeViewModel() -> PhotographerJobViewModel {
        PhotographerJobViewModel(
            store: InMemoryPhotographerJobStore(),
            workflowDefaults: .isolatedWorkflowDefaults(remembering: .photography)
        )
    }

    /// Plant: in `setupCameraName`, delete `|| current == automaticSetupCameraName`.
    @Test func theNextCameraReplacesAnAutomaticName() {
        let viewModel = makeViewModel()
        var name = viewModel.setupCameraName(current: "", detected: "FX6")
        #expect(name == "FX6")

        viewModel.resetForNextCard()
        name = viewModel.setupCameraName(current: name, detected: "A7SIII")

        #expect(name == "A7SIII")
    }

    /// Same plant.
    @Test func anUnknownCameraClearsAnAutomaticName() {
        let viewModel = makeViewModel()
        let name = viewModel.setupCameraName(current: "", detected: "FX6")

        #expect(viewModel.setupCameraName(current: name, detected: nil).isEmpty)
    }

    @Test func aTypedNameStays() {
        let viewModel = makeViewModel()
        _ = viewModel.setupCameraName(current: "", detected: "FX6")

        #expect(viewModel.setupCameraName(current: "Second shooter", detected: "A7SIII") == "Second shooter")
        #expect(viewModel.setupCameraName(current: "Second shooter", detected: nil) == "Second shooter")
    }

    /// The next card can be the same model, so the name is filled again.
    @Test func theSameModelKeepsItsName() {
        let viewModel = makeViewModel()
        let name = viewModel.setupCameraName(current: "", detected: "FX6")
        viewModel.resetForNextCard()

        #expect(viewModel.setupCameraName(current: name, detected: "FX6") == "FX6")
    }

    private func analysis() -> CardAnalysis {
        CardAnalysis(fingerprint: "preview", fileCount: 1, totalBytes: 10, companionGroups: [], sourcePaths: ["/card/A.ARW"])
    }

    /// A project card set up from the form with this name, then cancelled.
    private func finishCard(named name: String, in viewModel: PhotographerJobViewModel) throws -> CardIngest {
        viewModel.createWeddingJob(
            clientName: "Smith", jobName: "Smith Wedding", eventDate: Date(timeIntervalSince1970: 0)
        )
        viewModel.noteSetupCameraName(name)
        try viewModel.prepareCard(photographerName: "Mike", cameraName: name, analysis: analysis())
        viewModel.cancelIngest()
        return try #require(viewModel.activeCard)
    }

    /// Plant: in `restoredSetupCameraName`, delete the assignment to
    /// `automaticSetupCameraName`.
    @Test func theNextCameraReplacesARetriedCardsName() throws {
        let viewModel = makeViewModel()
        _ = viewModel.setupCameraName(current: "", detected: "FX6")
        let finished = try finishCard(named: "FX6", in: viewModel)
        let job = try #require(viewModel.activeJob)
        // Another card was detected before the retry.
        viewModel.resetForNextCard()
        _ = viewModel.setupCameraName(current: "FX6", detected: "A7SIII")

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var row = LocalTransferRecord(
            id: UUID(), createdAt: Date(timeIntervalSince1970: 0), source: try LocalTransferResource(url: root),
            destinations: [], verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), projectID: job.id, projectCardID: finished.id
        )
        row.state = .cancelled
        let retry = try #require(row.projectRetry(in: [row]))
        try viewModel.prepareProjectCardForRetry(jobID: job.id, cardID: finished.id, retry: retry)

        let name = viewModel.restoredSetupCameraName(for: try #require(viewModel.activeCard))
        #expect(name == "FX6")
        viewModel.noteSetupCameraName(name)
        viewModel.cancelIngest()
        viewModel.resetForNextCard()

        #expect(viewModel.setupCameraName(current: name, detected: "A7SIII") == "A7SIII")
    }

    /// The form is recreated after a run. Plant: in
    /// `restoredSetupCameraName`, delete `name != typedSetupCameraName`.
    @Test func aTypedNameStaysAfterTheFormIsRecreated() throws {
        let viewModel = makeViewModel()
        _ = viewModel.setupCameraName(current: "", detected: "FX6")
        let finished = try finishCard(named: "Second shooter", in: viewModel)

        let name = viewModel.restoredSetupCameraName(for: finished)
        viewModel.resetForNextCard()

        #expect(viewModel.setupCameraName(current: name, detected: "A7SIII") == "Second shooter")
    }

    /// Changing the name of a card that is ready to start would make the
    /// person set it up again. Plant: drop the `localState` check.
    @Test func aCardWaitingToStartKeepsItsName() throws {
        let viewModel = makeViewModel()
        var card = try finishCard(named: "Second shooter", in: viewModel)
        card.localState = .notStarted
        viewModel.noteSetupCameraName("")

        let name = viewModel.restoredSetupCameraName(for: card)

        #expect(viewModel.setupCameraName(current: name, detected: "A7SIII") == "Second shooter")
    }
}
