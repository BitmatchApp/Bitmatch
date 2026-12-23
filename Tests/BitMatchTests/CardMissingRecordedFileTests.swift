import CryptoKit
import Foundation
import XCTest
@testable import BitMatch
@testable import BitMatchEngine

/// The card's own ASC MHL record lists a clip the card no longer has, or one
/// that has changed since. The copy matches the card as it is now, but the card
/// must not be cleared: this may be the last chance to recover the clip.
@MainActor
final class CardMissingRecordedFileTests: XCTestCase {
    func testALostClipStillHoldsTheCardAfterARetryWithoutASCMHL() async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        try loseARecordedClip(f)

        let id: UUID
        weak var closed: LocalTransferJournal?
        do {
            let first = LocalTransferJournal(fileURL: f.journalURL)
            closed = first
            id = try first.enqueue(sourceURL: f.source, destinationURLs: [f.primary], verificationMode: .standard,
                cameraSettings: .init(), reportSettings: ReportPrefs(makeReport: true), generateASCMHL: true)
            _ = try await run(first, f)
            let failed = try XCTUnwrap(first.storedRecord(id: id))
            XCTAssertEqual(failed.state, .issues)
            XCTAssertFalse(failed.results.isEmpty)
            XCTAssertTrue(failed.results.allSatisfy(\.isSuccessStatus), "the copy itself is good")
            XCTAssertTrue(failed.sourceMediaConcern?.contains("lost.mov") == true, failed.summary)
        }
        let released = await waitUntil(timeout: .seconds(10)) { closed == nil }
        XCTAssertTrue(released, "the first run still has History open")

        let reopened = LocalTransferJournal(fileURL: f.journalURL)
        XCTAssertNil(reopened.persistenceError)
        XCTAssertEqual(reopened.records.map(\.id), [id])
        let retried = try await run(reopened, f, retrying: id)
        let retryID = try XCTUnwrap(retried)
        let retry = try XCTUnwrap(reopened.storedRecord(id: retryID))
        XCTAssertFalse(retry.results.isEmpty)
        XCTAssertTrue(retry.results.allSatisfy(\.isSuccessStatus))
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: retry, in: reopened.records), .safeToErase)
        XCTAssertTrue(SourceFaultLineage.mediaConcern(for: retry, in: reopened.records)?.contains("lost.mov") == true)

        let reports = try FileManager.default.contentsOfDirectory(
            at: f.primary.appendingPathComponent("Reports"), includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        XCTAssertFalse(reports.isEmpty)
        for report in reports {
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
            XCTAssertNotEqual(json["safeToErase"] as? Bool, true, report.lastPathComponent)
        }
    }

    /// Stop can end the only run that compares the card with its record. What
    /// it found until then has to be saved: a retry without ASC MHL does not
    /// compare them again, and would call the card safe.
    /// Plant: save it only when the ASC MHL step finishes.
    func testAChangedClipStillHoldsTheCardAfterStopAndARetryWithoutASCMHL() async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        try changeTheFirstOfTwoRecordedFiles(f)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.primary], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: ReportPrefs(makeReport: false), generateASCMHL: true)
        _ = try await run(journal, f, stopAfterOneRecordedFile: true)
        let stopped = try XCTUnwrap(journal.storedRecord(id: id))
        XCTAssertEqual(stopped.state, .cancelled, stopped.summary)
        XCTAssertTrue(stopped.sourceMediaConcern?.contains("A.ARW") == true, stopped.summary)

        let retried = try await run(journal, f, retrying: id)
        let retryID = try XCTUnwrap(retried)
        let retry = try XCTUnwrap(journal.storedRecord(id: retryID))
        XCTAssertFalse(retry.results.isEmpty)
        XCTAssertTrue(retry.results.allSatisfy(\.isSuccessStatus), "the copy itself is good")
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: retry, in: journal.records), .safeToErase)
        XCTAssertTrue(SourceFaultLineage.mediaConcern(for: retry, in: journal.records)?.contains("A.ARW") == true)
    }

    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    /// The switch decides whether BitMatch writes a record. It must not decide
    /// whether a lost clip is noticed.
    func testALostClipHoldsTheCardWithASCMHLOff() async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        try loseARecordedClip(f)
        let (record, safety) = try await runWithoutASCMHL(f)
        XCTAssertFalse(record.results.isEmpty)
        XCTAssertTrue(record.results.allSatisfy(\.isSuccessStatus), "the copy itself is good")
        XCTAssertTrue(record.sourceMediaConcern?.contains("lost.mov") == true, record.summary)
        XCTAssertNotEqual(safety, .safeToErase)
    }

    /// A record that cannot be read says nothing about the card, and never
    /// held one with ASC MHL off.
    func testADamagedRecordHoldsNothingWithASCMHLOff() async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        try loseARecordedClip(f)
        let folder = f.source.appendingPathComponent("ascmhl")
        let name = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(".mhl") })
        let manifest = folder.appendingPathComponent(name)
        try (Data(contentsOf: manifest) + Data("\n".utf8)).write(to: manifest)
        let (record, safety) = try await runWithoutASCMHL(f)
        XCTAssertNil(record.sourceMediaConcern)
        XCTAssertEqual(record.state, .completed, record.summary)
        XCTAssertEqual(safety, .safeToErase)
    }

    private func runWithoutASCMHL(_ f: CoordinatorFolders) async throws -> (LocalTransferRecord, CardSafetyState) {
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.primary], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        _ = try await run(journal, f)
        let record = try XCTUnwrap(journal.storedRecord(id: id))
        return (record, TransferLibraryPresentation.safetyState(for: record, in: journal.records))
    }
    #endif

    /// The card's record lists two files, and one of them is gone.
    private func loseARecordedClip(_ f: CoordinatorFolders) throws {
        let lost = f.source.appendingPathComponent("lost.mov")
        try Data("lost".utf8).write(to: lost)
        let recorded = try ["A.ARW", "lost.mov"].map { name in
            let data = try Data(contentsOf: f.source.appendingPathComponent(name))
            return ASCMHLGenerator.VerifiedFile(relativePath: name, size: Int64(data.count),
                expectedSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
        _ = try ASCMHLGenerator.generateInitialHistory(destinationURL: f.source, files: recorded,
                                                       startTime: Date(), toolVersion: "first")
        try FileManager.default.removeItem(at: lost)
    }

    /// The card's record lists two files, and the first has changed since. The
    /// second is large and recorded with SHA-1, which the copy does not compute,
    /// so the ASC MHL step has to read all of it again and can be stopped there.
    private func changeTheFirstOfTwoRecordedFiles(_ f: CoordinatorFolders) throws {
        func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 { digest.map { String(format: "%02x", $0) }.joined() }
        let changed = f.source.appendingPathComponent("A.ARW")
        let before = hex(Insecure.MD5.hash(data: try Data(contentsOf: changed)))
        let large = Data(count: 256 << 20)
        try large.write(to: f.source.appendingPathComponent("B.ARW"))
        let folder = f.source.appendingPathComponent("ascmhl")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let hashes = "<hash><path>A.ARW</path><md5 action=\"original\">\(before)</md5></hash>"
            + "<hash><path>B.ARW</path><sha1 action=\"original\">\(hex(Insecure.SHA1.hash(data: large)))</sha1></hash>"
        let manifest = Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0"><creatorinfo><creationdate>2026-01-01T00:00:00Z</creationdate><hostname>h</hostname><tool version="1">t</tool></creatorinfo><processinfo><process>in-place</process></processinfo><hashes>\(hashes)</hashes></hashlist>
            """.utf8)
        try manifest.write(to: folder.appendingPathComponent("0001_test.mhl"))
        let entry = "  <hashlist sequencenr=\"1\"><path>0001_test.mhl</path><c4>\(ASCMHLGenerator.c4(manifest))</c4></hashlist>\n"
        try Data("<ascmhldirectory xmlns=\"urn:ASC:MHL:DIRECTORY:v2.0\">\n\(entry)</ascmhldirectory>\n".utf8)
            .write(to: folder.appendingPathComponent("ascmhl_chain.xml"))
        try Data("CARD".utf8).write(to: changed)
    }

    /// Runs the queue to its end, first adding "Retry without ASC MHL" if
    /// asked, or pressing Stop once the ASC MHL step has done one file.
    private func run(_ journal: LocalTransferJournal, _ f: CoordinatorFolders, retrying id: UUID? = nil,
                     stopAfterOneRecordedFile: Bool = false) async throws -> UUID? {
        let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations: pipeline),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: f.defaults)
        var retryID: UUID?
        if let id {
            retryID = await coordinator.retryTransferPrepared(id, generateASCMHL: false)
            XCTAssertNotNil(retryID, coordinator.queueMessage ?? "")
        }
        if !coordinator.queueIsRunning { coordinator.startQueue() }
        if stopAfterOneRecordedFile {
            let reached = await waitUntil(timeout: .seconds(60), pollInterval: .milliseconds(1)) { @MainActor in
                coordinator.progress?.isASCMHL == true && coordinator.progress?.filesProcessed == 1
            }
            XCTAssertTrue(reached, "the ASC MHL step was over before Stop")
            coordinator.cancelOperation()
        }
        let finished = await waitUntil(timeout: .seconds(60)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished, coordinator.queueMessage ?? "Queue did not finish")
        return retryID
    }
}
