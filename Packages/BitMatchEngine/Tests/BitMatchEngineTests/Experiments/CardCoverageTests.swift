#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation
import CryptoKit
import Testing
import Synchronization
@testable import BitMatchEngine

struct CardCoverageTests {
    private struct Fixture {
        let base: URL
        let source: URL
        let drives: [URL]
        let record: LocalTransferRecord
        let name = "DCIM/A001.mov"

        init(payload: Data = Data("footage".utf8), settings: CameraLabelSettings = .init()) throws {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("CardCoverage-" + UUID().uuidString)
            base = root
            source = root.appendingPathComponent("Card")
            drives = ["A", "B"].map { root.appendingPathComponent($0) }
            let original = source.appendingPathComponent(name)
            let digest = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
            var rows: [ResultRow] = []
            for folder in [source] + drives {
                let file = folder.appendingPathComponent(folder == source ? name : "Day/Roll/" + name)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try payload.write(to: file)
                if folder != source {
                    rows.append(.init(path: original.path, status: ResultOutcome.verified.statusText,
                                      size: Int64(payload.count), checksum: digest, destination: folder.lastPathComponent,
                                      destinationPath: file.path))
                }
            }
            var transfer = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try .init(url: source),
                destinations: try drives.map { try LocalTransferResource(url: $0) },
                verificationMode: .standard, cameraSettings: settings, reportSettings: .init())
            transfer.state = .completed
            transfer.results = rows
            transfer.plannedFileCounts = [1,1]
            record = transfer
        }

        var clip: URL { source.appendingPathComponent(name) }
        func file(_ i: Int) -> URL { drives[i].appendingPathComponent("Day/Roll/" + name) }
        func clean() { try? FileManager.default.removeItem(at: base) }
        func check() throws -> CardCoverage.Snapshot {
            try CardCoverage.inspect(source: .init(url: source), record: record)
        }
    }

    @Test func currentSelectionAndTwoRealFolders() throws {
        let f = try Fixture()
        defer { f.clean() }
        let fresh = try LocalTransferResource(url: f.source)
        #expect(CardCoverage.latest(for: fresh, in: [f.record])?.id == f.record.id)
        let other = f.base.appendingPathComponent("Other/Card")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let impostor = try LocalTransferResource(url: other)
        #expect(CardCoverage.latest(for: impostor, in: [f.record]) == nil)
        #expect(throws: BackupRecoveryError.self) { try CardCoverage.inspect(source: impostor, record: f.record) }
        let result = try f.check()
        #expect(result.sourceCount == 1)
        #expect(result.withoutMatch == [])
        #expect(result.sourceDifferences.isEmpty)
        #expect(result.backups.map(\.matched) == [1, 1])
        #expect(result.completeFolderCount == 2)
        try FileManager.default.removeItem(at: f.file(1))
        let incomplete = try f.check()
        #expect(incomplete.completeFolderCount == 1 && incomplete.withoutMatch == [])
        #expect(result.backups.allSatisfy { $0.status == .checked && $0.differences.isEmpty })
    }

    @Test func addedTakeAndIndependentDriveDamage() throws {
        let f = try Fixture()
        defer { f.clean() }
        try Data("new take".utf8).write(to: f.source.appendingPathComponent("A002.mov"))
        try Data("damaged".utf8).write(to: f.file(1))
        let result = try f.check()
        #expect(result.sourceCount == 2)
        #expect(result.withoutMatch == ["A002.mov"])
        #expect(result.sourceDifferences == [.init(path: "A002.mov", reason: .unrecorded)])
        #expect(result.backups.map(\.matched) == [1, 0])
        #expect(result.backups[1].differences == [.init(path: f.name, reason: .changed)])
        try FileManager.default.removeItem(at: f.file(1))
        let missing = try f.check()
        #expect(missing.backups[1].differences.first?.reason == .missing)
        #expect(!FileManager.default.fileExists(atPath: f.file(1).path))
        try FileManager.default.removeItem(at: f.drives[1])
        let offline = try f.check()
        #expect(offline.withoutMatch == ["A002.mov"])
        #expect(offline.backups.map(\.status) == [.partial, .unavailable])
        #expect(!FileManager.default.fileExists(atPath: f.drives[1].path))
        try FileManager.default.removeItem(at: f.file(0))
        let lastCopyMissing = try f.check()
        #expect(lastCopyMissing.withoutMatch?.sorted() == ["A002.mov", f.name])
        #expect(lastCopyMissing.backups.map(\.matched) == [0, 0])
        try FileManager.default.removeItem(at: f.drives[0])
        let none = try f.check()
        #expect(none.sourceCount == 2 && none.withoutMatch == nil)
        #expect(none.inventoryOnly && none.storage == nil)
        #expect(none.sourceDifferences == [.init(path: "A002.mov", reason: .unrecorded)])
        #expect(none.backups.map(\.status) == [.unavailable, .unavailable])
    }


    @Test func offlineInventoryNeverCreditsUnseenBytes() throws {
        let f = try Fixture()
        defer { f.clean() }
        for url in f.drives { try FileManager.default.removeItem(at: url) }
        try Data("changed".utf8).write(to: f.clip) // Same length as "footage".
        let log = Mutex([CardCoverage.Progress.Stage]())
        let snapshot = try CardCoverage.inspect(source: f.record.source, record: f.record, progress: { update in
            log.withLock { $0.append(update.stage) }
        })
        #expect(snapshot.inventoryOnly)
        #expect(snapshot.sourceDifferences.isEmpty && snapshot.withoutMatch == nil)
        #expect(snapshot.backups.allSatisfy { $0.status == .unavailable && $0.matched == 0 })
        #expect(log.withLock { $0 } == [.inventory, .confirming])
        try Data("short".utf8).write(to: f.clip)
        let resized = try f.check()
        #expect(resized.sourceDifferences == [.init(path: f.name, reason: .sourceChanged)])
        try FileManager.default.removeItem(at: f.clip)
        let removed = try f.check()
        #expect(removed.sourceDifferences == [.init(path: f.name, reason: .noLongerOnSource)])
        #expect(removed.withoutMatch == nil)
    }

    @Test func noInventoryFromInconsistentEvidence() throws {
        let f = try Fixture()
        defer { f.clean() }
        var record = f.record
        record.plannedFileCounts = [2, 2]
        let snapshot = try CardCoverage.inspect(source: record.source, record: record)
        #expect(snapshot.sourceCount == nil && snapshot.withoutMatch == nil)
        #expect(snapshot.sourceDifferences.isEmpty && !snapshot.inventoryOnly)
        #expect(snapshot.backups.allSatisfy { $0.status == .insufficientRecord })
    }

    @Test func onlyGenuineFinderDataCanLeaveTheNewFileList() throws {
        let f = try Fixture()
        defer { f.clean() }
        let name = "DCIM/.DS_Store"
        let url = f.source.appendingPathComponent(name)
        try FinderMetadataFixtures.bud1(size: 6148).write(to: url)
        let first = try f.check()
        #expect(first.skippedFinderFiles == 1 && first.sourceCount == 1)
        #expect(first.sourceDifferences.isEmpty && first.withoutMatch == [])
        try Data(repeating: 0x63, count: 6148).write(to: url)
        let next = try f.check()
        #expect(next.skippedFinderFiles == 0 && next.sourceCount == 2)
        #expect(next.withoutMatch == [name])
        #expect(next.sourceDifferences == [.init(path: name, reason: .unrecorded)])
    }

    @Test func savedSelectionRespectsFinderOptOutAndKeepsExcludedFilesVisible() throws {
        var settings = CameraLabelSettings()
        settings.skipFinderViewFiles = false
        settings.excludedAppleDoublePaths = ["DCIM/._A001.mov"]
        let f = try Fixture(settings: settings)
        defer { f.clean() }
        try FinderMetadataFixtures.bud1(size: 6148).write(to: f.source.appendingPathComponent(".DS_Store"))
        try Data("sidecar".utf8).write(to: f.source.appendingPathComponent("DCIM/._A001.mov"))
        let result = try f.check()
        #expect(result.skippedFinderFiles == 0)
        #expect(result.sourceDifferences.contains(.init(path: ".DS_Store", reason: .unrecorded)))
        #expect(result.sourceDifferences.contains(.init(path: "DCIM/._A001.mov", reason: .excluded)))
        #expect(result.withoutMatch?.count == 2)
        #expect(result.completeFolderCount == 0)
    }

    @Test func aSingleLongClipAdvancesWithinEachReadAndCanStopMidFile() throws {
        let f = try Fixture(payload: Data(repeating: 0x62, count: 3_145_729))
        defer { f.clean() }
        try Data("later".utf8).write(to: f.source.appendingPathComponent("late.wav"))
        let log = Mutex([CardCoverage.Progress]())
        let result = try CardCoverage.inspect(source: f.record.source, record: f.record, progress: { update in
            log.withLock { $0.append(update) }
        })
        let updates = log.withLock { $0 }
        #expect(result.withoutMatch == ["late.wav"])
        #expect(updates.first?.stage == .inventory && updates.last?.stage == .confirming)
        #expect(updates.last?.fraction == nil)
        for stage in [CardCoverage.Progress.Stage.source, .backup(0), .backup(1)] {
            let work = updates.filter { $0.stage == stage }
            #expect(work.count >= 3)
            #expect(work.allSatisfy { $0.unrecordedCount == 1 })
        }
        let fractions = updates.compactMap(\.fraction)
        #expect(fractions == fractions.sorted())
        #expect(fractions.allSatisfy { $0 >= 0 && $0 < 1 })
        let stop = Mutex(false)
        let interrupted = Mutex([Double]())
        #expect(throws: CancellationError.self) {
            try CardCoverage.inspect(source: f.record.source, record: f.record, checkCancellation: {
                if stop.withLock({ $0 }) { throw CancellationError() }
            }, progress: { update in
                if let fraction = update.fraction, fraction > 0 {
                    interrupted.withLock { $0.append(fraction) }
                    if update.stage == .source { stop.withLock { $0 = true } }
                }
            })
        }
        #expect(stop.withLock { $0 })
        // If cancellation waits for the next loop, the full source pass
        // will reach one third. Only the first chunk should be reported.
        let stoppedAt = interrupted.withLock { $0 }
        #expect(stoppedAt.count == 1)
        let firstChunk = try #require(stoppedAt.first)
        #expect(firstChunk < 0.30)
    }

    @Test func sharedStorageNeverImpliesIndependentCopies() throws {
        typealias Storage = CardCoverage.Storage
        let source = Storage.Location(volume: "card", disk: "disk1")
        let facts = Storage.assess(source: source, folders: [
            0: .init(volume: "other partition", disk: "disk1"),
            1: .init(volume: "a", disk: "disk2"),
            2: .init(volume: "b", disk: "disk2"),
            3: .init(volume: "c", disk: nil)
        ])
        #expect(facts.onSourceDrive == [0])
        #expect(facts.sharingAnotherBackup == [1, 2])
        #expect(facts.separationUnknown)
        let detached = Storage.assess(source: source, folders: [
            0: .init(volume: "d", disk: "disk2")
        ], hasUncheckedFolders: true)
        #expect(detached.separationUnknown)
        #expect(detached.onSourceDrive.isEmpty && detached.sharingAnotherBackup.isEmpty)
        let mobile = Storage.assess(source: .init(volume: "s", disk: nil), folders: [
            0: .init(volume: "d", disk: nil), 1: .init(volume: "d", disk: nil), 2: .init(volume: "s", disk: nil)
        ])
        #expect(mobile.onSourceDrive == [2])
        #expect(mobile.sharingAnotherBackup == [0, 1])
        #expect(mobile.separationUnknown)
        let mixed = Storage.assess(source: source, folders: [
            0: .init(volume: "partition", disk: "disk1"),
            1: .init(volume: "partition", disk: nil)
        ])
        #expect(mixed.onSourceDrive == [0])
        #expect(mixed.sharingAnotherBackup == [0, 1])
        #expect(mixed.separationUnknown)
        let f = try Fixture()
        defer { f.clean() }
        let result = try f.check()
        #expect(result.storage?.onSourceDrive == [0, 1])
        try FileManager.default.removeItem(at: f.drives[0])
        let partial = try f.check()
        #expect(partial.storage?.onSourceDrive == [1])
        #expect(partial.storage?.separationUnknown == true)
        #expect(partial.backups[0].status == .unavailable)
    }

    @Test func sharedGapsCountOnceAndAnEmptyCardIsNotACleanResult() throws {
        let f = try Fixture()
        defer { f.clean() }
        for i in f.drives.indices { try FileManager.default.removeItem(at: f.file(i)) }
        let missing = try f.check()
        #expect(missing.withoutMatch == [f.name])
        try FileManager.default.removeItem(at: f.clip)
        let empty = try f.check()
        #expect(empty.sourceCount == 0)
        #expect(empty.sourceDifferences == [.init(path: f.name, reason: .noLongerOnSource)])
        #expect(empty.backups.allSatisfy { $0.status == .partial })
    }

    @Test func identicalEditsToAllCopiesDoNotBecomeCoverage() throws {
        let f = try Fixture()
        defer { f.clean() }
        for url in [f.clip, f.file(0), f.file(1)] { try Data("changed".utf8).write(to: url) }
        let result = try f.check()
        #expect(result.withoutMatch == [f.name])
        #expect(result.sourceDifferences.first?.reason == .sourceChanged)
        #expect(result.backups.map(\.matched) == [0, 0])
    }

    @Test func setupPreviewNeedsARealEmptyRecording() throws {
        let f = try Fixture()
        defer { f.clean() }
        for name in ["take.wav", "slate.MXF", "still.dng", "card.BRAW", "info.xml", "._empty.mov"] {
            try Data().write(to: f.source.appendingPathComponent(name))
        }
        var preview = EmptyRecordingPreview()
        preview.observe(.init(url: f.clip, relativePath: f.name, size: 0))
        #expect(preview.count == 0)
        for entry in try CardSource.enumerateSource(base: f.source).files { preview.observe(entry) }
        #expect(preview.count == 4 && preview.examples.count == 3)
        #expect(!preview.examples.contains("info.xml"))
    }

    @Test func emptyMediaIsNeverCountedAsCovered() throws {
        let f = try Fixture(payload: Data())
        defer { f.clean() }
        let result = try f.check()
        #expect(result.sourceDifferences.first?.reason == .emptyRecording)
        #expect(result.backups.map(\.matched) == [0, 0])
    }

    @Test func failClosedOnNewerAttemptAndCancellation() throws {
        let f = try Fixture()
        defer { f.clean() }
        var newer = LocalTransferRecord(id: UUID(), createdAt: .distantPast, source: f.record.source,
            destinations: f.record.destinations, verificationMode: .quick, cameraSettings: .init(), reportSettings: .init())
        newer.state = .failed
        let selected = try #require(CardCoverage.latest(for: f.record.source, in: [newer, f.record]))
        #expect(selected.id == newer.id)
        #expect(throws: BackupRecoveryError.self) { try CardCoverage.inspect(source: f.record.source, record: selected) }
        let cancel = Mutex(false)
        #expect(throws: CancellationError.self) {
            try CardCoverage.inspect(source: f.record.source, record: f.record, checkCancellation: {
                if cancel.withLock({ $0 }) { throw CancellationError() }
            }, progress: { _ in cancel.withLock { $0 = true } })
        }
    }

    @Test func changesDuringLastDiskLookupInvalidateEarlierMatches() throws {
        let f = try Fixture()
        defer { f.clean() }
        struct DelayedLookup: PhysicalDiskIdentityProviding {
            let second: URL
            let earlyClip: URL
            func physicalDiskIdentity(for url: URL) -> String? {
                if url.lastPathComponent == second.lastPathComponent {
                    try? FileManager.default.removeItem(at: earlyClip)
                }
                return nil
            }
        }
        let provider = DelayedLookup(second: f.drives[1], earlyClip: f.file(0))
        let result = try CardCoverage.inspect(source: f.record.source, record: f.record, storageProvider: provider)
        #expect(!FileManager.default.fileExists(atPath: f.file(0).path))
        #expect(result.backups.map(\.status) == [.changedDuringCheck, .checked])
        #expect(result.backups.map(\.matched) == [0, 1])
        #expect(result.completeFolderCount == 1)
        #expect(result.storage?.onSourceDrive == [1])
        #expect(result.storage?.separationUnknown == true)
    }

    @Test func replacingAClipAtTheSamePathDuringConfirmationInvalidatesItsFolder() throws {
        let f = try Fixture()
        defer { f.clean() }
        let file = f.file(0)
        let snapshot = try CardCoverage.inspect(source: f.record.source, record: f.record, progress: { update in
            if update.stage == .confirming {
                try? Data("changed".utf8).write(to: file, options: .atomic)
            }
        })
        #expect(try Data(contentsOf: file) == Data("changed".utf8))
        #expect(snapshot.backups.map(\.status) == [.changedDuringCheck, .checked])
        #expect(snapshot.completeFolderCount == 1)
        #expect(snapshot.storage?.onSourceDrive == [1])
    }

    @Test func changesWhileReadingTheLastBackupInvalidateEarlierMatches() throws {
        let f = try Fixture()
        defer { f.clean() }
        let early = f.file(0)
        let result = try CardCoverage.inspect(source: f.record.source, record: f.record, progress: { update in
            if update.stage == .backup(1) { try? FileManager.default.removeItem(at: early) }
        })
        #expect(result.backups.map(\.status) == [.changedDuringCheck, .checked])
        #expect(result.backups.map(\.matched) == [0, 1])
        let late = f.source.appendingPathComponent("late.wav")
        #expect(throws: BackupRecoveryError.self) {
            try CardCoverage.inspect(source: f.record.source, record: f.record, progress: { update in
                if update.stage == .backup(1) { try? Data("late".utf8).write(to: late) }
            })
        }
    }
}
#endif
