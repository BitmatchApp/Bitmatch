// FailureReasonTests.swift
// The engine names why a file failed in a bounded token the app can word.
import Foundation
import Testing
@testable import BitMatchEngine

@Suite struct FailureReasonTests {
    private func failedResult(_ error: NSError) -> FileOperationResult {
        FileOperationResult(
            sourceURL: URL(fileURLWithPath: "/card/a.mov"),
            destinationURL: URL(fileURLWithPath: "/Volumes/T9/a.mov"),
            success: false, error: error, fileSize: 1,
            verificationResult: nil, processingTime: 0
        )
    }

    @Test func rowCarriesOutOfSpaceReason() {
        let result = failedResult(NSError(
            domain: NSPOSIXErrorDomain, code: Int(ENOSPC),
            userInfo: [ResultFailureReason.userInfoKey: ResultFailureReason.outOfSpace.rawValue]
        ))
        let row = TransferCompletion.row(from: result, destinationRoots: [URL(fileURLWithPath: "/Volumes/T9")])
        #expect(row.failureReason == "outOfSpace")
    }

    @Test func rowWithoutReasonStaysNil() {
        let result = failedResult(NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)))
        let row = TransferCompletion.row(from: result, destinationRoots: [URL(fileURLWithPath: "/Volumes/T9")])
        #expect(row.failureReason == nil)
    }

    @Test func journalRoundTripKeepsReasonAndToleratesItsAbsence() throws {
        let row = ResultRow(path: "/card/a.mov", status: ResultOutcome.failed.statusText, size: 1,
                            checksum: nil, destination: "T9", failureReason: "companionConflict")
        let decoded = try JSONDecoder().decode(ResultRow.self, from: JSONEncoder().encode(row))
        #expect(decoded.failureReason == "companionConflict")

        let old = #"{"id":"\#(UUID().uuidString)","path":"/card/a.mov","status":"\#(ResultOutcome.failed.statusText)","size":1}"#
        let legacy = try JSONDecoder().decode(ResultRow.self, from: Data(old.utf8))
        #expect(legacy.failureReason == nil)
    }

    private func summary(_ reasons: [String?]) -> String {
        let rows = reasons.enumerated().map { index, reason in
            ResultRow(path: "/card/f\(index).mov", status: ResultOutcome.failed.statusText, size: 0,
                      checksum: nil, destination: "T9", destinationPath: "/Volumes/T9/f\(index).mov",
                      failureReason: reason)
        }
        return TransferCompletion.verdict(
            rows: rows, sourceFiles: nil, destinations: [URL(fileURLWithPath: "/Volumes/T9")],
            source: URL(fileURLWithPath: "/card"), settings: CameraLabelSettings(),
            mode: .standard, generateASCMHL: false, handoffIssues: [], reportIssue: nil,
            project: .init(didPersist: true, locallySafe: nil)
        ).message
    }

    @Test func summaryNamesAnUnsupportedEntryAndKeepsTheCard() {
        #expect(summary(["unsupportedSourceEntry"]).hasPrefix("1 file failed; the card holds an item BitMatch does not copy (a link, pipe, socket, device or resource fork). Keep the card"))
        #expect(summary(["unsupportedSourceEntry", "unsupportedSourceEntry"]).hasPrefix("2 files failed; the card holds items BitMatch does not copy"))
    }

    @Test func summaryNamesOutOfSpaceWhenEveryFailureSharesIt() {
        #expect(summary(["outOfSpace", "outOfSpace", "outOfSpace"]).hasPrefix("3 files failed; a backup ran out of space"))
    }

    /// The same way out as Settings gives. Leaving the files out would never
    /// make the card safe to erase, so the message may not suggest it. The switch
    /// is usually off already here, so the words must be true either way.
    /// Plant: say "turn off Leave out" again.
    @Test func summaryNamesCompanionConflictWhenEveryFailureSharesIt() {
        let text = summary(["companionConflict"])
        #expect(text.contains("Keep the card. To get it called safe to erase, copy it to APFS or Mac OS Extended backups with Leave out “._” companion files turned off in Settings"))
        #expect(!text.contains("Turn on"))
    }

    @Test func summaryDistinguishesAnUnstableSource() {
        #expect(summary(["sourceUnstable"]).contains("the card changed or could not be read consistently"))
        #expect(summary(["sourceReadFailed"]).contains("the card could not be read"))
    }

    @Test func exportedEvidenceRetainsClassifiedSourceFailure() throws {
        let row = ResultRow(path: "/card/a.mov", status: ResultOutcome.failed.statusText, size: 1,
                            checksum: nil, destination: "T9", failureReason: "sourceUnstable")
        let item = JSONReportItem(from: row)
        let object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
        #expect(object["failureReason"] as? String == "sourceUnstable")
        let csv = try EvidenceWriter.makeEnhancedCSV(results: [row], started: Date(timeIntervalSince1970: 0),
            duration: 1, filesPerSecond: 0, project: nil)
        #expect(csv.contains("the card changed or could not be read consistently"))
    }

    @Test func summaryStaysPlainWhenReasonsDiffer() {
        #expect(!summary(["outOfSpace", nil]).contains("ran out of space"))
        #expect(!summary(["outOfSpace", "companionConflict"]).contains("ran out of space"))
    }
}
