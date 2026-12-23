import CryptoKit
import Foundation
import XCTest
@testable import BitMatch
@testable import BitMatchEngine

/// The card's own ASC MHL record lists a clip the card no longer has. The
/// copy of what is left is good, but the card must not be cleared: this may
/// be the last chance to recover the clip.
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

    /// Runs the queue to its end, first adding "Retry without ASC MHL" if asked.
    private func run(_ journal: LocalTransferJournal, _ f: CoordinatorFolders, retrying id: UUID? = nil) async throws -> UUID? {
        let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations: pipeline),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: f.defaults)
        var retryID: UUID?
        if let id {
            retryID = await coordinator.retryTransferPrepared(id, generateASCMHL: false)
            XCTAssertNotNil(retryID, coordinator.queueMessage ?? "")
        }
        if !coordinator.queueIsRunning { coordinator.startQueue() }
        let finished = await waitUntil(timeout: .seconds(20)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished, coordinator.queueMessage ?? "Queue did not finish")
        return retryID
    }
}
