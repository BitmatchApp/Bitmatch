import Testing
@testable import BitMatch

struct PairingSheetStepTests {
    /// Plant: look at the code first.
    @Test func whoAsksComesBeforeTheCode() {
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: nil, networkMessage: nil) == .code("ABCD"))
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: "Cart iPad", networkMessage: nil) == .asking("Cart iPad"))
        #expect(PairingSheetStep.make(code: nil, requestedName: nil, networkMessage: nil) == .ended)
    }

    /// Plant: leave `networkMessage` out of the code step.
    @Test func aCodeThatCannotWorkSaysWhy() {
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: nil, networkMessage: "No network.")
            == .code("ABCD", problem: "No network."))
    }
}
