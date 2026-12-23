import Foundation
import PDFKit
import Testing
@testable import BitMatch
import BitMatchEngine

/// The transfer PDF names its card first, says what the app says about it,
/// and lists the problems before the full file list.
@MainActor
struct ReportCardVerdictTests {
    private func pdfText(state: CardSafetyState, rows: [ResultRow], source: String = "/Volumes/A001_CARD") throws -> String {
        let summary = ReportSummary(
            jobID: UUID(), started: Date(), finished: Date().addingTimeInterval(1), mode: .copyAndVerify,
            source: source, destinations: ["/Volumes/Backup"], totalFiles: rows.count,
            matched: rows.filter(\.isVerifiedStatus).count, issues: rows.filter { !$0.isSuccessStatus }.count,
            workers: 1, appVersion: "test", osVersion: "test", client: "", production: "", company: "",
            verificationMethod: "SHA-256", totalBytesProcessed: 10, averageSpeed: 1,
            clientLogoData: nil, companyLogoData: nil, photographyJob: nil, safetyState: state)
        let document = try #require(PDFDocument(data: ReportPDFRenderer.renderPDF(summary: summary, results: rows)))
        return (0..<document.pageCount).compactMap { document.page(at: $0)?.string }.joined(separator: "\n")
    }

    private func row(_ name: String, _ outcome: ResultOutcome) -> ResultRow {
        ResultRow(path: "/Volumes/A001_CARD/\(name)", status: outcome.statusText, size: 10,
                  checksum: outcome == .verified ? "abc" : nil, destination: "/Volumes/Backup")
    }

    @Test func cardNameComesBeforeTheReportTitle() throws {
        let text = try pdfText(state: .safeToErase, rows: [row("clip.mov", .verified)])
        let card = try #require(text.range(of: "A001_CARD"))
        let title = try #require(text.range(of: "BitMatch Verification Report"))
        #expect(card.lowerBound < title.lowerBound)
    }

    @Test func missingSourceKeepsTheReportTitle() throws {
        let text = try pdfText(state: .failed, rows: [], source: "—")
        #expect(text.contains("BitMatch Verification Report"))
        #expect(!text.contains("BitMatch Verification Report ·"))
    }

    /// The same rows and layout must show the good verdict only for the safe
    /// state, so a missing verdict cannot pass for a refused one.
    @Test func onlyTheSafeStateSaysSafeToErase() throws {
        let rows = [row("clip.mov", .verified)]
        for state in [CardSafetyState.safeToErase, .copiedNotVerified, .needsAttention, .failed, .interrupted] {
            let text = try pdfText(state: state, rows: rows)
            let safe = state == .safeToErase
            #expect(text.contains("Safe to erase") == safe, "\(state)")
            #expect(text.contains("NOT SAFE TO ERASE") == !safe, "\(state)")
        }
    }

    @Test func everyProblemComesBeforeTheFileList() throws {
        let failures = (0..<12).map { row(String(format: "failure-%02d.mov", $0), .failed) }
        let text = try pdfText(state: .failed, rows: [row("good.mov", .verified)] + failures)
        let list = try #require(text.range(of: "File results"))
        let before = text[..<list.lowerBound]
        #expect(before.contains("Issues Detail (12)"))
        for failure in failures { #expect(before.contains(failure.fileName)) }
        #expect(!before.contains("good.mov"))
    }

    @Test func fileListExplainsOnlyTheMarksItUses() throws {
        let mixed = try pdfText(state: .failed, rows: [row("good.mov", .verified), row("bad.mov", .failed)])
        #expect(mixed.contains("✓ verified"))
        #expect(mixed.contains("× failed"))
        #expect(!mixed.contains("not finished"))
        let quick = try pdfText(state: .copiedNotVerified, rows: [row("copy.mov", .copiedUnverified)])
        #expect(quick.contains("– not verified"))
        #expect(!quick.contains("✓"))
    }
}
