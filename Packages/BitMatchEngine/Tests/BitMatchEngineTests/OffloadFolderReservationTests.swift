import Foundation
import XCTest
@testable import BitMatchEngine

final class OffloadFolderReservationTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var card: URL!
    private var backups: [URL]!
    private var journalURL: URL { root.appendingPathComponent("history.json") }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        card = root.appendingPathComponent("reader/A001", isDirectory: true)
        backups = ["primary", "secondary"].map { root.appendingPathComponent($0, isDirectory: true) }
        for location in [card!] + backups { try fm.createDirectory(at: location, withIntermediateDirectories: true) }
        try Data("second card".utf8).write(to: card.appendingPathComponent("clip.mov"))
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    @discardableResult private func enqueue(_ journal: TransferJournal, card source: URL? = nil,
                                             project: UUID? = nil) throws -> UUID {
        try journal.enqueue(sourceURL: source ?? card, destinationURLs: backups, verificationMode: .standard,
                            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), projectID: project)
    }

    func testBothBackupsUseFirstSharedVacancyAndVerifyFootage() async throws {
        let old = backups[0].appendingPathComponent("A001", isDirectory: true)
        let oldClip = old.appendingPathComponent("clip.mov")
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try Data("first card".utf8).write(to: oldClip)
        try fm.createDirectory(at: backups[1].appendingPathComponent("A001-02"), withIntermediateDirectories: false)
        XCTAssertEqual(try OffloadFolderReservation.preview(source: card, destinations: backups, settings: CameraLabelSettings()), ["A001-03"])
        XCTAssertFalse(fm.fileExists(atPath: backups[0].appendingPathComponent("A001-03").path))
        let journal = TransferJournal(fileURL: journalURL)
        let id = try enqueue(journal)
        try journal.markRunning(id: id, reserveOutputFolders: true)
        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(record.outputReservation?.components, ["A001-03"])
        let copy = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                  settings: record.runCameraSettings, progressCallback: { _ in }, onFileResult: nil)
        XCTAssertEqual(copy.results.count, 2)
        XCTAssertTrue(copy.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        for backup in backups {
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("A001-03/clip.mov")), Data("second card".utf8))
        }
        XCTAssertEqual(try Data(contentsOf: oldClip), Data("first card".utf8))
    }

    func testRetryAfterRelaunchVerifiesOriginalFoldersAndRefusesReplacement() throws {
        var prior: UUID!
        do {
            let journal = TransferJournal(fileURL: journalURL)
            prior = try enqueue(journal)
            try journal.markRunning(id: prior, reserveOutputFolders: true)
            XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001"])
            try journal.interrupt(id: prior, summary: "Drive unplugged")
        }
        let journal = TransferJournal(fileURL: journalURL)
        let retry = try journal.requeue(id: prior)
        try journal.markRunning(id: retry, reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001"])
        try journal.interrupt(id: retry, summary: "Drive unplugged")
        let next = try journal.requeue(id: retry)
        let original = backups[1].appendingPathComponent("A001")
        try fm.moveItem(at: original, to: backups[1].appendingPathComponent("original"))
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        XCTAssertThrowsError(try journal.markRunning(id: next, reserveOutputFolders: true))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: original.path), [])
    }

    func testQueuedCardsWithSameNameAndFixedProjectCollision() throws {
        let other = root.appendingPathComponent("other/A001")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let journal = TransferJournal(fileURL: journalURL)
        let first = try enqueue(journal)
        let second = try enqueue(journal, card: other)
        try journal.markRunning(id: first, reserveOutputFolders: true)
        try journal.interrupt(id: first, summary: "Stopped")
        try journal.markRunning(id: second, sessionRecordIDs: [first], reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001-02"])
        try journal.interrupt(id: second, summary: "Stopped")
        let project = try enqueue(journal, project: UUID())
        XCTAssertThrowsError(try journal.markRunning(id: project, reserveOutputFolders: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("card number"))
        }
        XCTAssertFalse(fm.fileExists(atPath: backups[0].appendingPathComponent("A001-03").path))
    }

    func testRetryOfLegacyAttemptStartsFreshWhenFolderOwnershipWasNeverRecorded() throws {
        let journal = TransferJournal(fileURL: journalURL)
        let old = try enqueue(journal)
        try journal.markRunning(id: old)
        for backup in backups {
            try fm.createDirectory(at: backup.appendingPathComponent("A001"), withIntermediateDirectories: false)
        }
        try journal.interrupt(id: old, summary: "Legacy transfer")
        let retry = try journal.requeue(id: old)
        try journal.markRunning(id: retry, reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001-02"])
    }

    #if os(macOS)
    func testRecordedOutputOnExFATIsRecognizedAfterRemount() throws {
        let fixture = try Fixture(sourceFS: "APFS")
        defer { fixture.cleanup() }
        let journal = fixture.journal!
        let first = try fixture.enqueue()
        try journal.markRunning(id: first, reserveOutputFolders: true)
        try journal.interrupt(id: first, summary: "Card removed")
        try fixture.remountAll()
        let retry = try journal.requeue(id: first)
        let access = try journal.prepareToRun(id: retry)
        defer { access.release() }
        try journal.markRunning(id: retry, sourceURL: access.sourceURL, destinationURLs: access.destinationURLs, reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A002APFV"])
    }
    #endif

    func testWriterWinningDuringReservationCannotReceiveFootage() throws {
        let reserved = try OffloadFolderReservation.reserve(source: card, destinations: backups, settings: CameraLabelSettings(), exact: false) { candidate in
            if candidate == ["A001"] {
                let winner = backups[1].appendingPathComponent("A001")
                try fm.createDirectory(at: winner, withIntermediateDirectories: false)
                try Data("another writer".utf8).write(to: winner.appendingPathComponent("clip.mov"))
            }
        }
        XCTAssertEqual(reserved.components, ["A001-02"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups[0].appendingPathComponent("A001").path), [])
        XCTAssertEqual(try Data(contentsOf: backups[1].appendingPathComponent("A001/clip.mov")), Data("another writer".utf8))
    }
}
