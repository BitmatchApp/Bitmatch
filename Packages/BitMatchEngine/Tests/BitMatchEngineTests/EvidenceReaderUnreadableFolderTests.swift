import Foundation
import Testing
@testable import BitMatchEngine

/// A report scan says when it could not open part of what it was given.
@Suite struct EvidenceReaderUnreadableFolderTests {
    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("EvidenceReaderUnreadable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func aMissingRootIsUnreadableNotEmpty() async throws {
        let root = try makeFolder()
        try FileManager.default.removeItem(at: root)
        let scan = await EvidenceReader.scanReports(at: root)
        #expect(scan.reports.isEmpty)
        #expect(scan.skipped.map(\.isFolder) == [true])
    }

    @Test func aReadableEmptyFolderReportsNoProblem() async throws {
        let root = try makeFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(await EvidenceReader.scanReports(at: root).skipped.isEmpty)
    }

    @Test(arguments: [("Backup", true), ("System Volume Information", false)])
    func onlyAnOrdinaryClosedFolderIsReported(name: String, reported: Bool) async throws {
        let root = try makeFolder()
        let closed = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: closed, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: closed.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: closed.path)
            try? FileManager.default.removeItem(at: root)
        }
        try #require(!FileManager.default.isReadableFile(atPath: closed.path), "running as a user that can read mode 000 folders")
        let scan = await EvidenceReader.scanReports(at: root)
        #expect(scan.skipped.map(\.displayName) == (reported ? [name] : []))
        #expect(scan.skipped.allSatisfy { $0.isFolder })
    }

    @Test func systemFoldersAreRecognisedOnlyWhereTheyBelong() {
        #expect(EvidenceReader.isSystemPath(".Trashes/501"))
        #expect(EvidenceReader.isSystemPath("$RECYCLE.BIN"))
        #expect(!EvidenceReader.isSystemPath("Backup/lost+found"))
        #expect(!EvidenceReader.isSystemPath("Backup/Reports"))
    }
}
