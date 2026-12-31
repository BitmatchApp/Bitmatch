import Foundation
import Testing
@testable import BitMatchEngine

@Suite struct RemoteFolderReaderTests {
    private func withRoot(_ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RemoteFolderReaderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try body(root)
    }

    private func makeFolder(_ path: String, in root: URL) throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent(path, isDirectory: true),
                                                withIntermediateDirectories: true)
    }

    private func failure(_ body: () throws -> Void) -> RemoteFolderReader.Failure? {
        do { try body(); return nil } catch { return error as? RemoteFolderReader.Failure }
    }

    @Test func listsVisibleFoldersInFinderOrder() throws {
        try withRoot { root in
            for name in ["A10", "A2", ".hidden", "Audio"] { try makeFolder(name, in: root) }
            try Data("x".utf8).write(to: root.appendingPathComponent("clip.mov"))
            try Data("x".utf8).write(to: root.appendingPathComponent(".DS_Store"))
            let listing = try RemoteFolderReader.list(root: root, components: [])
            #expect(listing.folders == ["A2", "A10", "Audio"])
            #expect(listing.fileCount == 1)
        }
    }

    /// Fails if a name is normalised or re-encoded on the way out.
    @Test func keepsUnusualNames() throws {
        try withRoot { root in
            let names = ["🎬 Day 1", "Cafe\u{301}", "a:b", " spaced "]
            for name in names { try makeFolder(name + "/inside", in: root) }
            let listed = try RemoteFolderReader.list(root: root, components: []).folders
            #expect(listed.count == names.count)
            for name in listed {
                #expect(try RemoteFolderReader.list(root: root, components: [name]).folders == ["inside"])
            }
        }
    }

    /// Plant: drop `O_NOFOLLOW` from either open.
    @Test func refusesASymbolicLinkInsideTheRoot() throws {
        try withRoot { root in
            try makeFolder("real/deep", in: root)
            let link = root.appendingPathComponent("link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root.appendingPathComponent("real"))
            #expect(try RemoteFolderReader.list(root: root, components: []).folders == ["real"])
            #expect(failure { _ = try RemoteFolderReader.list(root: root, components: ["link"]) } == .notAFolder)
            #expect(failure { try RemoteFolderReader.validate(root: root, components: ["link", "deep"]) } == .notAFolder)
            #expect(failure { try RemoteFolderReader.validate(root: link, components: []) } == .notAFolder)
        }
    }

    @Test func refusesDotDotAndSlashComponents() throws {
        try withRoot { root in
            try makeFolder("a/b", in: root)
            for bad in ["..", ".", "", "a/b", "a\0b"] {
                #expect(failure { try RemoteFolderReader.validate(root: root, components: [bad]) } == .notAFolder)
            }
        }
    }

    @Test func reportsAMissingFolderAndAFile() throws {
        try withRoot { root in
            try Data().write(to: root.appendingPathComponent("file"))
            #expect(failure { try RemoteFolderReader.validate(root: root, components: ["gone"]) } == .unavailable)
            #expect(failure { try RemoteFolderReader.validate(root: root, components: ["file"]) } == .notAFolder)
        }
    }

    @Test func reportsAFolderItMayNotRead() throws {
        try withRoot { root in
            try makeFolder("locked", in: root)
            let locked = root.appendingPathComponent("locked").path
            #expect(chmod(locked, 0) == 0)
            defer { chmod(locked, 0o755) }
            #expect(failure { try RemoteFolderReader.validate(root: root, components: ["locked"]) } == .notPermitted)
        }
    }

    @Test func stopsWhenTheCallerIsGone() throws {
        try withRoot { root in
            try makeFolder("a", in: root)
            #expect(throws: CancellationError.self) {
                try RemoteFolderReader.list(root: root, components: []) { throw CancellationError() }
            }
        }
    }
}
