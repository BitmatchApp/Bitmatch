import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

/// The journal, the expected-exclusion queue policy and the scope evidence
/// accept a skipped Finder view file (`.DS_Store`) only when the one
/// predicate, `TransferCompletion.finderMetadataSkipsProven`, proves it.
@Suite(.serialized) struct FinderMetadataJournalTests {
    private struct Fixture {
        let root: URL
        let source: URL
        let destinations: [URL]
        let settings = CameraLabelSettings()
        var journalURL: URL { root.appendingPathComponent("journal.json") }

        init() throws {
            root = try FinderMetadataFixtures.makeTree()
            source = root.appendingPathComponent("card")
            destinations = [root.appendingPathComponent("BackupA"), root.appendingPathComponent("BackupB")]
            for folder in [source] + destinations {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try Data("clip".utf8).write(to: source.appendingPathComponent("A001.mov"))
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        func output(_ relative: String, on destination: URL) -> String {
            SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: settings)
                .appendingPathComponent(relative).path
        }

        func verified(_ relative: String, on destination: URL) -> ResultRow {
            ResultRow(path: source.appendingPathComponent(relative).path,
                      status: ResultOutcome.verified.statusText, size: 4, checksum: "fixture",
                      destination: destination.lastPathComponent,
                      destinationPath: output(relative, on: destination))
        }

        func skipped(_ relative: String, on destination: URL) -> ResultRow {
            ResultRow(path: source.appendingPathComponent(relative).path,
                      status: ResultOutcome.skippedFinderMetadata.statusText, size: 6148, checksum: nil,
                      destination: destination.lastPathComponent,
                      destinationPath: output(relative, on: destination))
        }

        /// One clip verified on both backups and `.DS_Store` skipped on both.
        var provenRows: [ResultRow] {
            destinations.flatMap { [verified("A001.mov", on: $0), skipped(".DS_Store", on: $0)] }
        }

        @discardableResult
        func finish(_ journal: TransferJournal, rows: [ResultRow], plan: [Int] = [1, 1],
                    proven: [String]?, fingerprint: String) throws -> LocalTransferRecord {
            let id = try journal.enqueue(sourceURL: source, destinationURLs: destinations, verificationMode: .standard,
                                         cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false),
                                         generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: plan)
            try journal.finish(id: id, results: rows, summary: "All files copied and verified", hadIssues: false,
                               sourceFingerprint: fingerprint, skippedFinderMetadataPaths: proven)
            return try #require(journal.records.first { $0.id == id })
        }
    }

    @Test func provenFinderSkipCannotExcuseConflictingDigestsForACopiedClip() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)
        var rows = f.provenRows
        let second = rows[2]
        rows[2] = ResultRow(path: second.path, status: second.status, size: second.size, checksum: "different",
                            destination: second.destination, destinationPath: second.destinationPath)
        let record = try f.finish(journal, rows: rows, proven: [".DS_Store"], fingerprint: "conflict")
        #expect(record.state == .issues)
        #expect(record.summary.contains("Do not erase"))
    }

    @Test func skippedRowsNeedProofForLineageAndIssueCounts() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)
        var proven = try f.finish(journal, rows: f.provenRows, proven: [".DS_Store"], fingerprint: "proven")
        proven.state = .issues
        var retry = proven
        retry = LocalTransferRecord(id: UUID(), createdAt: retry.createdAt, source: retry.source,
            destinations: retry.destinations, verificationMode: .standard, cameraSettings: retry.cameraSettings,
            reportSettings: retry.reportSettings, generateASCMHL: false, retryOf: proven.id)
        #expect(TransferJournal.finderMetadataSkipsProven(proven))
        #expect(proven.issueCount == 0)
        var excluded = proven
        excluded.results.append(ResultRow(path: f.source.appendingPathComponent("._A001.mov").path,
            status: ResultOutcome.excludedAppleDouble.statusText, size: 42, checksum: nil, destination: "BackupA"))
        #expect(excluded.issueCount == 1)
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, proven]) == .noFaultObserved)
        var unproven = proven
        unproven.skippedFinderMetadataPaths = nil
        #expect(!TransferJournal.finderMetadataSkipsProven(unproven))
        #expect(unproven.issueCount == 2)
        let assessment = SourceFaultLineage.assess(for: retry, in: [retry, unproven])
        #expect(assessment == .lineageIncomplete([]))
        #expect(assessment.preventsSafeToEraseClaim)
        unproven.results = unproven.results.map { row in
            guard row.isSkippedFinderMetadata else { return row }
            return ResultRow(path: row.path, status: row.status, size: row.size, checksum: row.checksum,
                destination: row.destination, destinationPath: row.destinationPath,
                failureReason: ResultFailureReason.outOfSpace.rawValue)
        }
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, unproven]) == .lineageIncomplete([]))
    }

    @Test func queueRejectsAPathBothSelectedAndSkipped() throws {
        let f = try Fixture(); defer { f.cleanup() }
        var settings = f.settings
        settings.excludedAppleDoublePaths = ["._A001.mov"]
        let rows = f.destinations.flatMap { destination in
            [f.verified(".DS_Store", on: destination), f.skipped(".DS_Store", on: destination),
             ResultRow(path: f.source.appendingPathComponent("._A001.mov").path,
                 status: ResultOutcome.excludedAppleDouble.statusText, size: 42, checksum: nil,
                 destination: destination.lastPathComponent, destinationPath: f.output("._A001.mov", on: destination))]
        }
        #expect(TransferCompletion.exactExpectedExclusionRows(rows: rows.filter { !$0.isSkippedFinderMetadata }, source: f.source,
            destinations: f.destinations, settings: settings, plannedFileCounts: [1, 1],
            finderMetadataSkipsProven: true))
        #expect(!TransferCompletion.exactExpectedExclusionRows(rows: rows, source: f.source,
            destinations: f.destinations, settings: settings, plannedFileCounts: [1, 1],
            finderMetadataSkipsProven: true))
    }

    // MARK: - Journal

    @Test func remountedBackupIsPersistedAndProvesSavedSkips() throws {
        let f = try Fixture(); defer { f.cleanup() }
        var journal: TransferJournal? = TransferJournal(fileURL: f.journalURL)
        let id = try journal!.enqueue(sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                                     cameraSettings: f.settings, reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        let moved = f.root.appendingPathComponent("MovedBackup", isDirectory: true)
        try FileManager.default.moveItem(at: f.destinations[0], to: moved)
        let runDestinations = [moved, f.destinations[1]]
        try journal!.markRunning(id: id, sourceURL: f.source, destinationURLs: runDestinations)
        try journal!.recordPlan(id: id, fileCounts: [1, 1])
        let rows = runDestinations.flatMap { [f.verified("A001.mov", on: $0), f.skipped(".DS_Store", on: $0)] }
        try journal!.finish(id: id, results: rows, summary: "verified", hadIssues: false,
                           sourceFingerprint: "remounted-card", skippedFinderMetadataPaths: [".DS_Store"])
        journal = nil // release the history lock so a fresh journal can read the file
        let record = try #require(TransferJournal(fileURL: f.journalURL).records.first)
        #expect(record.runDestinationURLs == runDestinations)
        #expect(record.state == .completed)
        #expect(TransferJournal.finderMetadataSkipsProven(record))
        journal = TransferJournal(fileURL: f.journalURL)
        #expect(journal!.matchingVerifiedRecord(sourceFingerprint: "remounted-card") != nil)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        json.removeValue(forKey: "runDestinationURLs")
        let legacy = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.runDestinationURLs == nil)
        #expect(legacy.resultDestinationURLs == legacy.destinations.map(\.url))
    }

    @Test func remountedBackupKeepsExpectedExclusionQueueQualification() throws {
        let f = try Fixture(); defer { f.cleanup() }
        var journal: TransferJournal? = TransferJournal(fileURL: f.journalURL)
        var settings = f.settings
        settings.excludedAppleDoublePaths = ["._A001.mov"]
        let id = try journal!.enqueue(sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                                     cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        let moved = f.root.appendingPathComponent("MovedBackup", isDirectory: true)
        try FileManager.default.moveItem(at: f.destinations[0], to: moved)
        let destinations = [moved, f.destinations[1]]
        try journal!.markRunning(id: id, sourceURL: f.source, destinationURLs: destinations)
        try journal!.recordPlan(id: id, fileCounts: [1, 1])
        let rows = destinations.flatMap { destination in
            [f.verified("A001.mov", on: destination), f.skipped(".DS_Store", on: destination),
             ResultRow(path: f.source.appendingPathComponent("._A001.mov").path,
                status: ResultOutcome.excludedAppleDouble.statusText, size: 42, checksum: nil,
                destination: destination.lastPathComponent, destinationPath: f.output("._A001.mov", on: destination))]
        }
        try journal!.finish(id: id, results: rows, summary: "Selected files verified", hadIssues: true,
                           expectedExclusionQueueQualification: .ordinaryTransfer,
                           sourceFingerprint: "remounted-exclusions", skippedFinderMetadataPaths: [".DS_Store"])
        journal = nil // release the history lock so a fresh journal can read the file
        let record = try #require(TransferJournal(fileURL: f.journalURL).records.first)
        #expect(TransferJournal.finderMetadataSkipsProven(record))
        #expect(TransferJournal.permitsExpectedExclusionQueueContinuation(record))
    }

    @Test(arguments: [".DS_Store", "\u{0301}Reel/.DS_Store"])
    func savedProofUsesRunSourceNameAndWorksOffline(skip: String) throws {
        let f = try Fixture(); defer { f.cleanup() }
        let runSource = f.root.appendingPathComponent("TodayCard", isDirectory: true)
        // The journal only accepts a directory, not a symlink as the selected
        // resource. Keep a differently named alias for the row spelling.
        try FileManager.default.moveItem(at: f.source, to: runSource)
        try FileManager.default.createSymbolicLink(at: f.source, withDestinationURL: runSource)
        var journal: TransferJournal? = TransferJournal(fileURL: f.journalURL)
        let id = try journal!.enqueue(sourceURL: runSource, destinationURLs: f.destinations, verificationMode: .standard,
                                     cameraSettings: f.settings, reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        try journal!.markRunning(id: id, sourceURL: runSource)
        try journal!.recordPlan(id: id, fileCounts: [1, 1])
        let rows = f.destinations.flatMap { destination in
            ["A001.mov", skip].map { name in
                ResultRow(path: f.source.appendingPathComponent(name).path,
                          status: name == skip ? ResultOutcome.skippedFinderMetadata.statusText : ResultOutcome.verified.statusText,
                          size: 4, checksum: name == skip ? nil : "fixture", destination: destination.lastPathComponent,
                          destinationPath: destination.appendingPathComponent("TodayCard/" + name).path)
            }
        }
        try journal!.finish(id: id, results: rows, summary: "verified", hadIssues: false,
                           sourceFingerprint: "card", skippedFinderMetadataPaths: [skip])
        let record = try #require(journal!.records.first)
        #expect(record.state == .completed)
        #expect(record.runSourceURL == runSource)
        for destination in f.destinations { try FileManager.default.removeItem(at: destination) }
        try FileManager.default.removeItem(at: f.source)
        try FileManager.default.removeItem(at: runSource)
        #expect(TransferJournal.finderMetadataSkipsProven(record))
        journal = nil
        let reloaded = try #require(TransferJournal(fileURL: f.journalURL).records.first)
        #expect(reloaded.runSourceURL == runSource)
        #expect(TransferJournal.finderMetadataSkipsProven(reloaded))
    }

    @Test func equivalentSpellingCannotSupplyAnotherFilesSkipProof() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)
        let rows = f.destinations.flatMap { [f.verified("A001.mov", on: $0), f.skipped("K/.DS_Store", on: $0)] }
        var record = try f.finish(journal, rows: rows, proven: ["K/.DS_Store"], fingerprint: "spelling")
        #expect(TransferJournal.finderMetadataSkipsProven(record))
        record.skippedFinderMetadataPaths = ["\u{212A}/.DS_Store"]
        #expect(!TransferJournal.finderMetadataSkipsProven(record))
    }

    @Test func aRecordWithProvenSkipsMatchesAsVerified() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)
        let record = try f.finish(journal, rows: f.provenRows, proven: [".DS_Store"], fingerprint: "card")
        #expect(record.skippedFinderMetadataPaths == [".DS_Store"])
        #expect(record.state == .completed, "a proven skip is not an issue: \(record.summary)")
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "card")?.id == record.id)
    }

    @Test func aRecordWithAnUnprovenSkippedRowDoesNotMatch() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)

        // Hand-edited status text with no proven list.
        let unproven = try f.finish(journal, rows: f.provenRows, proven: nil, fingerprint: "no-proof")
        #expect(unproven.state == .issues)
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "no-proof") == nil)

        // The proven list names a path with no row on one backup.
        let missing = f.destinations.flatMap { [f.verified("A001.mov", on: $0)] } + [f.skipped(".DS_Store", on: f.destinations[0])]
        let partial = try f.finish(journal, rows: missing, proven: [".DS_Store"], fingerprint: "missing-row")
        #expect(partial.state == .issues)
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "missing-row") == nil)

        // A plan that counted the skipped file is not covered by the selected rows,
        // so the record's own skipped rows cannot stand in for the manifest.
        try f.finish(journal, rows: f.provenRows, plan: [2, 2], proven: [".DS_Store"], fingerprint: "long-plan")
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "long-plan") == nil)

        // A proven path whose rows the final gate turned into failures.
        let failed = f.destinations.flatMap { destination -> [ResultRow] in
            let row = ResultRow(path: f.source.appendingPathComponent(".DS_Store").path, status: "❌ Failed",
                                size: 6148, checksum: nil, destination: destination.lastPathComponent,
                                destinationPath: f.output(".DS_Store", on: destination),
                                failureReason: ResultFailureReason.sourceUnstable.rawValue)
            return [f.verified("A001.mov", on: destination), row]
        }
        try f.finish(journal, rows: failed, proven: [".DS_Store"], fingerprint: "gate-failed")
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "gate-failed") == nil)
    }

    @Test func damagedReadbackCannotAdvertiseAnEarlierBackup() throws {
        let f = try Fixture(); defer { f.cleanup() }
        do {
            let journal = TransferJournal(fileURL: f.journalURL)
            let rows = f.destinations.map { f.verified("A001.mov", on: $0) }
            let completed = try f.finish(journal, rows: rows, proven: nil, fingerprint: "card")
            #expect(journal.matchingVerifiedRecord(sourceFingerprint: "card")?.id == completed.id)
        }
        let data = try Data(contentsOf: f.journalURL)
        let original = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        for change in ["missing", "conflict", "duplicateRoot", "failedRecopy", "readFailure", "missingRoot"] {
            var edited = original
            var saved = try #require(edited[0]["results"] as? [[String: Any]])
            switch change {
            case "missing": saved[1].removeValue(forKey: "checksum")
            case "conflict": saved[1]["checksum"] = "different"
            case "failedRecopy": saved[1]["recopyOutcome"] = "stillFailed"
            case "readFailure": saved[1]["failureReason"] = "sourceReadFailed"
            case "duplicateRoot": edited[0]["runDestinationURLs"] = Array(repeating: f.destinations[0].absoluteString, count: 2)
            default:
                edited[0]["runDestinationURLs"] = [f.destinations[0].absoluteString]
                edited[0]["plannedFileCounts"] = [1]
                saved.removeLast()
            }
            edited[0]["results"] = saved
            try JSONSerialization.data(withJSONObject: edited).write(to: f.journalURL)
            let restored = TransferJournal(fileURL: f.journalURL)
            #expect(restored.records.first?.state == .completed)
            #expect(restored.matchingVerifiedRecord(sourceFingerprint: "card") == nil, "Unexpected match after \(change)")
        }
    }

    @Test func distinctSourcesCannotClaimOneOutputTwice() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)
        let rows = f.destinations.flatMap { destination -> [ResultRow] in
            let first = f.verified("A001.mov", on: destination)
            let second = f.verified("A002.mov", on: destination)
            return [first, ResultRow(path: second.path, status: second.status, size: second.size,
                                     checksum: second.checksum, destination: second.destination,
                                     destinationPath: first.destinationPath)]
        }
        let record = try f.finish(journal, rows: rows, plan: [2, 2], proven: nil, fingerprint: "card")
        #expect(record.state == .issues)
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "card") == nil)
    }

    @Test func aHandEditedCompletedRecordWithoutProofDoesNotMatch() throws {
        let f = try Fixture(); defer { f.cleanup() }
        do {
            let journal = TransferJournal(fileURL: f.journalURL)
            try f.finish(journal, rows: f.provenRows, proven: [".DS_Store"], fingerprint: "card")
            #expect(journal.matchingVerifiedRecord(sourceFingerprint: "card") != nil)
        }
        let data = try Data(contentsOf: f.journalURL)
        var objects = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        objects[0].removeValue(forKey: "skippedFinderMetadataPaths")
        #expect(objects[0]["state"] as? String == "completed")
        try JSONSerialization.data(withJSONObject: objects).write(to: f.journalURL)
        let edited = TransferJournal(fileURL: f.journalURL)
        #expect(edited.records.first?.state == .completed)
        #expect(edited.matchingVerifiedRecord(sourceFingerprint: "card") == nil)

        objects[0]["skippedFinderMetadataPaths"] = ["DCIM/.DS_Store"]
        try JSONSerialization.data(withJSONObject: objects).write(to: f.journalURL)
        #expect(TransferJournal(fileURL: f.journalURL).matchingVerifiedRecord(sourceFingerprint: "card") == nil)
    }

    /// A checked-in 0.2.14-era journal, written by hand from the pre-Task-2
    /// keys (no `skippedFinderMetadataPaths`, no `skipFinderViewFiles`): the
    /// `.DS_Store` was copied and verified like any file on two backups, and
    /// the record keeps its verdict.
    @Test func aZeroPointTwoFixtureKeepsItsVerdict() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let fixture = try #require(Bundle.module.resourceURL)
            .appendingPathComponent("Fixtures/JournalCompatibility/record-0.2.14-verified.json")
        let text = try String(contentsOf: fixture, encoding: .utf8)
        #expect(!text.contains("skippedFinderMetadataPaths"))
        #expect(!text.contains("skipFinderViewFiles"))
        try FileManager.default.copyItem(at: fixture, to: f.journalURL)

        let old = TransferJournal(fileURL: f.journalURL)
        let record = try #require(old.records.first)
        #expect(record.skippedFinderMetadataPaths == nil)
        #expect(record.runSourceURL == nil)
        #expect(record.cameraSettings.skipFinderViewFiles, "a missing toggle decodes as on")
        #expect(record.state == .completed)
        #expect(record.plannedFileCounts == [2, 2])
        #expect(record.results.count == 4)
        #expect(record.results.allSatisfy { $0.isVerifiedStatus })
        #expect(TransferJournal.finderMetadataSkipsProven(record), "no skipped row and no list: nothing to prove")
        #expect(old.matchingVerifiedRecord(sourceFingerprint: "fixture-0.2.14-card")?.id == record.id)
    }

    /// The rebuilt-manifest gate on its own: rows and list consistent, but no
    /// saved plan, so the record's rows cannot stand in for the manifest.
    @Test func aRecordWithoutAPlanCannotProveItsSkips() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)
        let record = try f.finish(journal, rows: f.provenRows, proven: [".DS_Store"], fingerprint: "card")
        #expect(TransferJournal.finderMetadataSkipsProven(record))
        var withoutPlan = record
        withoutPlan.plannedFileCounts = nil
        #expect(!TransferJournal.finderMetadataSkipsProven(withoutPlan))
        var shortPlan = record
        shortPlan.plannedFileCounts = [2, 2]
        #expect(!TransferJournal.finderMetadataSkipsProven(shortPlan))
    }

    /// The journal's own safety net, apart from `hadIssues`: an unproven
    /// list, or a record where nothing was copied, is never `.completed`.
    @Test func finishIsIssuesWhenSkipsAreUnprovenOrNothingWasCopied() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)

        // Every row verified, but the proven list names a file with no row.
        let clipsOnly = f.destinations.map { f.verified("A001.mov", on: $0) }
        let unproven = try f.finish(journal, rows: clipsOnly, proven: [".DS_Store"], fingerprint: "no-skip-row")
        #expect(!TransferJournal.finderMetadataSkipsProven(unproven))
        #expect(unproven.state == .issues)

        // Proven skips and nothing else: no file was copied.
        let skipsOnly = f.destinations.map { f.skipped(".DS_Store", on: $0) }
        let nothing = try f.finish(journal, rows: skipsOnly, plan: [0, 0], proven: [".DS_Store"], fingerprint: "skips-only")
        #expect(TransferJournal.finderMetadataSkipsProven(nothing))
        #expect(nothing.state == .issues)
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "skips-only") == nil)
    }

    /// A skipped `.DS_Store` that stopped being a Finder view file mid-run
    /// fails at the final gate. It was never in the saved plan, so the
    /// record keeps the verdict's words ("the card changed"), not a
    /// generic "results are incomplete".
    @Test(arguments: [".DS_Store", "\u{0301}Reel/.DS_Store", "K/.DS_Store"])
    func aGateFailedSkipKeepsTheVerdictsSummary(skip: String) throws {
        let f = try Fixture(); defer { f.cleanup() }
        let journal = TransferJournal(fileURL: f.journalURL)
        let rows = f.destinations.flatMap { destination -> [ResultRow] in
            [f.verified("A001.mov", on: destination),
             ResultRow(path: f.source.appendingPathComponent(skip).path, status: ResultOutcome.failed.statusText,
                       size: 6148, checksum: nil, destination: destination.lastPathComponent,
                       destinationPath: f.output(skip, on: destination),
                       failureReason: ResultFailureReason.sourceUnstable.rawValue)]
        }
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                                     cameraSettings: f.settings, reportSettings: ReportPrefs(makeReport: false),
                                     generateASCMHL: false)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1, 1])
        let verdict = "2 files failed; the card changed or could not be read consistently. Keep the card"
        try journal.finish(id: id, results: rows, summary: verdict, hadIssues: true,
                           sourceFingerprint: "changed", skippedFinderMetadataPaths: [skip])
        let record = try #require(journal.records.first { $0.id == id })
        #expect(record.state == .issues)
        #expect(record.summary == verdict)
        #expect(!TransferJournal.finderMetadataSkipsProven(record))
        #expect(TransferJournal.plannedRows(record).count == 2)
        var unproven = record
        unproven.skippedFinderMetadataPaths = ["\u{212A}/.DS_Store"]
        // Even the canonically equivalent Kelvin sign must not excuse a different recorded path.
        #expect(TransferJournal.plannedRows(unproven).count == 4)
    }

    /// The saved-record queue check asks the proof even when no skipped row
    /// remains: a proven list with no rows behind it is not a clean record.
    @Test func theQueueRowCheckConsultsTheProofWithNoSkippedRow() throws {
        let f = try Fixture(); defer { f.cleanup() }
        var settings = f.settings
        settings.excludedAppleDoublePaths = ["._A001.mov"]
        let rows = f.destinations.flatMap { destination -> [ResultRow] in
            [f.verified("A001.mov", on: destination),
             ResultRow(path: f.source.appendingPathComponent("._A001.mov").path,
                       status: ResultOutcome.excludedAppleDouble.statusText, size: 42, checksum: nil,
                       destination: destination.lastPathComponent,
                       destinationPath: f.output("._A001.mov", on: destination))]
        }
        #expect(TransferCompletion.exactExpectedExclusionRows(
            rows: rows, source: f.source, destinations: f.destinations, settings: settings,
            plannedFileCounts: [1, 1], finderMetadataSkipsProven: true))
        #expect(!TransferCompletion.exactExpectedExclusionRows(
            rows: rows, source: f.source, destinations: f.destinations, settings: settings,
            plannedFileCounts: [1, 1], finderMetadataSkipsProven: false))
    }

    /// A queued card remounted at another path ("card 1"): the run's rows carry
    /// the path it was read at, the record keeps the path it was queued at.
    /// The proof follows the rows.
    @Test func aRemountedCardsRecordStillProvesItsSkips() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let mounted = f.root.appendingPathComponent("card 1")
        func row(_ relative: String, on destination: URL, skipped: Bool) -> ResultRow {
            ResultRow(path: mounted.appendingPathComponent(relative).path,
                      status: skipped ? ResultOutcome.skippedFinderMetadata.statusText : ResultOutcome.verified.statusText,
                      size: skipped ? 6148 : 4, checksum: skipped ? nil : "fixture",
                      destination: destination.lastPathComponent,
                      destinationPath: SafetyValidator.resolvedDestinationRoot(
                        source: mounted, destination: destination, settings: f.settings)
                        .appendingPathComponent(relative).path)
        }
        let rows = f.destinations.flatMap { [row("A001.mov", on: $0, skipped: false), row(".DS_Store", on: $0, skipped: true)] }
        var journal: TransferJournal? = TransferJournal(fileURL: f.journalURL)
        let id = try journal!.enqueue(sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                                     cameraSettings: f.settings, reportSettings: ReportPrefs(makeReport: false),
                                     generateASCMHL: false)
        // Moving the same folder models a resolved bookmark at a new mount
        // path while retaining the identity checked by markRunning.
        try FileManager.default.moveItem(at: f.source, to: mounted)
        try journal!.markRunning(id: id, sourceURL: mounted)
        try journal!.recordPlan(id: id, fileCounts: [1, 1])
        try journal!.finish(id: id, results: rows, summary: "verified", hadIssues: false,
                           sourceFingerprint: "remounted", skippedFinderMetadataPaths: [".DS_Store"])
        let record = try #require(journal!.records.first { $0.id == id })
        #expect(record.source.url.lastPathComponent == "card")
        #expect(record.runSourceURL == mounted)
        #expect(TransferJournal.finderMetadataSkipsProven(record))
        #expect(record.state == .completed, "\(record.summary)")
        journal = nil // release the history lock so a fresh journal can read the file
        let reloaded = try #require(TransferJournal(fileURL: f.journalURL).records.first { $0.id == id })
        #expect(reloaded.runSourceURL == mounted)
        #expect(TransferJournal.finderMetadataSkipsProven(reloaded))
        var legacy = reloaded
        legacy.runSourceURL = nil
        #expect(TransferJournal.finderMetadataSkipsProven(legacy), "older records use the row source")
        var wrongRunSource = reloaded
        wrongRunSource.runSourceURL = f.source
        #expect(!TransferJournal.finderMetadataSkipsProven(wrongRunSource), "output naming must match the run source")

        journal = TransferJournal(fileURL: f.journalURL)
        // Rows that do not agree on one card root prove nothing.
        try FileManager.default.moveItem(at: mounted, to: f.source)
        var split = rows
        split[0] = f.verified("A001.mov", on: f.destinations[0])
        let mixed = try f.finish(journal!, rows: split, proven: [".DS_Store"], fingerprint: "mixed")
        #expect(!TransferJournal.finderMetadataSkipsProven(mixed))
    }

    // MARK: - Real runs

    private func writeCard(_ f: Fixture, appleDouble: Bool) throws {
        try FinderMetadataFixtures.bud1(size: 6148).write(to: f.source.appendingPathComponent(".DS_Store"))
        guard appleDouble else { return }
        var bytes = [UInt8](repeating: 0, count: 42)
        func put(_ value: UInt32, _ offset: Int) {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        put(0x00051607, 0); put(0x00020000, 4); bytes[25] = 1
        put(2, 26); put(38, 30); put(4, 34)
        try Data(bytes).write(to: f.source.appendingPathComponent("._A001.mov"))
    }

    private func run(_ f: Fixture, settings: CameraLabelSettings) async throws -> (FileOperation, [Int]?) {
        let totals = Mutex<[Int]?>(nil)
        let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                                  settings: settings, estimatedTotalBytes: nil,
                                  progressCallback: { update in
                                      if let counts = update.perDestinationTotals {
                                          totals.withLock { if $0 == nil { $0 = counts } }
                                      }
                                  }, onFileResult: nil)
        return (operation, totals.withLock { $0 })
    }

    @Test func aRealRunRecordsAPlanWithoutSkippedFilesAndMatches() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try Fixture(); defer { f.cleanup() }
            try writeCard(f, appleDouble: false)
            let (operation, plan) = try await run(f, settings: f.settings)
            #expect(operation.skippedFinderMetadataPaths == [".DS_Store"])
            #expect(plan == [1, 1], "the planned counts leave out the skipped .DS_Store")

            let journal = TransferJournal(fileURL: f.journalURL)
            let id = try journal.enqueue(sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                                         cameraSettings: f.settings, reportSettings: ReportPrefs(makeReport: false),
                                         generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: try #require(plan))
            try journal.finish(id: id, results: TransferCompletion.rows(from: operation), summary: "Done", hadIssues: false,
                               sourceFingerprint: operation.sourceFingerprint,
                               skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
            let fingerprint = try #require(operation.sourceFingerprint)
            #expect(journal.records.first?.state == .completed)
            #expect(journal.matchingVerifiedRecord(sourceFingerprint: fingerprint)?.id == id)
        }
    }

    @Test func mixedAppleDoubleAndSkipsStillQualifiesTheQueue() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try Fixture(); defer { f.cleanup() }
            try writeCard(f, appleDouble: true)
            var settings = f.settings
            settings.excludedAppleDoublePaths = ["._A001.mov"]
            let (operation, plan) = try await run(f, settings: settings)
            #expect(operation.skippedFinderMetadataPaths == [".DS_Store"])
            #expect(operation.reviewedAppleDoubleExclusionPaths == ["._A001.mov"])
            #expect(plan == [1, 1])
            let ordinary = TransferCompletion.ProjectGate(
                didPersist: true, locallySafe: nil, allowsQueueContinuationForExpectedExclusions: true,
                expectedExclusionQueueIdentity: .ordinaryTransfer)
            let qualification = TransferCompletion.expectedExclusionQueueQualification(
                operation: operation, expectedMode: .standard, handoffIssues: [], reportIssue: nil, project: ordinary)
            #expect(qualification == .ordinaryTransfer)

            // Never safe: the AppleDouble rule is separate and unchanged.
            let rows = TransferCompletion.rows(from: operation)
            let verdict = TransferCompletion.verdict(
                rows: rows, sourceFiles: operation.sourceManifest, destinations: f.destinations, source: f.source,
                settings: settings, mode: .standard, generateASCMHL: false, handoffIssues: [], reportIssue: nil,
                project: ordinary, skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
            #expect(!verdict.success)
            #expect(verdict.message.contains("whole card is not backed up"))

            // The queue rechecks the saved record, without the card.
            let journal = TransferJournal(fileURL: f.journalURL)
            let id = try journal.enqueue(sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                                         cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false),
                                         generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: try #require(plan))
            try journal.finish(id: id, results: rows, summary: verdict.message, hadIssues: !verdict.success,
                               expectedExclusionQueueQualification: qualification,
                               sourceFingerprint: operation.sourceFingerprint,
                               skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
            let record = try #require(journal.records.first { $0.id == id })
            #expect(record.state == .issues)
            #expect(record.expectedExclusionQueueQualification == .ordinaryTransfer)
            #expect(TransferJournal.permitsExpectedExclusionQueueContinuation(record))
            #expect(journal.matchingVerifiedRecord(sourceFingerprint: try #require(operation.sourceFingerprint)) == nil)

            // Without the proven list the skipped rows do not stand.
            var unproven = record
            unproven.skippedFinderMetadataPaths = nil
            #expect(!TransferJournal.permitsExpectedExclusionQueueContinuation(unproven))
            var withoutList = operation
            withoutList.skippedFinderMetadataPaths = nil
            #expect(TransferCompletion.expectedExclusionQueueQualification(
                operation: withoutList, expectedMode: .standard, handoffIssues: [], reportIssue: nil, project: ordinary) == nil)
            var noManifest = FileOperation(
                sourceURL: operation.sourceURL, destinationURLs: operation.destinationURLs, startTime: operation.startTime,
                endTime: operation.endTime, results: operation.results, sourceManifest: operation.sourceManifest?.filter {
                    $0.lastPathComponent != ".DS_Store"
                }, sourceFingerprint: operation.sourceFingerprint, verificationMode: operation.verificationMode,
                settings: operation.settings, estimatedTotalBytes: nil)
            noManifest.reviewedAppleDoubleExclusionPaths = operation.reviewedAppleDoubleExclusionPaths
            noManifest.skippedFinderMetadataPaths = operation.skippedFinderMetadataPaths
            #expect(TransferCompletion.expectedExclusionQueueQualification(
                operation: noManifest, expectedMode: .standard, handoffIssues: [], reportIssue: nil, project: ordinary) == nil,
                "a skipped path that is not on the card's manifest is not proven")

            // Unproven skips with an AppleDouble exclusion still say the whole card is not backed up.
            let unprovenVerdict = TransferCompletion.verdict(
                rows: rows, sourceFiles: operation.sourceManifest, destinations: f.destinations, source: f.source,
                settings: settings, mode: .standard, generateASCMHL: false, handoffIssues: [], reportIssue: nil,
                project: ordinary, skippedFinderMetadataPaths: nil)
            #expect(!unprovenVerdict.success)
            #expect(unprovenVerdict.message.contains("Skipped-file records do not match this run"))
            #expect(unprovenVerdict.message.contains("Keep the source: the whole card is not backed up"))
        }
    }

    // MARK: - Scope evidence

    @Test func scopeEvidenceCountsSkips() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let rows = f.destinations.flatMap {
            [f.verified("A001.mov", on: $0), f.skipped(".DS_Store", on: $0), f.skipped("DCIM/.DS_Store", on: $0)]
        }
        let scope = VerificationScopeEvidence(selectedMode: .standard, results: rows, skipFinderViewFiles: true)
        #expect(scope.recordedSkippedFinderMetadata == 2)
        #expect(scope.recordedExcludedSourceFiles == 0)
        #expect(scope.recordedSelectedSourceFiles == 1)
        #expect(scope.recordedSelectedResults == 2)
        #expect(scope.exclusionLine == nil)
        // The report's line for the skips: never AppleDouble's wording.
        let line = try #require(TransferCompletion.finderMetadataSkipSummary(results: rows, skipsProven: true))
        #expect(line == "2 Finder view files (.DS_Store) skipped: not card content; Finder recreates them")
        #expect(!line.contains("whole card"))
        #expect(!line.contains("excluded"))
        #expect(scope.hasConsistentRecordedCounts)

        let oneRows = [f.verified("A001.mov", on: f.destinations[0]), f.skipped(".DS_Store", on: f.destinations[0])]
        #expect(VerificationScopeEvidence(selectedMode: .standard, results: oneRows).recordedSkippedFinderMetadata == 1)
        #expect(TransferCompletion.finderMetadataSkipSummary(results: oneRows, skipsProven: true)
            == "1 Finder view file (.DS_Store) skipped: not card content; Finder recreates them")
        let noSkips = [f.verified("A001.mov", on: f.destinations[0])]
        #expect(VerificationScopeEvidence(selectedMode: .standard, results: noSkips).recordedSkippedFinderMetadata == 0)
        #expect(TransferCompletion.finderMetadataSkipSummary(results: noSkips, skipsProven: true) == nil)
    }

    @Test func scopeEvidenceFromAnOlderReportDecodesWithNoSkips() throws {
        let f = try Fixture(); defer { f.cleanup() }
        let scope = VerificationScopeEvidence(selectedMode: .standard, results: [f.verified("A001.mov", on: f.destinations[0])])
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(scope)) as? [String: Any])
        #expect(object["recordedSkippedFinderMetadata"] == nil, "a run with no skip writes the keys it wrote before")
        let skipped = VerificationScopeEvidence(selectedMode: .standard, results: [
            f.verified("A001.mov", on: f.destinations[0]), f.skipped(".DS_Store", on: f.destinations[0])])
        let roundTrip = try JSONDecoder().decode(VerificationScopeEvidence.self, from: JSONEncoder().encode(skipped))
        #expect(roundTrip.recordedSkippedFinderMetadata == 1)
        let old = try JSONDecoder().decode(VerificationScopeEvidence.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(old.recordedSkippedFinderMetadata == 0)
        #expect(old.hasConsistentRecordedCounts)
        object["recordedSkippedFinderMetadata"] = -1
        let negative = try JSONDecoder().decode(VerificationScopeEvidence.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(!negative.hasConsistentRecordedCounts)
    }
}
