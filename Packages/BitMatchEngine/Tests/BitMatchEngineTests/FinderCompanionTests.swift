import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

/// On exFAT and FAT cards macOS keeps a `._.DS_Store` beside a `.DS_Store`.
/// It says something about Finder's file and nothing about the footage, so it
/// goes where that file goes: both are skipped, or neither is.
@Suite(.serialized) struct FinderCompanionTests {
    private struct Card: Sendable {
        let root: URL, source: URL, backups: [URL]
        var companion: URL { source.appendingPathComponent("._.DS_Store") }
    }

    private func card(dsStore: Data = FinderMetadataFixtures.bud1(size: 6148),
                      companion: Data? = FinderMetadataFixtures.appleDouble(), _ body: @escaping @Sendable (Card) async throws -> Void) async throws {
        try await FileOperationsTestLock.shared.run {
            let root = try FinderMetadataFixtures.makeTree()
            defer { try? FileManager.default.removeItem(at: root) }
            let card = Card(root: root, source: root.appendingPathComponent("card"),
                            backups: [root.appendingPathComponent("one"), root.appendingPathComponent("two")])
            for folder in [card.source] + card.backups { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            try Data("first clip".utf8).write(to: card.source.appendingPathComponent("A001.mov"))
            try dsStore.write(to: card.source.appendingPathComponent(".DS_Store"))
            try companion?.write(to: card.companion)
            try await body(card)
        }
    }

    /// As the app does it: the setting is on, and the card is reviewed.
    private func reviewed(_ card: Card, skipsFinderFiles: Bool = true) -> CameraLabelSettings {
        var settings = CameraLabelSettings()
        settings.excludedAppleDoublePaths = []
        settings.skipFinderViewFiles = skipsFinderFiles
        return settings.reviewingAppleDoubles(on: card.source)
    }

    private func run(_ card: Card, _ settings: CameraLabelSettings,
                     during: (@Sendable () -> Void)? = nil) async throws -> FileOperation {
        let done = Mutex(false)
        return try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: card.source, destinationURLs: card.backups, verificationMode: .standard,
                                  settings: settings, estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: { row in
                guard row.success, !done.withLock({ let was = $0; $0 = true; return was }) else { return }
                during?()
            })
    }

    private func verdict(_ card: Card, _ operation: FileOperation) -> TransferCompletion.Verdict {
        TransferCompletion.verdict(
            rows: TransferCompletion.rows(from: operation), sourceFiles: operation.sourceManifest, destinations: card.backups,
            source: card.source, settings: operation.settings, mode: .standard, generateASCMHL: false, handoffIssues: [],
            reportIssue: nil, project: .init(didPersist: true, locallySafe: nil),
            skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
    }

    /// Plant: skip only `.DS_Store`. A list saved by an older version still
    /// names the companion, and with the setting off there is no list.
    @Test(arguments: ["reviewed", "older list", "setting off"])
    func itNoLongerKeepsACardFromBeingSafe(kind: String) async throws {
        try await card { card in
            var settings = reviewed(card)
            #expect(settings.excludedAppleDoublePaths == [])
            if kind == "older list" { settings.excludedAppleDoublePaths = ["._.DS_Store"] }
            if kind == "setting off" { settings.excludedAppleDoublePaths = nil }
            let operation = try await run(card, settings)
            #expect(operation.skippedFinderMetadataPaths == [".DS_Store", "._.DS_Store"].sorted())
            let result = verdict(card, operation)
            #expect(result.success, "\(result.message)")
            for backup in card.backups {
                #expect(!FileManager.default.fileExists(atPath: backup.appendingPathComponent("card/._.DS_Store").path))
            }
            let plan = TransferCompletion.ascmhlPlan(
                results: operation.results, sourceFiles: operation.sourceManifest, destinations: card.backups, source: card.source,
                settings: settings, skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
            #expect(plan.issues.isEmpty && plan.jobs.count == 2, "\(plan.issues)")

            let journal = TransferJournal(fileURL: card.root.appendingPathComponent("history.json"))
            let id = try journal.enqueue(sourceURL: card.source, destinationURLs: card.backups, verificationMode: .standard,
                                         cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1, 1])
            try journal.finish(id: id, results: TransferCompletion.rows(from: operation), summary: result.message, hadIssues: !result.success,
                               sourceFingerprint: operation.sourceFingerprint, skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
            let record = try #require(journal.records.first)
            #expect(record.state == .completed)
            #expect(TransferJournal.finderMetadataSkipsProven(record))
        }
    }

    /// Finder info followed by attributes, as macOS lays them out.
    private static func companion(attributes: Data) -> Data {
        var bytes = FinderMetadataFixtures.appleDouble() + attributes
        let length = 32 + attributes.count
        for index in 0..<4 { bytes[34 + index] = UInt8(truncatingIfNeeded: length >> (24 - 8 * index)) }
        return bytes
    }

    /// The layout macOS writes when a `.DS_Store` has an attribute.
    @Test func aCompanionWithAttributesIsSkipped() async throws {
        try await card(companion: Self.companion(attributes: Data("\0\0ATTR".utf8) + Data(repeating: 0, count: 3000))) { card in
            let operation = try await run(card, reviewed(card))
            #expect(operation.skippedFinderMetadataPaths?.count == 2)
            #expect(verdict(card, operation).success)
        }
    }

    /// Plant: judge it by its name.
    @Test(arguments: ["ordinary bytes", "resource fork", "bytes nothing accounts for", "bytes an entry claims", "more than attributes need"])
    func onlyMacOSsOwnCompanionIsSkipped(kind: String) async throws {
        let bytes = switch kind {
        case "ordinary bytes": Data(repeating: 7, count: 4096)
        case "resource fork": FinderMetadataFixtures.appleDouble(forkData: [1, 2, 3])
        case "bytes nothing accounts for": FinderMetadataFixtures.appleDouble() + Data("footage".utf8)
        case "bytes an entry claims": Self.companion(attributes: Data("  footage".utf8))
        default: Self.companion(attributes: Data("\0\0ATTR".utf8) + Data(repeating: 7, count: 70_000))
        }
        try await card(companion: bytes) { card in
            var settings = CameraLabelSettings()
            settings.excludedAppleDoublePaths = nil
            let operation = try await run(card, settings)
            #expect(operation.skippedFinderMetadataPaths == [".DS_Store"])
            #expect(verdict(card, operation).success, "it was copied and verified like any other file")
            #expect(try Data(contentsOf: card.backups[0].appendingPathComponent("card/._.DS_Store")) == bytes)
        }
        // One that holds a fork is still left out by the other setting, and then keeps the card.
        guard kind != "ordinary bytes" else { return }
        try await card(companion: bytes) { card in
            let settings = reviewed(card)
            #expect(settings.excludedAppleDoublePaths == ["._.DS_Store"])
            let operation = try await run(card, settings)
            #expect(!verdict(card, operation).success)
        }
    }

    /// Plant: skip the companion whatever its file is.
    @Test(arguments: [true, false])
    func itStaysWithAFileThatIsNotSkipped(skipsFinderFiles: Bool) async throws {
        let ordinary = Data("not Finder's file".utf8)
        try await card(dsStore: skipsFinderFiles ? ordinary : FinderMetadataFixtures.bud1(size: 6148)) { card in
            let settings = reviewed(card, skipsFinderFiles: skipsFinderFiles)
            #expect(settings.excludedAppleDoublePaths == ["._.DS_Store"])
            let operation = try await run(card, settings)
            #expect((operation.skippedFinderMetadataPaths ?? []).isEmpty)
            #expect(!verdict(card, operation).success)
        }
    }

    /// A clip's own companion keeps the present rule.
    @Test func aClipsCompanionStillKeepsTheCard() async throws {
        try await card { card in
            try FinderMetadataFixtures.appleDouble().write(to: card.source.appendingPathComponent("._A001.mov"))
            let settings = reviewed(card)
            #expect(settings.excludedAppleDoublePaths == ["._A001.mov"])
            let operation = try await run(card, settings)
            #expect(!verdict(card, operation).success)
            let gate = TransferCompletion.ProjectGate(didPersist: true, locallySafe: nil, allowsQueueContinuationForExpectedExclusions: true,
                                                      expectedExclusionQueueIdentity: .ordinaryTransfer)
            #expect(TransferCompletion.expectedExclusionQueueQualification(
                operation: operation, expectedMode: .standard, handoffIssues: [], reportIssue: nil, project: gate) == .ordinaryTransfer)
        }
    }

    /// Finder writes and removes these while a card is copied.
    /// Plant: call a new, rewritten or missing companion a changed card.
    @Test(arguments: ["new", "rewritten", "removed", "removed with its file"])
    func finderMayChangeItDuringTheCopy(kind: String) async throws {
        try await card(companion: kind == "new" ? nil : FinderMetadataFixtures.appleDouble()) { card in
            let operation = try await run(card, reviewed(card)) {
                if kind.hasPrefix("removed") { try? FileManager.default.removeItem(at: card.companion) }
                else { try? FinderMetadataFixtures.appleDouble(tail: 9).write(to: card.companion) }
                if kind == "removed with its file" { try? FileManager.default.removeItem(at: card.source.appendingPathComponent(".DS_Store")) }
            }
            let result = verdict(card, operation)
            #expect(result.success, "\(result.message)")
            // And again after the copy, when BitMatch looks at the card once more.
            try FinderMetadataFixtures.appleDouble(tail: 5).write(to: card.companion)
            let evidence = try #require(operation.liveEvidence)
            let source = try LocalTransferResource(url: card.source), backups = try card.backups.map { try LocalTransferResource(url: $0) }
            #expect(try evidence.unchanged(source: source, destinations: backups, checkCancellation: {}))
            try Data(repeating: 7, count: 4096).write(to: card.companion)
            #expect(try evidence.unchanged(source: source, destinations: backups, checkCancellation: {}) == false)
        }
    }

    /// Plant: check only `.DS_Store` again at the end.
    @Test(arguments: [true, false])
    func oneThatTurnsIntoAnotherFileDuringTheCopyFails(wasThere: Bool) async throws {
        try await card(companion: wasThere ? FinderMetadataFixtures.appleDouble() : nil) { card in
            let operation = try await run(card, reviewed(card)) { try? Data(repeating: 7, count: 4096).write(to: card.companion) }
            #expect(!verdict(card, operation).success)
        }
    }

    /// The same after the copy, while the reports are written.
    /// Plant: let any companion pass the last look at the card.
    @Test(arguments: [true, false])
    func aCompanionThatAppearsAfterTheCopyNeedsItsFile(hasFile: Bool) async throws {
        try await card(companion: nil) { card in
            let operation = try await run(card, reviewed(card))
            #expect(verdict(card, operation).success)
            let folder = card.source.appendingPathComponent("DCIM")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try FinderMetadataFixtures.appleDouble().write(to: folder.appendingPathComponent("._.DS_Store"))
            if hasFile { try FinderMetadataFixtures.bud1(size: 6148).write(to: folder.appendingPathComponent(".DS_Store")) }
            let evidence = try #require(operation.liveEvidence)
            #expect(try evidence.unchanged(source: LocalTransferResource(url: card.source),
                                           destinations: card.backups.map { try LocalTransferResource(url: $0) },
                                           checkCancellation: {}) == hasFile)
        }
    }

    /// A card queued by an older version lists both kinds of companion. Its
    /// clip companion still holds the card, and the queue still goes on.
    /// Plant: compare the older list as it is.
    @Test func anOlderListStillLetsTheQueueGoOn() async throws {
        try await card { card in
            try FinderMetadataFixtures.appleDouble().write(to: card.source.appendingPathComponent("._A001.mov"))
            var settings = CameraLabelSettings()
            settings.excludedAppleDoublePaths = ["._.DS_Store", "._A001.mov"]
            let operation = try await run(card, settings)
            let result = verdict(card, operation)
            #expect(!result.success)
            let gate = TransferCompletion.ProjectGate(didPersist: true, locallySafe: nil, allowsQueueContinuationForExpectedExclusions: true,
                                                      expectedExclusionQueueIdentity: .ordinaryTransfer)
            let qualification = TransferCompletion.expectedExclusionQueueQualification(
                operation: operation, expectedMode: .standard, handoffIssues: [], reportIssue: nil, project: gate)
            #expect(qualification == .ordinaryTransfer)
            let journal = TransferJournal(fileURL: card.root.appendingPathComponent("history.json"))
            let id = try journal.enqueue(sourceURL: card.source, destinationURLs: card.backups, verificationMode: .standard,
                                         cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1, 1])
            try journal.finish(id: id, results: TransferCompletion.rows(from: operation), summary: result.message, hadIssues: true,
                               expectedExclusionQueueQualification: qualification,
                               sourceFingerprint: operation.sourceFingerprint, skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
            #expect(TransferJournal.permitsExpectedExclusionQueueContinuation(try #require(journal.records.first)))
        }
    }

    /// Without its `.DS_Store` a new companion is just a new file.
    @Test func aNewCompanionOfNothingIsAChangedCard() async throws {
        try await card(companion: nil) { card in
            let folder = card.source.appendingPathComponent("DCIM")
            let operation = try await run(card, reviewed(card)) {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try? FinderMetadataFixtures.appleDouble().write(to: folder.appendingPathComponent("._.DS_Store"))
            }
            #expect(!verdict(card, operation).success)
        }
    }
}
