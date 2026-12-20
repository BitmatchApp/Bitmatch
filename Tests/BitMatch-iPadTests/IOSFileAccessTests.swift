import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch_iPad

struct IOSFileAccessTests {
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
            #expect(try access.getFileSize(for: outputs[index]) == Int64(index == 0 ? bytes.count : blockSize))
        }
        #expect(try Data(contentsOf: outputs[0]) == bytes)
        #expect(try Data(contentsOf: outputs[1]) == bytes.prefix(blockSize))
        let fresh = base.appendingPathComponent("Reconnected")
        try access.createDirectory(at: fresh)
        let retry = try await TransferPipeline(fileSystem: access, checksum: ChecksumEngine.shared,
            pipelinedVerification: pipelined, fanOutHooks: .init(forceDirectFinalPublication: { _ in true }))
            .performFileOperation(sourceURL: source, destinationURLs: [fresh], verificationMode: .standard,
                                  settings: settings, progressCallback: { _ in }, onFileResult: nil)
        #expect(retry.results.count == 1)
        #expect(retry.results.first?.success == true)
        #expect(retry.results.first?.verificationResult?.isValid == true)
        let newRoot = SafetyValidator.resolvedDestinationRoot(source: source, destination: fresh, settings: settings)
        #expect(try Data(contentsOf: newRoot.appendingPathComponent("DCIM/100CAM/A016C001.mxf")) == bytes)
        #expect(try Data(contentsOf: outputs[1]) == bytes.prefix(blockSize))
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
