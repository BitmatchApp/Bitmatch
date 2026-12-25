import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

/// A link or pipe that appears beside unchanged clips. BitMatch never copies
/// one, and comparing regular files cannot see it, so each guard needs its own
/// check: the scan at the end of a run, and the later live check of the card.
struct LateUnsupportedEntryTests {
    enum Entry: CaseIterable, Sendable {
        case link, pipe

        func add(to card: URL) throws {
            let path = card.appendingPathComponent("extra").path
            switch self {
            case .link: try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: "clip.mov")
            case .pipe: try #require(mkfifo(path, 0o600) == 0)
            }
        }
    }

    private func folders() throws -> (root: URL, card: URL, backups: [URL]) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-late-entry-\(UUID().uuidString)", isDirectory: true)
        let card = root.appendingPathComponent("CARD", isDirectory: true)
        let backups = ["BACKUP_A", "BACKUP_B"].map { root.appendingPathComponent($0, isDirectory: true) }
        for folder in [card] + backups {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("camera data".utf8).write(to: card.appendingPathComponent("clip.mov"))
        return (root, card, backups)
    }

    private func copy(_ card: URL, to backups: [URL], hooks: DestinationWriter.FanOutHooks? = nil) async throws -> FileOperation {
        try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
            .performFileOperation(
                sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
    }

    @Test(arguments: Entry.allCases)
    func anEntryAddedDuringTheCopyFailsEveryRow(_ entry: Entry) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            // The card's only clip is opened once, after the first scan.
            let hooks = DestinationWriter.FanOutHooks(beforeSourceOpen: { _ in try entry.add(to: card) })
            let operation = try await copy(card, to: backups, hooks: hooks)
            try #require(try CardSource.enumerateSource(base: card).unsupported.count == 1)
            #expect(operation.results.count == 2)
            #expect(operation.results.allSatisfy {
                !$0.success && $0.failureReason == ResultFailureReason.sourceUnstable.rawValue
            })
            // The files themselves had verified, and the rows say so.
            // Plant: drop `recordedChecksumBeforeFailure` from the final scan.
            #expect(operation.results.allSatisfy { $0.recordedChecksumBeforeFailure != nil })
            #expect(operation.liveEvidence == nil)
        }
    }

    @Test(arguments: Entry.allCases)
    func anEntryAddedAfterTheCopyWithdrawsTheLiveCheck(_ entry: Entry) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            let operation = try await copy(card, to: backups)
            let evidence = try #require(operation.liveEvidence)
            let source = try LocalTransferResource(url: card)
            let destinations = try backups.map { try LocalTransferResource(url: $0) }
            // Unchanged first, so only the new entry can explain the refusal.
            try #require(try evidence.unchanged(source: source, destinations: destinations, checkCancellation: {}))
            try entry.add(to: card)
            #expect(try !evidence.unchanged(source: source, destinations: destinations, checkCancellation: {}))
        }
    }

    /// A drive that leaves during the live check takes its files along. That is
    /// no change to them, so the check has to fail: only then does the app ask
    /// whether the drive is still there. Gone files stand for the drive's own
    /// answers after it left, a moved folder for its missing mount.
    /// Plant: answer "changed" without looking for the backup folder again.
    @Test(arguments: [true, false])
    func aBackupThatLeavesDuringTheLiveCheckIsNotAChange(filesAreGone: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            let operation = try await copy(card, to: backups)
            let evidence = try #require(operation.liveEvidence)
            let source = try LocalTransferResource(url: card)
            let destinations = try backups.map { try LocalTransferResource(url: $0) }
            let looks = Mutex(0)
            // The error names the backup, so a later retry can still be safe.
            #expect {
                try evidence.unchanged(source: source, destinations: destinations, checkCancellation: {
                    // The second look comes once the first backup is open.
                    guard looks.withLock({ $0 += 1; return $0 }) == 2 else { return }
                    if filesAreGone {
                        try FileManager.default.removeItem(at: backups[0])
                    } else {
                        try FileManager.default.moveItem(at: backups[0], to: root.appendingPathComponent("away"))
                    }
                })
            } throws: { error in
                (error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String
                    == ResultFailureReason.destinationUnavailable.rawValue
            }
            // The error above came from the check, not from this move.
            #expect(!FileManager.default.fileExists(atPath: backups[0].path))
        }
    }

    /// Plant: return `.changed` for a backup too.
    @Test func theLiveCheckSaysWhichSideChanged() async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            defer { try? FileManager.default.removeItem(at: root) }
            let operation = try await copy(card, to: backups)
            let evidence = try #require(operation.liveEvidence)
            let source = try LocalTransferResource(url: card)
            let destinations = try backups.map { try LocalTransferResource(url: $0) }
            let extra = card.appendingPathComponent("late.mov")
            try Data("late".utf8).write(to: extra)
            let onCard = try evidence.check(source: source, destinations: destinations, checkCancellation: {})
            #expect(onCard == .changed)
            #expect(onCard.failureReason == .sourceUnstable)

            try FileManager.default.removeItem(at: extra)
            try #require(try evidence.unchanged(source: source, destinations: destinations, checkCancellation: {}))
            let copied = try #require(operation.results.first?.destinationURL)
            try FileManager.default.removeItem(at: copied)
            let onBackup = try evidence.check(source: source, destinations: destinations, checkCancellation: {})
            #expect(onBackup == .backupChanged)
            #expect(onBackup.failureReason == .destinationChangedAfterCheck)
        }
    }

    enum CardTrouble: CaseIterable, Sendable { case unreadable, unplugged, stopped }

    /// Only a card that is still there and can't be read is at fault.
    /// Plant: in `LiveTransferEvidence.check`, rethrow the card's error as it
    /// is, or tag it without looking for the card again.
    @Test(arguments: CardTrouble.allCases)
    func aCardErrorInTheLiveCheckIsAFaultOnlyIfTheCardIsThere(_ trouble: CardTrouble) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            let folder = card.appendingPathComponent("DCIM", isDirectory: true)
            defer {
                chmod(folder.path, 0o700)
                try? FileManager.default.removeItem(at: root)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("photo".utf8).write(to: folder.appendingPathComponent("a.jpg"))
            let operation = try await copy(card, to: backups)
            let evidence = try #require(operation.liveEvidence)
            let source = try LocalTransferResource(url: card)
            let destinations = try backups.map { try LocalTransferResource(url: $0) }
            // The last look of a good check comes while the card is read.
            let looks = Mutex(0)
            try #require(try evidence.unchanged(source: source, destinations: destinations, checkCancellation: {
                looks.withLock { $0 += 1 }
            }))
            let last = looks.withLock { $0 }
            looks.withLock { $0 = 0 }
            if trouble == .unreadable { try #require(chmod(folder.path, 0) == 0) }
            #expect {
                try evidence.unchanged(source: source, destinations: destinations, checkCancellation: {
                    guard looks.withLock({ $0 += 1; return $0 }) == last else { return }
                    if trouble == .unplugged {
                        try FileManager.default.moveItem(at: card, to: root.appendingPathComponent("away"))
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENXIO))
                    }
                    if trouble == .stopped { throw CancellationError() }
                })
            } throws: { error in
                (error is CancellationError) == (trouble == .stopped)
                    && (error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String
                        == (trouble == .unreadable ? ResultFailureReason.sourceReadFailed.rawValue : nil)
            }
        }
    }

    enum BackupTrouble: CaseIterable, Sendable { case copyDeleted, gone }
    enum CardState: CaseIterable, Sendable { case fine, clipDeleted, unreadable, gone }

    /// A backup problem clears the card for a later retry, so it must not hide
    /// a card that changed as well. A card that is gone too is not blamed, nor
    /// is one that can't be read just as the backup leaves.
    /// Plant: in `LiveTransferEvidence.check`, answer for the backup without
    /// looking at the card.
    @Test(arguments: BackupTrouble.allCases, CardState.allCases)
    func aBackupProblemDoesNotHideTheCard(_ trouble: BackupTrouble, _ state: CardState) async throws {
        try await FileOperationsTestLock.shared.run {
            let (root, card, backups) = try folders()
            let folder = card.appendingPathComponent("DCIM", isDirectory: true)
            defer {
                chmod(folder.path, 0o700)
                try? FileManager.default.removeItem(at: root)
            }
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("photo".utf8).write(to: folder.appendingPathComponent("a.jpg"))
            let operation = try await copy(card, to: backups)
            let evidence = try #require(operation.liveEvidence)
            let source = try LocalTransferResource(url: card)
            let destinations = try backups.map { try LocalTransferResource(url: $0) }
            try #require(try evidence.unchanged(source: source, destinations: destinations, checkCancellation: {}))

            switch trouble {
            case .copyDeleted: try FileManager.default.removeItem(at: #require(operation.results.first?.destinationURL))
            case .gone: try FileManager.default.removeItem(at: backups[0])
            }
            switch state {
            case .fine: break
            case .clipDeleted: try FileManager.default.removeItem(at: card.appendingPathComponent("clip.mov"))
            case .unreadable: try #require(chmod(folder.path, 0) == 0)
            case .gone: try FileManager.default.removeItem(at: card)
            }
            var saved: String?
            do {
                let finding = try evidence.check(source: source, destinations: destinations, checkCancellation: {})
                #expect(trouble == .copyDeleted)
                saved = finding.failureReason?.rawValue
            } catch {
                #expect(trouble == .gone)
                saved = (error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String
            }
            let expected: ResultFailureReason = switch (trouble, state) {
            case (_, .clipDeleted): .sourceUnstable
            // Not `.sourceUnstable`: a retry may clear a card that only changed.
            case (.copyDeleted, .unreadable): .sourceReadFailed
            case (.copyDeleted, _): .destinationChangedAfterCheck
            case (.gone, _): .destinationUnavailable
            }
            #expect(saved == expected.rawValue)
        }
    }
}
