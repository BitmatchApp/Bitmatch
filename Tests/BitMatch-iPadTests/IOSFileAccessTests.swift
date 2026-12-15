import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch_iPad

struct IOSFileAccessTests {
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
