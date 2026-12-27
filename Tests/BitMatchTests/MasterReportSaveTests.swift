import Foundation
import Testing
@testable import BitMatch

/// The save panel only asks about the PDF. The JSON goes beside it.
@MainActor
struct MasterReportSaveTests {
    /// Plant: write the JSON without looking for another file of that name.
    @Test func aJSONFileThatIsNotTheReportsIsNeverReplaced() throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("master-save-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pdf = folder.appendingPathComponent("A001.pdf"), json = folder.appendingPathComponent("A001.json")
        try Data("camera".utf8).write(to: json)
        #expect(throws: (any Error).self) { try MasterReportView.write(pdf: Data("p".utf8), json: Data("j".utf8), to: pdf) }
        #expect(try Data(contentsOf: json) == Data("camera".utf8))
        #expect(!FileManager.default.fileExists(atPath: pdf.path), "nothing is half saved")

        // Saved again over itself, which the panel asked about.
        let day = folder.appendingPathComponent("Day.pdf"), dayJSON = folder.appendingPathComponent("Day.json")
        for text in ["one", "two"] {
            let report = Data(#"{"cameras":[],"generatedAt":"\#(text)","totalTransfers":0,"verificationRate":0}"#.utf8)
            try MasterReportView.write(pdf: Data(text.utf8), json: report, to: day)
            #expect(try Data(contentsOf: day) == Data(text.utf8))
            #expect(try Data(contentsOf: dayJSON) == report)
        }

        // The panel asked about the PDF, not about somebody else's JSON.
        try Data("old".utf8).write(to: pdf)
        #expect(throws: (any Error).self) { try MasterReportView.write(pdf: Data("p".utf8), json: Data("j".utf8), to: pdf) }
        #expect(try Data(contentsOf: json) == Data("camera".utf8))
        #expect(try Data(contentsOf: pdf) == Data("old".utf8))
    }
}
