import AppKit
import Foundation
import PDFKit
import SwiftUI
import Testing
@testable import BitMatch
import BitMatchEngine

/// The Master Report survives its screen, keeps the device awake while it
/// scans, says when it could not read everything, and prints what is wrong.
@MainActor
struct MasterReportContinuityTests {
    private func card(_ name: String, verified: Bool, message: String, started: Date = Date()) -> TransferCard {
        func folder(_ path: String) -> FolderInfo {
            FolderInfo(url: URL(fileURLWithPath: path), fileCount: 3, totalSize: 1_000,
                       lastModified: started, isInternalDrive: false)
        }
        return TransferCard(
            source: folder("/Volumes/\(name)"), destinations: [folder("/Volumes/Backup")], cameraCard: nil,
            metadata: TransferMetadata(
                sourceURL: URL(fileURLWithPath: "/Volumes/\(name)"), destinationURLs: [], startTime: started,
                endTime: started.addingTimeInterval(60), totalFiles: 3, totalSize: 1_000,
                verificationMode: verified ? .standard : .quick, cameraSettings: nil),
            progress: 1, state: .completed(OperationCompletionInfo(success: verified, message: message)))
    }

    private func pdfText(_ result: MasterReportResult) throws -> String {
        try #require(PDFDocument(data: result.pdfData)?.string)
    }

    private func compact(_ text: String) -> String { text.filter { !$0.isWhitespace } }

    // MARK: Keeping the report

    @MainActor private final class Box { var request: MasterReportBarRequest? }

    /// What the screen offers its bottom bar: nil until a scan found transfers.
    private func barRequest(model: MasterReportModel?) async throws -> MasterReportBarRequest? {
        let box = Box()
        let platform = MasterReportPlatform(chooseLocationTitle: "Choose", locationHint: "", scanningHint: nil,
            deliverVerb: "Save", chooseLocation: { nil }, deliver: { _, _ in nil }, reveal: nil)
        let screen = MasterReportScreen(reportSettings: .constant(ReportPrefs()), platform: platform, showsInlineAction: false)
            .environment(\.masterReportModel, model)
            .backgroundPreferenceValue(MasterReportBarKey.self) { (request: MasterReportBarRequest?) -> Color in
                if let request { box.request = request }
                return Color.clear
            }
        let host = NSHostingView(rootView: screen)
        host.frame = CGRect(x: 0, y: 0, width: 700, height: 900)
        for _ in 0..<25 where box.request == nil {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        return box.request
    }

    @Test func aReplacedScreenShowsTheSameReport() async throws {
        let found = card("A001", verified: true, message: "Verified")
        let model = MasterReportModel(scanner: { _, _ in .init(cards: [found], skipped: []) })
        await model.choose(URL(fileURLWithPath: "/Volumes/Backup"))?.value
        for _ in 0..<2 {
            #expect(try await barRequest(model: model)?.presentation != nil)
        }
        #expect(try await barRequest(model: nil) == nil, "a screen with its own model starts empty")
    }

    // MARK: Staying awake

    @MainActor private final class Wakes {
        var next = 0
        var held: Set<Int> = []
        func begin() -> @MainActor () -> Void {
            next += 1
            let id = next
            held.insert(id)
            return { _ = self.held.remove(id) }
        }
    }

    @Test func theScanHoldsTheDeviceAwakeOnlyWhileItRuns() async {
        let wakes = Wakes()
        var heldDuringScan = 0
        let model = MasterReportModel(
            scanner: { _, _ in heldDuringScan = wakes.held.count; return .init(cards: [], skipped: []) },
            keepAwake: { wakes.begin() })
        await model.choose(URL(fileURLWithPath: "/Volumes/Backup"))?.value
        #expect(heldDuringScan == 1)
        #expect(wakes.held.isEmpty)
    }

    @Test func aReplacedOrCancelledScanLetsGoAtOnce() async {
        let wakes = Wakes()
        let model = MasterReportModel(
            scanner: { _, _ in
                try? await Task.sleep(for: .seconds(30))
                return .init(cards: [], skipped: [])
            },
            keepAwake: { wakes.begin() })
        let first = model.choose(URL(fileURLWithPath: "/Volumes/A"))
        let second = model.choose(URL(fileURLWithPath: "/Volumes/B"))
        #expect(wakes.held == [2])
        model.cancelScan()
        #expect(wakes.held.isEmpty)
        await first?.value
        await second?.value
        #expect(wakes.held.isEmpty)
    }

    // MARK: Reading the drive

    @Test func anUnreadableDriveIsNotReportedAsEmpty() async {
        let missing = FileManager.default.temporaryDirectory.appendingPathComponent("missing-\(UUID())")
        let model = MasterReportModel(keepAwake: { return {} })
        await model.choose(missing)?.value
        #expect(model.phase == .scanned)
        #expect(model.couldNotReadEverything)
        #expect(model.skippedReports.isEmpty, "a folder is not counted as a damaged report")
        #expect(MasterReportPresentation.noReportsDetail.contains("first backup"))
    }

    // MARK: The PDF

    @Test func thePDFSaysWhatIsWrongWhenAndForWhichDay() async throws {
        let day = Date(timeIntervalSince1970: 1_780_000_000)
        let late = card("A002", verified: false, message: "Copied, not verified", started: day.addingTimeInterval(3_600))
        let early = card("A001", verified: true, message: "Verified", started: day)
        var delivered: MasterReportResult?
        let model = MasterReportModel(day: day, scanner: { _, _ in .init(cards: [late, early], skipped: []) },
                                      keepAwake: { return {} })
        await model.choose(URL(fileURLWithPath: "/Volumes/Backup"))?.value
        await model.generate(configuration: .default()) { result, _ in
            delivered = result
            return .shared
        }
        let text = compact(try pdfText(try #require(delivered)))
        #expect(text.contains(compact("Copied, not verified — do not erase the card")))
        #expect(text.contains(compact("Reports written: " + day.formatted(date: .complete, time: .omitted))))
        #expect(text.contains(compact(late.timestamp.formatted(date: .omitted, time: .shortened))))
        #expect(!text.contains("⚠️"))
        let first = try #require(text.range(of: "A001", options: .backwards))
        let second = try #require(text.range(of: "A002", options: .backwards))
        #expect(first.lowerBound < second.lowerBound, "oldest first, as on screen")
    }

    @Test func notesBreakBetweenWords() async throws {
        let words = (0..<120).map { "production\($0)note" }
        var configuration = SharedReportGenerationService.ReportConfiguration.default()
        configuration.productionNotes = words.joined(separator: " ")
        let result = try await SharedReportGenerationService().generateMasterReport(
            transfers: [card("A001", verified: true, message: "Verified")], configuration: configuration)
        let printed = Set(try pdfText(result).split(whereSeparator: \.isWhitespace).map(String.init))
        for word in words { #expect(printed.contains(word), "\(word) was split across lines") }
    }
}
