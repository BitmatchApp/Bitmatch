import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// Check names the folders as the screen does and says what it leaves out.
@MainActor
struct CheckWordingTests {
    private func result(changed: [String] = [], missing: [String] = [], new: [String] = []) -> SavedChecksumCheck.Result {
        SavedChecksumCheck.Result(root: URL(fileURLWithPath: "/card"), matchingPaths: ["a.mov"],
                                  changedPaths: changed, missingPaths: missing, newPaths: new, records: [])
    }

    @Test(arguments: [CompareBlock.sameFolder, .rightInsideLeft, .leftInsideRight])
    func blockedFoldersAreNamedAsOnScreen(block: CompareBlock) {
        let words = block.message.lowercased().split { !$0.isLetter }
        #expect(!words.contains("left"))
        #expect(!words.contains("right"))
        if block != .sameFolder { #expect(block.message.contains(ComparePresentation.anotherFolderLabel)) }
    }

    @Test func theTwoNestedMessagesDiffer() {
        #expect(CompareBlock.rightInsideLeft.message.hasPrefix("The folder under"))
        #expect(CompareBlock.leftInsideRight.message.hasPrefix("The folder you’re checking"))
    }

    @Test func changedOrMissingFilesSayKeepTheOriginals() {
        #expect(ComparePresentation.keepOriginals(for: result(changed: ["b.mov"])) == ComparePresentation.keepOriginalsMessage)
        #expect(ComparePresentation.keepOriginals(for: result(missing: ["b.mov"])) == ComparePresentation.keepOriginalsMessage)
        #expect(ComparePresentation.keepOriginals(for: result(new: ["b.mov"])) == nil)
    }

    @Test func aCutListOfMovesSaysSo() {
        #expect(ComparePresentation.movesNote(count: 200) == nil)
        #expect(ComparePresentation.movesNote(count: 201) == "Showing the first 200 of 201 possible moves.")
    }

    /// Finder files, checksum records, reports and status files can be in no
    /// list at all, so the line under "Export report" may not promise them.
    @Test func theReportSaysWhichFilesItLeavesOut() {
        let note = ComparePresentation.reportNote
        #expect(!note.lowercased().contains("every file"))
        for kind in ["hidden macOS files", "checksum records", "reports", "status files"] {
            #expect(note.contains(kind), "\(kind)")
        }
    }
}
