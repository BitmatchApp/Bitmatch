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

    func testCanonicalFilenameCollisionCannotSilentlyReplaceAnEntry() async throws {
        final class AliasListing: FakeFileAccess, @unchecked Sendable {
            override func getFileList(from folderURL: URL) async throws -> [URL] {
                ["caf\u{e9}.mov", "cafe\u{301}.mov"].map { folderURL.appendingPathComponent($0) }
            }
        }
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        do {
            _ = try await FolderComparer(fileAccess: AliasListing(), checksum: ChecksumEngine.shared)
                .compare(left: folders.left, right: folders.right, verificationMode: .quick) { _ in }
            XCTFail("An ambiguous list cannot be compared.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("same filename")) }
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

    /// Plant: in `compareContents`, rethrow instead of adding to `unreadable`.
    func testAnUnreadableClipIsNamedAndTheOthersAreStillCompared() async throws {
        for mode in [VerificationMode.standard, .paranoid] {
            for lockLeft in [true, false] {
                let folders = try makeFolders()
                defer { try? FileManager.default.removeItem(at: folders.root) }
                for side in [folders.left, folders.right] {
                    for name in ["bad.mov", "changed.mov", "good.mov"] {
                        try Data("clip".utf8).write(to: side.appendingPathComponent(name))
                    }
                }
                try Data("CLIP".utf8).write(to: folders.right.appendingPathComponent("changed.mov"))
                let locked = (lockLeft ? folders.left : folders.right).appendingPathComponent("bad.mov")
                XCTAssertEqual(chmod(locked.path, 0), 0)
                let stats = try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .compare(left: folders.left, right: folders.right, verificationMode: mode, progress: { _ in })
                XCTAssertEqual(stats.unreadablePaths, ["bad.mov"])
                XCTAssertEqual(stats.mismatchedPaths, ["changed.mov"])
                XCTAssertEqual(stats.matchingPaths, ["good.mov"])
                XCTAssertFalse(stats.isClean)
            }
        }
    }

    /// Plant: in `compareContents`, drop the `isReachable` guard.
    func testAPulledDriveEndsTheComparisonAndNamesTheClip() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        for side in [folders.left, folders.right] {
            try Data("clip".utf8).write(to: side.appendingPathComponent("clip.mov"))
        }
        do {
            _ = try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                .compare(left: folders.left, right: folders.right, verificationMode: .standard) { progress in
                    guard progress.filesProcessed == 0 else { return }
                    try? FileManager.default.moveItem(at: folders.right, to: folders.root.appendingPathComponent("gone"))
                }
            XCTFail("A missing folder cannot be compared")
        } catch {
            XCTAssertEqual(error as? SavedChecksumCheck.CheckError, .unreadableMedia("clip.mov"))
        }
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

    /// Mutate the file that really was compared first, independent of Set order.
    private func compareWhileChangingFiles(
        mode: VerificationMode = .standard,
        extraOnRight: String? = nil,
        change: @escaping @Sendable (URL, URL, String) throws -> Void
    ) async throws -> CompareStats {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        for folder in [folders.left, folders.right] {
            for name in ["A.mov", "B.mov"] {
                try Data("good".utf8).write(to: folder.appendingPathComponent(name))
            }
        }
        if let extraOnRight {
            let extra = folders.right.appendingPathComponent(extraOnRight)
            try FileManager.default.createDirectory(at: extra.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("extra".utf8).write(to: extra)
        }
        let comparer = FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
        return try await comparer.compare(left: folders.left, right: folders.right, verificationMode: mode) { progress in
            guard progress.filesProcessed == 1, let file = progress.currentFile else { return }
            do { try change(folders.left, folders.right, file) }
            catch { XCTFail("Mutation failed: \(error)") }
        }
    }

    func testReplacingCheckedClipWithSameSizeDataPreventsAMatch() async throws {
        for side in [0, 1] {
            do {
                _ = try await compareWhileChangingFiles { left, right, file in
                    let checked = (side == 0 ? left : right).appendingPathComponent(file)
                    try Data("oops".utf8).write(to: checked, options: .atomic)
                }
                XCTFail("The comparison missed a replaced clip on side \(side)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("changed during comparison"), "\(error)")
            }
        }
    }

    func testNewEntriesDuringComparePreventAMatch() async throws {
        for mode in [VerificationMode.standard, .quick] {
            do {
                _ = try await compareWhileChangingFiles(mode: mode) { left, right, _ in
                    if mode == .standard {
                        try Data("another clip".utf8).write(to: left.appendingPathComponent("C.mov"))
                    } else {
                        try FileManager.default.createSymbolicLink(
                            at: right.appendingPathComponent("link"), withDestinationURL: right.appendingPathComponent("B.mov"))
                    }
                }
                XCTFail("The comparison missed an added entry in \(mode)")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("changed during comparison"), "\(error)")
            }
        }
    }

    func testNewDestinationFinderMetadataDoesNotInvalidateComparison() async throws {
        let stats = try await compareWhileChangingFiles { _, right, _ in
            try Data().write(to: right.appendingPathComponent(".DS_Store"))
        }
        XCTAssertTrue(stats.isClean)
        XCTAssertEqual(stats.commonCount, 2)
        XCTAssertEqual(stats.matchingPaths.count, 2)
        XCTAssertEqual(stats.matchingPaths, stats.matchingPaths.sorted())
    }

    func testClipAppearingAfterEmptyScanDoesNotFinishAsEmpty() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        let comparer = FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
        do {
            _ = try await comparer.compare(left: folders.left, right: folders.right, verificationMode: .standard) { progress in
                guard progress.overallProgress == 0 else { return }
                do { try Data("clip".utf8).write(to: folders.left.appendingPathComponent("late.mov")) }
                catch { XCTFail("Could not add clip: \(error)") }
            }
            XCTFail("An added clip must invalidate the initial empty scan")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed during comparison"), "\(error)")
        }
    }

    func testSeparateListingProviderStillRechecksSizes() async throws {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        let access = FakeFileAccess(backing: LocalFileAccess())
        let comparer = FolderComparer(fileAccess: access, checksum: ChecksumEngine.shared)
        for folder in [folders.left, folders.right] {
            try Data("ok".utf8).write(to: folder.appendingPathComponent("A.mov"))
        }
        do {
            _ = try await comparer.compare(left: folders.left, right: folders.right, verificationMode: .quick) { progress in
                guard progress.overallProgress == 0 else { return }
                do { try Data("longer".utf8).write(to: folders.right.appendingPathComponent("A.mov")) }
                catch { XCTFail("Could not update clip: \(error)") }
            }
            XCTFail("A new size must invalidate Quick comparison even without file identity")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed during comparison"), "\(error)")
        }
    }

    /// Compares both ways round, with one clip in each folder, and returns
    /// what was found in the extra folder's own terms.
    private func compareBothWays(
        extras: [String: Data]
    ) async throws -> [(differences: [String], hidden: [String], clean: Bool)] {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        for side in [folders.left, folders.right] {
            try Data("clip".utf8).write(to: side.appendingPathComponent("clip.mov"))
        }
        for (path, data) in extras {
            let url = folders.left.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        let first = try await compare(folders.left, folders.right)
        let second = try await compare(folders.right, folders.left)
        XCTAssertEqual(first.onlyInRightPaths + first.hiddenOnlyInRightPaths, [])
        XCTAssertEqual(second.onlyInLeftPaths + second.hiddenOnlyInLeftPaths, [])
        return [(first.onlyInLeftPaths, first.hiddenOnlyInLeftPaths, first.isClean),
                (second.onlyInRightPaths, second.hiddenOnlyInRightPaths, second.isClean)]
    }

    /// Plant: in `FolderComparer.extras`, skip a `hidden` path instead of
    /// keeping it, or treat only one side's hidden files as `hidden`.
    func testHiddenFilesAndBitMatchRecordsReadTheSameInEitherBox() async throws {
        let names = [".DS_Store", "._clip.mov", "ascmhl/0001_BitMatch_2026-12-24_120000Z.mhl", "ascmhl/ascmhl_chain.xml",
                     "card_20260925_120000.mhl", "card_20260925_120000.mhl.md5"]
        let extras = Dictionary(uniqueKeysWithValues: names.map {
            ($0, $0 == "._clip.mov" ? FinderMetadataFixtures.appleDouble() : Data("x".utf8))
        })
        for found in try await compareBothWays(extras: extras) {
            XCTAssertTrue(found.clean)
            XCTAssertEqual(found.differences, [])
            XCTAssertEqual(Set(found.hidden), Set(names), "They must be named, whichever box holds them")
        }
    }

    /// Plant: in `FolderComparer.bitMatchRecords`, accept every `.mhl`.
    func testACardsOwnRecordAndUnprovenFilesAreADifferenceInEitherBox() async throws {
        let names = ["._clip.mov", "ascmhl/0001_card_2026-12-24_120000Z.mhl", "ascmhl/ascmhl_chain.xml", "A001.mhl"]
        for found in try await compareBothWays(extras: Dictionary(uniqueKeysWithValues: names.map { ($0, Data("x".utf8)) })) {
            XCTAssertFalse(found.clean)
            XCTAssertEqual(Set(found.differences), Set(names))
            XCTAssertEqual(found.hidden, [])
        }
    }

    /// Plant: in `FolderComparer.inventory`, leave every `._` name out of
    /// `common` again, or in `compareContents` drop `hiddenDiffer`.
    func testCompanionsInBothFoldersAreCompared() async throws {
        for mode in [VerificationMode.quick, .standard, .paranoid] {
            let folders = try makeFolders()
            defer { try? FileManager.default.removeItem(at: folders.root) }
            for (index, side) in [folders.left, folders.right].enumerated() {
                func write(_ name: String, _ data: Data) throws { try data.write(to: side.appendingPathComponent(name)) }
                for name in ["same.mov", "changed.mov", "camera.mov", "edited.mov"] { try write(name, Data("clip".utf8)) }
                try write("._same.mov", FinderMetadataFixtures.appleDouble())
                try write("._edited.mov", FinderMetadataFixtures.appleDouble(tail: UInt8(index)))
                // Trailing bytes give the two different sizes, for Quick.
                try write("._changed.mov", FinderMetadataFixtures.appleDouble() + Data(repeating: 1, count: index))
                try write("._camera.mov", Data(repeating: 1, count: 5 + index))
            }
            let stats = try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                .compare(left: folders.left, right: folders.right, verificationMode: mode, progress: { _ in })
            XCTAssertEqual(stats.matchingPaths, (mode == .quick ? ["._edited.mov"] : [])
                + ["._same.mov", "camera.mov", "changed.mov", "edited.mov", "same.mov"], "\(mode)")
            XCTAssertEqual(stats.hiddenDifferPaths, mode == .quick ? ["._changed.mov"] : ["._changed.mov", "._edited.mov"], "\(mode)")
            XCTAssertEqual(stats.mismatchedPaths, ["._camera.mov"], "Not macOS metadata, so it is ordinary data: \(mode)")
        }
    }

    /// Plant: in `FolderComparer.isMacMetadata`, allow every resource fork, or
    /// in `companions` drop the "Icon\r" exception.
    func testAHiddenFileWithResourcesIsADifference() async throws {
        let resources: [UInt8] = [0, 0, 0, 2, 7, 7]
        for forkData in [[], resources] {
            let differs = !forkData.isEmpty
            let companion = FinderMetadataFixtures.appleDouble(forkData: forkData)
            for found in try await compareBothWays(extras: ["._clip.mov": companion]) {
                XCTAssertEqual(found.clean, !differs)
                XCTAssertEqual(found.differences, differs ? ["._clip.mov"] : [])
                XCTAssertEqual(found.hidden, differs ? [] : ["._clip.mov"])
            }
        }
        let icon = ["Icon\r": Data(), "._Icon\r": FinderMetadataFixtures.appleDouble(forkData: resources)]
        for found in try await compareBothWays(extras: icon) {
            XCTAssertTrue(found.clean)
            XCTAssertEqual(Set(found.hidden), Set(icon.keys))
        }

        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        for (index, side) in [folders.left, folders.right].enumerated() {
            try Data("clip".utf8).write(to: side.appendingPathComponent("clip.mov"))
            try FinderMetadataFixtures.appleDouble(forkData: [0, 0, 0, 2, 7, UInt8(index)])
                .write(to: side.appendingPathComponent("._clip.mov"))
        }
        let stats = try await compare(folders.left, folders.right)
        XCTAssertEqual(stats.mismatchedPaths, ["._clip.mov"])
        XCTAssertEqual(stats.hiddenDifferPaths, [])
        XCTAssertFalse(stats.isClean)
    }

    /// Compares two clips and a `._` file in both folders. `change` runs before
    /// the first file is read.
    private func compareWhileRewritingCompanion(
        _ companion: Data, onRight: Data? = nil, change: @escaping @Sendable (_ left: URL, _ right: URL) throws -> Void
    ) async throws -> CompareStats {
        let folders = try makeFolders()
        defer { try? FileManager.default.removeItem(at: folders.root) }
        for side in [folders.left, folders.right] {
            for name in ["A.mov", "B.mov"] { try Data("clip".utf8).write(to: side.appendingPathComponent(name)) }
            try companion.write(to: side.appendingPathComponent("._A.mov"))
        }
        if let onRight { try onRight.write(to: folders.right.appendingPathComponent("._A.mov")) }
        return try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .compare(left: folders.left, right: folders.right, verificationMode: .standard) { progress in
                guard progress.filesProcessed == 0 else { return }
                do {
                    try change(folders.left.appendingPathComponent("._A.mov"), folders.right.appendingPathComponent("._A.mov"))
                } catch { XCTFail("Rewrite failed: \(error)") }
            }
    }

    /// The first rewrite differs, the second only gives the file a new number.
    /// Plant: in `rewrittenMetadata`, return nil for every change, or in
    /// `isMacMetadata` use the listed size.
    func testMacOSRewritingItsOwnFileDoesNotEndTheComparison() async throws {
        let original = FinderMetadataFixtures.appleDouble()
        for rewritten in [FinderMetadataFixtures.appleDouble(tail: 9) + Data([1, 2]), original] {
            let stats = try await compareWhileRewritingCompanion(original) { _, right in
                try rewritten.write(to: right, options: .atomic)
            }
            XCTAssertTrue(stats.isClean)
            XCTAssertEqual(stats.matchingPaths, ["A.mov", "B.mov"])
            XCTAssertEqual(stats.hiddenDifferPaths, ["._A.mov"])
        }
    }

    /// Plant: in `compareContents`, drop `hasLostMetadata` in the `catch`, or
    /// where a file that differs is judged, or in `hasLostMetadata` accept a
    /// file that was not macOS's own.
    func testMacOSRemovingItsOwnFileIsNotAProblem() async throws {
        let original = FinderMetadataFixtures.appleDouble()
        // With two sizes nothing is read, so there is no read error either.
        for onRight in [original, original + Data([1])] {
            let stats = try await compareWhileRewritingCompanion(original, onRight: onRight) { _, right in
                try FileManager.default.removeItem(at: right)
            }
            XCTAssertTrue(stats.isClean)
            XCTAssertEqual(stats.matchingPaths, ["A.mov", "B.mov"])
            XCTAssertEqual(stats.hiddenDifferPaths, ["._A.mov"])
            XCTAssertEqual(stats.hiddenOnlyInLeftPaths, [])
        }
        let camera = Data("camera".utf8)
        let lost = try? await compareWhileRewritingCompanion(camera, onRight: camera + Data([1])) { _, right in
            try FileManager.default.removeItem(at: right)
        }
        XCTAssertEqual(lost?.mismatchedPaths, ["._A.mov"])
    }

    /// Plant: in `rewrittenMetadata`, accept every `._` name, or look only at
    /// what the file is now.
    func testAChangedFileWithRealContentsStillEndsTheComparison() async throws {
        let withResources = FinderMetadataFixtures.appleDouble(forkData: [0, 0, 0, 2, 7, 7])
        let finderInfo = FinderMetadataFixtures.appleDouble()
        for (original, rewritten) in [(withResources, withResources), (withResources, finderInfo),
                                      (finderInfo, withResources), (Data("camera".utf8), Data("camera".utf8))] {
            do {
                _ = try await compareWhileRewritingCompanion(original) { left, right in
                    for side in [left, right] { try rewritten.write(to: side, options: .atomic) }
                }
                XCTFail("The comparison missed a changed file")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("changed during comparison"), "\(error)")
            }
        }
    }

    /// Another tool finishes and writes its record while the clips are read.
    /// Plant: in `rewrittenMetadata`, want the same one-sided paths as before,
    /// or in `compareContents` report those of `original`.
    func testAnotherToolsNewRecordDoesNotEndTheComparison() async throws {
        let own = "ascmhl/0001_BitMatch_2026-12-24_120000Z.mhl"
        for before in [nil, "card.mhl", own] {
            let stats = try await compareWhileChangingFiles(extraOnRight: before) { _, right, _ in
                let folder = right.appendingPathComponent("ascmhl")
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try Data("record".utf8).write(to: folder.appendingPathComponent("0002_tool.mhl"))
            }
            XCTAssertEqual(stats.onlyInRightPaths, ["ascmhl/0002_tool.mhl"] + (before == "card.mhl" ? ["card.mhl"] : []))
            XCTAssertEqual(stats.onlyInRightCount, stats.onlyInRightPaths.count)
            XCTAssertEqual(stats.hiddenOnlyInRightPaths, before == own ? [own] : [])
            XCTAssertEqual(stats.matchingPaths, ["A.mov", "B.mov"])
            XCTAssertFalse(stats.isClean)
        }
    }

    /// "All other files match" needs the same last look as "Folders match".
    /// Plant: in `compareContents`, take the last look only for equal paths.
    func testAChangedClipIsNoticedBesideAnotherToolsRecord() async throws {
        let record = "ascmhl/0001_tool.mhl"
        let stats = try await compareWhileChangingFiles(extraOnRight: record) { _, _, _ in }
        XCTAssertEqual(stats.onlyInRightPaths, [record])
        XCTAssertEqual(stats.matchingPaths, ["A.mov", "B.mov"])
        for deletes in [false, true] {
            do {
                _ = try await compareWhileChangingFiles(extraOnRight: record) { _, right, file in
                    let checked = right.appendingPathComponent(file)
                    if deletes { try FileManager.default.removeItem(at: checked) }
                    else { try Data("oops".utf8).write(to: checked, options: .atomic) }
                }
                XCTFail("The comparison missed a changed clip")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("changed during comparison"), "\(error)")
            }
        }
        // Folders that differ anyway are still reported as they were found.
        let differing = try await compareWhileChangingFiles(extraOnRight: "C.mov") { _, right, file in
            try Data("oops".utf8).write(to: right.appendingPathComponent(file), options: .atomic)
        }
        XCTAssertEqual(differing.onlyInRightPaths, ["C.mov"])
    }
}
