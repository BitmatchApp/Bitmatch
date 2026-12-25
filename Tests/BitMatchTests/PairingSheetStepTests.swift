import Testing
@testable import BitMatch

struct PairingSheetStepTests {
    /// Plant: look at the code first.
    @Test func whoAsksComesBeforeTheCode() {
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: nil, problem: nil) == .code("ABCD"))
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: "Cart iPad", problem: nil) == .asking("Cart iPad"))
        #expect(PairingSheetStep.make(code: nil, requestedName: nil, problem: nil) == .ended)
    }

    /// Plant: leave `problem` out of the code step.
    @Test func aCodeThatCannotWorkSaysWhy() {
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: nil, problem: "No network.")
            == .code("ABCD", problem: "No network."))
    }

    /// The sheet announces this. Plant: always return nil for `problem`.
    @Test func onlyAShownProblemIsReadOut() {
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: nil, problem: "No network.").problem == "No network.")
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: nil, problem: nil).problem == nil)
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: "Cart iPad", problem: "No network.").problem == nil)
        #expect(PairingSheetStep.make(code: nil, requestedName: nil, problem: "No network.").problem == nil)
    }
}
