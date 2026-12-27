import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch_iPad

struct IOSFileAccessTests {
    /// Even a byte-for-byte match to an empty recording is only a match
    /// against one backup. It must never erase the original warning.
    @Test func importedEmptyRecordingMatchesWithoutClearingTheCard() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("A001", isDirectory: true)
        let drive = root.appendingPathComponent("Shuttle", isDirectory: true)
        let journal = root.appendingPathComponent("History.json")
        let output = drive.appendingPathComponent("A001/clip.wav")
        for folder in [source, output.deletingLastPathComponent()] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data().write(to: output)
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: source),
            destinations: [try LocalTransferResource(url: drive)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        record.endedAt = Date()
        record.state = .issues
        record.plannedFileCounts = [1]
        record.results = [ResultRow(path: source.appendingPathComponent("clip.wav").path,
            status: ResultOutcome.verified.statusText, size: 0,
            checksum: "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
            destination: "Shuttle", destinationPath: output.path)]
        let warning = "1 empty recording on the source. Keep the card and check clip.wav."
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        json["sourceMediaConcern"] = warning
        record = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: json))
        try PortableBackup.publish(record: record, index: 0)
        try FileManager.default.removeItem(at: source)
        let result = try ImportedBackup.scan(drive, journal: journal)
        #expect(result.added == 1 && result.rejected == 0)
        let item = try #require(ImportedBackup.load(journal: journal).items.first)
        #expect(item.hadIssues)
        let plan = try item.plan()
        try plan.check()
        let message = BackupInspectionPresentation.checked(plan, imported: item)
        #expect(message.contains("1 recorded file") && message.contains("imported receipt"))
        #expect(message.contains("Shuttle") && message.contains(String(item.id.prefix(10))))
        #expect(message.contains("original card wasn’t checked"))
        #expect(TransferLibraryPresentation.safetyState(for: record, in: [record]) == .needsAttention)
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        try Data([1]).write(to: output)
        #expect(throws: (any Error).self) { try plan.check() }
    }

    /// Exercise the same Files adapter used by local Copy & Verify on
    /// iPhone and iPad. Force marker publication to model Files' lifs mount.
    /// These are disposable app-container files, not a USB or permission test.
    @Test(.serialized, arguments: [false, true])
    func twoBackupsKeepTheCompletedCopyWhenOneDisconnects(pipelined: Bool) async throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("MobileCopy-\(UUID())")
        try fm.createDirectory(at: base, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: base) }
        let source = base.appendingPathComponent("A016")
        let backups = ["First", "Second"].map { base.appendingPathComponent($0) }
        let access = IOSFileSystemService.shared
        for folder in backups + [source] { try access.createDirectory(at: folder) }
        let clip = source.appendingPathComponent("DCIM/100CAM/A016C001.mxf")
        try access.createDirectory(at: clip.deletingLastPathComponent())
        let blockSize = 4 * 1024 * 1024
        let bytes = Data(repeating: 0x6A, count: blockSize) + Data([0x02, 0x1D])
        try bytes.write(to: clip, options: .withoutOverwriting)
        let settings = CameraLabelSettings()
        let pipeline = TransferPipeline(fileSystem: access, checksum: ChecksumEngine.shared,
            pipelinedVerification: pipelined, fanOutHooks: .init(beforeWrite: { index, _, chunk in
                if index == 1 && chunk == 1 { throw POSIXError(.ENOTCONN) }
            }, forceDirectFinalPublication: { _ in true }))
        let op = try await pipeline.performFileOperation(sourceURL: source, destinationURLs: backups,
            verificationMode: .standard, settings: settings, progressCallback: { _ in }, onFileResult: nil)
        #expect(op.results.count == 2)
        #expect(op.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == 1)
        #expect(op.results.filter { !$0.success }.count == 1)
        let outputs = backups.map {
            SafetyValidator.resolvedDestinationRoot(source: source, destination: $0, settings: settings)
                .appendingPathComponent("DCIM/100CAM/A016C001.mxf")
        }
        for (index, backup) in backups.enumerated() {
            let root = SafetyValidator.resolvedDestinationRoot(source: source, destination: backup, settings: settings)
            let files = try await access.getFileList(from: root)
            let markers = files.filter { $0.lastPathComponent.hasPrefix("BITMATCH_TRANSFER_STATUS_") }
            #expect(markers.count == 1)
            let marker = try #require(markers.first)
            let records = try String(contentsOf: marker, encoding: .utf8).split(separator: "\n")
            let expected = index == 0 ? "Record: 1 filesVerified " : "Record: 0 incomplete "
            #expect(records.last?.hasPrefix(expected) == true)
        }
        #expect(try Data(contentsOf: outputs[0]) == bytes)
        // The half copy leaves the clip's name free for a retry, with its bytes kept.
        #expect(!fm.fileExists(atPath: outputs[1].path))
        let asides = try fm.contentsOfDirectory(at: outputs[1].deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasSuffix(".bitmatch-failed") }
        #expect(asides.count == 1)
        let aside = try #require(asides.first)
        #expect(aside.lastPathComponent.hasPrefix("A016C001.mxf."))
        #expect(try Data(contentsOf: aside) == bytes.prefix(blockSize))
        let fresh = base.appendingPathComponent("Reconnected")
        try access.createDirectory(at: fresh)
        // The same backup again, and another one.
        for target in [backups[1], fresh] {
            let retry = try await TransferPipeline(fileSystem: access, checksum: ChecksumEngine.shared,
                pipelinedVerification: pipelined, fanOutHooks: .init(forceDirectFinalPublication: { _ in true }))
                .performFileOperation(sourceURL: source, destinationURLs: [target], verificationMode: .standard,
                                      settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(retry.results.count == 1)
            #expect(retry.results.first?.success == true)
            #expect(retry.results.first?.verificationResult?.isValid == true)
            let newRoot = SafetyValidator.resolvedDestinationRoot(source: source, destination: target, settings: settings)
            #expect(try Data(contentsOf: newRoot.appendingPathComponent("DCIM/100CAM/A016C001.mxf")) == bytes)
        }
        #expect(try Data(contentsOf: aside) == bytes.prefix(blockSize))
        #expect(try Data(contentsOf: clip) == bytes)
    }

    @Test func compareReadsFilesAccessibleThroughTheirParent() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let left = base.appendingPathComponent("card")
        let right = base.appendingPathComponent("backup")
        for folder in [left, right] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("sample".utf8).write(to: folder.appendingPathComponent("clip"))
        }
        let access = IOSFileSystemService.shared
        #expect(await access.validateFileAccess(url: left))
        #expect(try await access.getFileList(from: left).count == 1)
        #expect(try await access.getUnsupportedEntries(from: left).isEmpty)
        #expect(try access.getFileSize(for: left.appendingPathComponent("clip")) == 6)
        let comparer = FolderComparer(fileAccess: access, checksum: ChecksumEngine.shared)
        let match = try await comparer.compare(left: left, right: right, verificationMode: .standard) { _ in }
        #expect(match.isClean && match.commonCount == 1)
        try Data("change".utf8).write(to: right.appendingPathComponent("clip"))
        let mismatch = try await comparer.compare(left: left, right: right, verificationMode: .standard) { _ in }
        #expect(mismatch.mismatchedPaths == ["clip"])
        #expect(throws: (any Error).self) { try access.getFileSize(for: left.appendingPathComponent("missing")) }
    }
}
