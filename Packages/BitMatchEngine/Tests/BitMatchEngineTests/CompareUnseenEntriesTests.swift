import Darwin
import Foundation
import XCTest
@testable import BitMatchEngine

/// A comparison may only call two folders a match over files it actually
/// compared. Entries it cannot read (links, pipes) must be named, and two
/// folders with no file to compare are not a match.
final class CompareUnseenEntriesTests: XCTestCase {
    private func makeFolders() throws -> (root: URL, left: URL, right: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("compare-unseen-" + UUID().uuidString)
        let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
        return (root, left, right)
    }

    private func compare(_ left: URL, _ right: URL) async throws -> CompareStats {
        try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .compare(left: left, right: right, verificationMode: .standard, progress: { _ in })
    }

    func testTwoEmptyFoldersCompareNothing() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        let stats = try await compare(folders.left, folders.right)
        XCTAssertTrue(stats.comparedNothing)
        XCTAssertEqual(stats.commonCount, 0)
    }

    func testMatchingFilesAreNotComparedNothing() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        try Data("clip".utf8).write(to: folders.left.appendingPathComponent("clip.mov"))
        try Data("clip".utf8).write(to: folders.right.appendingPathComponent("clip.mov"))
        let stats = try await compare(folders.left, folders.right)
        XCTAssertTrue(stats.isClean)
        XCTAssertFalse(stats.comparedNothing)
        XCTAssertEqual(stats.notComparedPaths, [])
    }

    func testSymlinkOnOneSideIsNamedAndNotClean() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        try Data("clip".utf8).write(to: folders.left.appendingPathComponent("clip.mov"))
        try Data("clip".utf8).write(to: folders.right.appendingPathComponent("clip.mov"))
        try FileManager.default.createSymbolicLink(
            at: folders.left.appendingPathComponent("link.mov"),
            withDestinationURL: folders.left.appendingPathComponent("clip.mov"))
        let stats = try await compare(folders.left, folders.right)
        XCTAssertEqual(stats.notComparedPaths, ["link.mov"])
        XCTAssertFalse(stats.isClean)
    }

    func testPipeOnTheBackupSideIsNamedAndNeverOpened() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        try Data("clip".utf8).write(to: folders.left.appendingPathComponent("clip.mov"))
        try Data("clip".utf8).write(to: folders.right.appendingPathComponent("clip.mov"))
        XCTAssertEqual(mkfifo(folders.right.appendingPathComponent("pipe").path, 0o600), 0)
        let stats = try await compare(folders.left, folders.right)
        XCTAssertEqual(stats.notComparedPaths, ["pipe"])
        XCTAssertFalse(stats.isClean)
    }

    func testSameSymlinkOnBothSidesIsStillNotAMatch() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        for side in [folders.left, folders.right] {
            try Data("clip".utf8).write(to: side.appendingPathComponent("clip.mov"))
            try FileManager.default.createSymbolicLink(
                at: side.appendingPathComponent("link.mov"), withDestinationURL: side.appendingPathComponent("clip.mov"))
        }
        let stats = try await compare(folders.left, folders.right)
        XCTAssertEqual(stats.notComparedPaths, ["link.mov"])
        XCTAssertFalse(stats.isClean)
    }
}
