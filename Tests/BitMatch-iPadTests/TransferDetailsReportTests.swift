import Foundation
import Testing
import PDFKit
@testable import BitMatch_iPad
import BitMatchEngine

@MainActor
struct TransferDetailsReportTests {
    @Test func historyPDFCountsOnlySuccessfulPlannedBytes() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("history-success-bytes-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: root),
            destinations: [try LocalTransferResource(url: root)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        record.state = .issues
        record.plannedFileCounts = [2]
        record.results = [
            ResultRow(path: "/card/good", status: ResultOutcome.verified.statusText, size: 4096, checksum: "abc", destination: root.path),
            ResultRow(path: "/card/failed", status: ResultOutcome.failed.statusText, size: 8192, checksum: nil, destination: root.path)
        ]
        let pdf = try #require(PDFDocument(data: try await ReportExporter.historyPDF(record: record, history: [record], includeThumbnails: false)))
        let text = try #require(pdf.string)
        #expect(text.contains(ByteCountPresentation.fileSize(4096)))
        #expect(!text.contains(ByteCountPresentation.fileSize(12288)))
        #expect(text.contains("1/2 selected backup results"))
        let json = try TransferHistoryDocument(record: record, history: [record], asCSV: false).data
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect((object["totalBytesProcessed"] as? NSNumber)?.int64Value == 4096)
    }

    @Test func historyExportsKeepSavedDetailsAndUnsafeVerdict() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("details-history-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: root),
            destinations: [try LocalTransferResource(url: root)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(notes: "Keep card, backup B missing", operatorName: "Alex, \"DIT\""))
        record.state = .issues
        record.summary = "Transfer incomplete"
        record.results = [ResultRow(path: "/card/clip.mov", status: ResultOutcome.failed.statusText, size: 5,
                                   checksum: nil, destination: "Backup")]
        let json = try TransferHistoryDocument(record: record, history: [record], asCSV: false).data
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(object["operatorName"] as? String == record.reportSettings.operatorName)
        #expect(object["notes"] as? String == record.reportSettings.notes)
        #expect(object["state"] as? String == LocalTransferState.issues.rawValue)
        let scope = try #require(object["verificationScope"] as? [String: Any])
        #expect(scope["selectedMode"] as? String == "Standard")
        #expect(scope["recordedVerifiedResults"] as? Int == 0)
        #expect(scope["recordedSelectedResults"] as? Int == 1)
        #expect(scope["configuredChecks"] == nil)
        #expect(object["selectedFilePlanRecorded"] as? Bool == false)
        #expect(object["savedVerdict"] as? String == "Needs attention")
        #expect(object["savedSafeToErase"] as? Bool == false)
        let csv = String(decoding: try TransferHistoryDocument(record: record, history: [record], asCSV: true).data, as: UTF8.self)
        #expect(csv.contains("\"operatorName\",\"Alex, \"\"DIT\"\"\""))
        #expect(csv.contains(record.reportSettings.notes))
        #expect(csv.contains("Original selected-file plan was not saved; export describes recorded results only"))
        #expect(csv.contains("\"savedSafeToErase\",\"false\""))
        let pdfData = try await ReportExporter.historyPDF(record: record, history: [record], includeThumbnails: false)
        let pdf = try #require(PDFDocument(data: pdfData))
        if let path = ProcessInfo.processInfo.environment["BITMATCH_WORKFLOW_SNAPSHOT_OUTPUT_DIR"]
            ?? ProcessInfo.processInfo.environment["TEST_RUNNER_BITMATCH_WORKFLOW_SNAPSHOT_OUTPUT_DIR"] {
            let directory = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try pdfData.write(to: directory.appendingPathComponent("transfer-details-history.pdf"))
        }
        let text = try #require(pdf.string)
        #expect(text.contains("Operator: Alex"))
        #expect(text.contains(record.reportSettings.notes))
        #expect(text.contains("NOT SAFE TO ERASE"))
        #expect(text.contains("1 recorded source file · 1 file issue"))
        #expect(!text.contains("Empty"))
        #expect(!text.contains("Check plan:"))
        #expect(!text.contains("no separate card reread"))
        #expect(text.contains("Original selected-file plan was not saved"))
        #expect(record.state == .issues)
    }

    @Test func excludedMetadataIsDisclosedWithoutInventingFileErrors() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("excluded-report-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: root),
            destinations: [try LocalTransferResource(url: root)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        record.state = .issues; record.summary = "Selected files verified"
        record.plannedFileCounts = [1]
        record.results = [ResultRow(path: "/card/clip.mov", status: ResultOutcome.verified.statusText,
                                   size: 5, checksum: "fixture", destination: "Backup"),
                          ResultRow(path: "/card/._clip.mov", status: ResultOutcome.excludedAppleDouble.statusText,
                                   size: 42, checksum: nil, destination: "Backup")]
        let document = try #require(PDFDocument(data: try await ReportExporter.historyPDF(record: record, history: [record], includeThumbnails: false)))
        let text = try #require(document.string)
        #expect(text.contains("0 file issues"))
        #expect(!text.contains("Issues Detail"))
        #expect(text.contains("1 intentionally excluded result"))
        #expect(text.filter { !$0.isWhitespace }.contains("._clip.mov"))
        #expect(text.contains("Check plan:"))
        #expect(text.contains("complete handoff evidence was not established"))
        #expect(text.contains("Saved: 1/1 selected backup results marked verified"))
        #expect(text.contains("NOT SAFE TO ERASE"))
        #expect(!text.contains("Selected files verified"))
        #expect(!text.contains("VERIFICATION SUCCESSFUL"))
    }

    @Test func completedPartialPlanStaysUnsafeInHistoryPDF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ipad-completed-partial-report-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: root),
            destinations: [try LocalTransferResource(url: root)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        record.state = .completed
        record.summary = "Transfer complete"
        record.plannedFileCounts = [2]
        record.results = [ResultRow(path: "/card/clip.mov", status: ResultOutcome.verified.statusText,
                                    size: 5, checksum: "fixture", destination: "Backup",
                                    destinationPath: root.appendingPathComponent("clip.mov").path)]
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        let pdf = try #require(PDFDocument(data: try await ReportExporter.historyPDF(record: record, history: [record], includeThumbnails: false)))
        let text = try #require(pdf.string)
        #expect(text.contains("Saved results do not cover the selected-file plan"))
        #expect(text.contains("NOT SAFE TO ERASE"))
        #expect(!text.contains("Transfer complete"))
        #expect(!text.contains("VERIFICATION SUCCESSFUL"))
    }

    @Test func csvDetailsCannotBecomeSpreadsheetFormulas() throws {
        let root = FileManager.default.temporaryDirectory
        let record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: root),
            destinations: [], verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(notes: "  =1+1", operatorName: "@SUM(1,2)"))
        let csv = String(decoding: try TransferHistoryDocument(record: record, history: [record], asCSV: true).data, as: UTF8.self)
        #expect(csv.contains("'@SUM(1,2)"))
        #expect(csv.contains("'  =1+1"))
        let json = try #require(JSONSerialization.jsonObject(with: TransferHistoryDocument(record: record, history: [record], asCSV: false).data) as? [String: Any])
        #expect(json["operatorName"] as? String == "@SUM(1,2)")
    }

    @Test func rememberedDetailsRoundTripOnThisPlatform() throws {
        let name = "BitMatch.DetailsTests.\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = ReportPrefsStore(defaults: defaults)
        store.save(ReportPrefs(notes: "Next card", operatorName: "Alex"))
        #expect(store.load().operatorName == "Alex")
        #expect(store.load().notes == "Next card")
        var cleared = store.load(); cleared.operatorName = ""; cleared.notes = ""; store.save(cleared)
        #expect(store.load().operatorName.isEmpty)
        #expect(store.load().notes.isEmpty)
    }
}
