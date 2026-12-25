import Foundation
import Testing
@testable import BitMatchEngine

/// BitMatch copies a file's contents, not its resource fork. A fork that holds
/// something must be named; ordinary Finder information must not be.
struct ResourceForkTests {
    private func folders() throws -> (root: URL, card: URL, backups: [URL]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-fork-\(UUID().uuidString)", isDirectory: true)
        let card = root.appendingPathComponent("CARD", isDirectory: true)
        let backups = ["BACKUP_A", "BACKUP_B"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in [card] + backups {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("camera data".utf8).write(to: card.appendingPathComponent("clip.mov"))
        return (root, card, backups)
    }

    private func set(_ name: String, _ value: [UInt8], on file: URL) throws {
        try #require(setxattr(file.path, name, value, value.count, 0, 0) == 0, "\(name): \(errno)")
    }

    /// Header, data and index lengths as the format lays them out.
    private func fork(data: [UInt8]) -> [UInt8] {
        func number(_ value: Int) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) } }
        let map = [UInt8](repeating: 0, count: 30)
        let header = number(256) + number(256 + data.count) + number(data.count) + number(map.count)
        return header + [UInt8](repeating: 0, count: 240) + data + map
    }

    private func copy(_ card: URL, to backups: [URL]) async throws -> FileOperation {
        try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(
                sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
    }

    /// Plant: remove the `hasResourceFork` loop from `enumerateSource`.
    @Test func aResourceForkIsNamedOnEveryBackupAndTheFileIsStillCopied() async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            try set("com.apple.ResourceFork", fork(data: [0, 0, 0, 2, 7, 7]), on: card.appendingPathComponent("clip.mov"))
            let operation = try await copy(card, to: backups)
            #expect(operation.results.count == 4)
            #expect(operation.results.filter { $0.success && $0.sourceURL.lastPathComponent == "clip.mov" }.count == 2)
            let failed = operation.results.filter { !$0.success }
            #expect(failed.count == 2)
            #expect(failed.allSatisfy {
                $0.failureReason == ResultFailureReason.unsupportedSourceEntry.rawValue
                    && $0.sourceURL.lastPathComponent == "clip.mov (resource fork)"
            })
            #expect(operation.liveEvidence == nil)
        }
    }

    /// Plant: count any extended attribute, or a fork without resources.
    @Test func ordinaryFinderInformationAndEmptyForksAreNotNamed() async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            let clip = card.appendingPathComponent("clip.mov")
            try set("com.apple.FinderInfo", [UInt8](repeating: 0, count: 8) + [4] + [UInt8](repeating: 0, count: 23), on: clip)
            try set("com.apple.metadata:_kMDItemUserTags", Array("tags".utf8), on: clip)
            try set("com.apple.metadata:kMDItemFinderComment", Array("comment".utf8), on: clip)
            try set("com.apple.ResourceFork", fork(data: []), on: clip)
            let icon = card.appendingPathComponent("Icon\r")
            try Data().write(to: icon)
            try set("com.apple.ResourceFork", fork(data: [0, 0, 0, 2, 7, 7]), on: icon)
            #expect(try CardSource.enumerateSource(base: card).unsupported.isEmpty)
            let operation = try await copy(card, to: backups)
            #expect(operation.results.count == 4)
            #expect(operation.results.allSatisfy { $0.success })
            #expect(operation.liveEvidence != nil)
        }
    }

    /// Plant: throw for every other error in `hasResourceFork`.
    @Test func anUnreadableForkIsListedAndDoesNotRefuseTheCard() throws {
        let (root, card, _) = try folders()
        defer { try? FileManager.default.removeItem(at: root) }
        let unreadable: (String) -> Int = { _ in errno = EIO; return -1 }
        #expect(try CardSource.hasResourceFork(card.appendingPathComponent("clip.mov"), readSize: unreadable))
        // The card itself went away.
        #expect(throws: (any Error).self) {
            try CardSource.hasResourceFork(root.appendingPathComponent("GONE/clip.mov"), readSize: unreadable)
        }
    }

    /// exFAT and FAT show a "._" file as a fork, and that file is copied.
    @Test func onlyDrivesThatStoreForksAreAsked() throws {
        let (root, card, _) = try folders()
        defer { try? FileManager.default.removeItem(at: root) }
        try set("com.apple.ResourceFork", fork(data: [0, 0, 0, 2, 7, 7]), on: card.appendingPathComponent("clip.mov"))
        func found(_ type: String) throws -> [CardSource.UnsupportedEntryKind] {
            try CardSource.enumerateSource(base: card, mount: { (type: type, path: $0.path) }).unsupported.map(\.kind)
        }
        #expect(try found("apfs") == [.resourceFork])
        #expect(try found("hfs") == [.resourceFork])
        #expect(try found("exfat").isEmpty)
        #expect(try found("msdos").isEmpty)
    }
}
