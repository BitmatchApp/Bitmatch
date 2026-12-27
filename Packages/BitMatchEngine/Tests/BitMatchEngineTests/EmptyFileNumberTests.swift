import CryptoKit
import Darwin
import Foundation
import Testing
@testable import BitMatchEngine

/// An untouched empty file on exFAT can get another file number. That alone
/// is not a change; any other difference still is.
struct EmptyFileNumberTests {
    private func identity(device: UInt64 = 7, inode: UInt64 = 100, size: Int64 = 0, modified: Int64 = 50,
                          modifiedNano: Int64 = 1, changed: Int64 = 60, changedNano: Int64 = 2) -> VerifiedFileIdentity {
        .init(device: device, inode: inode, size: size, modificationSeconds: modified,
              modificationNanoseconds: modifiedNano, changeSeconds: changed, changeNanoseconds: changedNano)
    }

    private func entry(_ identity: VerifiedFileIdentity?, size: Int64 = 0, streamed: Int64? = nil) -> FileEntry {
        var entry = FileEntry(url: URL(fileURLWithPath: "/CARD/PRIVATE/EMPTY.BIN"), relativePath: "PRIVATE/EMPTY.BIN",
                              size: size, modificationDate: Date(timeIntervalSince1970: 50))
        entry.identity = identity
        entry.plannedStreamSize = streamed
        return entry
    }

    /// Plant: compare the identities with `!=` alone.
    @Test func aNewNumberOnAnEmptyCardFileIsNotAChangedCard() {
        #expect(sourceChangeReason(initial: [entry(identity())], current: [entry(identity(inode: 101))]) == nil)
    }

    /// Plant: leave out any one of the compared fields.
    @Test func everyOtherDifferenceStillChangesTheCard() {
        let others = [identity(device: 8, inode: 101), identity(inode: 101, modified: 51), identity(inode: 101, modifiedNano: 3),
                      identity(inode: 101, changed: 61), identity(inode: 101, changedNano: 3), identity(inode: 101, size: 1)]
        for other in others {
            #expect(sourceChangeReason(initial: [entry(identity())], current: [entry(other)]) != nil, "\(other)")
        }
        #expect(sourceChangeReason(initial: [entry(identity())], current: [entry(nil)]) != nil)
        // A file with contents keeps the strict rule.
        #expect(sourceChangeReason(initial: [entry(identity(size: 9), size: 9)],
                                   current: [entry(identity(inode: 101, size: 9), size: 9)]) != nil)
        // An HDE clip announces no bytes and is not empty.
        #expect(sourceChangeReason(initial: [entry(identity(), streamed: 9)],
                                   current: [entry(identity(inode: 101), streamed: 9)]) != nil)
    }

    /// The check after the reports, and every later one, has its own comparison.
    /// Real folders with one clip and one empty file; only the recorded
    /// identities are altered, as if the drive gave out other numbers since.
    private func laterCheck(streamed: Int64? = nil, losesFolder: Bool = false,
                            card alterCard: (VerifiedFileIdentity) -> VerifiedFileIdentity = { $0 },
                            backup alterBackup: (VerifiedFileIdentity) -> VerifiedFileIdentity = { $0 },
                            of altered: String = "EMPTY.BIN") throws -> LiveTransferEvidence.Finding {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-empty-number-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("CARD", isDirectory: true)
        let backup = root.appendingPathComponent("BACKUP", isDirectory: true)
        let copy = backup.appendingPathComponent("CARD", isDirectory: true)
        for folder in [card, copy] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("EMPTY.BIN"))
            try Data("camera data".utf8).write(to: folder.appendingPathComponent("clip.mov"))
        }
        var files = try CardSource.enumerateSource(base: card).files
        try #require(files.count == 2)
        let pinned = try PinnedDestinationDirectory.open(
            destination: backup, rootComponents: ["CARD"], createMissing: false)
        var readback = [VerifiedFileIdentity]()
        for index in files.indices {
            let isAltered = files[index].relativePath == altered
            let onCard = try #require(files[index].identity)
            let onBackup = try #require(try pinned.currentRegularFileIdentity(at: files[index].relativePath))
            if isAltered {
                files[index].identity = alterCard(onCard)
                files[index].plannedStreamSize = streamed
            }
            readback.append(isAltered ? alterBackup(onBackup) : onBackup)
        }
        let evidence = try #require(LiveTransferEvidence(
            files: files, readback: [readback], destinations: [backup], roots: [copy], skipFinderFiles: true))
        let resources = try (LocalTransferResource(url: card), LocalTransferResource(url: backup))
        if losesFolder { try FileManager.default.removeItem(at: copy) }
        return try evidence.check(source: resources.0, destinations: [resources.1], checkCancellation: {})
    }

    /// Its files are gone as surely as when each was deleted.
    /// Plant: let the failure to open the folder end the check.
    @Test func aDeletedBackupFolderIsAChangedBackup() throws {
        #expect(try laterCheck(losesFolder: true) == .backupChanged)
    }

    private func moved(_ old: VerifiedFileIdentity, modifiedBy seconds: Int64 = 0) -> VerifiedFileIdentity {
        identity(device: old.device, inode: old.inode &+ 1, size: old.size,
                 modified: old.modificationSeconds + seconds, modifiedNano: old.modificationNanoseconds,
                 changed: old.changeSeconds, changedNano: old.changeNanoseconds)
    }

    /// Plant: compare the card's or the backup's identities with `==` alone.
    @Test func theLaterCheckAcceptsANewNumberOnAnEmptyFile() throws {
        #expect(try laterCheck() == .unchanged)
        #expect(try laterCheck(card: { moved($0) }) == .unchanged)
        #expect(try laterCheck(backup: { moved($0) }) == .unchanged)
    }

    /// Plant: accept any new number, or forget that an HDE clip is not empty.
    @Test func theLaterCheckStillFindsEveryOtherDifference() throws {
        #expect(try laterCheck(card: { moved($0, modifiedBy: 1) }) == .changed)
        #expect(try laterCheck(backup: { moved($0, modifiedBy: 1) }) == .backupChanged)
        #expect(try laterCheck(card: { moved($0) }, of: "clip.mov") == .changed)
        #expect(try laterCheck(backup: { moved($0) }, of: "clip.mov") == .backupChanged)
        #expect(try laterCheck(streamed: 9, card: { moved($0) }) == .changed)
    }

    private func touched(_ old: VerifiedFileIdentity) -> VerifiedFileIdentity {
        identity(device: old.device, inode: old.inode, size: old.size,
                 modified: old.modificationSeconds, modifiedNano: old.modificationNanoseconds,
                 changed: old.changeSeconds - 1, changedNano: old.changeNanoseconds)
    }

    /// Finder set a tag on a clip of a backup. A run that ends with it still
    /// says that the backup changed.
    /// Plant: answer `.backupChanged`, or `.backupTouched` for a card file.
    @Test(arguments: ["clip.mov", "EMPTY.BIN"])
    func aTouchedBackupFileIsNotAChangedOne(name: String) throws {
        let finding = try laterCheck(backup: { touched($0) }, of: name)
        #expect(finding == .backupTouched)
        #expect(finding.failureReason == .destinationChangedAfterCheck)
        #expect(try laterCheck(card: { touched($0) }, of: name) == .changed)
        #expect(try laterCheck(card: { touched($0) }, backup: { touched($0) }, of: name) == .changed)
    }

    /// A real run over one clip and one empty file. Only an identity recorded
    /// during the run is altered, through `hooks`.
    private func run(_ mode: VerificationMode, hooks: DestinationWriter.FanOutHooks) async throws -> [String: FileOperationResult] {
        try await FileOperationsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("bitmatch-empty-run-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let card = root.appendingPathComponent("CARD", isDirectory: true)
            let backup = root.appendingPathComponent("BACKUP", isDirectory: true)
            for folder in [card, backup] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data().write(to: card.appendingPathComponent("EMPTY.BIN"))
            try Data("camera data".utf8).write(to: card.appendingPathComponent("clip.mov"))
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
                .performFileOperation(
                    sourceURL: card, destinationURLs: [backup], verificationMode: mode,
                    settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
            try #require(operation.results.count == 2)
            return Dictionary(uniqueKeysWithValues: operation.results.map { ($0.sourceURL.lastPathComponent, $0) })
        }
    }

    /// The card file gets its new number after the copy, before the backup is
    /// verified. Plant: compare either identity in `multiDigestVerification`
    /// with `==` alone, or accept any new number.
    @Test(arguments: [VerificationMode.standard, .thorough, .paranoid])
    func verifyingAcceptsANewNumberOnlyOnAnEmptyCardFile(mode: VerificationMode) async throws {
        let cases: [(String, Int64)] = [("EMPTY.BIN", 0), ("EMPTY.BIN", 1), ("clip.mov", 0)]
        for (name, seconds) in cases {
            var hooks = DestinationWriter.FanOutHooks()
            hooks.recordedCardIdentityBeforeVerify = { path, copied in
                path == name ? self.moved(copied, modifiedBy: seconds) : copied
            }
            let rows = try await run(mode, hooks: hooks)
            let row = try #require(rows[name])
            let accepted = name == "EMPTY.BIN" && seconds == 0
            #expect(row.success == accepted, "\(name) \(seconds)")
            #expect(row.failureReason == (accepted ? nil : ResultFailureReason.sourceUnstable.rawValue), "\(name) \(seconds)")
            #expect(rows.values.filter { $0.success }.count == (accepted ? 2 : 1))
        }
    }

    /// The backup file gets its new number after the fresh read, which this
    /// test's own drive never needs. Plant: at final coverage in
    /// `TransferPipeline`, compare with `==` alone, or accept any difference.
    @Test(arguments: [VerificationMode.standard, .thorough, .paranoid])
    func finalCoverageAcceptsANewNumberOnAnEmptyBackupFile(mode: VerificationMode) async throws {
        for seconds in [Int64(0), 1] {
            var hooks = DestinationWriter.FanOutHooks()
            hooks.recordedIdentityBeforeFinalCoverage = { _, _, recorded in self.moved(recorded, modifiedBy: seconds) }
            let rows = try await run(mode, hooks: hooks)
            let row = try #require(rows["EMPTY.BIN"])
            #expect(row.success == (seconds == 0))
            #expect(row.failureReason == (seconds == 0 ? nil : ResultFailureReason.destinationChangedAfterCheck.rawValue))
            #expect(rows["clip.mov"]?.success == true)
        }
    }

    /// Real folders, but the drive gives one file a new number at every look.
    private struct Renumbering: FileAccess {
        let name: String
        let looks = Locked<UInt64>(0)
        private let real = LocalFileAccess()

        init(name: String) { self.name = name }

        func comparisonInventory(from folderURL: URL) async throws -> CardSource.SourceEnumeration? {
            let look = looks.value + 1
            looks.set(look)
            let found = try CardSource.enumerateSource(base: folderURL)
            let files = found.files.map { file in
                guard file.relativePath == name, let old = file.identity else { return file }
                var file = file
                file.identity = VerifiedFileIdentity(
                    device: old.device, inode: old.inode &+ look, size: old.size,
                    modificationSeconds: old.modificationSeconds, modificationNanoseconds: old.modificationNanoseconds,
                    changeSeconds: old.changeSeconds, changeNanoseconds: old.changeNanoseconds)
                return file
            }
            return CardSource.SourceEnumeration(files: files, unsupported: found.unsupported)
        }

        func validateFileAccess(url: URL) async -> Bool { await real.validateFileAccess(url: url) }
        func startAccessing(url: URL) -> Bool { true }
        func stopAccessing(url: URL) {}
        func getFileList(from folderURL: URL) async throws -> [URL] { try await real.getFileList(from: folderURL) }
        func getFileSize(for url: URL) throws -> Int64 { try real.getFileSize(for: url) }
        func createDirectory(at url: URL) throws { try real.createDirectory(at: url) }
        func freeSpace(at url: URL) -> Int64 { real.freeSpace(at: url) }
    }

    /// Plant: in `FolderComparer.Inventory.unchanged`, compare the identities
    /// with `==` alone, or accept any new number.
    @Test(arguments: ["EMPTY.BIN", "clip.mov"])
    func aFolderCheckAcceptsANewNumberOnlyOnAnEmptyFile(renumbered: String) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-empty-compare-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let left = root.appendingPathComponent("left"), right = root.appendingPathComponent("right")
        for folder in [left, right] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appendingPathComponent("EMPTY.BIN"))
            try Data("camera data".utf8).write(to: folder.appendingPathComponent("clip.mov"))
        }
        let comparer = FolderComparer(fileAccess: Renumbering(name: renumbered), checksum: ChecksumEngine.shared)
        do {
            let stats = try await comparer.compare(left: left, right: right, verificationMode: .standard) { _ in }
            #expect(renumbered == "EMPTY.BIN")
            #expect(stats.isClean && stats.commonCount == 2)
        } catch {
            #expect(renumbered == "clip.mov" && error.localizedDescription.contains("changed during comparison"), "\(error)")
        }
    }

    /// The saved-checksum check compares its own kind of identity.
    /// Plant: in `ClassicMHLFile.Identity.isUnchanged`, use `==` alone, or
    /// leave out any one of the compared fields.
    @Test func aSavedChecksumCheckAcceptsANewNumberOnlyOnAnEmptyFile() {
        func file(_ change: (inout stat) -> Void = { _ in }) -> ClassicMHLFile.Identity {
            var info = stat()
            info.st_dev = 7
            info.st_ino = 100
            info.st_mtimespec = timespec(tv_sec: 50, tv_nsec: 1)
            info.st_ctimespec = timespec(tv_sec: 60, tv_nsec: 2)
            change(&info)
            return ClassicMHLFile.Identity(info)
        }
        #expect(file { $0.st_ino = 101 }.isUnchanged(from: file()))
        #expect(!file { $0.st_dev = 8 }.isUnchanged(from: file()))
        #expect(!file { $0.st_size = 1 }.isUnchanged(from: file()))
        #expect(!file { $0.st_mtimespec.tv_sec = 51 }.isUnchanged(from: file()))
        #expect(!file { $0.st_mtimespec.tv_nsec = 3 }.isUnchanged(from: file()))
        #expect(!file { $0.st_ctimespec.tv_sec = 61 }.isUnchanged(from: file()))
        #expect(!file { $0.st_ctimespec.tv_nsec = 3 }.isUnchanged(from: file()))
        let clip = file { $0.st_size = 9 }
        #expect(clip.isUnchanged(from: clip))
        #expect(!file { $0.st_size = 9; $0.st_ino = 101 }.isUnchanged(from: clip))
    }

    private func row(reused: Bool, success: Bool = true, size: Int64 = 0) -> FileOperationResult {
        let sha = SHA256.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        let md5 = Insecure.MD5.hash(data: Data()).map { String(format: "%02x", $0) }.joined()
        let file = URL(fileURLWithPath: "/BACKUP/EMPTY.BIN")
        let verification = VerificationResult(
            sourceChecksum: sha, destinationChecksum: sha, matches: true, checksumType: .sha256,
            processingTime: 0, fileSize: size, sourceDigests: .init(sha256: sha),
            destinationDigests: .init(sha256: sha, md5: md5), destinationReadIdentity: identity())
        return .init(sourceURL: file, destinationURL: file, success: success, error: nil, fileSize: size,
                     verificationResult: verification, processingTime: 0, wasReused: reused)
    }

    /// Plant: allow only reused files, only Standard, or only "exfat".
    @Test(arguments: ["exfat", "lifs"], [VerificationMode.standard, .thorough, .paranoid])
    func aRenumberedEmptyBackupFileIsReadAgain(fileSystem: String, mode: VerificationMode) {
        for reused in [false, true] {
            #expect(DestinationWriter.emptyFileNeedsFreshRead(
                row(reused: reused), currentIdentity: identity(inode: 101), mode: mode, fileSystem: fileSystem))
        }
    }

    @Test func nothingElseGetsAFreshRead() {
        func eligible(_ row: FileOperationResult, _ current: VerifiedFileIdentity?, mode: VerificationMode = .thorough,
                      on fileSystem: String = "exfat") -> Bool {
            DestinationWriter.emptyFileNeedsFreshRead(row, currentIdentity: current, mode: mode, fileSystem: fileSystem)
        }
        let moved = identity(inode: 101), new = row(reused: false)
        #expect(!eligible(new, moved, mode: .quick))
        for other in ["apfs", "hfs", "smbfs"] { #expect(!eligible(new, moved, on: other), "\(other)") }
        #expect(!eligible(new, nil))
        #expect(!eligible(new, identity()))
        #expect(!eligible(new, identity(inode: 101, size: 1)))
        #expect(!eligible(new, identity(inode: 101, changed: 61)))
        #expect(!eligible(row(reused: false, success: false), moved))
        #expect(!eligible(row(reused: false, size: 1), moved))
    }
}
