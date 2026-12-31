import Foundation
import Testing
@testable import BitMatchEngine

struct SourceFaultLineageTests {
    @Test func recordingWarningFollowsOnlyExplicitUniqueRetryLinks() throws {
        let first = try record(state: .issues)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(first)) as? [String: Any])
        let text = "1 empty recording on the source. Keep the card and check A001.wav."
        json["sourceMediaConcern"] = text
        let parent = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: json))
        let next = try record(retryOf: parent.id, state: .interrupted)
        defer { try? FileManager.default.removeItem(at: next.source.url.deletingLastPathComponent()) }
        let child = try record(retryOf: next.id)
        defer { try? FileManager.default.removeItem(at: child.source.url.deletingLastPathComponent()) }
        let records = [child, next, parent]
        #expect(SourceFaultLineage.mediaConcern(for: parent, in: records) == text)
        #expect(SourceFaultLineage.mediaConcern(for: child, in: records) == "Earlier attempt — " + text)
        #expect(SourceFaultLineage.assess(for: child, in: records).preventsSafeToEraseClaim)
        #expect(SourceFaultLineage.mediaConcern(for: child, in: [child, parent]) == nil)
        #expect(SourceFaultLineage.mediaConcern(for: child, in: records + [first]) == nil)
        #expect(SourceFaultLineage.mediaConcern(for: first, in: records) == nil)
        for ambiguous in [[first, parent], [parent, first]] {
            #expect(SourceFaultLineage.assess(for: next, in: [next] + ambiguous).preventsSafeToEraseClaim)
        }
        #expect(SourceFaultLineage.assess(for: parent, in: [first, parent]).preventsSafeToEraseClaim)
        #expect(SourceFaultLineage.mediaConcern(for: child, in: records + [child]) == nil)
        json["id"] = child.id.uuidString
        json["retryOf"] = parent.id.uuidString
        json["sourceMediaConcern"] = "This attempt needs review."
        let current = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(SourceFaultLineage.mediaConcern(for: current, in: records) == "This attempt needs review.")
    }

    private func resource(_ url: URL) throws -> LocalTransferResource {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return try LocalTransferResource(url: url)
    }

    private func record(
        retryOf: UUID? = nil,
        rows: [ResultRow] = [],
        state: LocalTransferState = .completed
    ) throws -> LocalTransferRecord {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SourceFaultLineage-\(UUID().uuidString)")
        var record = LocalTransferRecord(
            id: UUID(), createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            source: try resource(root.appendingPathComponent("card")),
            destinations: [try resource(root.appendingPathComponent("backup"))],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(), generateASCMHL: false, retryOf: retryOf)
        record.state = state
        record.results = rows
        return record
    }

    /// The card came out while two clips were still to be copied. Back in, one
    /// of them is no longer listed: the copy is good, but that clip is nowhere.
    /// Plant: leave `missingAfterReconnect` out of `assess` or `mediaConcern`.
    @Test func aClipThatDidNotComeBackWithTheCardHoldsIt() throws {
        func row(_ name: String, _ failure: ResultFailureReason? = nil, on backup: String = "one") -> ResultRow {
            ResultRow(path: name, status: (failure == nil ? ResultOutcome.verified : .failed).statusText, size: 100_000,
                      checksum: nil, destination: backup, failureReason: failure?.rawValue)
        }
        func attempt(_ rows: [ResultRow], retryOf: UUID? = nil, _ state: LocalTransferState = .completed) throws -> LocalTransferRecord {
            let made = try record(retryOf: retryOf, rows: rows, state: state)
            try? FileManager.default.removeItem(at: made.source.url.deletingLastPathComponent())
            return made
        }
        let pulled = try attempt([row("A.mov"), row("B.mov", .sourceNotConnected), row("C.mov", .sourceNotConnected),
                                  row(".DS_Store", .sourceNotConnected)], .interrupted)
        let whole = try attempt([row("A.mov"), row("B.mov"), row("C.mov")], retryOf: pulled.id)
        #expect(SourceFaultLineage.assess(for: whole, in: [whole, pulled]) == .noFaultObserved)
        #expect(SourceFaultLineage.mediaConcern(for: whole, in: [whole, pulled]) == nil)

        let short = try attempt([row("A.mov"), row("B.mov")], retryOf: pulled.id)
        #expect(SourceFaultLineage.assess(for: short, in: [short, pulled]).preventsSafeToEraseClaim)
        #expect(SourceFaultLineage.mediaConcern(for: short, in: [short, pulled])?.contains("C.mov") == true)
        // Another retry does not make it forget.
        let later = try attempt([row("A.mov"), row("B.mov")], retryOf: short.id)
        #expect(SourceFaultLineage.assess(for: later, in: [later, short, pulled]).preventsSafeToEraseClaim)

        // Copied to every backup by a retry in between, then deleted.
        let between = try attempt([row("A.mov"), row("B.mov", .sourceNotConnected), row("C.mov")], retryOf: pulled.id, .interrupted)
        let last = try attempt([row("A.mov"), row("B.mov")], retryOf: between.id)
        #expect(SourceFaultLineage.assess(for: last, in: [last, between, pulled]) == .noFaultObserved)
        // Copied to only one of two backups by the retry in between.
        let half = try attempt([row("A.mov"), row("B.mov"), row("C.mov"), row("C.mov", .destinationUnavailable, on: "two")],
                               retryOf: pulled.id, .issues)
        let after = try attempt([row("A.mov"), row("B.mov")], retryOf: half.id)
        #expect(SourceFaultLineage.assess(for: after, in: [after, half, pulled]).preventsSafeToEraseClaim)
        // Before the run has results there is nothing to compare.
        let waiting = try attempt([], retryOf: pulled.id, .running)
        #expect(SourceFaultLineage.assess(for: waiting, in: [waiting, pulled]) == .noFaultObserved)
    }

    /// One card and its attempts, newest first in `records`.
    private struct PulledCard {
        let card: LocalTransferResource, backups: [LocalTransferResource]
        var records: [LocalTransferRecord] = []

        mutating func run(_ rows: [ResultRow], retryOf: UUID? = nil, _ state: LocalTransferState = .completed,
                          planned: Int? = nil) -> LocalTransferRecord {
            let start = Date(timeIntervalSince1970: 1_700_000_000 + Double(records.count) * 100)
            var record = LocalTransferRecord(id: UUID(), createdAt: start, source: card, destinations: backups,
                verificationMode: .standard, cameraSettings: .init(), reportSettings: ReportPrefs(),
                generateASCMHL: false, retryOf: retryOf)
            record.state = state
            record.startedAt = start
            record.endedAt = start.addingTimeInterval(50)
            record.results = rows
            record.plannedFileCounts = backups.map { _ in planned ?? Set(rows.map(\.path)).count }
            records.insert(record, at: 0)
            return record
        }

        func holds(_ record: LocalTransferRecord) -> Bool {
            SourceFaultLineage.assess(for: record, in: records).preventsSafeToEraseClaim
        }
        func names(_ record: LocalTransferRecord) -> String? { SourceFaultLineage.mediaConcern(for: record, in: records) }
    }

    private func pulledCard(backups: Int = 1) throws -> PulledCard {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("PulledCard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        return PulledCard(card: try resource(root.appendingPathComponent("card")),
                          backups: try (0..<backups).map { try resource(root.appendingPathComponent("backup\($0)")) })
    }

    private func clip(_ name: String, _ failure: ResultFailureReason? = nil, size: Int64 = 100_000,
                      status: ResultOutcome = .verified, detail: String? = nil) -> ResultRow {
        ResultRow(path: name, status: (failure == nil ? status : .failed).statusText, size: size,
                  checksum: nil, destination: "backup", failureReason: failure?.rawValue, failureDetail: detail)
    }

    /// Adding the card again instead of pressing Retry must not hide it.
    /// Plant: look only at the attempts linked by `retryOf`.
    @Test func aLostClipHoldsACardThatWasAddedAgain() throws {
        var run = try pulledCard()
        _ = run.run([clip("A.mov"), clip("B.mov", .sourceNotConnected)], .interrupted)
        let whole = run.run([clip("A.mov"), clip("B.mov")])
        #expect(!run.holds(whole))
        run = try pulledCard()
        _ = run.run([clip("A.mov"), clip("B.mov", .sourceNotConnected)], .interrupted)
        let short = run.run([clip("A.mov")])
        #expect(run.holds(short))
        #expect(run.names(short)?.contains("B.mov") == true)
        // Formatted and used again with the same names: another shoot.
        run = try pulledCard()
        _ = run.run([clip("A.mov"), clip("B.mov", .sourceNotConnected)], .interrupted)
        let reused = run.run([clip("A.mov", size: 90_000)])
        #expect(!run.holds(reused))
        #expect(run.names(reused) == nil)
    }

    /// The clip was lost on another branch of the retries.
    /// Plant: look only at the direct chain.
    @Test func aLostClipHoldsARetryOfAnOlderAttempt() throws {
        var run = try pulledCard()
        let first = run.run([clip("A.mov", .destinationUnavailable)], .issues)
        let branch = run.run([clip("A.mov"), clip("NEW.mov", .sourceNotConnected)], retryOf: first.id, .interrupted)
        let again = run.run([clip("A.mov")], retryOf: first.id)
        #expect(run.holds(again))
        // An attempt that was over before the clip was there is not blamed.
        run = try pulledCard()
        let early = run.run([clip("A.mov")])
        _ = run.run([clip("A.mov"), clip("NEW.mov", .sourceNotConnected)], retryOf: early.id, .interrupted)
        #expect(!run.holds(early))
        _ = branch
    }

    /// Stopped before the second backup had it, or before it was read back.
    /// Plant: count any successful row as a backup of the clip.
    @Test func aStoppedRetryDoesNotSettleALostClip() throws {
        for stopped in [[clip("B.mov")], [clip("B.mov", status: .copiedUnverified), clip("B.mov", status: .copiedUnverified)]] {
            var run = try pulledCard(backups: 2)
            let pulled = run.run([clip("A.mov"), clip("A.mov"), clip("B.mov", .sourceNotConnected), clip("B.mov", .sourceNotConnected)], .interrupted)
            let middle = run.run([clip("A.mov"), clip("A.mov")] + stopped, retryOf: pulled.id, .cancelled)
            let last = run.run([clip("A.mov"), clip("A.mov")], retryOf: middle.id)
            #expect(run.holds(last))
        }
        var run = try pulledCard(backups: 2)
        let pulled = run.run([clip("A.mov"), clip("A.mov"), clip("B.mov", .sourceNotConnected), clip("B.mov", .sourceNotConnected)], .interrupted)
        let middle = run.run([clip("A.mov"), clip("A.mov"), clip("B.mov"), clip("B.mov")], retryOf: pulled.id, .cancelled)
        let last = run.run([clip("A.mov"), clip("A.mov")], retryOf: middle.id)
        #expect(!run.holds(last), "it is on both backups")
    }

    /// Plant: compare paths alone, or skip every name that starts with "._".
    @Test func aSmallerClipUnderTheSameNameIsNotTheLostOne() throws {
        func after(_ before: ResultRow, _ now: [ResultRow]) throws -> Bool {
            var run = try pulledCard()
            let pulled = run.run([clip("A.mov"), before], .interrupted)
            let next = run.run([clip("A.mov")] + now, retryOf: pulled.id)
            return run.holds(next)
        }
        #expect(try after(clip("B.mov", .sourceNotConnected), [clip("B.mov", size: 70_000)]))
        #expect(try after(clip("B.mov", .sourceNotConnected), [clip("B.mov", size: 170_000)]), "another recording")
        #expect(try after(clip("._B.wav", .sourceNotConnected), []))
        // Files that the camera or macOS rewrites and removes.
        #expect(try !after(clip("MEDIAPRO.XML", .sourceNotConnected, size: 900), [clip("MEDIAPRO.XML", size: 1_100)]))
        #expect(try !after(clip("._B.mov", .sourceNotConnected, size: 4_096), []))
        #expect(try !after(clip(".DS_Store", .sourceNotConnected), []))
    }

    /// Stopped after the card came out, before every file had its turn. Those
    /// have no row, so nothing says which they were. Adding the card again
    /// copies all of it, and the number of files tells whether one is gone.
    /// Plant: leave out the files without a row.
    @Test func filesThatNeverHadTheirTurnHoldARetry() throws {
        for (linked, now, holds) in [(true, ["A.mov", "B.mov", "C.mov"], true), (false, ["A.mov", "B.mov"], true),
                                     (false, ["A.mov", "B.mov", "C.mov"], false)] {
            var run = try pulledCard()
            let pulled = run.run([clip("A.mov"), clip("B.mov", .sourceNotConnected)], .cancelled, planned: 3)
            let next = run.run(now.map { clip($0) }, retryOf: linked ? pulled.id : nil)
            #expect(run.holds(next) == holds)
            #expect((run.names(next) != nil) == holds)
        }
    }

    /// The backup could not take one clip, and then the card came out.
    /// Plant: look only for the clips the disconnect itself stopped.
    @Test func aClipThatFailedForAnotherReasonHasToComeBackToo() throws {
        for returns in [true, false] {
            var run = try pulledCard()
            let pulled = run.run([clip("BIG.mov", .fileTooLargeForBackup), clip("B.mov", .sourceNotConnected)], .interrupted)
            let next = run.run([clip("B.mov")] + (returns ? [clip("BIG.mov")] : []), retryOf: pulled.id)
            #expect(run.holds(next) == !returns)
        }
    }

    /// The card came out during the last look at it, after every file had its
    /// turn. Only the attempt says so, not a file.
    /// Plant: look only at the files' own reasons.
    @Test func aCardThatCameOutAtTheEndIsCheckedToo() throws {
        for returns in [true, false] {
            var run = try pulledCard()
            _ = run.run([clip("A.mov"), clip("BIG.mov", .fileTooLargeForBackup)], .interrupted)
            run.records[0].failureReason = ResultFailureReason.sourceNotConnected.rawValue
            let next = run.run([clip("A.mov")] + (returns ? [clip("BIG.mov")] : []), retryOf: run.records[0].id)
            #expect(run.holds(next) == !returns)
        }
    }

    /// Two backups were asked for. A later run to one drive is not enough.
    /// Plant: compare with the later run's own number of backups only.
    @Test func oneBackupDoesNotSettleAClipMeantForTwo() throws {
        var two = try pulledCard(backups: 2)
        let pulled = two.run([clip("A.mov"), clip("A.mov"), clip("B.mov", .sourceNotConnected), clip("B.mov", .sourceNotConnected)], .interrupted)
        var one = PulledCard(card: two.card, backups: [two.backups[0]], records: two.records)
        _ = one.run([clip("A.mov"), clip("B.mov")])
        two.records = one.records
        let next = two.run([clip("A.mov"), clip("A.mov")], retryOf: pulled.id)
        #expect(two.holds(next))
    }

    /// The card stayed in, but a backup failed. The reason clears the card,
    /// so the clip it stopped has to be there for the retry.
    /// Plant: look only at attempts during which the card came out.
    @Test(arguments: [ResultFailureReason.destinationUnavailable, .destinationReadbackFailed, .fileTooLargeForBackup, .earlierCopyUnusable])
    func aClipThatABackupCouldNotTakeHasToBeThere(reason: ResultFailureReason) throws {
        for returns in [true, false] {
            var run = try pulledCard()
            let failed = run.run([clip("A.mov"), clip("B.mov", reason)], .issues)
            let next = run.run([clip("A.mov")] + (returns ? [clip("B.mov")] : []), retryOf: failed.id)
            #expect(run.holds(next) == !returns)
            #expect((run.names(next)?.contains("B.mov") == true) == !returns)
        }
        // Stopped before C had its turn: a retry can't tell whether it is there.
        var run = try pulledCard()
        let stopped = run.run([clip("A.mov"), clip("B.mov", reason)], .cancelled, planned: 3)
        #expect(run.holds(run.run([clip("A.mov"), clip("B.mov"), clip("D.mov")], retryOf: stopped.id)))
    }

    /// The backup was full, and the card changed during the same copy.
    /// Plant: leave out a card that changed.
    @Test func aClipLeftOutWhileTheCardChangedHasToBeThere() throws {
        for returns in [true, false] {
            var run = try pulledCard()
            let changed = clip("A.mov", .sourceUnstable, detail: SourceFaultLineage.cardChangedDetail)
            let full = run.run([changed, clip("B.mov", .outOfSpace)], .issues)
            let next = run.run([clip("A.mov")] + (returns ? [clip("B.mov")] : []), retryOf: full.id)
            #expect(run.holds(next) == !returns)
        }
    }

    /// A small file next to a clip came back cut short. A camera's own index
    /// files grow, and those do not matter.
    /// Plant: accept a small file of any size.
    @Test func aSmallFileThatCameBackShorterHoldsARetry() throws {
        for (size, holds) in [(Int64(12_000), true), (40_000, false), (50_000, false)] {
            var run = try pulledCard()
            let pulled = run.run([clip("A.mov"), clip("A.srt", .sourceNotConnected, size: 40_000)], .interrupted)
            let next = run.run([clip("A.mov"), clip("A.srt", size: size)], retryOf: pulled.id)
            #expect(run.holds(next) == holds)
        }
    }

    /// The first clip filled the backup, so no file got as far as another reason.
    /// Plant: leave out a full backup.
    @Test func aClipThatDidNotFitHasToBeThere() throws {
        for returns in [true, false] {
            var run = try pulledCard()
            let full = run.run([clip("A.mov", .outOfSpace), clip("B.mov", .outOfSpace)], .issues)
            let next = run.run([clip("A.mov")] + (returns ? [clip("B.mov")] : []), retryOf: full.id)
            #expect(run.holds(next) == !returns)
        }
    }

    /// Cancelled when only the fast one of two backups had the clip.
    /// Plant: look only at files with a failed row.
    @Test func aClipOnOneOfTwoBackupsHasToBeThere() throws {
        for returns in [true, false] {
            var run = try pulledCard(backups: 2)
            let failed = run.run([clip("A.mov", .destinationUnavailable), clip("A.mov", .destinationUnavailable), clip("B.mov")], .cancelled)
            let next = run.run([clip("A.mov"), clip("A.mov")] + (returns ? [clip("B.mov"), clip("B.mov")] : []), retryOf: failed.id)
            #expect(run.holds(next) == !returns)
        }
    }

    /// A full backup, or a person who stops the copy, was explained before.
    /// Plant: hold every retry of an attempt that did not finish.
    @Test func aCancelledCopyOrAFullBackupDoesNotHoldARetry() throws {
        for rows in [[clip("A.mov")], [clip("A.mov"), clip("B.mov", .outOfSpace)]] {
            var run = try pulledCard()
            let stopped = run.run(rows, .cancelled, planned: 3)
            let next = run.run([clip("A.mov"), clip("B.mov"), clip("C.mov")], retryOf: stopped.id)
            #expect(!run.holds(next))
        }
    }

    /// Many cards carry one. A run that was cut short has no list of the files
    /// it proved to be Finder's, and the retry looks at it again.
    /// Plant: count the skipped row as a failure nobody explained.
    @Test func aFinderViewFileDoesNotHoldAPulledCard() throws {
        var run = try pulledCard()
        let skipped = clip("DCIM/.DS_Store", status: .skippedFinderMetadata)
        let pulled = run.run([clip("A.mov"), skipped, clip("B.mov", .sourceNotConnected)], .interrupted, planned: 2)
        let next = run.run([clip("A.mov"), clip("B.mov")], retryOf: pulled.id)
        #expect(!run.holds(next))
        #expect(run.names(next) == nil)
    }

    /// The camera used the name before. That backup is of another recording.
    /// Plant: let any attempt that verified the name and size settle it.
    @Test func anEarlierShootDoesNotSettleALostClip() throws {
        var run = try pulledCard()
        _ = run.run([clip("A.mov"), clip("C0001.mov")])
        let pulled = run.run([clip("A.mov"), clip("C0001.mov", .sourceNotConnected)], .interrupted)
        let next = run.run([clip("A.mov")], retryOf: pulled.id)
        #expect(run.holds(next))
    }

    /// A camera removes and rewrites small index files. A card that was added
    /// again is not held for one.
    /// Plant: treat every file alike.
    @Test func aLostIndexFileOnlyHoldsARetry() throws {
        for linked in [true, false] {
            var run = try pulledCard()
            let pulled = run.run([clip("A.mov"), clip("A.XML", .sourceNotConnected, size: 900)], .interrupted)
            let next = run.run([clip("A.mov")], retryOf: linked ? pulled.id : nil)
            #expect(run.holds(next) == linked)
        }
    }

    /// A retry that was stopped early has not listed the whole card.
    /// Plant: take any rows for the whole card.
    @Test func aRetryStoppedEarlyDoesNotCallClipsLost() throws {
        var run = try pulledCard()
        let pulled = run.run([clip("A.mov"), clip("B.mov", .sourceNotConnected)], .interrupted)
        let stopped = run.run([clip("A.mov")], retryOf: pulled.id, .cancelled, planned: 2)
        #expect(run.names(stopped) == nil)
    }

    private func failedRowWithoutReason() -> ResultRow {
        ResultRow(path: "CLIPS/clip.MOV", status: ResultOutcome.failed.statusText,
                  size: 4, checksum: nil, destination: "backup")
    }

    private func faultRow(_ reason: ResultFailureReason) -> ResultRow {
        ResultRow(path: "CLIPS/clip.MOV", status: ResultOutcome.failed.statusText,
                  size: 4, checksum: nil, destination: "backup", failureReason: reason.rawValue)
    }

    private func successRow() -> ResultRow {
        ResultRow(path: "CLIPS/clip.MOV", status: ResultOutcome.verified.statusText,
                  size: 4, checksum: "abc", destination: "backup")
    }

    /// A drive that dropped out explains its own rows, and a verified retry
    /// is clean. It never explains why a whole attempt stopped. Plant: count
    /// its rows as the explanation for an interrupted attempt.
    @Test(arguments: [LocalTransferState.issues, .failed, .interrupted])
    func aDisconnectedBackupExplainsOnlyItsOwnRows(state: LocalTransferState) throws {
        let first = try record(rows: [successRow(), faultRow(.destinationUnavailable)], state: state)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first])
            == (state == .issues ? .noFaultObserved : .lineageIncomplete([])))
        var named = first
        named.failureReason = ResultFailureReason.destinationUnavailable.rawValue
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, named]) == .noFaultObserved)
    }

    /// A clip too large for one backup says nothing against the card, and the
    /// other backups carry on. So it never explains why a whole attempt
    /// stopped. Plant: count its row as the explanation.
    @Test(arguments: [LocalTransferState.issues, .failed, .interrupted])
    func aClipTooLargeForABackupExplainsOnlyItsOwnRow(state: LocalTransferState) throws {
        let row = ResultRow(path: "CLIPS/clip.MOV", status: ResultOutcome.failed.statusText,
                            size: 4, checksum: nil, destination: "backup", failureReason: "fileTooLargeForBackup")
        let first = try record(rows: [successRow(), row], state: state)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let retry = try record(retryOf: first.id, rows: [successRow()])
        defer { try? FileManager.default.removeItem(at: retry.source.url.deletingLastPathComponent()) }
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first])
            == (state == .issues ? .noFaultObserved : .lineageIncomplete([])))
    }

    @Test func aFailedRecopyDoesNotExplainAwayTheInitialMismatch() throws {
        // Older journals keep the second error but give this row the generic failure status.
        for status in [ResultOutcome.failed, .checksumMismatch] {
            let row = ResultRow(path: "CLIPS/clip.MOV", status: status.statusText,
                size: 4, checksum: nil, destination: "backup", failedOutputMarking: "marked",
                recopyOutcome: "stillFailed", failureReason: ResultFailureReason.outOfSpace.rawValue)
            let first = try record(rows: [row], state: .issues)
            defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
            let retry = try record(retryOf: first.id, rows: [successRow()])
            defer { try? FileManager.default.removeItem(at: retry.source.url.deletingLastPathComponent()) }
            #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
        }
    }

    @Test func verifiedRetryKeepsEarlierSourceFault() throws {
        let first = try record(rows: [faultRow(.sourceReadFailed)])
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first])
            == .priorFaultFound([.init(attemptID: first.id, reasons: [ResultFailureReason.sourceReadFailed.rawValue])]))
    }

    /// Retrying the first attempt again must not step around what its other
    /// retries found. Plant: return no records from `otherBranches`.
    @Test func aFaultOnAnotherBranchOfTheRetryTreeCounts() throws {
        let first = try record(rows: [faultRow(.outOfSpace)], state: .issues)
        let sibling = try record(retryOf: first.id, rows: [faultRow(.sourceReadFailed)], state: .issues)
        let again = try record(retryOf: first.id, rows: [successRow()])
        defer { for item in [first, sibling, again] {
            try? FileManager.default.removeItem(at: item.source.url.deletingLastPathComponent())
        } }
        let fault = SourceFaultLineage.PriorFault(attemptID: sibling.id, reasons: ["sourceReadFailed"])
        #expect(SourceFaultLineage.assess(for: again, in: [again, sibling, first]) == .priorFaultFound([fault]))
        // The fault can also sit further down that branch, or below the attempt itself.
        let clean = try record(retryOf: first.id, rows: [faultRow(.outOfSpace)], state: .issues)
        let deeper = try record(retryOf: clean.id, rows: [faultRow(.sourceUnstable)], state: .issues)
        defer { for item in [clean, deeper] {
            try? FileManager.default.removeItem(at: item.source.url.deletingLastPathComponent())
        } }
        let deep = SourceFaultLineage.PriorFault(attemptID: deeper.id, reasons: ["sourceUnstable"])
        #expect(SourceFaultLineage.assess(for: again, in: [again, deeper, clean, first]) == .priorFaultFound([deep]))
        #expect(SourceFaultLineage.assess(for: first, in: [again, deeper, clean, first]) == .priorFaultFound([deep]))
        // Different contents leave the card unproven there too.
        var differs = sibling
        differs.results = [faultRow(.existingDestinationContentDiffers)]
        #expect(SourceFaultLineage.assess(for: again, in: [again, differs, first]) == .lineageIncomplete([]))
    }

    /// Plant: judge other branches with `predecessorIsUnclassified`.
    @Test func otherBranchesThatFoundNothingAboutTheCardDoNotHoldARetry() throws {
        let first = try record(rows: [faultRow(.outOfSpace)], state: .issues)
        let again = try record(retryOf: first.id, rows: [successRow()])
        var other = try record(retryOf: first.id)
        defer { for item in [first, again, other] {
            try? FileManager.default.removeItem(at: item.source.url.deletingLastPathComponent())
        } }
        for state in [LocalTransferState.queued, .running, .cancelled, .interrupted, .completed] {
            other.state = state
            #expect(SourceFaultLineage.assess(for: again, in: [again, other, first]) == .noFaultObserved)
        }
        other.state = .issues
        other.results = [faultRow(.destinationUnavailable)]
        #expect(SourceFaultLineage.assess(for: again, in: [again, other, first]) == .noFaultObserved)
        // A fault in a different card's history says nothing about this one.
        let stranger = try record(rows: [faultRow(.sourceReadFailed)], state: .issues)
        defer { try? FileManager.default.removeItem(at: stranger.source.url.deletingLastPathComponent()) }
        #expect(SourceFaultLineage.assess(for: again, in: [again, stranger, first]) == .noFaultObserved)
    }

    /// Adding a card again after a read fault, instead of pressing Retry.
    /// Plant: return no faults from `unlinkedFaults`.
    @Test func addingACardAgainDoesNotHideItsReadFault() throws {
        let first = try record(rows: [faultRow(.sourceReadFailed)], state: .issues)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let again = attempt(on: first, rows: [successRow()])
        let fault = SourceFaultLineage.PriorFault(attemptID: first.id, reasons: ["sourceReadFailed"])
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]) == .priorFaultFound([fault]))
        // The attempt after that one is no cleaner.
        let third = attempt(on: first, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: third, in: [third, again, first]) == .priorFaultFound([fault]))
        // The card failed before any file was read, so there are no rows.
        var unread = attempt(on: first, rows: [], state: .failed)
        unread.failureReason = ResultFailureReason.sourceReadFailed.rawValue
        #expect(SourceFaultLineage.assess(for: again, in: [again, unread]).preventsSafeToEraseClaim)
        // A card that waited longer can run later than one added after it.
        var early = again, late = first
        late.endedAt = Date(timeIntervalSince1970: 1_700_000_100)
        early.startedAt = Date(timeIntervalSince1970: 1_700_000_200)
        #expect(SourceFaultLineage.assess(for: early, in: [late, early]) == .priorFaultFound([fault]))
        early.startedAt = Date(timeIntervalSince1970: 1_700_000_050)
        #expect(SourceFaultLineage.assess(for: early, in: [late, early]) == .noFaultObserved)
    }

    /// Plant: count `sourceNotConnected` as a source fault.
    @Test func aCardThatWentAwayDuringTheCopyCanBecomeSafe() throws {
        var first = try record(rows: [faultRow(.sourceNotConnected)], state: .interrupted)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        first.failureReason = ResultFailureReason.sourceNotConnected.rawValue
        let again = attempt(on: first, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]) == .noFaultObserved)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        defer { try? FileManager.default.removeItem(at: retry.source.url.deletingLastPathComponent()) }
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .noFaultObserved)
    }

    /// Plant: leave out `stillHolds` or `isSameCard`, or let `stillHolds`
    /// accept any one file.
    @Test func aReusedCardIsNotHeldByAnOldReadFault() throws {
        func row(_ path: String, _ size: Int64, _ reason: ResultFailureReason? = nil) -> ResultRow {
            ResultRow(path: path, status: (reason == nil ? ResultOutcome.verified : .failed).statusText,
                      size: size, checksum: reason == nil ? "abc" : nil, destination: "backup",
                      failureReason: reason?.rawValue)
        }
        let old = try record(rows: [row("DCIM/C0001.MP4", 9_000, .sourceUnstable), row("STATUS.BIN", 28, .sourceUnstable)],
                             state: .issues)
        defer { try? FileManager.default.removeItem(at: old.source.url.deletingLastPathComponent()) }
        // Formatted in a camera that kept the volume ID and starts again at C0001.
        let reused = attempt(on: old, rows: [row("DCIM/C0001.MP4", 7_000), row("STATUS.BIN", 28)])
        #expect(SourceFaultLineage.assess(for: reused, in: [reused, old]) == .noFaultObserved)
        // New clips beside the one that could not be read change nothing.
        let added = attempt(on: old, rows: [row("DCIM/C0001.MP4", 9_000), row("DCIM/C0002.MP4", 7_000)])
        #expect(SourceFaultLineage.assess(for: added, in: [added, old]).preventsSafeToEraseClaim)
        // Another card that holds a file with the same name and size.
        let stranger = try record(rows: [row("DCIM/C0001.MP4", 9_000)])
        defer { try? FileManager.default.removeItem(at: stranger.source.url.deletingLastPathComponent()) }
        #expect(SourceFaultLineage.assess(for: stranger, in: [stranger, old]) == .noFaultObserved)
        // A backup problem in an attempt without a link says nothing about the card.
        let full = attempt(on: old, rows: [row("DCIM/C0001.MP4", 9_000, .outOfSpace)], state: .issues)
        #expect(SourceFaultLineage.assess(for: added, in: [added, full]) == .noFaultObserved)
    }

    /// A copy that did not match may mean the card returned other bytes.
    /// Plant: in `findDoubt`, leave out `rowLeavesCardUnproven`, or let
    /// `wroteAny` always answer false or true.
    @Test func addingACardAgainDoesNotHideACopyThatDidNotMatch() throws {
        func row(_ outcome: ResultOutcome, _ reason: ResultFailureReason? = nil) -> ResultRow {
            ResultRow(path: "CLIPS/clip.MOV", status: outcome.statusText, size: 4,
                      checksum: outcome == .verified ? "abc" : nil, destination: "backup",
                      destinationPath: "/Volumes/BACKUP/CLIPS/clip.MOV", failureReason: reason?.rawValue)
        }
        let first = try record(rows: [row(.checksumMismatch)], state: .issues)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let again = attempt(on: first, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]) == .lineageIncomplete([]))
        // A different file was in the way. It can be another card's, unless
        // an earlier attempt at this card wrote it.
        let blocked = attempt(on: first, rows: [row(.failed, .existingDestinationContentDiffers)], state: .issues)
        let wrote = attempt(on: first, rows: [row(.verified)])
        #expect(SourceFaultLineage.assess(for: again, in: [again, blocked]) == .noFaultObserved)
        #expect(SourceFaultLineage.assess(for: again, in: [again, blocked, wrote]) == .lineageIncomplete([]))
    }

    /// Refused before anything was copied, because the list of left-out `._`
    /// files was out of date. Plant: in `predecessorIsUnclassified`, drop the
    /// look at the summary, or accept any summary.
    @Test(arguments: [LocalTransferState.failed, .interrupted])
    func aRetryOfACardRefusedForItsMetadataListCanBecomeSafe(state: LocalTransferState) throws {
        var first = try record(state: state)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let refused = #expect(throws: FileOperationError.self) {
            _ = try AppleDoubleSelection.excluded(in: [], reviewedPaths: ["._gone.mov"])
        }
        // What the app saves. Something else may be added after it.
        first.summary = try #require(refused?.localizedDescription) + " The reports could not be replaced."
        let retry = try record(retryOf: first.id, rows: [successRow()])
        defer { try? FileManager.default.removeItem(at: retry.source.url.deletingLastPathComponent()) }
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .noFaultObserved)
        first.summary = "Something else went wrong."
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
    }

    /// Every copy matched, but a clip differs from the card's own ASC MHL
    /// record, and the next run does not compare them. An empty clip is looked
    /// for in every run, so it does not hold a card it was deleted from.
    /// Plant: in `findDoubt`, leave out `differsFromCardRecord`, or let it
    /// accept any concern.
    @Test func addingACardAgainDoesNotHideAClipThatDiffersFromTheCardsRecord() throws {
        func row(_ path: String) -> ResultRow {
            ResultRow(path: path, status: ResultOutcome.verified.statusText, size: 9_000, checksum: "abc", destination: "backup")
        }
        func saying(_ concern: String?, _ record: LocalTransferRecord) throws -> LocalTransferRecord {
            var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
            json["sourceMediaConcern"] = concern
            return try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let clean = try record(rows: [row("A001.mov"), row("A002.mov")], state: .issues)
        defer { try? FileManager.default.removeItem(at: clean.source.url.deletingLastPathComponent()) }
        let one = ASCMHLGenerator.GenerationError.differsFromRecord("A001.mov", count: 1).cardConcern
        let two = ASCMHLGenerator.GenerationError.differsFromRecord("A001.mov", count: 2).cardConcern
        // Saved records hold this text.
        #expect(one == "A001.mov does not match the card’s earlier ASC MHL record. The copy matches the card as it is now. Keep the card.")
        let again = attempt(on: clean, rows: [row("A001.mov"), row("A002.mov")])
        for concern in [one, two] {
            let first = try saying(concern, clean)
            #expect(SourceFaultLineage.assess(for: again, in: [again, first]) == .lineageIncomplete([]))
        }
        let without = attempt(on: clean, rows: [row("A002.mov")])
        #expect(SourceFaultLineage.assess(for: without, in: [without, try saying(one, clean)]) == .noFaultObserved)
        let empty = try saying("1 empty recording on the source. Keep the card and check A001.wav.", clean)
        #expect(SourceFaultLineage.assess(for: again, in: [again, empty]) == .noFaultObserved)
    }

    /// Something was added to the card during the copy, and it was copied
    /// again. Plant: in `findDoubt`, ignore `recordedChecksumBeforeFailure`,
    /// or always count the reason on the record.
    @Test func aCardThatOnlyChangedDuringTheCopyCanBecomeSafe() throws {
        func changed(_ path: String, verified: Bool) -> ResultRow {
            ResultRow(path: path, status: ResultOutcome.failed.statusText, size: 4, checksum: nil, destination: "backup",
                      failureReason: ResultFailureReason.sourceUnstable.rawValue,
                      recordedChecksumBeforeFailure: verified ? "abc" : nil)
        }
        let first = try record(rows: [changed("CLIPS/clip.MOV", verified: true)], state: .issues)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let again = attempt(on: first, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]) == .noFaultObserved)
        // Every file had verified, and the last look at the card found a change.
        var late = attempt(on: first, rows: [successRow()], state: .failed)
        late.failureReason = ResultFailureReason.sourceUnstable.rawValue
        #expect(SourceFaultLineage.assess(for: again, in: [again, late]) == .noFaultObserved)
        late.failureReason = ResultFailureReason.sourceReadFailed.rawValue
        #expect(SourceFaultLineage.assess(for: again, in: [again, late]).preventsSafeToEraseClaim)
        // A file that never verified still counts beside one that did.
        let mixed = attempt(on: first, rows: [changed("CLIPS/other.MOV", verified: true),
                                              changed("CLIPS/clip.MOV", verified: false)], state: .issues)
        #expect(SourceFaultLineage.assess(for: again, in: [again, mixed]).preventsSafeToEraseClaim)
    }

    /// The same, where no checksum says that the files had been read.
    /// Plant: in `findDoubt`, ignore the detail or `changedAsAWhole`, or in
    /// `changedAsAWhole`, leave out the planned count, the detail or the
    /// number of files.
    @Test func aCardThatChangedDuringAnOlderOrQuickCopyCanBecomeSafe() throws {
        func row(_ path: String, _ reason: ResultFailureReason = .sourceUnstable, detail: String? = nil) -> ResultRow {
            ResultRow(path: path, status: ResultOutcome.failed.statusText, size: 4, checksum: nil, destination: "backup",
                      failureReason: reason.rawValue, failureDetail: detail)
        }
        let changed = SourceFaultLineage.cardChangedDetail
        #expect((completionGateError("1 new file", reason: .sourceUnstable).userInfo["BitMatchFailureDetail"] as? String) == changed)
        let clip = "CLIPS/clip.MOV", other = "CLIPS/other.MOV"
        // Quick mode, or a backup that was already full.
        let quick = try record(rows: [row(clip, detail: changed), row(other, detail: changed)], state: .issues)
        defer { try? FileManager.default.removeItem(at: quick.source.url.deletingLastPathComponent()) }
        let again = attempt(on: quick, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: again, in: [again, quick]) == .noFaultObserved)
        let full = attempt(on: quick, rows: [row(clip, detail: changed), row(clip, .outOfSpace)], state: .issues)
        #expect(SourceFaultLineage.assess(for: again, in: [again, full]) == .noFaultObserved)
        // As 0.3.3 saved it: every row the same, and nothing more.
        var old = attempt(on: quick, rows: [row(clip), row(other)], state: .issues)
        old.plannedFileCounts = [2]
        #expect(SourceFaultLineage.assess(for: again, in: [again, old]) == .noFaultObserved)
        // Part of the plan is not the whole card.
        old.plannedFileCounts = [3]
        #expect(SourceFaultLineage.assess(for: again, in: [again, old]).preventsSafeToEraseClaim)
        // One clip on two backups. It may have read badly.
        var single = attempt(on: quick, rows: [row(clip), row(clip)], state: .issues)
        single.plannedFileCounts = [1, 1]
        #expect(SourceFaultLineage.assess(for: again, in: [again, single]).preventsSafeToEraseClaim)
        // This version says so when the card itself gave different answers.
        let note = ResultFailureReason.sourceUnstable.rowNote
        var misread = attempt(on: quick, rows: [row(clip, detail: note), row(other, detail: note)], state: .issues)
        misread.plannedFileCounts = [2]
        #expect(SourceFaultLineage.assess(for: again, in: [again, misread]).preventsSafeToEraseClaim)
        // One clip could not be read, and then the card changed too.
        let both = attempt(on: quick, rows: [row(clip, .sourceReadFailed), row(other, detail: changed)], state: .issues)
        #expect(SourceFaultLineage.assess(for: again, in: [again, both]).preventsSafeToEraseClaim)
    }

    /// "The card changed during the copy. Run it again." Retry is that, too.
    /// Plant: in `sourceFaultReasons`, leave out `saysCardChanged` or
    /// `changedAfterReading`, or let either accept any `sourceUnstable`.
    @Test func aRetryOfACardThatOnlyChangedCanBecomeSafe() throws {
        func row(_ path: String, _ reason: ResultFailureReason, detail: String?) -> ResultRow {
            ResultRow(path: path, status: ResultOutcome.failed.statusText, size: 4, checksum: nil, destination: "backup",
                      failureReason: reason.rawValue, failureDetail: detail)
        }
        let changed = row("CLIPS/clip.MOV", .sourceUnstable, detail: SourceFaultLineage.cardChangedDetail)
        var first = try record(rows: [changed], state: .issues)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let retry = try record(retryOf: first.id, rows: [successRow()])
        defer { try? FileManager.default.removeItem(at: retry.source.url.deletingLastPathComponent()) }
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .noFaultObserved)
        // No good copy is left of what a recovery found changed.
        var recovery = first
        recovery.results = [row("CLIPS/clip.MOV", .sourceUnstable, detail: SourceFaultLineage.cardChangedInRecoveryDetail)]
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, recovery]).preventsSafeToEraseClaim)
        // A retry that found the change, beside another retry.
        let sibling = try record(retryOf: first.id, rows: [changed], state: .issues)
        defer { try? FileManager.default.removeItem(at: sibling.source.url.deletingLastPathComponent()) }
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, sibling, first]) == .noFaultObserved)
        // Everything had verified when the last look found the change.
        first.state = .interrupted
        first.results = [successRow()]
        first.failureReason = ResultFailureReason.sourceUnstable.rawValue
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .noFaultObserved)
        first.failureReason = ResultFailureReason.sourceReadFailed.rawValue
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]).preventsSafeToEraseClaim)
        // A clip that read badly still counts, also in a record from 0.3.3.
        first.state = .issues
        first.failureReason = nil
        for bad in [row("CLIPS/other.MOV", .sourceReadFailed, detail: nil),
                    row("CLIPS/other.MOV", .sourceUnstable, detail: ResultFailureReason.sourceUnstable.rowNote),
                    row("CLIPS/other.MOV", .sourceUnstable, detail: nil)] {
            first.results = [changed, bad]
            #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]).preventsSafeToEraseClaim)
        }
    }

    /// Two clips could not be read, and the larger one was then deleted.
    /// Plant: in `stillHolds`, ask for at least half of the bytes again.
    @Test func deletingOneBadClipDoesNotHideAnother() throws {
        func row(_ path: String, _ size: Int64, _ reason: ResultFailureReason? = nil) -> ResultRow {
            ResultRow(path: path, status: (reason == nil ? ResultOutcome.verified : .failed).statusText, size: size,
                      checksum: reason == nil ? "abc" : nil, destination: "backup", failureReason: reason?.rawValue)
        }
        let first = try record(rows: [row("DCIM/C0001.MP4", 6_000_000, .sourceReadFailed),
                                      row("DCIM/C0002.MP4", 1_000_000, .sourceReadFailed),
                                      row("STATUS.BIN", 28, .sourceReadFailed)], state: .issues)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let again = attempt(on: first, rows: [row("DCIM/C0002.MP4", 1_000_000), row("STATUS.BIN", 28)])
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]).preventsSafeToEraseClaim)
        // A small camera file alone does not make it the same footage.
        let reused = attempt(on: first, rows: [row("DCIM/D0001.MP4", 1_000_000), row("STATUS.BIN", 28)])
        #expect(SourceFaultLineage.assess(for: reused, in: [reused, first]) == .noFaultObserved)
    }

    /// History asks on every redraw. The rows change here without a new
    /// revision, which the journal never does, to show they are not read again.
    /// Plant: in `doubt`, always call `findDoubt`, or leave out the revision.
    @Test func finishedAttemptsAreComparedOncePerRevision() throws {
        var first = try record(rows: [faultRow(.sourceReadFailed)], state: .issues)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        var again = attempt(on: first, rows: [successRow()])
        first.revision = 1
        again.revision = 1
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]).preventsSafeToEraseClaim)
        first.results = [faultRow(.outOfSpace)]
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]).preventsSafeToEraseClaim)
        first.revision = 2
        #expect(SourceFaultLineage.assess(for: again, in: [again, first]) == .noFaultObserved)
    }

    /// A new attempt at the same card, without a retry link.
    private func attempt(on other: LocalTransferRecord, rows: [ResultRow],
                         state: LocalTransferState = .completed) -> LocalTransferRecord {
        var record = LocalTransferRecord(
            id: UUID(), createdAt: other.createdAt, source: other.source, destinations: other.destinations,
            verificationMode: .standard, cameraSettings: .init(), reportSettings: ReportPrefs(), generateASCMHL: false)
        record.state = state
        record.results = rows
        return record
    }

    @Test func legacyProjectRetryCannotHideAnEarlierReadFailure() throws {
        let first = try record(state: .failed)
        defer { try? FileManager.default.removeItem(at: first.source.url.deletingLastPathComponent()) }
        let job = UUID(), card = UUID()
        // Use the same resources and timestamp throughout. The journal's order
        // and project IDs distinguish attempts, even after a clock adjustment.
        func attempt(_ failure: ResultFailureReason?, retryOf: UUID? = nil) -> LocalTransferRecord {
            var row = LocalTransferRecord(
                id: UUID(), createdAt: first.createdAt, source: first.source, destinations: first.destinations,
                verificationMode: .standard, cameraSettings: .init(), reportSettings: ReportPrefs(),
                projectID: job, projectCardID: card, retryOf: retryOf)
            row.state = failure == nil ? .completed : .failed
            row.failureReason = failure?.rawValue
            row.results = failure == nil ? [successRow()] : []
            return row
        }
        let fault = attempt(.sourceReadFailed)
        let legacy = attempt(.outOfSpace) // 0.3.2 did not link project retries.
        let retry = attempt(nil, retryOf: legacy.id)
        let direct = attempt(nil)
        #expect(SourceFaultLineage.assess(for: direct, in: [direct, fault]) == .lineageIncomplete([]))
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, legacy, fault]) == .lineageIncomplete([]))
        #expect(SourceFaultLineage.assess(for: retry, in: [legacy, fault]) == .lineageIncomplete([]))
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, legacy]) == .noFaultObserved)
        #expect(SourceFaultLineage.assess(for: direct, in: [fault, direct, legacy]) == .noFaultObserved)
        let linked = attempt(nil, retryOf: fault.id)
        let explicit = SourceFaultLineage.PriorFault(attemptID: fault.id, reasons: ["sourceReadFailed"])
        #expect(SourceFaultLineage.assess(for: linked, in: [linked, fault]) == .priorFaultFound([explicit]))
        #expect(SourceFaultLineage.assess(for: linked, in: [linked, fault, attempt(.sourceUnstable)])
            == .lineageIncomplete([explicit]))
    }

    @Test func legacyHoldRequiresTheSameProjectCardAndUnresolvedEvidence() throws {
        let base = try record()
        defer { try? FileManager.default.removeItem(at: base.source.url.deletingLastPathComponent()) }
        let job = UUID(), card = UUID()
        func attempt(_ jobID: UUID?, _ cardID: UUID?) -> LocalTransferRecord {
            LocalTransferRecord(
                id: UUID(), createdAt: base.createdAt, source: base.source, destinations: base.destinations,
                verificationMode: .standard, cameraSettings: .init(), reportSettings: ReportPrefs(),
                projectID: jobID, projectCardID: cardID)
        }
        let current = attempt(job, card)
        var prior = attempt(job, card)
        prior.state = .interrupted
        #expect(SourceFaultLineage.assess(for: current, in: [current, prior]) == .lineageIncomplete([]))
        prior.state = .issues
        prior.results = [faultRow(.sourceUnstable)]
        #expect(SourceFaultLineage.assess(for: current, in: [current, prior]) == .lineageIncomplete([]))
        for other in [attempt(UUID(), card), attempt(job, UUID()), attempt(nil, card), attempt(job, nil), base] {
            #expect(SourceFaultLineage.assess(for: other, in: [other, prior]) == .noFaultObserved)
        }
        prior.results = [faultRow(.outOfSpace)]
        #expect(SourceFaultLineage.assess(for: current, in: [current, prior]) == .noFaultObserved)
        prior.results = []
        for state in [LocalTransferState.queued, .running, .cancelled] {
            prior.state = state
            #expect(SourceFaultLineage.assess(for: current, in: [current, prior]) == .noFaultObserved)
        }
    }

    @Test func faultsTraverseMultipleLinksOldestFirst() throws {
        let first = try record(rows: [faultRow(.sourceUnstable)])
        let second = try record(retryOf: first.id, rows: [faultRow(.sourceReadFailed)])
        let third = try record(retryOf: second.id, rows: [successRow()])
        let faults = SourceFaultLineage.assess(for: third, in: [third, second, first]).faults
        #expect(faults.map(\.attemptID) == [first.id, second.id])
    }

    @Test func nonSourceFailuresAndSuccessesDoNotWarn() throws {
        let first = try record(rows: [faultRow(.outOfSpace), successRow()])
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .noFaultObserved)
        // A successful row carrying a reason token is not a fault.
        let clean = try record(rows: [ResultRow(
            path: "CLIPS/clip.MOV", status: ResultOutcome.verified.statusText,
            size: 4, checksum: "abc", destination: "backup",
            failureReason: ResultFailureReason.sourceUnstable.rawValue)])
        let afterClean = try record(retryOf: clean.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: afterClean, in: [afterClean, clean]) == .noFaultObserved)
    }

    @Test func assessmentDistinguishesCompleteFromBrokenChains() throws {
        // No retry link at all: the chain is trivially complete.
        let standalone = try record(rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: standalone, in: [standalone]) == .noFaultObserved)

        // A faulted predecessor, fully reachable.
        let first = try record(rows: [faultRow(.sourceUnstable)])
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first])
            == .priorFaultFound([.init(attemptID: first.id, reasons: [ResultFailureReason.sourceUnstable.rawValue])]))

        // A retry whose predecessor is gone: unknown, not "no fault".
        let orphan = try record(retryOf: UUID(), rows: [successRow()])
        let orphanAssessment = SourceFaultLineage.assess(for: orphan, in: [orphan])
        #expect(orphanAssessment == .lineageIncomplete([]))
        #expect(orphanAssessment.preventsSafeToEraseClaim)
        #expect(orphanAssessment.faults.isEmpty)
    }

    @Test func missingPredecessorAndCyclesStopWithoutClaiming() throws {
        let orphan = try record(retryOf: UUID(), rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: orphan, in: [orphan]).faults.isEmpty)

        let firstID = UUID()
        let secondID = UUID()
        var first = try record(retryOf: secondID, rows: [faultRow(.sourceUnstable)])
        first = LocalTransferRecord(
            id: firstID, createdAt: first.createdAt, source: first.source,
            destinations: first.destinations, verificationMode: .standard,
            cameraSettings: .init(), reportSettings: ReportPrefs(),
            generateASCMHL: false, retryOf: secondID)
        first.results = [faultRow(.sourceUnstable)]
        var second = try record(retryOf: firstID, rows: [successRow()])
        second = LocalTransferRecord(
            id: secondID, createdAt: second.createdAt, source: second.source,
            destinations: second.destinations, verificationMode: .standard,
            cameraSettings: .init(), reportSettings: ReportPrefs(),
            generateASCMHL: false, retryOf: firstID)
        second.results = [successRow()]
        // The cycle terminates; the one reachable fault is still reported,
        // and the assessment says the chain was never fully walked.
        #expect(SourceFaultLineage.assess(for: second, in: [second, first]).faults.count == 1)
        #expect(SourceFaultLineage.assess(for: second, in: [second, first]).preventsSafeToEraseClaim)
        if case .lineageIncomplete(let faults) = SourceFaultLineage.assess(for: second, in: [second, first]) {
            #expect(faults.count == 1)
        } else {
            Issue.record("Expected lineageIncomplete for a cyclic chain")
        }
    }

    /// An attempt that failed before this release wrote reason tokens, or
    /// that failed before producing rows, says nothing about the card. It
    /// is unknown, never clean.
    @Test(arguments: [LocalTransferState.failed, .interrupted, .issues])
    func unclassifiedUnsuccessfulPredecessorIsIncompleteNotClean(state: LocalTransferState) throws {
        let first = try record(rows: [], state: state)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
    }

    /// GitHub #93 review: attempt 1 verifies, attempt 2 finds the backup's
    /// existing file has the same size but different contents, and attempt
    /// 3 verifies after that file is removed. The mismatch may mean the card
    /// returned different bytes, so it explains nothing about the card and
    /// attempt 3 must not reach safe to erase. A size conflict stays a
    /// classified backup-side failure.
    @Test(arguments: [LocalTransferState.issues, .failed])
    func contentDiffersConflictLeavesTheCardUnproven(state: LocalTransferState) throws {
        let first = try record(rows: [successRow()])
        let second = try record(retryOf: first.id, rows: [faultRow(.existingDestinationContentDiffers)], state: state)
        let third = try record(retryOf: second.id, rows: [successRow()])
        let assessment = SourceFaultLineage.assess(for: third, in: [third, second, first])
        #expect(assessment == .lineageIncomplete([]))
        #expect(assessment.preventsSafeToEraseClaim)

        let sizeConflict = try record(retryOf: first.id, rows: [faultRow(.existingDestinationConflict)], state: state)
        let afterSize = try record(retryOf: sizeConflict.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: afterSize, in: [afterSize, sizeConflict, first]) == .noFaultObserved)
    }

    @Test func failedRowWithoutReasonIsIncompleteNotClean() throws {
        let first = try record(rows: [failedRowWithoutReason()], state: .issues)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
    }

    /// A cancellation is the person's choice, not a card fault, and a
    /// classified non-source failure says the card read fine.
    @Test func cancelledAndNonSourceFailuresStillCountAsWalked() throws {
        let cancelled = try record(rows: [], state: .cancelled)
        let outOfSpace = try record(retryOf: cancelled.id, rows: [faultRow(.outOfSpace)], state: .issues)
        let retry = try record(retryOf: outOfSpace.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, outOfSpace, cancelled]) == .noFaultObserved)
    }

    @Test func chainOfExactlyTheLimitCompletesAndOneMoreDoesNot() throws {
        var records: [LocalTransferRecord] = [try record(rows: [successRow()])]
        for _ in 0..<SourceFaultLineage.maximumLinks {
            records.append(try record(retryOf: records.last!.id, rows: [successRow()]))
        }
        // records.last has exactly maximumLinks predecessors.
        #expect(SourceFaultLineage.assess(for: records.last!, in: records) == .noFaultObserved)
        records.append(try record(retryOf: records.last!.id, rows: [successRow()]))
        #expect(SourceFaultLineage.assess(for: records.last!, in: records) == .lineageIncomplete([]))
    }

    /// The card failed during the final check, after every file had been
    /// published as verified. The interrupted record carries only
    /// successful rows and no reason, so it must read as unknown.
    @Test(arguments: [LocalTransferState.interrupted, .failed])
    func unfinishedPredecessorWithOnlySuccessfulRowsIsIncomplete(state: LocalTransferState) throws {
        let first = try record(rows: [successRow()], state: state)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
    }

    /// A failed attempt that explains itself with a non-source reason is
    /// classified: the card read fine, the backup did not.
    @Test func failedPredecessorWithClassifiedNonSourceReasonIsWalked() throws {
        let first = try record(rows: [successRow(), faultRow(.outOfSpace)], state: .failed)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .noFaultObserved)
    }

    /// A failure explained on the record itself: "not connected" never read
    /// the card and counts as walked; a record-level source read failure is
    /// a prior fault.
    @Test func recordLevelReasonsClassifyRowlessFailures() throws {
        var notConnected = try record(rows: [], state: .failed)
        notConnected.failureReason = ResultFailureReason.sourceNotConnected.rawValue
        let afterNotConnected = try record(retryOf: notConnected.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: afterNotConnected, in: [afterNotConnected, notConnected]) == .noFaultObserved)

        var unreadable = try record(rows: [], state: .failed)
        unreadable.failureReason = ResultFailureReason.sourceReadFailed.rawValue
        let afterUnreadable = try record(retryOf: unreadable.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: afterUnreadable, in: [afterUnreadable, unreadable])
            == .priorFaultFound([.init(attemptID: unreadable.id, reasons: [ResultFailureReason.sourceReadFailed.rawValue])]))
    }

    /// One explained row never explains another: a failed attempt with an
    /// out-of-space row and a row that died for no recorded reason is unknown.
    @Test func mixedExplainedAndUnexplainedRowsAreIncomplete() throws {
        let first = try record(rows: [faultRow(.outOfSpace), failedRowWithoutReason()], state: .failed)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
        var explainedRecord = try record(rows: [failedRowWithoutReason()], state: .failed)
        explainedRecord.failureReason = ResultFailureReason.backupRefused.rawValue
        let retry2 = try record(retryOf: explainedRecord.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry2, in: [retry2, explainedRecord]) == .lineageIncomplete([]))
    }

    private func omittedRows() -> [ResultRow] {
        [
            ResultRow(path: "CLIPS/._clip.MOV", status: ResultOutcome.excludedAppleDouble.statusText,
                      size: 4_096, checksum: nil, destination: "backup"),
        ]
    }

    /// A reviewed AppleDouble exclusion is a deliberate omission, not a
    /// failure. It carries no reason and must not
    /// make an otherwise explained attempt unknown, or a clean retry could
    /// never reach safe to erase.
    @Test(arguments: [LocalTransferState.failed, .interrupted, .issues, .cancelled])
    func omittedRowsDoNotMakeAnExplainedAttemptUnknown(state: LocalTransferState) throws {
        let first = try record(rows: [successRow(), faultRow(.outOfSpace)] + omittedRows(), state: state)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .noFaultObserved)
    }

    /// Omitted rows never explain a stop either: a genuinely unexplained
    /// failed row beside them still leaves the attempt unknown, and a failed
    /// attempt whose only non-success rows are omissions says nothing.
    @Test func omittedRowsNeverExplainAnUnexplainedFailure() throws {
        let first = try record(rows: [failedRowWithoutReason()] + omittedRows(), state: .failed)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
        let onlyOmitted = try record(rows: [successRow()] + omittedRows(), state: .failed)
        let afterOmitted = try record(retryOf: onlyOmitted.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: afterOmitted, in: [afterOmitted, onlyOmitted]) == .lineageIncomplete([]))
    }

    /// A cancelled attempt is the person's choice, but a row that failed
    /// unexplained before the cancel is still unexplained.
    @Test func cancelledAttemptWithAnUnexplainedRowIsIncomplete() throws {
        let first = try record(rows: [successRow(), failedRowWithoutReason()], state: .cancelled)
        let retry = try record(retryOf: first.id, rows: [successRow()])
        #expect(SourceFaultLineage.assess(for: retry, in: [retry, first]) == .lineageIncomplete([]))
    }
}
