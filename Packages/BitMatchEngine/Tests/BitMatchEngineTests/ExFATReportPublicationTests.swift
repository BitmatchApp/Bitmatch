#if os(macOS)
import Foundation
import Darwin
import XCTest
@testable import BitMatchEngine

/// Run against a disposable, already mounted exFAT volume, not a user drive.
final class ExFATReportPublicationTests: XCTestCase {
    private func makeFixture(environmentKey: String = "BITMATCH_TEST_EXFAT_REPORT_ROOT") throws -> URL {
        guard let path = ProcessInfo.processInfo.environment[environmentKey] else {
            throw XCTSkip("Set \(environmentKey) to a disposable exFAT mount")
        }
        let mount = URL(fileURLWithPath: path, isDirectory: true)
        var fs = statfs()
        guard statfs(mount.path, &fs) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let type = withUnsafeBytes(of: fs.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard type == "exfat" else { throw XCTSkip("Expected exFAT, got " + type) }
        let root = mount.appendingPathComponent("bitmatch-report-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    func testWithdrawalOnExFATPreservesBytesUnderHiddenName() throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let report = root.appendingPathComponent("BitMatch_Report_2026-12-05T20-00-00Z.json")
        let bytes = Data("owned report".utf8)
        try bytes.write(to: report)
        let id = UUID()
        let occupied = root.appendingPathComponent(ReportName.withdrawnName(report: report.lastPathComponent, recordID: id))
        let foreign = Data("existing file".utf8)
        try foreign.write(to: occupied)
        let hidden = try PinnedReportFile(url: report).withdraw(recordID: id)
        XCTAssertNotEqual(hidden, occupied)
        XCTAssertEqual(try Data(contentsOf: occupied), foreign)
        XCTAssertFalse(FileManager.default.fileExists(atPath: report.path))
        XCTAssertEqual(try Data(contentsOf: hidden), bytes)
    }

    private func writeReport(to root: URL, id: UUID, date: Date, replacing: [URL]? = nil,
                             beforePublish: (@Sendable (URL) throws -> Void)? = nil) async throws -> [URL] {
        try await EvidenceWriter.write(kind: .copyAndVerify, destinationURLs: [root],
            pdfData: Data("test PDF".utf8), results: [], finished: date, checksumAlgorithm: nil,
            jobID: id, started: date, duration: 1, sourceURL: nil, fileCount: 0, matchCount: 0,
            totalBytesProcessed: 0, workers: 1, filesPerSecond: 1, prefs: .init(),
            generateFullReport: true, projectCSV: nil, projectJSON: Optional<String>.none,
            safeToErase: replacing == nil, replacing: replacing, recordIntendedPaths: { _ in },
            beforePublish: beforePublish)
    }

    func testReportPublicationAndReplacementOnExFAT() async throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), date = Date()
        let files = try await writeReport(to: root, id: id, date: date)
        XCTAssertEqual(Set(files.map(\.pathExtension)), Set(["csv", "pdf", "json"]))
        let json = try XCTUnwrap(files.last)
        XCTAssertEqual(json.pathExtension, "json")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        XCTAssertEqual(object["safeToErase"] as? Bool, true)

        let replacement = try await writeReport(to: root, id: id, date: date, replacing: files)
        XCTAssertEqual(replacement, files)
        let updated = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        XCTAssertEqual(updated["safeToErase"] as? Bool, false)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Reports").path)
        XCTAssertEqual(Set(names), Set(files.map(\.lastPathComponent)))
    }

    func testJournalWithdrawsPublishedReportsAfterInterruptionOnExFAT() async throws {
        let root = try makeFixture(environmentKey: "BITMATCH_TEST_EXFAT_TRANSFER_ROOT")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: source) }
        let history = source.deletingLastPathComponent().appendingPathComponent("bitmatch-report-history-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: history) }
        let media = Data(repeating: 97, count: 64 * 1024)
        try media.write(to: source.appendingPathComponent("clip.bin"))
        let journal = TransferJournal(fileURL: history.appendingPathComponent("journal.json"), recoverReportsOnInit: false)
        let id = try journal.enqueue(sourceURL: source, destinationURLs: [root], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init(), generateASCMHL: true)
        try journal.markRunning(id: id)
        let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: source, destinationURLs: [root], verificationMode: .standard,
                settings: .init(), progressCallback: { _ in }, onFileResult: nil)
        XCTAssertEqual(operation.results.count, 1)
        XCTAssertTrue(operation.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        let plan = TransferCompletion.ascmhlPlan(results: operation.results, sourceFiles: operation.sourceManifest,
            destinations: [root], source: source, settings: .init())
        XCTAssertTrue(plan.issues.isEmpty)
        let job = try XCTUnwrap(plan.jobs.first)
        _ = try ASCMHLGenerator.generateInitialHistory(destinationURL: job.root, files: job.files,
            startTime: operation.startTime, sourceURL: source, toolVersion: "issue-97-test")
        let files = try await EvidenceWriter.write(kind: .copyAndVerify, destinationURLs: [root],
            pdfData: nil, results: TransferCompletion.rows(from: operation), finished: Date(), checksumAlgorithm: nil,
            jobID: id, started: operation.startTime, duration: 1, sourceURL: source, fileCount: 1, matchCount: 1,
            totalBytesProcessed: Int64(media.count), workers: 1, filesPerSecond: 1, prefs: .init(),
            generateFullReport: true, projectCSV: nil, projectJSON: Optional<String>.none,
            safeToErase: true, recordIntendedPaths: { try journal.recordPendingReportPaths(id: id, paths: $0) },
            recordIntendedFacts: { try journal.recordIntendedReportFacts(id: id, facts: $0) })
        XCTAssertEqual(try Data(contentsOf: job.root.appendingPathComponent("clip.bin")), media)
        let record = try XCTUnwrap(journal.records.first)
        var hidden: [String: String] = [:]
        let outcomes = TransferJournal.withdrawReports(record: record, paths: files.map(\.path)) { path, withdrawn in
            hidden[path] = withdrawn
        }
        for file in files {
            XCTAssertEqual(outcomes[file.path], .withdrawn)
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(hidden[file.path])))
        }
    }

    func testCleanupRemovesNativeAppleDoubleForOwnershipMarker() throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let stage = root.appendingPathComponent(".bitmatch-staging-" + id.uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
        let marker = stage.appendingPathComponent(".bitmatch-owner")
        try Data(id.uuidString.utf8).write(to: marker)
        let attribute = Array("0081;00000001;BitMatchTest;".utf8)
        let set = attribute.withUnsafeBytes {
            setxattr(marker.path, "com.apple.quarantine", $0.baseAddress, $0.count, 0, 0)
        }
        XCTAssertEqual(set, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stage.appendingPathComponent("._.bitmatch-owner").path))
        XCTAssertEqual(try TransferJournal.removeOwnedStagingDirectory(stage, recordID: id, facts: []), .removed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stage.path))
    }

    func testExhaustedVolumeRemovesPartialReportAndStaging() async throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        var filesystem = statfs()
        guard statfs(root.path, &filesystem) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let free = Int(filesystem.f_bavail) * Int(filesystem.f_bsize)
        guard (8 * 1024 * 1024...64 * 1024 * 1024).contains(free) else {
            throw XCTSkip("The disk-full probe requires an 8–64 MiB disposable volume")
        }
        // Staging fits. Staging plus the public copy does not.
        let pdf = Data(repeating: 0x61, count: free * 2 / 3)
        let date = Date()
        do {
            _ = try await EvidenceWriter.write(kind: .copyAndVerify, destinationURLs: [root],
                pdfData: pdf, results: [], finished: date, checksumAlgorithm: nil,
                jobID: UUID(), started: date, duration: 1, sourceURL: nil, fileCount: 0, matchCount: 0,
                totalBytesProcessed: 0, workers: 1, filesPerSecond: 1, prefs: .init(),
                generateFullReport: true, projectCSV: nil, projectJSON: Optional<String>.none,
                safeToErase: true, recordIntendedPaths: { _ in })
            XCTFail("Expected publication to run out of space")
        } catch {
            let failure = error as NSError
            XCTAssertEqual(failure.domain, NSPOSIXErrorDomain)
            XCTAssertEqual(failure.code, Int(ENOSPC))
            let names = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Reports").path)
            XCTAssertEqual(names, [])
        }
    }

    func testReportCollisionRollsBackEarlierFilesOnExFAT() async throws {
        let root = try makeFixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let reports = root.appendingPathComponent("Reports")
        let foreign = Data("existing JSON".utf8)
        do {
            _ = try await writeReport(to: root, id: UUID(), date: Date(), beforePublish: { url in
                if url.pathExtension == "json" { try foreign.write(to: url, options: .withoutOverwriting) }
            })
            XCTFail("Publication must reject the existing JSON")
        } catch {
            let files = try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil)
            XCTAssertEqual(files.count, 1)
            let json = try XCTUnwrap(files.first)
            XCTAssertEqual(json.pathExtension, "json")
            XCTAssertEqual(try Data(contentsOf: json), foreign)
        }
    }
}
#endif
