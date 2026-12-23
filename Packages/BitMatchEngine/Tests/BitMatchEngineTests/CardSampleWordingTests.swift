import Foundation
import Testing
@testable import BitMatchEngine

/// What reports and Setup say about Standard has to match the card sample.
struct CardSampleWordingTests {
    @Test func standardSaysWhichPartOfTheCardIsReadAgain() {
        for text in [VerificationScopeEvidence.checkPlan(for: .standard), VerificationMode.standard.description] {
            #expect(text.contains("three small pieces of each file of 8 MB or more"), "\(text)")
            #expect(!text.contains("no separate card reread"))
        }
        // History rebuilds this line for copies made before the sample existed.
        #expect(VerificationScopeEvidence.checkPlan(for: .standard).contains("not in older BitMatch versions"))
        for mode in VerificationMode.allCases where mode != .standard {
            #expect(!VerificationScopeEvidence.checkPlan(for: mode).contains("small pieces"))
            #expect(!mode.description.contains("small pieces"))
        }
    }

    @Test func theSampleIsStillWhatTheTextSays() {
        #expect(CardSample.smallestFile == 8 * 1024 * 1024)
        let size = Int(CardSample.smallestFile)
        var sample = CardSample(fileSize: CardSample.smallestFile, enabled: true)
        sample.observe(Data(count: size))
        #expect(sample.pieces.count == 3)
        #expect(sample.pieces.allSatisfy { $0.count <= CardSample.pieceSize })
        var smaller = CardSample(fileSize: CardSample.smallestFile - 1, enabled: true)
        smaller.observe(Data(count: size - 1))
        #expect(smaller.pieces.isEmpty)
    }
}
