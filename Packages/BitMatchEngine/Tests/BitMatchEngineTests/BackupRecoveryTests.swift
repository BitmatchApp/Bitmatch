import Foundation
import Testing
import CryptoKit
@testable import BitMatchEngine

struct RecordedFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("Recovery-" + UUID().uuidString)
    let record: LocalTransferRecord
    let target: LocalTransferResource
    let donorFile: URL
    var journal: URL { root.appendingPathComponent("history.json") }

    init(data: Data = Data("original".utf8), name: String = "Sound/clip.wav", mode: VerificationMode = .standard) throws {
        let card = root.appendingPathComponent("Card")
        let donor = root.appendingPathComponent("Drive 1")
        let other = root.appendingPathComponent("Drive 2")
        let replacement = root.appendingPathComponent("Drive 3")
        donorFile = donor.appendingPathComponent("Card/" + name)
        for url in [card, donorFile.deletingLastPathComponent(), other, replacement] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try data.write(to: donorFile)
        target = try LocalTransferResource(url: replacement)
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try .init(url: card),
                                         destinations: [try .init(url: donor), try .init(url: other)],
                                         verificationMode: mode, cameraSettings: .init(), reportSettings: .init())
        record.state = .issues
        record.plannedFileCounts = [1, 1]
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        record.results = [
            ResultRow(path: card.appendingPathComponent(name).path, status: ResultOutcome.verified.statusText,
                      size: Int64(data.count), checksum: digest, destination: "Drive 1", destinationPath: donorFile.path),
            ResultRow(path: card.appendingPathComponent(name).path, status: ResultOutcome.failed.statusText,
                      size: Int64(data.count), checksum: nil, destination: "Drive 2",
                      destinationPath: other.appendingPathComponent("Card/" + name).path)
        ]
        self.record = record
        // No card and no second disk are needed for recovery.
        try FileManager.default.removeItem(at: card)
        try FileManager.default.removeItem(at: other)
    }

    func clean() { try? FileManager.default.removeItem(at: root) }
    func attempts() throws -> [BackupRecoveryReceipt] {
        try BackupRecoveryReceipt.history(journal: journal, transferID: record.id)
    }
    func run(id: UUID = UUID(), progress: @escaping BackupRecoveryPlan.Progress = { _, _, _ in }) async throws -> BackupRecoveryReceipt {
        let plan = try BackupRecoveryPlan(record: record, index: 0)
        return try await plan.run(to: target, journal: journal, progress: progress, id: id,
                                  prove: { _, _, _ in RecoveryStorage(donor: 1, target: 2) })
    }
}

struct BackupRecoveryTests {
    @Test func recoveryKeepsMarkedDirectoryAndFilenameSeparate() async throws {
        let name = "Sound/\u{0301}Reel/\u{0301}clip.wav"
        let f = try RecordedFixture(name: name)
        defer { f.clean() }
        let receipt = try await f.run()
        #expect(receipt.isComplete)
        #expect(try Data(contentsOf: receipt.destination.appendingPathComponent(name)) == Data("original".utf8))
        #expect(try Data(contentsOf: f.donorFile) == Data("original".utf8))
        #expect(try f.attempts().first?.isComplete == true)
    }

    @Test func cardAbsentAndVerifiedDonor() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        #expect(try f.attempts().isEmpty)
        try BackupRecoveryPlan(record: f.record, index: 0).check()
        let receipt = try await f.run()
        #expect(receipt.isComplete)
        #expect(try Data(contentsOf: receipt.destination.appendingPathComponent("Sound/clip.wav")) == Data("original".utf8))
        #expect(try f.attempts().first?.isComplete == true)
        #expect(try !String(decoding: receipt.json(), as: UTF8.self).contains("bookmark"))
        #expect(!FileManager.default.fileExists(atPath: f.record.source.url.path))
        #expect(f.record.state == .issues)
        #expect(receipt.checkedAgainst == .localTransfer && receipt.copiedFromBackup == true)
        let data = try receipt.json()
        var old = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        old.removeValue(forKey: "checkedAgainst")
        old.removeValue(forKey: "copiedFromBackup")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let legacy = try decoder.decode(BackupRecoveryReceipt.self, from: JSONSerialization.data(withJSONObject: old))
        #expect(legacy.isComplete && legacy.checkedAgainst == nil && legacy.copiedFromBackup == nil)
    }

    @Test func incompleteConflictingOrUnverifiedEvidence() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        #expect(throws: BackupRecoveryError.self) { try BackupRecoveryPlan(record: f.record, index: 1) }
        var bad = f.record
        bad.plannedFileCounts = [2, 1]
        #expect(throws: BackupRecoveryError.self) { try BackupRecoveryPlan(record: bad, index: 0) }
        bad = f.record
        let row = bad.results[1]
        bad.results[1] = ResultRow(path: row.path, status: row.status, size: row.size, checksum: nil,
                                   destination: row.destination, destinationPath: row.destinationPath,
                                   recordedChecksumBeforeFailure: String(repeating: "0", count: 64))
        #expect(throws: BackupRecoveryError.self) { try BackupRecoveryPlan(record: bad, index: 0) }
        bad = f.record
        bad.state = .interrupted
        #expect(throws: BackupRecoveryError.self) { try BackupRecoveryPlan(record: bad, index: 0) }
        let quick = try RecordedFixture(mode: .quick)
        defer { quick.clean() }
        #expect(throws: BackupRecoveryError.self) { try BackupRecoveryPlan(record: quick.record, index: 0) }
    }

    @Test func storageProofCannotBeBypassedBySeparateFolders() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let plan = try BackupRecoveryPlan(record: f.record, index: 0)
        await #expect(throws: BackupRecoveryError.self) { try await plan.recover(to: f.target, journal: f.journal) }
        #expect(try f.attempts().first?.failure != nil)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.target.url.path).isEmpty)
    }

    @Test func sameLengthCorruptionAndSymlinkAreRefusedBeforeWrites() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        try Data("tampered".utf8).write(to: f.donorFile)
        await #expect(throws: (any Error).self) { try await f.run() }
        let other = f.root.appendingPathComponent("other.wav")
        try Data("original".utf8).write(to: other)
        try FileManager.default.removeItem(at: f.donorFile)
        try FileManager.default.createSymbolicLink(at: f.donorFile, withDestinationURL: other)
        await #expect(throws: (any Error).self) { try await f.run() }
        #expect(try f.attempts().allSatisfy { $0.donorVerifiedAt == nil && !$0.isComplete })
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.target.url.path).isEmpty)
    }

    /// Plant: in `revalidate`, drop the `ENOENT` catch.
    @Test func aCheckNamesARecordedFileThatIsGone() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let plan = try BackupRecoveryPlan(record: f.record, index: 0)
        try FileManager.default.removeItem(at: f.donorFile)
        var changed: String?
        do { try plan.check() } catch BackupRecoveryError.changed(let path) { changed = path } catch {}
        #expect(changed == "Sound/clip.wav")
    }

    enum LateEvent: CaseIterable, Sendable { case touched, rewritten, emptyFileRenumbered }

    /// The bytes matched, then the file's details moved before the check ended.
    /// Only a rewritten file is a change.
    /// Plant: in `confirmSame`, throw `.changed` for `.touched`, or drop `isSameEmptyFile`.
    @Test(arguments: LateEvent.allCases)
    func onlyARewrittenFileIsAChangeAfterItsBytesMatched(event: LateEvent) throws {
        let f = try RecordedFixture(data: Data((event == .emptyFileRenumbered ? "" : "original").utf8))
        defer { f.clean() }
        let plan = try BackupRecoveryPlan(record: f.record, index: 0)
        let root = try PinnedDestinationDirectory.open(destination: f.record.destinations[0].url,
                                                       rootComponents: [], createMissing: false)
        var stamp = try #require(try plan.revalidate(root, progress: { _, _ in }).first)
        switch event {
        case .touched:
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.donorFile.path)
        case .rewritten:
            try Data("0riginal".utf8).write(to: f.donorFile)
        case .emptyFileRenumbered:
            stamp = VerifiedFileIdentity(
                device: stamp.device, inode: stamp.inode &+ 1, size: 0,
                modificationSeconds: stamp.modificationSeconds, modificationNanoseconds: stamp.modificationNanoseconds,
                changeSeconds: stamp.changeSeconds, changeNanoseconds: stamp.changeNanoseconds)
        }
        var found: LateEvent?
        do {
            try plan.confirm(root, [stamp], donor: true)
            found = .emptyFileRenumbered
        } catch BackupRecoveryError.touched { found = .touched } catch BackupRecoveryError.changed { found = .rewritten }
        #expect(found == event)
    }

    /// Finder's file sorts before the clip, and Finder rewrites or removes it.
    /// Plant: in `revalidate`, throw at once, or only for a file that is gone;
    /// or in `isFinderFile`, leave out one of the names.
    @Test(arguments: [".DS_Store", "._Sound"])
    func aRewrittenFinderFileDoesNotHideADamagedClip(name: String) throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        let finder = f.donorFile.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(name)
        let view = Data("view".utf8)
        try view.write(to: finder)
        record.plannedFileCounts = [2, 2]
        for row in f.record.results {
            let backup = try #require(row.destinationPath).replacingOccurrences(of: "Sound/clip.wav", with: name)
            let digest = SHA256.hash(data: view).map { String(format: "%02x", $0) }.joined()
            record.results.append(ResultRow(
                path: row.path.replacingOccurrences(of: "Sound/clip.wav", with: name), status: row.status,
                size: Int64(view.count), checksum: row.checksum == nil ? nil : digest,
                destination: row.destination, destinationPath: backup))
        }
        let plan = try BackupRecoveryPlan(record: record, index: 0)
        #expect(plan.files.map(\.path) == [name, "Sound/clip.wav"])
        func changedFile() -> String? {
            do { try plan.check() } catch BackupRecoveryError.changed(let path) { return path } catch {}
            return nil
        }
        #expect(changedFile() == nil)
        try Data("View".utf8).write(to: finder)
        #expect(changedFile() == name)
        try Data("damaged!".utf8).write(to: f.donorFile)
        #expect(changedFile() == "Sound/clip.wav")
        try FileManager.default.removeItem(at: finder)
        #expect(changedFile() == "Sound/clip.wav")
        try Data("original".utf8).write(to: f.donorFile)
        #expect(changedFile() == name)
    }

    @Test func raceKeepsOtherWritersFileAndOriginalReceipt() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let first = try await f.run()
        let output = first.destination.appendingPathComponent("Sound/clip.wav")
        try Data("someone else".utf8).write(to: output)
        let id = UUID()
        let raced = f.target.url.appendingPathComponent("BitMatch Recovery " + id.uuidString)
        try FileManager.default.createDirectory(at: raced, withIntermediateDirectories: false)
        await #expect(throws: BackupRecoveryError.self) { try await f.run(id: id) }
        #expect(try Data(contentsOf: output) == Data("someone else".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: raced.path).isEmpty)
        #expect(try f.attempts().filter(\.isComplete).count == 1)
    }

    @Test(arguments: [BackupRecoveryPlan.Phase.checking, .copying, .publishing])
    func replacementRace(phase: BackupRecoveryPlan.Phase) async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let id = UUID()
        let output = f.target.url.appendingPathComponent("BitMatch Recovery " + id.uuidString + "/Sound/clip.wav")
        await #expect(throws: (any Error).self) {
            try await f.run(id: id) { current, done, _ in
                guard current == phase && done == 1 else { return }
                try? Data("tampered".utf8).write(to: phase == .checking ? f.donorFile : output, options: .atomic)
            }
        }
        let receipt = try #require(f.attempts().first)
        #expect(!receipt.isComplete && receipt.failure != nil)
        #expect((receipt.outputVerifiedAt != nil) == (phase == .publishing))
        if phase != .checking { #expect(try Data(contentsOf: output) == Data("tampered".utf8)) }
    }

    @Test func disconnectedDuringReadNeverPublishes() throws {
        let f = try RecordedFixture(data: Data(repeating: 0x62, count: 1_048_577))
        defer { f.clean() }
        let plan = try BackupRecoveryPlan(record: f.record, index: 0)
        let donor = try PinnedDestinationDirectory.open(destination: f.record.destinations[0].url,
                                                         rootComponents: [], createMissing: false)
        let file = try #require(plan.files.first)
        var reads = 0
        #expect(throws: (any Error).self) {
            _ = try file.read(from: donor, at: file.backupPath, consume: { _ in
                reads += 1
                if reads == 1 { try FileManager.default.removeItem(at: f.donorFile) }
            })
        }
        #expect(reads >= 1)
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.target.url.path).isEmpty)
    }

    // Reopen the actual on-disk evidence from each phase, as a fresh launch
    // would see it after process death. The completed folder is deliberately
    // present when these old receipts are reloaded.
    @Test(arguments: [BackupRecoveryPlan.Phase.checking, .copying, .publishing])
    func interruptedReceiptsNeverPromotedByFilePresence(phase: BackupRecoveryPlan.Phase) async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let snapshot = f.root.appendingPathComponent("Snapshot")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: false)
        let result = try await f.run { current, done, _ in
            if current == phase && (done == 0 || phase == .publishing) {
                try? FileManager.default.copyItem(at: f.root.appendingPathComponent("BackupRecovery"),
                                                  to: snapshot.appendingPathComponent("BackupRecovery"))
            }
        }
        #expect(result.isComplete)
        let stale = try BackupRecoveryReceipt.history(journal: snapshot.appendingPathComponent("history.json"),
                                                       transferID: f.record.id)
        let receipt = try #require(stale.first)
        #expect(receipt.id == result.id && !receipt.isComplete && receipt.publishedAt == nil)
        #expect((receipt.donorVerifiedAt != nil) == (phase != .checking))
        #expect((receipt.outputVerifiedAt != nil) == (phase == .publishing))
    }

    @Test func corruptedSiblingDoesNotHideValidRecovery() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let result = try await f.run()
        let dir = f.root.appendingPathComponent("BackupRecovery/" + f.record.id.uuidString)
        try Data("{".utf8).write(to: dir.appendingPathComponent("broken.json"))
        try result.json().write(to: dir.appendingPathComponent(UUID().uuidString + ".json"))
        let history = try BackupRecoveryReceipt.loadHistory(journal: f.journal, transferID: f.record.id)
        #expect(history.attempts.map(\.id) == [result.id])
        #expect(history.unreadable == 2)
    }

    @Test func originalErrorSurvivesLossOfReceiptStorage() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        do {
            _ = try await f.run { phase, count, _ in
                guard phase == .checking, count == 0 else { return }
                let dir = f.root.appendingPathComponent("BackupRecovery")
                try? FileManager.default.removeItem(at: dir)
                try? Data("blocked".utf8).write(to: dir)
                try? Data("replaced".utf8).write(to: f.donorFile)
            }
            Issue.record("A changed donor must fail")
        } catch let error as BackupRecoveryPlan.UnrecordedFailure {
            #expect(error.cause is BackupRecoveryError)
            #expect(error.localizedDescription.contains(error.cause.localizedDescription))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.target.url.path).isEmpty)
    }

    @Test(arguments: [true, false])
    func finderViewStateMustBeProven(genuine: Bool) async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let id = UUID()
        let url = f.target.url.appendingPathComponent("BitMatch Recovery " + id.uuidString + "/.DS_Store")
        let progress: BackupRecoveryPlan.Progress = { phase, _, _ in
            guard phase == .publishing else { return }
            let bytes = genuine ? FinderMetadataFixtures.bud1(size: 6148) : Data("media".utf8)
            do { try bytes.write(to: url) } catch { Issue.record("Fixture write failed") }
        }
        if genuine {
            let receipt = try await f.run(id: id, progress: progress)
            #expect(receipt.isComplete)
        } else {
            await #expect(throws: BackupRecoveryError.self) { try await f.run(id: id, progress: progress) }
            #expect(try f.attempts().first?.isComplete == false)
        }
    }

    @Test func noWritableReceiptNoDriveMutation() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        try Data("occupied".utf8).write(to: f.root.appendingPathComponent("BackupRecovery"))
        await #expect(throws: (any Error).self) { try await f.run() }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.target.url.path).isEmpty)
    }

    @Test func cancellationLeavesInterruptedEvidence() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let task = Task {
            try await f.run { phase, _, _ in
                if phase == .copying { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        let receipt = try #require(f.attempts().first)
        #expect(receipt.donorVerifiedAt != nil && receipt.outputVerifiedAt == nil && !receipt.isComplete)
        #expect(receipt.failure?.contains("Cancelled") == true)
    }
}
