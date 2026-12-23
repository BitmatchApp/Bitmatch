import Foundation
import Testing
@testable import BitMatch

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
}
