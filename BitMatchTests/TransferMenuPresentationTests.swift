import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

struct TransferMenuPresentationTests {
    private func outcome(_ state: OperationState, checksum: String? = "fixture",
                         output: String? = "/Volumes/Shuttle A/card/clip.mov") -> TransferOutcomePresentation {
        // A completed claim with no successful rows has nothing verified
        // and must not read as safe (assurance audit P2), so the fixture
        // carries the one verified row a real safe transfer would have.
        TransferOutcomePresentation.make(
            state: state,
            rows: [ResultRow(
                path: "/card/clip.mov",
                status: ResultOutcome.verified.statusText,
                size: 1,
                checksum: checksum,
                destination: "Shuttle A",
                destinationPath: output
            )],
            destinations: [URL(fileURLWithPath: "/Volumes/Shuttle A")],
            hasErrors: false,
            hasCriticalErrors: false,
            errorCount: 0,
            warningCount: 0,
            duration: 10,
            verificationMode: .standard,
            canRetry: true,
            canExport: true,
            sourceName: "A001"
        )
    }

    @Test func missingVerificationEvidenceNeverEnablesEject() {
        let missing = outcome(.completed(.init(success: true, message: "Verified")), checksum: nil)
        #expect(TransferMenuPresentation.make(isTransferRunning: false, outcome: missing,
            sourceName: "A001", sourceIsEjectable: true).ejectTitle == nil)
    }

    @Test func aDestinationNameAloneCannotEnableEject() {
        for output: String? in [nil, "/Volumes/Shuttle A", "/Volumes/Shuttle A2/card/clip.mov"] {
            let ambiguous = outcome(.completed(.init(success: true, message: "Verified")), output: output)
            #expect(ambiguous.safetyState == .needsAttention)
            #expect(ambiguous.bytesVerified == nil)
            #expect(TransferMenuPresentation.make(isTransferRunning: false, outcome: ambiguous,
                sourceName: "A001", sourceIsEjectable: true).ejectTitle == nil)
        }
    }

    /// The File menu calls the outcome presentation's existing eject gate.
    /// No non-verified state may expose a primary Eject command.
    @Test func ejectRequiresSafeToEraseAndAnEjectableSource() {
        let safe = outcome(.completed(.init(success: true, message: "")))
        #expect(TransferMenuPresentation.make(
            isTransferRunning: false,
            outcome: safe,
            sourceName: "A001",
            sourceIsEjectable: true
        ).ejectTitle == "Eject A001")

        let unsafeStates: [OperationState] = [
            .completed(.init(success: false, message: "", copiedNotVerified: true)),
            .completed(.init(success: false, message: "needs attention")),
            .failed,
            .cancelled
        ]
        for state in unsafeStates {
            #expect(TransferMenuPresentation.make(
                isTransferRunning: false,
                outcome: outcome(state),
                sourceName: "A001",
                sourceIsEjectable: true
            ).ejectTitle == nil)
        }

        #expect(TransferMenuPresentation.make(
            isTransferRunning: false,
            outcome: safe,
            sourceName: "A001",
            sourceIsEjectable: false
        ).ejectTitle == nil)
        #expect(TransferMenuPresentation.make(
            isTransferRunning: true,
            outcome: safe,
            sourceName: "A001",
            sourceIsEjectable: true
        ).ejectTitle == nil)
    }
}
