import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

struct QueueAdmissionTests {
    private func fixture() throws -> (root: URL, source: URL, backup: URL, journal: TransferJournal) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-admission-\(UUID())")
        let source = root.appendingPathComponent("reader-a/NO NAME")
        let backup = root.appendingPathComponent("Backup")
        for url in [source, backup] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        try Data("source remains untouched".utf8).write(to: source.appendingPathComponent("clip.mov"))
        return (root, source, backup, TransferJournal(fileURL: root.appendingPathComponent("journal.json")))
    }

    @Test(arguments: [true, false])
    func replacementAtStartIsRefused(replaceSource: Bool) throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.journal.enqueue(sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
                                      cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        let access = try f.journal.prepareToRun(id: id)
        defer { access.release() }
        let selected = replaceSource ? access.sourceURL : access.destinationURLs[0]
        try FileManager.default.moveItem(at: selected, to: f.root.appendingPathComponent("original"))
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) {
            try f.journal.markRunning(id: id, sourceURL: access.sourceURL, destinationURLs: access.destinationURLs)
        }
        #expect(f.journal.records.first?.state == .queued)
        #expect(f.journal.records.first?.startedAt == nil)
    }

    @Test(arguments: ["NO NAME", "no name", "nested", "sibling", "same-source"])
    func queuedOutputMatrix(caseName: String) throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let second = caseName == "same-source" ? f.source : f.root.appendingPathComponent("reader-b/\(caseName)")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let firstID = try f.journal.enqueue(sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
                                           cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        var settings = CameraLabelSettings()
        if caseName == "nested" { settings.destinationPathComponents = ["NO NAME", "nested"] }
        try f.journal.enqueue(sourceURL: second, destinationURLs: [f.backup], verificationMode: .standard,
                              cameraSettings: settings, reportSettings: ReportPrefs())
        if ["sibling", "same-source"].contains(caseName) {
            try f.journal.markRunning(id: firstID)
            #expect(f.journal.records.first { $0.id == firstID }?.state == .running)
        } else {
            #expect(throws: (any Error).self) { try f.journal.markRunning(id: firstID) }
            #expect(f.journal.records.allSatisfy { $0.state == .queued })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.backup.path).isEmpty)
        #expect(try String(contentsOf: f.source.appendingPathComponent("clip.mov"), encoding: .utf8) == "source remains untouched")
    }

    /// A dead network drive can hold up the reading of another waiting card's
    /// drives. History has to stay readable meanwhile, or the app freezes.
    /// Plant: in `TransferJournal.markRunning`, read the other cards' outputs inside `commit`.
    @Test func historyStaysReadableWhileAnotherCardsDrivesAreRead() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let other = f.root.appendingPathComponent("reader-b/B001")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let box = Mutex<(journal: TransferJournal?, answers: [Bool])>((nil, []))
        let journal = TransferJournal(fileURL: f.root.appendingPathComponent("second.json"), beforeQueueOutputLookup: {
            guard let journal = box.withLock({ $0.journal }) else { return }
            let answered = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                _ = journal.records
                answered.signal()
            }
            let inTime = answered.wait(timeout: .now() + 5) == .success
            box.withLock { $0.answers.append(inTime) }
        })
        box.withLock { $0.journal = journal }
        defer { box.withLock { $0.journal = nil } }
        let first = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
                                        cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.enqueue(sourceURL: other, destinationURLs: [f.backup], verificationMode: .standard,
                            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.markRunning(id: first)
        let answers = box.withLock { $0.answers }
        #expect(answers == [true])
        #expect(journal.records.first { $0.id == first }?.state == .running)
    }

    /// Plant: in `TransferJournal.markRunning`, skip a neighbor whose outputs were not read.
    @Test func aCardAddedWhileDrivesAreReadStillCountsAsACollision() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let sibling = f.root.appendingPathComponent("reader-b/B001")
        let sameName = f.root.appendingPathComponent("reader-c/NO NAME")
        for url in [sibling, sameName] { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        let box = Mutex<TransferJournal?>(nil)
        let journal = TransferJournal(fileURL: f.root.appendingPathComponent("second.json"), beforeQueueOutputLookup: {
            // Only during the first lookup.
            guard let journal = box.withLock({ held in defer { held = nil }; return held }) else { return }
            _ = try? journal.enqueue(sourceURL: sameName, destinationURLs: [f.backup], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        })
        box.withLock { $0 = journal }
        let first = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
                                        cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.enqueue(sourceURL: sibling, destinationURLs: [f.backup], verificationMode: .standard,
                            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        #expect(throws: FileOperationError.self) { try journal.markRunning(id: first) }
        #expect(journal.records.count == 3)
        #expect(journal.records.allSatisfy { $0.state == .queued })
    }

    /// iOS can mount two cards at one identifier-named path. Reading the
    /// waiting card's record must not file this card under the other's name.
    /// Plant: in `TransferJournal.markRunning`, drop the `VolumeRoute.adopt` line.
    @Test func aCardKeepsItsOwnNameWhenAnotherRecordNamesTheSamePath() throws {
        let f = try fixture()
        let card = f.root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer {
            VolumeRoute.forget(card)
            try? FileManager.default.removeItem(at: f.root)
        }
        try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
        VolumeRoute.adopt("A001", for: card)
        let first = try f.journal.enqueue(sourceURL: card, destinationURLs: [f.backup], verificationMode: .standard,
                                          cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        VolumeRoute.adopt("A002", for: card)
        let second = try f.journal.enqueue(sourceURL: card, destinationURLs: [f.backup], verificationMode: .standard,
                                           cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        // Make the first record another card, not a second copy of this one.
        var saved = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: f.root.appendingPathComponent("journal.json"))) as? [[String: Any]])
        let index = try #require(saved.firstIndex { $0["id"] as? String == first.uuidString })
        var source = try #require(saved[index]["source"] as? [String: Any])
        source["creationDate"] = try #require(source["creationDate"] as? Double) - 60
        saved[index]["source"] = source
        let edited = f.root.appendingPathComponent("edited.json")
        try JSONSerialization.data(withJSONObject: saved).write(to: edited)

        let journal = TransferJournal(fileURL: edited)
        #expect(journal.records.first { $0.id == first }?.source.displayName == "A001")
        let access = try journal.prepareToRun(id: second)
        defer { access.release() }
        try journal.markRunning(id: second, sourceURL: access.sourceURL, destinationURLs: access.destinationURLs,
                                reserveOutputFolders: true)
        #expect(journal.records.first { $0.id == second }?.outputReservation?.components == ["A002"])
    }

    @Test func finishedCardStillReservesItsOutputWithinTheCurrentSession() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = try f.journal.enqueue(sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
                                          cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try f.journal.markRunning(id: first)
        try f.journal.interrupt(id: first, summary: "Interrupted", results: [])
        // Renaming/ejecting the source later must not move the output reservation.
        try FileManager.default.moveItem(at: f.source, to: f.root.appendingPathComponent("renamed-source"))
        let secondSource = f.root.appendingPathComponent("reader-b/NO NAME")
        try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: true)
        let second = try f.journal.enqueue(sourceURL: secondSource, destinationURLs: [f.backup], verificationMode: .standard,
                                           cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        #expect(throws: (any Error).self) { try f.journal.markRunning(id: second, sessionRecordIDs: [first, second]) }
        #expect(f.journal.records.first?.state == .queued)
    }

    @Test func retryLineageAndPlanSurviveRoundTripWithoutChangingPreviousAttempt() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var reports = ReportPrefs()
        reports.operatorName = "Alex"
        reports.notes = "Morning card"
        let id = try f.journal.enqueue(sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
                                      cameraSettings: CameraLabelSettings(), reportSettings: reports)
        try f.journal.markRunning(id: id)
        try f.journal.recordPlan(id: id, fileCounts: [4])
        #expect(throws: (any Error).self) { try f.journal.recordPlan(id: id, fileCounts: [-1]) }
        #expect(throws: (any Error).self) { try f.journal.recordPlan(id: id, fileCounts: [3]) }
        try f.journal.interrupt(id: id, summary: "Interrupted", results: [])
        let original = try JSONEncoder().encode(#require(f.journal.records.first))
        let retry = try f.journal.requeue(id: id)
        try f.journal.replaceQueued(id: retry, sourceURL: f.source, destinationURLs: [f.backup],
                                   verificationMode: .thorough, cameraSettings: CameraLabelSettings(),
                                   reportSettings: reports, generateASCMHL: false)
        let decoded = try JSONDecoder().decode([LocalTransferRecord].self, from: JSONEncoder().encode(f.journal.records))
        #expect(decoded.first?.retryOf == id)
        #expect(decoded.first?.plannedFileCounts == nil)
        #expect(decoded.first?.reportSettings.notes == "Morning card")
        #expect(decoded.last?.plannedFileCounts == [4])
        // Compare decoded values through sorted JSON to avoid key-order dependence.
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        #expect(try encoder.encode(decoded.last) == encoder.encode(JSONDecoder().decode(LocalTransferRecord.self, from: original)))
    }

    @Test func priorBackupHintRequiresEveryPlannedFileExactlyOnce() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        func row(_ name: String) -> ResultRow {
            ResultRow(path: name, status: ResultOutcome.verified.statusText, size: 1,
                      checksum: "fixture", destination: "Backup",
                      destinationPath: f.backup.appendingPathComponent(name).path)
        }
        func complete(plan: [Int]?, results: [ResultRow], fingerprint: String) throws {
            let id = try f.journal.enqueue(sourceURL: f.source, destinationURLs: [f.backup],
                                           verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                                           reportSettings: ReportPrefs())
            try f.journal.markRunning(id: id)
            if let plan { try f.journal.recordPlan(id: id, fileCounts: plan) }
            try f.journal.finish(id: id, results: results, summary: "Done", hadIssues: false,
                                 sourceFingerprint: fingerprint)
        }
        try complete(plan: [2], results: [row("a.mov")], fingerprint: "missing")
        #expect(f.journal.matchingVerifiedRecord(sourceFingerprint: "missing") == nil)
        try complete(plan: [2], results: [row("a.mov"), row("a.mov")], fingerprint: "duplicate")
        #expect(f.journal.matchingVerifiedRecord(sourceFingerprint: "duplicate") == nil)
        try complete(plan: [2], results: [row("a.mov"), row("b.mov")], fingerprint: "complete")
        #expect(f.journal.matchingVerifiedRecord(sourceFingerprint: "complete") != nil)
        try complete(plan: nil, results: [row("a.mov")], fingerprint: "legacy")
        #expect(f.journal.records.first(where: { $0.sourceFingerprint == "legacy" })?.state == .issues)
        #expect(f.journal.matchingVerifiedRecord(sourceFingerprint: "legacy") == nil)
    }

    @Test func failedPlanWriteCannotFinishAsACompleteVerifiedTransfer() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try f.journal.markRunning(id: id)

        // Put a directory at the journal file path for one write, then
        // restore the original file. This reproduces a failed plan save
        // followed by a successful terminal write without changing the card.
        let journalURL = f.root.appendingPathComponent("journal.json")
        let savedURL = f.root.appendingPathComponent("journal-saved.json")
        try FileManager.default.moveItem(at: journalURL, to: savedURL)
        try FileManager.default.createDirectory(at: journalURL, withIntermediateDirectories: true)
        #expect(throws: (any Error).self) {
            try f.journal.recordPlan(id: id, fileCounts: [1])
        }
        #expect(f.journal.records.first?.plannedFileCounts == nil)
        try FileManager.default.removeItem(at: journalURL)
        try FileManager.default.moveItem(at: savedURL, to: journalURL)

        let row = ResultRow(
            path: f.source.appendingPathComponent("clip.mov").path,
            status: ResultOutcome.verified.statusText, size: 24, checksum: "fixture",
            destination: f.backup.lastPathComponent,
            destinationPath: f.backup.appendingPathComponent("clip.mov").path
        )
        try f.journal.finish(
            id: id, results: [row], summary: "Selected files verified",
            hadIssues: false, sourceFingerprint: "card"
        )
        let finished = try #require(f.journal.records.first)
        #expect(finished.state == .issues)
        #expect(finished.summary.contains("Transfer results are incomplete"))
        #expect(finished.summary.contains("Do not erase"))
        #expect(finished.results.count == 1)
        #expect(f.journal.matchingVerifiedRecord(sourceFingerprint: "card") == nil)
        #expect(try String(contentsOf: f.source.appendingPathComponent("clip.mov"), encoding: .utf8) == "source remains untouched")
    }

    @Test func directRetryCannotReuseAnEarlierSelectedFilePlan() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let id = try f.journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.backup], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try f.journal.markRunning(id: id)
        try f.journal.recordPlan(id: id, fileCounts: [1])
        try f.journal.interrupt(id: id, summary: "Interrupted", results: [])

        try f.journal.markRunning(id: id)
        #expect(f.journal.records.first?.plannedFileCounts == nil)
        #expect(f.journal.records.first?.quickOnlyUnverified == nil)
        try f.journal.recordPlan(id: id, fileCounts: [2])
        #expect(f.journal.records.first?.plannedFileCounts == [2])
    }
}
