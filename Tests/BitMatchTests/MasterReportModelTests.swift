import Foundation
import PDFKit
import Testing
@testable import BitMatch

/// The one Master Report screen's model and rules (UI plan step 4.10).
/// Scanning and rendering are injected, so these run without a drive or a PDF.
@MainActor
struct MasterReportModelTests {

    // MARK: - Fixtures

    private func card(camera: String, roll: String, verified: Bool = true,
                      files: Int = 10, bytes: Int64 = 1_000, finished: Date = Date()) -> TransferCard {
        let source = URL(fileURLWithPath: "/Volumes/\(roll)")
        let folder = FolderInfo(url: source, fileCount: files, totalSize: bytes,
                                lastModified: finished, isInternalDrive: false)
        return TransferCard(
            source: folder,
            destinations: [FolderInfo(url: URL(fileURLWithPath: "/Volumes/Backup/\(roll)"), fileCount: files,
                                      totalSize: bytes, lastModified: finished, isInternalDrive: false)],
            cameraCard: CameraCard(
                name: camera, manufacturer: "Unknown", model: camera, fileCount: files, totalSize: bytes,
                detectionConfidence: 0.95, metadata: [:], volumeURL: source, cameraType: .generic, mediaPath: source
            ),
            metadata: TransferMetadata(
                sourceURL: source, destinationURLs: [], startTime: finished.addingTimeInterval(-60),
                endTime: finished, totalFiles: files, totalSize: bytes,
                verificationMode: verified ? .standard : .quick, cameraSettings: nil
            ),
            progress: 1,
            state: .completed(OperationCompletionInfo(success: verified, message: verified ? "Verified" : "Not verified"))
        )
    }

    private func fakeResult() -> MasterReportResult {
        let configuration = SharedReportGenerationService.ReportConfiguration.default()
        return MasterReportResult(
            pdfData: Data("pdf".utf8),
            jsonData: Data("{}".utf8),
            reportData: ReportData(
                configuration: configuration,
                generatedAt: Date(),
                summary: .init(totalTransfers: 0, totalFiles: 0, totalSize: 0, formattedSize: "0", verificationRate: 0),
                cameraGroups: [],
                allTransfers: []
            ),
            generatedAt: Date()
        )
    }

    private struct WriteFailed: Error {}

    /// A model that has scanned `cards` from a fake folder.
    private func scannedModel(_ cards: [TransferCard]) async -> MasterReportModel {
        let model = MasterReportModel(
            scanner: { _, _ in ReportScanner.ScanResult(cards: cards, skipped: []) },
            renderer: { [self] _, _ in fakeResult() }
        )
        await model.choose(URL(fileURLWithPath: "/Volumes/Backup"))?.value
        return model
    }

    // MARK: - Changed cards

    /// The report on the drive says verified for ever. A card this device
    /// found changed must not count, also when that happened after the scan.
    /// Plants: in `MasterReportModel`, drop `withholdChangedCards()` after the
    /// scan; drop it in `generate`.
    @Test func aCardFoundChangedLaterIsNotCountedAsVerified() async throws {
        let scanned = UUID(), later = UUID()
        var first = card(camera: "FX6", roll: "A001"), second = card(camera: "FX6", roll: "A002")
        first.jobID = scanned
        second.jobID = later
        let clean = card(camera: "FX6", roll: "A003")
        var changed: Set<UUID> = [scanned]
        var rendered: [TransferCard] = []
        let cards = [first, second, clean]
        let model = MasterReportModel(
            scanner: { _, _ in ReportScanner.ScanResult(cards: cards, skipped: []) },
            renderer: { [self] cards, _ in rendered = cards; return fakeResult() }
        )
        model.hasChanged = { changed.contains($0) }
        await model.choose(URL(fileURLWithPath: "/Volumes/Backup"))?.value
        #expect(model.cards.map(\.verified) == [false, true, true])
        #expect(MasterReportPresentation.statusText(for: model.cards[0]) == "Keep the card")
        #expect(model.selection.count == 3)

        changed.insert(later)
        await model.generate(configuration: .default()) { _, _ in .shared }
        #expect(rendered.map(\.verified) == [false, false, true])
    }

    /// Plant: in the Mac's `MasterReportView.platform`, leave out `hasChanged`.
    @Test func theScreenAsksHistoryWhichCardsChanged() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = LocalTransferJournal(fileURL: folder.appendingPathComponent("history.json"))
        let platform = MasterReportView.platform(journal: journal)
        let id = UUID()
        #expect(!platform.hasChanged(id))
        journal.changedForGoodIDs.insert(id)
        #expect(platform.hasChanged(id))
        let unreadable = UUID()
        journal.unreadableBackupIDs.insert(unreadable)
        #expect(platform.hasChanged(unreadable))
    }

    /// A finished scan stays on screen. Its green "Verified" must go as soon
    /// as a check finds the card changed, without a new scan or a report.
    /// Plants: in `MasterReportModel.follow`, drop the `historyWatch` line; in
    /// the Mac's `MasterReportView.platform`, leave out `historyChanges`.
    @Test func anOpenReportStopsSayingVerifiedWhenACardIsFoundChanged() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = LocalTransferJournal(fileURL: folder.appendingPathComponent("history.json"))
        let id = UUID()
        var found = card(camera: "FX6", roll: "A001")
        found.jobID = id
        let model = await scannedModel([found, card(camera: "FX6", roll: "A002")])
        model.follow(MasterReportView.platform(journal: journal))
        #expect(model.selectedTotals.verifiedText == "2 of 2")

        // What `LocalTransferJournal.markChanged` does.
        journal.changedForGoodIDs.insert(id)
        journal.objectWillChange.send()
        #expect(model.selectedTotals.verifiedText == "1 of 2")
        #expect(model.cards.first.map { MasterReportPresentation.statusText(for: $0) } == "Keep the card")
    }

    /// Plant: in `MasterReportModel.generate`, drop the `while` loop.
    @Test func aCardFoundChangedWhileTheReportIsMadeIsNotSavedAsVerified() async {
        let id = UUID()
        var found = card(camera: "FX6", roll: "A001")
        found.jobID = id
        let cards = [found, card(camera: "FX6", roll: "A002")]
        var changed: Set<UUID> = []
        var rendered: [[Bool]] = []
        let model = MasterReportModel(
            scanner: { _, _ in ReportScanner.ScanResult(cards: cards, skipped: []) },
            renderer: { [self] cards, _ in
                rendered.append(cards.map(\.verified))
                changed.insert(id)
                return fakeResult()
            }
        )
        model.hasChanged = { changed.contains($0) }
        await model.choose(URL(fileURLWithPath: "/Volumes/Backup"))?.value
        var rendersBeforeDelivery = 0
        await model.generate(configuration: .default()) { _, _ in
            rendersBeforeDelivery = rendered.count
            return .shared
        }
        #expect(rendered == [[true, true], [false, true]])
        #expect(rendersBeforeDelivery == 2)
        #expect(model.generation == .delivered(.shared))
    }

    /// Plants: in `MasterReportModel`, always set `.delivered` at the end of
    /// `generate`; drop the `generation = .idle` line in `withholdChangedCards`.
    @Test(arguments: [true, false])
    func aReportWithACardFoundChangedSinceIsNotShownAsSaved(duringSave: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let journal = LocalTransferJournal(fileURL: folder.appendingPathComponent("history.json"))
        let id = UUID()
        var found = card(camera: "FX6", roll: "A001")
        found.jobID = id
        let model = await scannedModel([found])
        model.follow(MasterReportView.platform(journal: journal))
        func findChanged() {
            journal.changedForGoodIDs.insert(id)
            journal.objectWillChange.send()
        }
        await model.generate(configuration: .default()) { _, _ in
            if duringSave { findChanged() }
            return .shared
        }
        if !duringSave {
            #expect(model.generation == .delivered(.shared))
            findChanged()
        }
        #expect(model.generation == .idle)
    }

    // MARK: - Grouping

    @Test func zeroByteMasterReportTotalsUseEmptyWording() {
        let totals = MasterReportPresentation.totals([
            card(camera: "FX6", roll: "A001", files: 1, bytes: 0)
        ])
        #expect(totals.sizeText == "Empty")
        #expect(!totals.sizeText.contains("Zero KB"))
    }

    @Test func nonVerifiedMasterReportCardWarnsNotToErase() {
        let unverified = card(camera: "FX6", roll: "A001", verified: false)
        #expect(MasterReportPresentation.statusText(for: unverified) == "Not verified — do not erase the card")
        #expect(MasterReportPresentation.statusText(for: card(camera: "FX6", roll: "A002")) == "Verified")
    }

    /// Plant: in `MasterReportPresentation.groups`, return one flat group:
    /// `[MasterReportCameraGroup(name: "All", cards: cards)]`.
    @Test func groupsByCamera() throws {
        let day = Date()
        let cards = [
            card(camera: "FX6", roll: "A002", files: 5, bytes: 500, finished: day.addingTimeInterval(120)),
            card(camera: "Alexa", roll: "B001", verified: false, files: 7, bytes: 700, finished: day),
            card(camera: "FX6", roll: "A001", files: 3, bytes: 300, finished: day),
        ]

        let groups = MasterReportPresentation.groups(cards)

        #expect(groups.map(\.name) == ["Alexa", "FX6"])
        let fx6 = try #require(groups.last)
        #expect(fx6.cards.map(\.source.name) == ["A001", "A002"])
        #expect(fx6.totalFiles == 8)
        #expect(fx6.totalSize == 800)
        #expect(fx6.verifiedCount == 2)
        #expect(groups.first?.verifiedCount == 0)
    }

    @Test func rollHintsAreScopedAndDoNotAffectVerification() {
        let date = Date(timeIntervalSince1970: 1_780_000_000)
        func roll(_ name: String, _ camera: String = "FX6", _ offset: Double = 0) -> TransferCard {
            card(camera: camera, roll: name, finished: date.addingTimeInterval(offset))
        }
        let cards = [roll("A003"), roll("A001"), roll("A003"), roll("B001"), roll("B003", "FX9"),
                     roll("C002"), roll("C004", "FX6", 86400), roll("DCIM001"), roll("DCIM003"),
                     roll("A090"), roll("A0004"), roll("20261213"), roll("20261215")]
        #expect(MasterReportPresentation.rollGaps(cards) == ["A002"])
        #expect(MasterReportPresentation.rollGaps([roll("A001", "A001"), roll("A003", "A003")]) == ["A002"])
        #expect(MasterReportPresentation.rollNote(cards + [roll("A002")]) == nil)
        #expect(MasterReportPresentation.rollNote(cards + [roll("A002", "Other label")]) == nil)
        #expect(MasterReportPresentation.totals(cards).allVerified)
        #expect(MasterReportPresentation.rollGaps([roll("A-003"), roll("A-006")]) == ["A-004", "A-005"])
    }

    @Test func rollHintsAppearInBothExportsWithoutChangingCounts() async throws {
        let day = Date(timeIntervalSince1970: 1_780_000_000)
        let cards = ["A001", "A003"].map { card(camera: "FX6", roll: $0, finished: day) }
        let report = try await SharedReportGenerationService().generateMasterReport(transfers: cards, configuration: .default())
        let json = try #require(JSONSerialization.jsonObject(with: report.jsonData) as? [String: Any])
        #expect(json["rollNumbersAbsentFromIncludedReports"] as? [String] == ["A002"])
        #expect(json["totalTransfers"] as? Int == 2)
        #expect(PDFDocument(data: report.pdfData)?.string?.contains("A002") == true)
    }

    // MARK: - Generating

    /// Plant: in `MasterReportModel.generate`, replace
    /// `guard let delivery = try await deliver(...) else { ... }` with
    /// `let delivery = (try? await deliver(...)) ?? .shared`, so a failed or
    /// cancelled write still reads as a success.
    @Test func successOnlyAfterWrite() async {
        let model = await scannedModel([card(camera: "FX6", roll: "A001")])
        let configuration = SharedReportGenerationService.ReportConfiguration.default()

        var stateDuringWrite: MasterReportModel.Generation?
        await model.generate(configuration: configuration) { _, _ in
            stateDuringWrite = model.generation
            throw WriteFailed()
        }
        #expect(stateDuringWrite == .generating)
        guard case .failed = model.generation else {
            Issue.record("A failed write must not read as saved: \(model.generation)")
            return
        }

        await model.generate(configuration: configuration) { _, _ in nil }
        #expect(model.generation == .idle, "A cancelled save panel or share sheet is not a success")

        let saved = URL(fileURLWithPath: "/tmp/MasterReport.pdf")
        await model.generate(configuration: configuration) { _, _ in .saved(saved) }
        #expect(model.generation == .delivered(.saved(saved)))
    }

    /// Plant: in `MasterReportPresentation.make`, delete the
    /// `if selectedCount == 0 { ... }` branch.
    @Test func generateNeedsASelection() async throws {
        let model = await scannedModel([card(camera: "FX6", roll: "A001")])
        #expect(model.presentation(deliverVerb: "Save").canGenerate)
        #expect(model.presentation(deliverVerb: "Save").actionTitle == "Create Master Report")

        model.setGroup(try #require(model.groups.first), included: false)

        let presentation = model.presentation(deliverVerb: "Save")
        #expect(!presentation.canGenerate)
        #expect(presentation.nextStep == .selectTransfers)
        #expect(presentation.actionTitle == "Select transfers to include")
    }

    /// Plant: in `MasterReportPresentation.make`, return `nextStep: nil` for
    /// the `!hasLocation` case.
    @Test func noLocationNamesTheStep() {
        let model = MasterReportModel(scanner: { _, _ in ReportScanner.ScanResult(cards: [], skipped: []) })
        let presentation = model.presentation(deliverVerb: "Share")
        #expect(!presentation.canGenerate)
        #expect(presentation.nextStep == .chooseLocation)
        #expect(presentation.actionTitle == "Choose a drive to scan")
    }

    // MARK: - Scanning

    /// Changing the day scans again, and a slower scan for the old day that
    /// finishes last never replaces the new day's results.
    /// Plant: in `MasterReportModel.scan`, delete
    /// `guard let self, self.activeScanID == scanID else { return }` down to
    /// `guard let self else { return }`.
    @Test func staleScanIsIgnored() async {
        let calendar = Calendar(identifier: .gregorian)
        let today = Date()
        let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
        let oldCard = card(camera: "FX6", roll: "OLD")
        let newCard = card(camera: "FX6", roll: "NEW")
        var scannedDays: [Date] = []

        let model = MasterReportModel(
            day: today,
            calendar: calendar,
            scanner: { _, day in
                scannedDays.append(day)
                if calendar.isDate(day, inSameDayAs: today) {
                    // The first scan is slow, ignores cancellation (as a long
                    // directory walk between checks does), and ends last.
                    await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { done.resume() }
                    }
                    return ReportScanner.ScanResult(cards: [oldCard], skipped: [])
                }
                return ReportScanner.ScanResult(cards: [newCard], skipped: [])
            }
        )

        let first = model.choose(URL(fileURLWithPath: "/Volumes/Backup"))
        model.day = yesterday
        let second = model.currentScan
        await second?.value
        // Let the superseded scan finish too, after the newer one.
        await first?.value

        #expect(scannedDays.count == 2)
        #expect(model.phase == .scanned)
        #expect(model.cards.map(\.source.name) == ["NEW"])
        #expect(model.selection == Set([newCard.id]))
    }
}
