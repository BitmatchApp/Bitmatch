#if os(macOS)
import Foundation
import XCTest
import Synchronization
@testable import BitMatchEngine

/// Exercise direct publication and the journal on real disposable images.
/// ENOTCONN is injected at the writer boundary. This is not an SMB server.
final class ReconnectPublicationTests: XCTestCase {
    func testDisconnectThenRelaunchKeepsOldBytesAndRequiresAFreshFolder() async throws {
        guard ProcessInfo.processInfo.environment["BITMATCH_RECONNECT_IMAGES"] == "1" else {
            throw XCTSkip("Set BITMATCH_RECONNECT_IMAGES=1 for disposable hdiutil images")
        }
        let f = try Fixture(sourceFS: "FAT32", backupSize: "1200m")
        defer { f.cleanup() }
        let name = "A002C001.mxf"
        let chunk = 4 * 1024 * 1024
        let media = Data(repeating: 0x57, count: chunk) + Data(repeating: 0x31, count: 4919)
        try media.write(to: f.sourceFolder.appendingPathComponent(name))
        let id = try f.enqueue()
        try f.journal.markRunning(id: id, reserveOutputFolders: true)
        let original = try XCTUnwrap(f.journal.records.first)
        let settings = original.runCameraSettings
        func output(_ settings: CameraLabelSettings) -> URL {
            SafetyValidator.resolvedDestinationRoot(source: f.sourceFolder, destination: f.destinationFolder, settings: settings)
        }
        let first = output(settings)
        let stale = first.appendingPathComponent(name)
        func requireIncomplete() throws {
            XCTAssertEqual(try Data(contentsOf: stale), media.prefix(chunk))
            let files = try FileManager.default.contentsOfDirectory(at: first, includingPropertiesForKeys: nil)
            let markers = files.filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
            XCTAssertFalse(markers.isEmpty)
            for marker in markers {
                XCTAssertEqual(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent), .incomplete)
            }
        }
        var hooks = DestinationWriter.FanOutHooks(beforeWrite: { _, _, index in
            if index == 1 { throw POSIXError(.ENOTCONN) }
        }, forceDirectFinalPublication: { _ in true })
        #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
        let ticketURL = f.scratch.appendingPathComponent("private-checkpoint.json")
        hooks.checkpointStride = Int64(chunk)
        hooks.saveCheckpoint = { _, ticket in
            if ticket.path == name {
                try JSONEncoder().encode(ticket).write(to: ticketURL, options: .withoutOverwriting)
            }
        }
        #endif
        let interrupted = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                                           fanOutHooks: hooks)
        let op = try await interrupted.performFileOperation(sourceURL: f.sourceFolder,
            destinationURLs: [f.destinationFolder], verificationMode: .standard, settings: settings,
            progressCallback: { _ in }, onFileResult: nil)
        XCTAssertTrue(op.results.contains { $0.sourceURL.lastPathComponent == name && !$0.success })
        // The writer set its half copy aside. A process that died mid-write
        // could not: put it back where that process would have left it.
        let aside = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: first, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix(name + ".") && $0.pathExtension == "bitmatch-failed" })
        try FileManager.default.moveItem(at: aside, to: stale)
        try requireIncomplete()

        // No finish or interrupt call. A process that died mid-write must recover
        // as interrupted across both a journal reload and new device numbers.
        try f.remountAll()
        try f.assertRemountShiftedDeviceNumbers(of: original, "FAT32")
        let journal = f.reloadJournal()
        XCTAssertEqual(journal.records.first?.state, .interrupted)
        try requireIncomplete()
        let retry = try journal.requeue(id: id)
        let pipeline = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
        let folder = try PinnedDestinationDirectory.open(destination: first, rootComponents: [], createMissing: false)
        let savedFolder = try XCTUnwrap(original.outputReservation?.directories.first)
        XCTAssertTrue(try savedFolder.matches(folder.reservationIdentity()),
                      "The original exFAT reservation must survive the remount")
        try journal.markRunning(id: retry, reserveOutputFolders: true)
        let retrySettings = try XCTUnwrap(journal.records.first { $0.id == retry }).runCameraSettings
        XCTAssertEqual(output(retrySettings), first)
        let existing = try await pipeline.performFileOperation(sourceURL: f.sourceFolder,
            destinationURLs: [f.destinationFolder], verificationMode: .standard, settings: retrySettings,
            progressCallback: { _ in }, onFileResult: nil)
        XCTAssertTrue(existing.results.contains { $0.sourceURL.lastPathComponent == name && !$0.success })
        try journal.interrupt(id: retry, summary: "Old output preserved")
        try requireIncomplete()
        let fresh = try f.enqueue()
        try journal.markRunning(id: fresh, reserveOutputFolders: true)
        let newSettings = try XCTUnwrap(journal.records.first { $0.id == fresh }).runCameraSettings
        XCTAssertNotEqual(output(newSettings), first)
        #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
        let ticket = try JSONDecoder().decode(PartialCheckpoint.self, from: Data(contentsOf: ticketURL))
        let payload = Mutex(0)
        var resume = DestinationWriter.FanOutHooks()
        resume.readCheckpoint = { path in path == name ? (ticket, folder) : nil }
        resume.sourceDidRead = { url, data in
            if url.lastPathComponent == name { payload.withLock { $0 += data.count } }
            return data
        }
        let freshPipeline = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                                              fanOutHooks: resume)
        #else
        let freshPipeline = pipeline
        #endif
        let backup = try await freshPipeline.performFileOperation(sourceURL: f.sourceFolder,
            destinationURLs: [f.destinationFolder], verificationMode: .standard, settings: newSettings,
            progressCallback: { _ in }, onFileResult: nil)
        #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
        XCTAssertEqual(payload.withLock { $0 }, 4919)
        #endif
        XCTAssertFalse(backup.results.isEmpty)
        XCTAssertTrue(backup.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        XCTAssertEqual(try Data(contentsOf: output(newSettings).appendingPathComponent(name)), media)
        XCTAssertEqual(try Data(contentsOf: f.sourceFolder.appendingPathComponent(name)), media)
        try requireIncomplete()
    }
}
#endif
