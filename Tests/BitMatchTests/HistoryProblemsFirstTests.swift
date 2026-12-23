import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// History lists at most 100 results, so problems must come first.
struct HistoryProblemsFirstTests {
    private func row(_ name: String, _ outcome: ResultOutcome, checksum: String? = nil) -> ResultRow {
        ResultRow(path: "/card/\(name)", status: outcome.statusText, size: 10, checksum: checksum, destination: "Backup")
    }

    @Test func aLateFailureIsListedBeforeGoodFiles() {
        var rows = (0..<200).map { row("good-\($0).mov", .verified, checksum: "abc") }
        rows[150] = row("bad.mov", .failed)
        rows[180] = row("mismatch.mov", .checksumMismatch)
        let preview = TransferHistoryResultPresentation.previewRows(rows, limit: 100)
        #expect(preview.count == 100)
        #expect(preview.prefix(3).map(\.fileName) == ["bad.mov", "mismatch.mov", "good-0.mov"])
    }

    @Test func unverifiedComesBetweenFailedAndVerified() {
        let rows = [row(".DS_Store", .skippedFinderMetadata), row("good.mov", .verified, checksum: "abc"),
                    row("no-evidence.mov", .verified), row("copied.mov", .copiedUnverified), row("bad.mov", .failed)]
        #expect(TransferHistoryResultPresentation.previewRows(rows, limit: 100).map(\.fileName)
            == ["bad.mov", "no-evidence.mov", "copied.mov", "good.mov", ".DS_Store"])
        #expect(TransferHistoryResultPresentation.previewRows(rows, limit: 2).map(\.fileName)
            == ["bad.mov", "no-evidence.mov"])
        #expect(TransferHistoryResultPresentation.previewRows(rows, limit: 0).isEmpty)
    }
}
