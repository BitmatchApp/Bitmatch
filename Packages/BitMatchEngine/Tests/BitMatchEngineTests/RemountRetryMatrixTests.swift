#if os(macOS)
import Foundation
import XCTest
@testable import BitMatchEngine

/// Retry after the card and the backup drive were unplugged and plugged
/// back in. Source and destination each live on their own disk image; a
/// third image is attached first on every reattach so device numbers shift.
/// Design: docs/superpowers/specs/2026-11-18-reconnect-retry-identity-design.md
final class RemountRetryMatrixTests: XCTestCase {
    static let sourceFilesystems = ["APFS", "ExFAT", "FAT32", "UDF"]

    #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
    func testReturningCardRechecksMediaAfterRemount() async throws {
        for fs in ["ExFAT", "FAT32"] {
            // The real copy path keeps a 1 GB free-space reserve on each backup.
            let f = try Fixture(sourceFS: fs, backupSize: "1100m")
            defer { f.cleanup() }
            let id = try f.enqueue()
            try f.journal.markRunning(id: id, reserveOutputFolders: true)
            // macOS may create AppleDouble sidecars on these filesystems.
            let original = try CardSource.enumerateSource(base: f.sourceFolder).files.map(\.relativePath)
            XCTAssertTrue(original.contains("A002C001.mxf"), fs)
            let run = try XCTUnwrap(f.journal.records.first?.runCameraSettings)
            let copy = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                .performFileOperation(sourceURL: f.sourceFolder, destinationURLs: [f.destinationFolder],
                    verificationMode: .standard, settings: run, progressCallback: { _ in }, onFileResult: nil)
            XCTAssertEqual(copy.results.count, original.count, fs)
            XCTAssertTrue(copy.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true }, fs)
            try f.journal.recordPlan(id: id, fileCounts: [original.count])
            try f.journal.finish(id: id, results: TransferCompletion.rows(from: copy), summary: "Checked", hadIssues: false)
            let first = try XCTUnwrap(f.journal.records.first)
            try f.remountAll()
            try f.assertRemountShiftedDeviceNumbers(of: first, fs)
            let history = f.reloadJournal()
            let returned = try LocalTransferResource(url: f.sourceFolder)
            let record = try XCTUnwrap(CardCoverage.latest(for: returned, in: history.records), fs)
            let checked = try CardCoverage.inspect(source: returned, record: record)
            XCTAssertEqual(checked.backups.map(\.status), [.checked], fs)
            XCTAssertEqual(checked.backups.map(\.matched), [original.count], fs)
            XCTAssertEqual(checked.withoutMatch, [], fs)
            try Data("late".utf8).write(to: f.sourceFolder.appendingPathComponent("A002C002.mxf"))
            let updated = try CardCoverage.inspect(source: returned, record: record)
            let added = try CardSource.enumerateSource(base: f.sourceFolder).files.map(\.relativePath)
                .filter { !original.contains($0) }
            XCTAssertTrue(added.contains("A002C002.mxf"), fs)
            XCTAssertEqual(try XCTUnwrap(updated.withoutMatch).sorted(), added.sorted(), fs)
            try f.swapSourceImage()
            let replacement = try LocalTransferResource(url: f.sourceFolder)
            XCTAssertNil(CardCoverage.latest(for: replacement, in: history.records), fs)
        }
    }
    #endif

    func testImagesOnOneBackingDriveCannotSatisfyASecondCopy() throws {
        let f = try Fixture(sourceFS: "APFS")
        defer { f.cleanup() }
        let original = try LocalTransferResource(url: f.scratch)
        func assertSameHost() throws {
            let pair = [f.sourceFolder, f.destinationFolder]
            let assessment = BackupIndependencePolicy.assess(destinations: pair)
            XCTAssertEqual(assessment.resolvedIdentityCopyCount, 1)
            XCTAssertEqual(assessment.independentCopyCount, 1)
            XCTAssertEqual(assessment.warnings.count, 1)
            let withHost = BackupIndependencePolicy.assess(destinations: pair + [f.scratch])
            XCTAssertEqual(withHost.resolvedIdentityCopyCount, 1)
            XCTAssertEqual(withHost.unresolvedDestinationCount, 0)
            XCTAssertThrowsError(try RecoveryStorage.prove(original: original, donor: pair[0], target: pair[1])) {
                guard case BackupRecoveryError.storage = $0 else { return XCTFail("Expected a storage refusal") }
            }
        }
        try assertSameHost()
        try f.remountAll()
        try assertSameHost()
    }

    func testRetryAfterRemountOnEveryFilesystem() throws {
        for fs in Self.sourceFilesystems { try retryAfterRemount(fs) }
    }

    private func retryAfterRemount(_ fs: String) throws {
        let f = try Fixture(sourceFS: fs)
        defer { f.cleanup() }
        let id = try f.enqueue()
        let stored = try XCTUnwrap(f.journal.records.first)
        XCTAssertNotNil(stored.source.fileID, fs)
        XCTAssertNotNil(stored.destinations[0].fileID, fs)
        try f.remountAll()
        try f.assertRemountShiftedDeviceNumbers(of: stored, fs)
        let access = try f.journal.prepareToRun(id: id)
        defer { access.release() }
        XCTAssertNoThrow(try f.journal.markRunning(id: id, sourceURL: access.sourceURL, destinationURLs: access.destinationURLs), fs)
        XCTAssertEqual(f.journal.records.first?.state, .running, fs)
    }

    func testReauthorizeAfterRemountOnEveryFilesystem() throws {
        for fs in Self.sourceFilesystems { try reauthorizeAfterRemount(fs) }
    }

    private func reauthorizeAfterRemount(_ fs: String) throws {
        let f = try Fixture(sourceFS: fs)
        defer { f.cleanup() }
        let id = try f.enqueue()
        let stored = try XCTUnwrap(f.journal.records.first)
        try f.remountAll()
        try f.assertRemountShiftedDeviceNumbers(of: stored, fs)
        XCTAssertNoThrow(try f.journal.reauthorize(id: id, resourceIndex: 0, newURL: f.sourceFolder), fs)
        XCTAssertNoThrow(try f.journal.reauthorize(id: id, resourceIndex: 1, newURL: f.destinationFolder), fs)
        if fs != "UDF" {   // read-only: no sibling folder can be made
            let other = f.sourceFolder.deletingLastPathComponent().appendingPathComponent("B001OTHER", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            XCTAssertThrowsError(try f.journal.reauthorize(id: id, resourceIndex: 0, newURL: other), fs) { error in
                guard case LocalTransferJournalError.identityMismatch = error else { return XCTFail("\(fs): \(error)") }
            }
        }
    }

    func testReadAccessAfterRemount() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        try f.enqueue()
        try f.remountAll()
        let access = try f.journal.records[0].destinations[0].beginReadAccess()
        defer { access.release() }
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: access.url.path))
    }

    func testRetryAfterRemountAtADifferentMountPoint() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        try f.remountAll(sourceMountPoint: f.scratch.appendingPathComponent("mount-b", isDirectory: true))
        let access = try f.journal.prepareToRun(id: id)
        defer { access.release() }
        XCTAssertTrue(access.sourceURL.path.contains("mount-b"))
        XCTAssertNoThrow(try f.journal.markRunning(id: id, sourceURL: access.sourceURL, destinationURLs: access.destinationURLs))
    }

    // MARK: Task 4: record-vs-record after remount

    func testSameCardRecheckAfterRemountIsStillExempt() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        try f.enqueue()                       // A, queued, same output root
        try f.remountAll()
        let b = try f.enqueue()               // B: same card after remount, resourceIDs differ
        XCTAssertNotEqual(f.journal.records[0].source.resourceID, f.journal.records[1].source.resourceID, "precondition")
        XCTAssertNoThrow(try f.journal.markRunning(id: b), "rechecking the same card is exempt from the overlap check")
    }

    func testMixedGenerationPairIsNotTheSameCard() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let a = try f.enqueue()
        let b = try f.enqueue()
        try f.stripFileID(recordID: b)        // B is a 0.2.11-shape record for the same card
        let reloaded = f.reloadJournal()
        XCTAssertNil(reloaded.records.first { $0.id == b }?.source.fileID, "precondition")
        XCTAssertNotNil(reloaded.records.first { $0.id == a }?.source.fileID, "precondition")
        XCTAssertThrowsError(try reloaded.markRunning(id: b), "a mixed old/new pair never earns the same-card exemption") { error in
            guard case FileOperationError.unsafeOperation = error else { return XCTFail("expected the output-overlap refusal, got \(error)") }
        }
    }

    func testRetryLineageSurvivesRemountOnlyForMatchingGenerations() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        let ancestor = UUID()
        try f.editRecord(recordID: id) { $0["retryOf"] = ancestor.uuidString }
        try f.remountAll()
        do {
            let journal = f.reloadJournal()
            try journal.replaceQueued(id: id, sourceURL: f.sourceFolder, destinationURLs: [f.destinationFolder],
                                      verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                                      reportSettings: ReportPrefs(), generateASCMHL: true)
            XCTAssertEqual(journal.records[0].retryOf, ancestor, "new/new across a remount keeps the lineage")
        }
        try f.editRecord(recordID: id) { $0["retryOf"] = ancestor.uuidString; ($0["source"] as? NSMutableDictionary)?.removeObject(forKey: "fileID") }
        do {
            let journal = f.reloadJournal()
            XCTAssertNil(journal.records[0].source.fileID, "precondition")
            try journal.replaceQueued(id: id, sourceURL: f.sourceFolder, destinationURLs: [f.destinationFolder],
                                      verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                                      reportSettings: ReportPrefs(), generateASCMHL: true)
            XCTAssertNil(journal.records[0].retryOf, "old/new is not the same folder: lineage cleared")
        }
        // The prepared-resource overload follows the same rule.
        try f.editRecord(recordID: id) { $0["retryOf"] = ancestor.uuidString }
        do {
            let journal = f.reloadJournal()
            XCTAssertNotNil(journal.records[0].source.fileID, "precondition: new-shape after the previous replace")
            try journal.replaceQueued(id: id, source: try LocalTransferResource(url: f.sourceFolder),
                                      destinations: [try LocalTransferResource(url: f.destinationFolder)],
                                      verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                                      reportSettings: ReportPrefs(), generateASCMHL: true)
            XCTAssertEqual(journal.records[0].retryOf, ancestor, "prepared overload: new/new keeps the lineage")
        }
        try f.editRecord(recordID: id) { $0["retryOf"] = ancestor.uuidString; ($0["source"] as? NSMutableDictionary)?.removeObject(forKey: "fileID") }
        do {
            let journal = f.reloadJournal()
            try journal.replaceQueued(id: id, source: try LocalTransferResource(url: f.sourceFolder),
                                      destinations: [try LocalTransferResource(url: f.destinationFolder)],
                                      verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                                      reportSettings: ReportPrefs(), generateASCMHL: true)
            XCTAssertNil(journal.records[0].retryOf, "prepared overload: old/new clears the lineage")
        }
    }

    func testStoredFileIDWithNoFreshFileIDIsRefusedByTheJournal() throws {
        // The card folder moves, on its own volume, into a path where the file
        // identifier is not trusted. The fresh read at the new path yields no
        // trusted identifier; the record must be refused and the journal file
        // left byte-identical.
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        let before = try Data(contentsOf: f.journalURL)
        let cloud = f.sourceFolder.deletingLastPathComponent().appendingPathComponent("Library/CloudStorage/Provider", isDirectory: true)
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: true)
        let moved = cloud.appendingPathComponent("A002APFV", isDirectory: true)
        try FileManager.default.moveItem(at: f.sourceFolder, to: moved)
        XCTAssertNil(try LocalTransferResource(url: moved).fileID, "precondition: not trusted there")
        // An exFAT bookmark does not follow a move, so preparation fails at
        // resolution; the identity path below is the one under test.
        XCTAssertThrowsError(try f.journal.prepareToRun(id: id))
        XCTAssertThrowsError(try f.journal.markRunning(id: id, sourceURL: moved, destinationURLs: [f.destinationFolder])) { error in
            guard case LocalTransferJournalError.unavailable = error else { return XCTFail("\(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: f.journalURL), before, "a refusal never writes the journal")
    }

    func testSnapshotMismatchOnFileIDRejectsPrepareToRun() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        let record = f.journal.records[0]
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(record.source), options: .mutableContainers) as? NSMutableDictionary)
        json["fileID"] = (json["fileID"] as! UInt64) + 1
        let tampered = try JSONDecoder().decode(LocalTransferResource.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertThrowsError(try f.journal.prepareToRun(id: id, expectedResources: [tampered] + record.destinations)) { error in
            guard case LocalTransferJournalError.invalidState = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: Task 5: replacements are refused after a remount

    func testRecreatedFolderAtTheSamePathIsRefusedAfterRemount() throws {
        for fs in ["ExFAT", "FAT32"] { try recreatedFolderIsRefused(fs) }
    }

    private func recreatedFolderIsRefused(_ fs: String) throws {
        let f = try Fixture(sourceFS: fs)
        defer { f.cleanup() }
        let id = try f.enqueue()
        let stored = try XCTUnwrap(f.journal.records.first)
        let before = try Data(contentsOf: f.journalURL)
        try f.remountAll()
        try f.recreateSourceFolder()   // same path, same name, born later
        try f.remountAll()
        let impostor = try LocalTransferResource(url: f.sourceFolder)
        XCTAssertNotNil(impostor.fileID, fs)
        XCTAssertNotEqual(impostor.creationDate, stored.source.creationDate, "\(fs): precondition, born later")
        if fs == "FAT32" {
            // FAT reuses the directory slot, so only the birth time tells them apart.
            XCTAssertEqual(impostor.fileID, stored.source.fileID, "\(fs): precondition, identifier reused")
        }
        XCTAssertThrowsError(try f.journal.markRunning(id: id, sourceURL: f.sourceFolder, destinationURLs: [f.destinationFolder]), fs) { error in
            guard case LocalTransferJournalError.unavailable = error else { return XCTFail("\(fs): \(error)") }
        }
        XCTAssertThrowsError(try f.journal.prepareToRun(id: id), fs) { error in
            guard case LocalTransferJournalError.unavailable = error else { return XCTFail("\(fs): \(error)") }
        }
        XCTAssertThrowsError(try f.journal.reauthorize(id: id, resourceIndex: 0, newURL: f.sourceFolder), fs) { error in
            guard case LocalTransferJournalError.identityMismatch = error else { return XCTFail("\(fs): \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: f.journalURL), before, "\(fs): a refusal never writes the journal")
        XCTAssertEqual(f.journal.records.first?.state, .queued, fs)
    }

    func testDifferentImageWithTheSameVolumeNameIsRefusedAfterRemount() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        try f.swapSourceImage()        // another exFAT image, same volume name, same folder, same mount point
        XCTAssertThrowsError(try f.journal.prepareToRun(id: id)) { error in
            guard case LocalTransferJournalError.unavailable = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try f.journal.reauthorize(id: id, resourceIndex: 0, newURL: f.sourceFolder)) { error in
            guard case LocalTransferJournalError.identityMismatch = error else { return XCTFail("\(error)") }
        }
    }

    func testDifferentFolderOnTheSameVolumeIsRefusedOnReauthorize() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        try f.remountAll()
        let other = f.sourceFolder.deletingLastPathComponent().appendingPathComponent("B001OTHER", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        XCTAssertThrowsError(try f.journal.reauthorize(id: id, resourceIndex: 0, newURL: other)) { error in
            guard case LocalTransferJournalError.identityMismatch = error else { return XCTFail("\(error)") }
        }
        XCTAssertNoThrow(try f.journal.reauthorize(id: id, resourceIndex: 0, newURL: f.sourceFolder))
        XCTAssertNoThrow(try f.journal.reauthorize(id: id, resourceIndex: 1, newURL: f.destinationFolder))
    }

    func testSameFileIDOnAnotherVolumeIsRefused() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let twin = try DiskImage(scratch: f.scratch, name: "twin", fs: "ExFAT", volname: "A002APFV", size: "16m")
        try twin.attach()
        defer { try? twin.detach() }
        let twinFolder = twin.mount.appendingPathComponent("A002APFV", isDirectory: true)
        try FileManager.default.createDirectory(at: twinFolder, withIntermediateDirectories: true)
        let original = try LocalTransferResource(url: f.sourceFolder)
        let impostor = try LocalTransferResource(url: twinFolder)
        XCTAssertNotNil(original.fileID, "precondition")
        XCTAssertEqual(original.fileID, impostor.fileID, "precondition: synthesized IDs collide across identically laid-out volumes")
        XCTAssertNotEqual(original.volumeID, impostor.volumeID)
        XCTAssertThrowsError(try original.validateIdentity(at: twinFolder)) { error in
            guard case LocalTransferJournalError.unavailable = error else { return XCTFail("\(error)") }
        }
    }

    // MARK: Task 6: records written before fileID existed

    func testLegacyRecordValidatesInSameMountAndIsRefusedAfterRemount() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        try f.stripFileID(recordID: id)
        let journal = f.reloadJournal()
        XCTAssertNil(journal.records[0].source.fileID, "precondition: 0.2.11 shape")
        do {
            let access = try journal.prepareToRun(id: id)
            access.release()
        }
        try f.remountAll()
        XCTAssertThrowsError(try journal.prepareToRun(id: id), "exactly as today") { error in
            guard case LocalTransferJournalError.unavailable = error else { return XCTFail("\(error)") }
        }
        XCTAssertThrowsError(try journal.reauthorize(id: id, resourceIndex: 0, newURL: f.sourceFolder)) { error in
            guard case LocalTransferJournalError.identityMismatch = error else { return XCTFail("\(error)") }
        }
    }

    func testLegacyRecordGainsFileIDThroughSameMountReauthorize() throws {
        let f = try Fixture(sourceFS: "ExFAT")
        defer { f.cleanup() }
        let id = try f.enqueue()
        try f.stripFileID(recordID: id)
        let journal = f.reloadJournal()
        XCTAssertNil(journal.records[0].source.fileID, "precondition")
        XCTAssertNoThrow(try journal.reauthorize(id: id, resourceIndex: 0, newURL: f.sourceFolder))
        XCTAssertNoThrow(try journal.reauthorize(id: id, resourceIndex: 1, newURL: f.destinationFolder))
        XCTAssertNotNil(journal.records[0].source.fileID, "the upgrade path")
        XCTAssertNotNil(journal.records[0].destinations[0].fileID)
        try f.remountAll()
        let access: LocalTransferAccess
        do {
            access = try journal.prepareToRun(id: id)
        } catch {
            // Preserve the original refusal. Only then inspect the two
            // disposable images without retrying or replacing either token.
            let record = journal.records[0]
            let source = f.identityDiagnostic(record.source, expected: f.sourceFolder)
            let backup = f.identityDiagnostic(record.destinations[0], expected: f.destinationFolder)
            XCTFail("Legacy remount refused (\(error)). Source [\(source)]. Backup [\(backup)].")
            return
        }
        defer { access.release() }
        XCTAssertNoThrow(try journal.markRunning(id: id, sourceURL: access.sourceURL, destinationURLs: access.destinationURLs))
    }
}

/// Disposable disk images for one test. Images are created and attached with
/// hdiutil; cleanup detaches whatever is still mounted and removes scratch.
final class Fixture {
    let scratch: URL
    /// Reopen with `reloadJournal()` to observe file edits; the old instance
    /// must be released first because it holds the journal's file lock.
    private(set) var journal: TransferJournal!
    private var source: DiskImage
    private let destination: DiskImage
    private let shifter: DiskImage
    private(set) var sourceFolder: URL
    private(set) var destinationFolder: URL
    let sourceFS: String

    init(sourceFS: String, backupSize: String = "16m") throws {
        self.sourceFS = sourceFS
        scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("remount-\(sourceFS.lowercased())-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        source = try DiskImage(scratch: scratch, name: "card", fs: sourceFS, volname: "A002APFV", size: sourceFS == "FAT32" ? "64m" : "16m")
        destination = try DiskImage(scratch: scratch, name: "backup", fs: "ExFAT", volname: "BACKUP", size: backupSize)
        shifter = try DiskImage(scratch: scratch, name: "shifter", fs: "APFS", volname: "SHIFTER", size: "16m")
        try source.attach(); try destination.attach()
        // UDF mounts read-only, so its volume root stands in for the card folder.
        sourceFolder = sourceFS == "UDF" ? source.mount : source.mount.appendingPathComponent("A002APFV", isDirectory: true)
        if sourceFS != "UDF" {
            try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
            try Data("clip".utf8).write(to: sourceFolder.appendingPathComponent("A002C001.mxf"))
        }
        destinationFolder = destination.mount.appendingPathComponent("Day 1", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationFolder, withIntermediateDirectories: true)
        journal = TransferJournal(fileURL: scratch.appendingPathComponent("journal.json"))
    }

    @discardableResult
    func enqueue() throws -> UUID {
        try journal.enqueue(source: try LocalTransferResource(url: sourceFolder),
                            destinations: [try LocalTransferResource(url: destinationFolder)],
                            verificationMode: .standard, cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
    }

    /// Detach source and destination, attach the shifter, reattach both.
    func remountAll(sourceMountPoint: URL? = nil) throws {
        try source.detach(); try destination.detach()
        if !shifter.mounted { try shifter.attach() }
        try destination.attach()
        if let sourceMountPoint {
            try FileManager.default.createDirectory(at: sourceMountPoint, withIntermediateDirectories: true)
            try source.attach(at: sourceMountPoint)
            sourceFolder = sourceFS == "UDF" ? sourceMountPoint : sourceMountPoint.appendingPathComponent("A002APFV", isDirectory: true)
        } else {
            try source.attach()
        }
    }

    var journalURL: URL { scratch.appendingPathComponent("journal.json") }

    /// Comparison flags only. Keep paths, identifiers and bookmark bytes
    /// out of diagnostics. This is a second observation after a failure.
    func identityDiagnostic(_ stored: LocalTransferResource, expected: URL) -> String {
        var stale = false
        let resolved = try? URL(resolvingBookmarkData: stored.bookmark, options: [.withSecurityScope, .withoutUI],
                                relativeTo: nil, bookmarkDataIsStale: &stale)
        let samePath = resolved.map { PathContainment.isSamePath($0.path, expected.path) } ?? false
        var flags = ["resolved=\(resolved != nil)", "stale=\(stale)", "expectedPath=\(samePath)"]
        if let fresh = try? LocalTransferResource(url: expected) {
            flags += ["sameVolume=\(fresh.volumeID == stored.volumeID)",
                      "sameFileID=\(fresh.fileID == stored.fileID)",
                      "sameCreationDate=\(fresh.creationDate == stored.creationDate)",
                      "readable=\(FileManager.default.isReadableFile(atPath: expected.path))"]
        } else {
            flags.append("freshIdentityUnavailable")
        }
        return flags.joined(separator: ", ")
    }

    /// Precondition for every remount test: both device-bearing identifiers
    /// changed and both device-free identifiers did not.
    func assertRemountShiftedDeviceNumbers(of stored: LocalTransferRecord, _ fs: String,
                                           file: StaticString = #filePath, line: UInt = #line) throws {
        let freshSource = try LocalTransferResource(url: sourceFolder)
        let freshDestination = try LocalTransferResource(url: destinationFolder)
        XCTAssertNotEqual(freshSource.resourceID, stored.source.resourceID, "\(fs): source device number must shift", file: file, line: line)
        XCTAssertNotEqual(freshDestination.resourceID, stored.destinations[0].resourceID, "\(fs): destination device number must shift", file: file, line: line)
        XCTAssertNotNil(freshSource.fileID, fs, file: file, line: line)
        XCTAssertEqual(freshSource.fileID, stored.source.fileID, fs, file: file, line: line)
        XCTAssertEqual(freshDestination.fileID, stored.destinations[0].fileID, fs, file: file, line: line)
    }

    @discardableResult
    func reloadJournal() -> TransferJournal {
        journal = nil
        journal = TransferJournal(fileURL: journalURL)
        return journal
    }

    /// Rewrites one record in the journal file; reload a journal to observe it.
    /// The caller's journal instance holds the file lock until it is released.
    func editRecord(recordID: UUID, _ edit: (NSMutableDictionary) -> Void) throws {
        let records = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: journalURL), options: .mutableContainers) as? NSMutableArray)
        for case let record as NSMutableDictionary in records where (record["id"] as? String) == recordID.uuidString { edit(record) }
        try JSONSerialization.data(withJSONObject: records).write(to: journalURL)
    }

    func stripFileID(recordID: UUID) throws {
        try editRecord(recordID: recordID) { record in
            (record["source"] as? NSMutableDictionary)?.removeObject(forKey: "fileID")
            for case let d as NSMutableDictionary in (record["destinations"] as? NSArray) ?? [] { d.removeObject(forKey: "fileID") }
        }
    }

    /// Delete the card folder and make a new one at the same path, born later.
    func recreateSourceFolder() throws {
        try FileManager.default.removeItem(at: sourceFolder)
        sleep(3)   // FAT stores birth times at 2 s resolution
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try Data("clip".utf8).write(to: sourceFolder.appendingPathComponent("A002C001.mxf"))
    }

    /// Replace the card with a different image of the same name and layout at the same mount point.
    func swapSourceImage() throws {
        try source.detach()
        let replacement = try DiskImage(scratch: scratch, name: "card-replacement", fs: sourceFS, volname: "A002APFV", size: sourceFS == "FAT32" ? "64m" : "16m")
        try replacement.attach(at: source.mount)
        source = replacement
        try FileManager.default.createDirectory(at: sourceFolder, withIntermediateDirectories: true)
        try Data("clip".utf8).write(to: sourceFolder.appendingPathComponent("A002C001.mxf"))
    }

    func detachSource() throws { try source.detach() }
    func attachSource() throws { try source.attach() }

    func cleanup() {
        for image in [source, destination, shifter] { try? image.detach() }
        try? FileManager.default.removeItem(at: scratch)
    }
}

final class DiskImage {
    let image: URL
    let defaultMount: URL
    private(set) var mount: URL
    private(set) var mounted = false
    private let scratch: URL

    init(scratch: URL, name: String, fs: String, volname: String, size: String) throws {
        self.scratch = scratch
        image = scratch.appendingPathComponent("\(name).dmg")
        defaultMount = scratch.appendingPathComponent("\(name)-mount", isDirectory: true)
        mount = defaultMount
        try FileManager.default.createDirectory(at: defaultMount, withIntermediateDirectories: true)
        try Self.run(scratch: scratch, ["create", "-quiet", "-size", size, "-fs", fs, "-volname", volname, "-o", image.path])
    }

    func attach(at point: URL? = nil) throws {
        mount = point ?? defaultMount
        try Self.run(scratch: scratch, ["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path])
        mounted = true
    }

    func detach() throws {
        guard mounted else { return }
        try Self.run(scratch: scratch, ["detach", mount.path])
        mounted = false
    }

    static func run(scratch: URL, _ arguments: [String]) throws {
        let log = scratch.appendingPathComponent("hdiutil-\(UUID().uuidString).txt")
        guard FileManager.default.createFile(atPath: log.path, contents: nil) else {
            throw NSError(domain: "DiskImage", code: 1, userInfo: [NSLocalizedDescriptionKey: "Could not create diagnostic log"])
        }
        let handle = try FileHandle(forWritingTo: log)
        defer { try? handle.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = (try? String(contentsOf: log, encoding: .utf8)) ?? "No output"
            throw NSError(domain: "DiskImage.hdiutil", code: Int(process.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "hdiutil \(arguments.first ?? "") failed: \(detail)"])
        }
    }
}
#endif
