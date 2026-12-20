import Foundation
import Testing
@testable import BitMatchEngine

struct PortableBackupTests {
    @Test func validateRecordedSpellingBeforeFoldingPaths() {
        let root = URL(fileURLWithPath: "/tmp/Card", isDirectory: true)
        let name = "\u{0301}clip.mov"
        #expect(RecordedBackupFile.relative("/private/tmp/Card/" + name, under: root) == name)
        for prefix in ["./", "Reel/../", "/", "Reel//"] {
            #expect(RecordedBackupFile.relative("/tmp/Card/" + prefix + name, under: root) == nil)
        }
        #expect(RecordedBackupFile.relative("/tmp/Card/" + name + "/", under: root) == nil)
    }

    @Test func importedReceiptCountsRealComponentsAndChecksTheEntireSuffix() throws {
        let f = try RecordedFixture(name: "K/clip.wav")
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        let receipt = try PortableBackup(record: record, index: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let json = String(decoding: try encoder.encode(receipt), as: UTF8.self)
        func imported(_ prefix: String, name: String = "K/clip.wav") throws -> PortableBackup {
            let modified = json.replacingOccurrences(of: "Card/K/clip.wav", with: prefix + name)
            let changed = try JSONDecoder().decode(PortableBackup.self, from: Data(modified.utf8))
            #expect(changed.files.first?.path == "K/clip.wav")
            #expect(changed.files.first?.backupPath.utf8.elementsEqual((prefix + name).utf8) == true)
            return changed
        }
        let atLimit = String(repeating: "\u{0301}a/", count: 253)
        #expect(try imported(atLimit).validate() == 8)
        #expect(try imported("Card\u{0600}/").validate() == 8)
        for prefix in ["", "Card/"] {
            let alias = try imported(prefix, name: "\u{212A}/clip.wav")
            #expect(throws: BackupRecoveryError.self) { try alias.validate() }
        }
        for prefix in ["Card/" + atLimit, "/\u{0301}Card/", "Not"] {
            let invalid = try imported(prefix)
            #expect(throws: BackupRecoveryError.self) { try invalid.validate() }
        }
        for prefix in ["Card/../\u{0301}Reel/", "Card//"] {
            let invalid = try imported(prefix)
            #expect(throws: FileOperationError.self) { try invalid.validate() }
        }
    }

    @Test func oversizedInventoriesAreIdentifiedBeforePublication() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.plannedFileCounts = [100_000, 100_001]
        #expect(!PortableBackup.exceedsFileLimit(record: record, index: 0))
        #expect(PortableBackup.exceedsFileLimit(record: record, index: 1))
        #expect(!PortableBackup.exceedsFileLimit(record: record, index: -1))
        #expect(throws: BackupRecoveryError.self) { try PortableBackup(record: record, index: 1) }
    }

    @Test func recordedSourceAliasDoesNotNeedToRemainMounted() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        let parent = f.root.appendingPathComponent("source-alias")
        let actual = f.record.source.url
        // The recovery fixture starts with both of these disconnected.
        for url in [actual, f.record.destinations[1].url] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        try FileManager.default.createSymbolicLink(at: parent, withDestinationURL: actual.deletingLastPathComponent())
        let alias = parent.appendingPathComponent(actual.lastPathComponent)
        do {
            let journal = TransferJournal(fileURL: f.journal)
            let id = try journal.enqueue(sourceURL: alias, destinationURLs: f.record.destinations.map(\.url),
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
            try journal.markRunning(id: id, sourceURL: alias)
            try journal.recordPlan(id: id, fileCounts: [1, 1])
            try journal.finish(id: id, results: f.record.results, summary: "Fixture", hadIssues: true)
        }
        try FileManager.default.removeItem(at: parent)
        let saved = try #require(TransferJournal(fileURL: f.journal).records.first)
        #expect(saved.runSourceURL?.path == alias.path)
        let receipt = try PortableBackup(record: saved, index: 0)
        #expect(receipt.files.map(\.path) == ["Sound/clip.wav"])
    }

    @Test func uppercaseHexInAnImportedReceiptChecksTheSameBytes() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        let receipt = try PortableBackup(record: record, index: 0)
        let original = try #require(receipt.files.first?.sha256)
        let json = String(decoding: try JSONEncoder().encode(receipt), as: UTF8.self)
            .replacingOccurrences(of: original, with: original.uppercased())
        let imported = try JSONDecoder().decode(PortableBackup.self, from: Data(json.utf8))
        let plan = try BackupRecoveryPlan(imported: imported, resource: record.destinations[0])
        try plan.check()
        try Data("modified".utf8).write(to: f.donorFile)
        #expect(throws: (any Error).self) { try plan.check() }
    }

    @Test func absentMacAndOtherBackup() async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        let destination = record.destinations[0].url
        let journal = f.root.appendingPathComponent("another Macintosh/history.json")
        try PortableBackup.publish(record: record, index: 0)
        #expect(throws: (any Error).self) { try PortableBackup.publish(record: record, index: 0) }
        #expect(throws: (any Error).self) { try PortableBackup.publish(record: record, index: 1) }
        let result = try ImportedBackup.scan(destination, journal: journal)
        #expect(result.added == 1 && result.rejected == 0)
        _ = try ImportedBackup.scan(destination, journal: journal)
        let index = try ImportedBackup.load(journal: journal)
        #expect(index.items.count == 1 && index.conflicts.isEmpty)
        let item = try #require(index.items.first)
        #expect(item.hadIssues)
        let data = try Data(contentsOf: destination.appendingPathComponent("Reports/" + (try PortableBackup(record: record, index: 0)).fileName))
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("bookmark") && !text.contains(f.root.lastPathComponent) && !text.contains("safeToErase"))
        let plan = try item.plan()
        try plan.check()
        // Match the app's imported recovery path. The journal argument is
        // an anchor for a sibling directory, never another imported receipt.
        let attempts = ImportedBackup.directory(journal: journal).appendingPathComponent("attempts.json")
        let output = try await plan.run(to: f.target, journal: attempts, progress: { _, _, _ in },
                                        prove: { _, _, _ in RecoveryStorage(donor: 1, target: 2) })
        #expect(output.checkedAgainst == .importedReceipt && output.copiedFromBackup == true)
        #expect(!FileManager.default.fileExists(atPath: attempts.path))
        #expect(try BackupRecoveryReceipt.history(journal: attempts, transferID: record.id).first?.id == output.id)
        let after = try ImportedBackup.load(journal: journal)
        #expect(after.rejected == 0 && after.items.count == 1 && after.conflicts.isEmpty)
        #expect(try Data(contentsOf: output.destination.appendingPathComponent("Sound/clip.wav")) == Data("original".utf8))
        #expect(!FileManager.default.fileExists(atPath: journal.path))
        try Data("changed!".utf8).write(to: f.donorFile)
        #expect(throws: (any Error).self) { try item.plan().check() }
    }

    @Test func reimportFromADifferentLocationRequiresNewReview() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        let first = record.destinations[0].url
        try PortableBackup.publish(record: record, index: 0)
        _ = try ImportedBackup.scan(first, journal: f.journal)
        let reviewed = try #require(ImportedBackup.load(journal: f.journal).items.first)
        let other = f.root.appendingPathComponent("Replacement").appendingPathComponent(first.lastPathComponent)
        try FileManager.default.createDirectory(at: other.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: first, to: other)
        _ = try ImportedBackup.scan(other, journal: f.journal)
        let current = try #require(ImportedBackup.load(journal: f.journal).items.first)
        #expect(current.id == reviewed.id)
        #expect(throws: BackupRecoveryError.self) { try reviewed.plan() }
        try current.plan().check()
    }

    @Test func tamperingAndConflictingImportsRemainSeparate() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        let destination = record.destinations[0].url
        try PortableBackup.publish(record: record, index: 0)
        _ = try ImportedBackup.scan(destination, journal: f.journal)
        let first = try #require(ImportedBackup.load(journal: f.journal).items.first)
        let url = destination.appendingPathComponent("Reports/" + (try PortableBackup(record: record, index: first.index)).fileName)
        let data = try Data(contentsOf: url)
        for broken in [Data(data.prefix(19)), Data(String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "clip.wav", with: "file.wav").utf8)] {
            try broken.write(to: url)
            let scan = try ImportedBackup.scan(destination, journal: f.journal)
            #expect(scan.rejected == 1 && scan.added == 0)
        }
        try FileManager.default.removeItem(at: url)
        record.endedAt = record.endedAt?.addingTimeInterval(3)
        try PortableBackup.publish(record: record, index: 0)
        _ = try ImportedBackup.scan(destination, journal: f.journal)
        let index = try ImportedBackup.load(journal: f.journal)
        #expect(index.items.count == 2 && index.conflicts == [record.id])
        #expect(throws: FileOperationError.self) { try first.plan() }
        #expect(!FileManager.default.fileExists(atPath: f.journal.path))
    }

    @Test func receiptRemovedWhileCheckingCannotReportAMatch() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        try PortableBackup.publish(record: record, index: 0)
        _ = try ImportedBackup.scan(record.destinations[0].url, journal: f.journal)
        let item = try #require(ImportedBackup.load(journal: f.journal).items.first)
        let plan = try item.plan()
        let entry = ImportedBackup.directory(journal: f.journal).appendingPathComponent(item.id + ".json")
        #expect(throws: FileOperationError.self) {
            try plan.check { done, total in
                if done == total { try? FileManager.default.removeItem(at: entry) }
            }
        }
        #expect(!FileManager.default.fileExists(atPath: entry.path))
        #expect(try Data(contentsOf: f.donorFile) == Data("original".utf8))
    }

    @Test(arguments: [BackupRecoveryPlan.Phase.checking, .publishing])
    func conflictingImportDuringRecoveryCannotProduceACompleteReceipt(phase: BackupRecoveryPlan.Phase) async throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        let destination = record.destinations[0].url
        try PortableBackup.publish(record: record, index: 0)
        _ = try ImportedBackup.scan(destination, journal: f.journal)
        let item = try #require(ImportedBackup.load(journal: f.journal).items.first)
        let plan = try item.plan()
        let name = try PortableBackup(record: record, index: 0).fileName
        try FileManager.default.removeItem(at: destination.appendingPathComponent("Reports/" + name))
        record.endedAt = record.endedAt?.addingTimeInterval(3)
        try PortableBackup.publish(record: record, index: 0)
        await #expect(throws: FileOperationError.self) {
            try await plan.run(to: f.target, journal: f.journal, progress: { step, done, total in
                if step == phase && done == total {
                    _ = try? ImportedBackup.scan(destination, journal: f.journal)
                }
            }, prove: { _, _, _ in RecoveryStorage(donor: 1, target: 2) })
        }
        #expect(try ImportedBackup.load(journal: f.journal).conflicts == [record.id])
        let attempt = try #require(f.attempts().first)
        #expect(!attempt.isComplete && attempt.failure != nil && attempt.publishedAt == nil)
        if phase == .checking { #expect(!FileManager.default.fileExists(atPath: attempt.destination.path)) }
        #expect(try Data(contentsOf: f.donorFile) == Data("original".utf8))
    }

    @Test func noWritesOnPartialOrQuickRecordsOrLinkedReports() throws {
        let f = try RecordedFixture()
        defer { f.clean() }
        var record = f.record
        record.endedAt = Date()
        let reports = record.destinations[0].url.appendingPathComponent("Reports")
        record.state = .interrupted
        #expect(throws: (any Error).self) { try PortableBackup.publish(record: record, index: 0) }
        record.state = .issues
        record.plannedFileCounts = [2, 2]
        #expect(throws: (any Error).self) { try PortableBackup.publish(record: record, index: 0) }
        #expect(!FileManager.default.fileExists(atPath: reports.path))
        record.plannedFileCounts = [1, 1]
        try FileManager.default.createSymbolicLink(at: reports, withDestinationURL: f.target.url)
        #expect(throws: (any Error).self) { try PortableBackup.publish(record: record, index: 0) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.target.url.path).isEmpty)
        let quick = try RecordedFixture(mode: .quick)
        defer { quick.clean() }
        var unverified = quick.record
        unverified.endedAt = Date()
        #expect(throws: (any Error).self) { try PortableBackup.publish(record: unverified, index: 0) }
    }
}
