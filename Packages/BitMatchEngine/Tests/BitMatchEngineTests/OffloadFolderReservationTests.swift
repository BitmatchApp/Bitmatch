import Foundation
import XCTest
@testable import BitMatchEngine

final class OffloadFolderReservationTests: XCTestCase {
    private let fm = FileManager.default
    private var root: URL!
    private var card: URL!
    private var backups: [URL]!
    private var journalURL: URL { root.appendingPathComponent("history.json") }

    override func setUpWithError() throws {
        root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        card = root.appendingPathComponent("reader/A001", isDirectory: true)
        backups = ["primary", "secondary"].map { root.appendingPathComponent($0, isDirectory: true) }
        for location in [card!] + backups { try fm.createDirectory(at: location, withIntermediateDirectories: true) }
        try Data("second card".utf8).write(to: card.appendingPathComponent("clip.mov"))
    }

    override func tearDownWithError() throws {
        if let root { try fm.removeItem(at: root) }
    }

    func testReservationCannotHideASeparatorBeforeACombiningMark() throws {
        var settings = CameraLabelSettings()
        settings.outputReservation = OffloadFolderReservation(components: ["Job/\u{301}A"], directories: [])
        XCTAssertThrowsError(try SafetyValidator.resolvedDestinationRootChecked(
            source: card, destination: backups[0], settings: settings
        )) { error in
            guard case FileOperationError.unsafeOperation(let reason) = error else {
                return XCTFail("Unexpected error \(error)")
            }
            XCTAssertTrue(reason.contains("Invalid destination path component"))
        }
        XCTAssertTrue(try fm.contentsOfDirectory(atPath: backups[0].path).isEmpty)
    }

    @discardableResult private func enqueue(_ journal: TransferJournal, card source: URL? = nil,
                                             project: UUID? = nil) throws -> UUID {
        try journal.enqueue(sourceURL: source ?? card, destinationURLs: backups, verificationMode: .standard,
                            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), projectID: project)
    }

    func testOnlyLatestExplicitProjectRetryCanAdoptTheSameBackupFolders() throws {
        let job = UUID(), ingest = UUID()
        let first: UUID, second: UUID, original: LocalTransferRecord
        do {
            let journal = TransferJournal(fileURL: journalURL)
            let path = ["Cafe\u{301}", "A_017"]
            func enqueue(_ retry: LocalTransferRecord.ProjectRetry? = nil, route: [String]? = nil,
                         destinations: [URL]? = nil, source: URL? = nil, otherCard: UUID? = nil) throws -> UUID {
                try journal.enqueue(sourceURL: source ?? card, destinationURLs: destinations ?? backups,
                                    verificationMode: .standard, cameraSettings: CameraLabelSettings(destinationPathComponents: route ?? path),
                                    reportSettings: ReportPrefs(), projectID: job, projectCardID: otherCard ?? ingest,
                                    retryingProject: retry)
            }
            first = try enqueue()
            XCTAssertNil(journal.records.first?.projectRetry(in: journal.records))
            try journal.markRunning(id: first, reserveOutputFolders: true)
            try journal.interrupt(id: first, summary: "Reader reset", reason: .sourceUnstable)
            original = try XCTUnwrap(journal.records.first)
            let claim = try XCTUnwrap(original.projectRetry(in: journal.records))
            XCTAssertThrowsError(try enqueue())
            XCTAssertThrowsError(try enqueue(claim, otherCard: UUID()))
            XCTAssertThrowsError(try enqueue(claim, source: root))
            XCTAssertThrowsError(try enqueue(claim, destinations: Array(backups.reversed())))
            XCTAssertThrowsError(try enqueue(claim, route: ["Café", "A_017"]))
            XCTAssertThrowsError(try enqueue(claim, route: [path[0], "A__017"]))
            XCTAssertEqual(journal.records.count, 1)
            second = try enqueue(claim)
            XCTAssertThrowsError(try enqueue(claim))
            XCTAssertNil(original.projectRetry(in: journal.records))
            XCTAssertThrowsError(try journal.markRunning(id: second, reserveOutputFolders: true))
            try journal.fail(id: second, summary: "Admission failed")
        }
        let third: UUID, failed: LocalTransferRecord
        do {
            let restored = TransferJournal(fileURL: journalURL)
            failed = try XCTUnwrap(restored.records.first)
            XCTAssertEqual(failed.retryOf, first)
            XCTAssertEqual(failed.outputReservation?.directories, original.outputReservation?.directories)
            third = try restored.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                cameraSettings: original.cameraSettings, reportSettings: ReportPrefs(), projectID: job, projectCardID: ingest,
                retryingProject: try XCTUnwrap(failed.projectRetry(in: restored.records)))
        }
        let restarted = TransferJournal(fileURL: journalURL)
        XCTAssertEqual(restarted.records.first?.projectRetryRevision, failed.revision)
        XCTAssertThrowsError(try restarted.markRunning(id: third, reserveOutputFolders: true, projectRetryID: first))
        let stranded = try XCTUnwrap(restarted.records.first)
        XCTAssertEqual(stranded.state, .interrupted)
        XCTAssertEqual(stranded.retryOf, second)
        let fourth = try restarted.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
            cameraSettings: original.cameraSettings, reportSettings: ReportPrefs(), projectID: job, projectCardID: ingest,
            retryingProject: try XCTUnwrap(stranded.projectRetry(in: restarted.records)))
        try restarted.markRunning(id: fourth, reserveOutputFolders: true, projectRetryID: third)
        let running = try XCTUnwrap(restarted.records.first)
        XCTAssertEqual(running.retryOf, third)
        XCTAssertTrue(SourceFaultLineage.assess(for: running, in: restarted.records).preventsSafeToEraseClaim)
    }

    func testRelaunchBeforeFirstProjectReservationLeavesOrdinaryQueueAndRequiresFreshReview() throws {
        let job = UUID(), ingest = UUID(), settings = CameraLabelSettings(destinationPathComponents: ["A017"])
        let first: UUID, ordinary: UUID
        do {
            let journal = TransferJournal(fileURL: journalURL)
            ordinary = try enqueue(journal)
            first = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                cameraSettings: settings, reportSettings: ReportPrefs(), projectID: job, projectCardID: ingest)
        }
        let journal = TransferJournal(fileURL: journalURL)
        XCTAssertEqual(journal.records.first(where: { $0.id == ordinary })?.state, .queued)
        let attempt = try XCTUnwrap(journal.records.first(where: { $0.id == first }))
        XCTAssertEqual(attempt.state, .interrupted)
        XCTAssertNil(attempt.outputReservation)
        let retry = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
            cameraSettings: settings, reportSettings: ReportPrefs(), projectID: job, projectCardID: ingest,
            retryingProject: try XCTUnwrap(attempt.projectRetry(in: journal.records)))
        try fm.createDirectory(at: backups[0].appendingPathComponent("A017"), withIntermediateDirectories: true)
        XCTAssertThrowsError(try journal.markRunning(id: retry, reserveOutputFolders: true, projectRetryID: first))
        XCTAssertFalse(fm.fileExists(atPath: backups[0].appendingPathComponent("A017-02").path))
    }

    func testBothBackupsUseFirstSharedVacancyAndVerifyFootage() async throws {
        let old = backups[0].appendingPathComponent("A001", isDirectory: true)
        let oldClip = old.appendingPathComponent("clip.mov")
        try fm.createDirectory(at: old, withIntermediateDirectories: false)
        try Data("first card".utf8).write(to: oldClip)
        try fm.createDirectory(at: backups[1].appendingPathComponent("A001-02"), withIntermediateDirectories: false)
        XCTAssertEqual(try OffloadFolderReservation.preview(source: card, destinations: backups, settings: CameraLabelSettings()), ["A001-03"])
        XCTAssertFalse(fm.fileExists(atPath: backups[0].appendingPathComponent("A001-03").path))
        let journal = TransferJournal(fileURL: journalURL)
        let id = try enqueue(journal)
        try journal.markRunning(id: id, reserveOutputFolders: true)
        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(record.outputReservation?.components, ["A001-03"])
        let copy = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                  settings: record.runCameraSettings, progressCallback: { _ in }, onFileResult: nil)
        XCTAssertEqual(copy.results.count, 2)
        XCTAssertTrue(copy.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        for backup in backups {
            XCTAssertEqual(try Data(contentsOf: backup.appendingPathComponent("A001-03/clip.mov")), Data("second card".utf8))
        }
        XCTAssertEqual(try Data(contentsOf: oldClip), Data("first card".utf8))
    }

    func testRetryAfterRelaunchVerifiesOriginalFoldersAndRefusesReplacement() throws {
        var prior: UUID!
        do {
            let journal = TransferJournal(fileURL: journalURL)
            prior = try enqueue(journal)
            try journal.markRunning(id: prior, reserveOutputFolders: true)
            XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001"])
            try journal.interrupt(id: prior, summary: "Drive unplugged")
        }
        let journal = TransferJournal(fileURL: journalURL)
        let retry = try journal.requeue(id: prior)
        try journal.markRunning(id: retry, reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001"])
        try journal.interrupt(id: retry, summary: "Drive unplugged")
        let next = try journal.requeue(id: retry)
        let original = backups[1].appendingPathComponent("A001")
        try fm.moveItem(at: original, to: backups[1].appendingPathComponent("original"))
        try fm.createDirectory(at: original, withIntermediateDirectories: false)
        XCTAssertThrowsError(try journal.markRunning(id: next, reserveOutputFolders: true))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: original.path), [])
    }

    func testQueuedCardsWithSameNameAndFixedProjectCollision() throws {
        let other = root.appendingPathComponent("other/A001")
        try fm.createDirectory(at: other, withIntermediateDirectories: true)
        let journal = TransferJournal(fileURL: journalURL)
        let first = try enqueue(journal)
        let second = try enqueue(journal, card: other)
        try journal.markRunning(id: first, reserveOutputFolders: true)
        try journal.interrupt(id: first, summary: "Stopped")
        try journal.markRunning(id: second, sessionRecordIDs: [first], reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001-02"])
        try journal.interrupt(id: second, summary: "Stopped")
        let project = try enqueue(journal, project: UUID())
        XCTAssertThrowsError(try journal.markRunning(id: project, reserveOutputFolders: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("card number"))
        }
        XCTAssertFalse(fm.fileExists(atPath: backups[0].appendingPathComponent("A001-03").path))
    }

    func testRetryOfLegacyAttemptStartsFreshWhenFolderOwnershipWasNeverRecorded() throws {
        let journal = TransferJournal(fileURL: journalURL)
        let old = try enqueue(journal)
        try journal.markRunning(id: old)
        for backup in backups {
            try fm.createDirectory(at: backup.appendingPathComponent("A001"), withIntermediateDirectories: false)
        }
        try journal.interrupt(id: old, summary: "Legacy transfer")
        let retry = try journal.requeue(id: old)
        try journal.markRunning(id: retry, reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A001-02"])
    }

    #if os(macOS)
    func testRecordedOutputOnExFATIsRecognizedAfterRemount() throws {
        let fixture = try Fixture(sourceFS: "APFS")
        defer { fixture.cleanup() }
        let journal = fixture.journal!
        let first = try fixture.enqueue()
        try journal.markRunning(id: first, reserveOutputFolders: true)
        try journal.interrupt(id: first, summary: "Card removed")
        try fixture.remountAll()
        let retry = try journal.requeue(id: first)
        let access = try journal.prepareToRun(id: retry)
        defer { access.release() }
        try journal.markRunning(id: retry, sourceURL: access.sourceURL, destinationURLs: access.destinationURLs, reserveOutputFolders: true)
        XCTAssertEqual(journal.records.first?.outputReservation?.components, ["A002APFV"])
    }
    #endif

    func testWriterWinningDuringReservationCannotReceiveFootage() throws {
        let reserved = try OffloadFolderReservation.reserve(source: card, destinations: backups, settings: CameraLabelSettings(), exact: false) { candidate in
            if candidate == ["A001"] {
                let winner = backups[1].appendingPathComponent("A001")
                try fm.createDirectory(at: winner, withIntermediateDirectories: false)
                try Data("another writer".utf8).write(to: winner.appendingPathComponent("clip.mov"))
            }
        }
        XCTAssertEqual(reserved.components, ["A001-02"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: backups[0].appendingPathComponent("A001").path), [])
        XCTAssertEqual(try Data(contentsOf: backups[1].appendingPathComponent("A001/clip.mov")), Data("another writer".utf8))
    }
}

#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
extension OffloadFolderReservationTests {
    func testSourceConcernSurvivesCancellationAndIsNeverAttachedToAnotherAttempt() throws {
        let first: UUID
        do {
            let journal = TransferJournal(fileURL: journalURL)
            first = try enqueue(journal)
            let operation = UUID()
            try journal.markRunning(id: first, operationID: operation, reserveOutputFolders: true)
            let settings = try XCTUnwrap(journal.records.first?.runCameraSettings)
            let bound = journal.reviewingSource(settings, id: first, operationID: operation)
            let review = try XCTUnwrap(bound.reviewSource)
            let encoded = try JSONEncoder().encode(bound)
            XCTAssertNil(try JSONDecoder().decode(CameraLabelSettings.self, from: encoded).reviewSource)
            XCTAssertNil(try review(CardSource.enumerateSource(base: card)))
            try Data().write(to: card.appendingPathComponent("A001.MXF"))
            let files = try CardSource.enumerateSource(base: card)
            let stale = journal.reviewingSource(settings, id: first, operationID: UUID())
            XCTAssertThrowsError(try stale.reviewSource?(files))
            XCTAssertNil(journal.records.first?.sourceMediaConcern)
            let concern = try XCTUnwrap(review(files))
            XCTAssertTrue(concern.contains("1 empty recording"))
            XCTAssertTrue(concern.contains("A001.MXF"))
            XCTAssertFalse(concern.contains(card.path))
            try journal.cancel(id: first)
            XCTAssertThrowsError(try review(files))
        }
        let journal = TransferJournal(fileURL: journalURL)
        let saved = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(saved.state, .cancelled)
        XCTAssertTrue(saved.summary.contains("A001.MXF"))
        XCTAssertNotNil(saved.sourceMediaConcern)
        let next = try journal.requeue(id: first)
        let child = try XCTUnwrap(journal.records.first(where: { $0.id == next }))
        XCTAssertTrue(SourceFaultLineage.assess(for: child, in: journal.records).preventsSafeToEraseClaim)
    }

    func testMatchingBackupsOfAnEmptyRecordingDoNotClearTheSource() async throws {
        try Data().write(to: card.appendingPathComponent("sound.wav"))
        let journal = TransferJournal(fileURL: journalURL)
        let id = try enqueue(journal)
        let operation = UUID()
        try journal.markRunning(id: id, operationID: operation, reserveOutputFolders: true)
        let settings = try XCTUnwrap(journal.records.first?.runCameraSettings)
        let copy = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                  settings: journal.reviewingSource(settings, id: id, operationID: operation),
                                  progressCallback: { _ in }, onFileResult: nil)
        XCTAssertEqual(copy.results.count, 4)
        XCTAssertTrue(copy.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        XCTAssertTrue(copy.sourceMediaConcern?.contains("sound.wav") == true)
        XCTAssertNil(copy.liveEvidence)
        try journal.recordPlan(id: id, fileCounts: [2, 2])
        try journal.finish(id: id, results: TransferCompletion.rows(from: copy), summary: "Matching bytes", hadIssues: false)
        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(record.state, .issues)
        XCTAssertFalse(TransferJournal.permitsExpectedExclusionQueueContinuation(record))
        XCTAssertTrue(record.summary.contains("sound.wav"))
    }

    func testReturningCardCoverageAfterRealCopyAndRelaunch() async throws {
        let audio = Data(repeating: 0x53, count: 1_048_579)
        try audio.write(to: card.appendingPathComponent("take.wav"))
        let components = try reviewedComponents(.unitFirst)
        let settings = CameraLabelSettings(destinationPathComponents: components)
        do {
            let journal = TransferJournal(fileURL: journalURL)
            let id = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                cameraSettings: settings, reportSettings: ReportPrefs(), projectID: UUID(), projectCardID: UUID())
            try journal.markRunning(id: id, reserveOutputFolders: true)
            let run = try XCTUnwrap(journal.records.first?.runCameraSettings)
            let copy = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                .performFileOperation(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                      settings: run, progressCallback: { _ in }, onFileResult: nil)
            XCTAssertEqual(copy.results.count, 4)
            XCTAssertTrue(copy.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
            try journal.recordPlan(id: id, fileCounts: [2, 2])
            try journal.finish(id: id, results: TransferCompletion.rows(from: copy), summary: "Checked", hadIssues: false)
        }
        let history = TransferJournal(fileURL: journalURL)
        let before = try Data(contentsOf: journalURL)
        let returned = try LocalTransferResource(url: card)
        let record = try XCTUnwrap(CardCoverage.latest(for: returned, in: history.records))
        let first = try CardCoverage.inspect(source: returned, record: record)
        XCTAssertEqual(first.backups.map(\.matched), [2, 2])
        XCTAssertEqual(first.withoutMatch, [])

        // Complementary gaps still cover both originals once. Neither
        // backup is complete. The new take has no confirmed copy at all.
        let roots = backups.map { parent in components.reduce(parent) { $0.appendingPathComponent($1) } }
        try fm.removeItem(at: roots[0].appendingPathComponent("clip.mov"))
        var changed = audio
        changed[changed.count - 1] ^= 1
        try changed.write(to: roots[1].appendingPathComponent("take.wav"))
        let split = try CardCoverage.inspect(source: returned, record: record)
        XCTAssertEqual(first.completeFolderCount, 2)
        XCTAssertEqual(split.backups.map(\.matched), [1, 1])
        XCTAssertEqual(split.withoutMatch, [])
        XCTAssertEqual(split.completeFolderCount, 0)
        try Data("another take".utf8).write(to: card.appendingPathComponent("late.mov"))
        let after = try CardCoverage.inspect(source: returned, record: record)
        XCTAssertEqual(after.sourceCount, 3)
        XCTAssertEqual(after.backups.map(\.matched), [1, 1])
        XCTAssertEqual(after.withoutMatch, ["late.mov"])
        XCTAssertEqual(after.sourceDifferences, [.init(path: "late.mov", reason: .unrecorded)])
        XCTAssertEqual(after.backups.map(\.status), [.partial, .partial])
        XCTAssertEqual(after.backups[0].differences, [.init(path: "clip.mov", reason: .missing)])
        XCTAssertEqual(after.backups[1].differences, [.init(path: "take.wav", reason: .changed)])
        XCTAssertEqual(try Data(contentsOf: journalURL), before)
    }

    private func reviewedComponents(_ layout: ProductionFolderPreview.Layout) throws -> [String] {
        let preview = try ProductionFolderPreview(production: "Cafe\u{301}", day: 3, department: .camera("A_CAM"),
                                                  roll: "A017", layout: layout)
        return try preview.reviewedProjectComponents(for: backups.map { _ in .init(id: UUID(), plannedRoots: []) })
    }

    /// Plant: render against the current preset at start or discard a project's reservation on retry.
    func testProductionFolderIsFrozenThroughRelaunchAndProjectRetry() throws {
        let projectID = UUID(), cardID = UUID()
        let reviewed = try reviewedComponents(.unitFirst)
        var draft = CameraLabelSettings(destinationPathComponents: reviewed)
        let original: UUID
        do {
            let journal = TransferJournal(fileURL: journalURL)
            original = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                cameraSettings: draft, reportSettings: ReportPrefs(), projectID: projectID, projectCardID: cardID)
            try journal.markRunning(id: original, reserveOutputFolders: true)
        }
        draft.destinationPathComponents = try reviewedComponents(.dayFirst)
        XCTAssertNotEqual(draft.destinationPathComponents, reviewed)
        let queued: LocalTransferRecord, retry: UUID
        do {
            let journal = TransferJournal(fileURL: journalURL)
            queued = try XCTUnwrap(journal.records.first { $0.id == original })
            let components = try XCTUnwrap(queued.cameraSettings.destinationPathComponents)
            XCTAssertEqual(components.map { Data($0.utf8) }, reviewed.map { Data($0.utf8) })
            XCTAssertEqual(queued.state, .interrupted)
            let before = try XCTUnwrap(journal.records.first { $0.id == original }?.outputReservation)
            XCTAssertEqual(before.components.map { Data($0.utf8) }, reviewed.map { Data($0.utf8) })
            // Project rows use a new attempt with projectRetryID, not ordinary requeue.
            retry = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                cameraSettings: queued.cameraSettings, reportSettings: ReportPrefs(), projectID: projectID, projectCardID: cardID,
                retryingProject: try XCTUnwrap(journal.records.first?.projectRetry(in: journal.records)))
            try journal.markRunning(id: retry, reserveOutputFolders: true, projectRetryID: original)
            let after = try XCTUnwrap(journal.records.first { $0.id == retry }?.outputReservation)
            XCTAssertEqual(after.directories.count, backups.count)
            XCTAssertEqual(after.directories, before.directories)
            XCTAssertEqual(after.components.map { Data($0.utf8) }, reviewed.map { Data($0.utf8) })
            try journal.interrupt(id: retry, summary: "Second interruption")

        }
        // The second backup still has the same visible path but a different
        // directory identity. A retry must not adopt the replacement.
        let leaf = backups[1].appendingPathComponent(reviewed.joined(separator: "/"))
        try fm.moveItem(at: leaf, to: backups[1].appendingPathComponent("previous"))
        try fm.createDirectory(at: leaf, withIntermediateDirectories: false)
        let restarted = TransferJournal(fileURL: journalURL)
        let next = try restarted.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
            cameraSettings: queued.cameraSettings, reportSettings: ReportPrefs(), projectID: projectID, projectCardID: cardID,
            retryingProject: try XCTUnwrap(restarted.records.first?.projectRetry(in: restarted.records)))
        XCTAssertThrowsError(try restarted.markRunning(id: next, reserveOutputFolders: true, projectRetryID: retry))
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: leaf.path), [])
        XCTAssertFalse(fm.fileExists(atPath: leaf.path + "-02"))
    }

    /// A second writer can win between preflight and the actual mkdir.
    /// Leave earlier empty leaves alone and never adopt or delete the winner.
    func testProductionFolderCollisionDuringReservationStopsWithoutRenaming() throws {
        let reviewed = try reviewedComponents(.dayFirst)
        let settings = CameraLabelSettings(destinationPathComponents: reviewed)
        let roots = backups.map { $0.appendingPathComponent(reviewed.joined(separator: "/")) }
        let winner = roots[1].appendingPathComponent("clip.mov")
        XCTAssertThrowsError(try OffloadFolderReservation.reserve(source: card, destinations: backups,
                                                                  settings: settings, exact: true) { components in
            XCTAssertEqual(components, reviewed)
            try fm.createDirectory(at: roots[1], withIntermediateDirectories: false)
            try Data("another writer".utf8).write(to: winner)
        })
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: roots[0].path), [])
        XCTAssertEqual(try Data(contentsOf: winner), Data("another writer".utf8))
        for root in roots { XCTAssertFalse(fm.fileExists(atPath: root.path + "-02")) }
    }

    /// Plant: fall back to the ordinary '-02' suffix when the second backup is occupied.
    func testProductionFolderTakenAfterReviewStopsBothBackups() throws {
        let reviewed = try reviewedComponents(.dayFirst)
        let journal = TransferJournal(fileURL: journalURL)
        let id = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
            cameraSettings: CameraLabelSettings(destinationPathComponents: reviewed),
            reportSettings: ReportPrefs(), projectID: UUID(), projectCardID: UUID())
        let roots = backups.map { $0.appendingPathComponent(reviewed.joined(separator: "/")) }
        try fm.createDirectory(at: roots[1], withIntermediateDirectories: true)
        let existing = roots[1].appendingPathComponent("clip.mov")
        try Data("another camera".utf8).write(to: existing)
        XCTAssertThrowsError(try journal.markRunning(id: id, reserveOutputFolders: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("A017"))
            // Nothing was read from the card, and the error says so.
            XCTAssertEqual((error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String,
                           ResultFailureReason.backupRefused.rawValue)
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("another camera".utf8))
        XCTAssertFalse(fm.fileExists(atPath: roots[0].path))
        for root in roots { XCTAssertFalse(fm.fileExists(atPath: root.path + "-02")) }
        XCTAssertNil(journal.records.first?.outputReservation)
    }
}
#endif
