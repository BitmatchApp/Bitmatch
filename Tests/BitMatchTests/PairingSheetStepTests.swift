import Testing
@testable import BitMatch

struct PairingSheetStepTests {
    /// Plant: look at the code first.
    @Test func whoAsksComesBeforeTheCode() {
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: nil) == .code("ABCD"))
        #expect(PairingSheetStep.make(code: "ABCD", requestedName: "Cart iPad") == .asking("Cart iPad"))
        #expect(PairingSheetStep.make(code: nil, requestedName: nil) == .ended)
    }
}
