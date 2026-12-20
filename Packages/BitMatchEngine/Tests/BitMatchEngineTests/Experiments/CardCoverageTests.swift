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

        init(payload: Data = Data("footage".utf8)) throws {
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
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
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
        #expect(none.sourceCount == nil && none.withoutMatch == nil)
        #expect(none.backups.map(\.status) == [.unavailable, .unavailable])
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
            }, progress: { _, _ in cancel.withLock { $0 = true } })
        }
    }

    @Test func changesWhileReadingTheLastBackupInvalidateEarlierMatches() throws {
        let f = try Fixture()
        defer { f.clean() }
        let early = f.file(0)
        let result = try CardCoverage.inspect(source: f.record.source, record: f.record, progress: { done, _ in
            if done == 2 { try? FileManager.default.removeItem(at: early) }
        })
        #expect(result.backups.map(\.status) == [.changedDuringCheck, .checked])
        #expect(result.backups.map(\.matched) == [0, 1])
        let late = f.source.appendingPathComponent("late.wav")
        #expect(throws: BackupRecoveryError.self) {
            try CardCoverage.inspect(source: f.record.source, record: f.record, progress: { done, _ in
                if done == 2 { try? Data("late".utf8).write(to: late) }
            })
        }
    }
}
#endif
