#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// What History offers after an attempt left a partly copied file behind.
@MainActor
struct RecoveryReviewPresentationTests {
    /// A saved recovery point is written only by a running transfer, so add
    /// one to the saved form of a record.
    private func attempt(state: LocalTransferState, rows: [ResultRow] = [], recoverable: Bool = true,
                         movedAside: Bool = false) throws -> LocalTransferRecord {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = try LocalTransferResource(url: root)
        var record = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: folder, destinations: [folder], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: true)
        record.state = state
        record.results = rows
        record.operationID = UUID()
        guard recoverable else { return record }
        var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        saved["prefixHints"] = Data("saved point".utf8).base64EncodedString()
        if movedAside {
            let file: [String: Any] = ["device": 1, "inode": 2, "size": 3, "modificationSeconds": 4, "modificationNanoseconds": 5,
                                       "changeSeconds": 6, "changeNanoseconds": 7]
            let ticket: [String: Any] = [
                "path": "clip.mov", "source": file, "partial": file, "birthSeconds": 1, "birthNanoseconds": 1,
                "prefixSHA256": Data(repeating: 1, count: 32).base64EncodedString(), "marker": "status", "markerIdentity": file,
                "directory": ["inode": 1, "birthSeconds": 1, "birthNanoseconds": 1, "device": 1],
                "heldAs": "clip.mov.bitmatch-failed"]
            let operation = try #require(record.operationID).uuidString
            saved["prefixHints"] = try JSONSerialization.data(withJSONObject: [[
                "record": record.id.uuidString, "operation": operation,
                "fingerprint": String(repeating: "a", count: 64), "ticket": ticket] as [String: Any]]).base64EncodedString()
        }
        saved["outputReservation"] = ["components": ["CARD"], "directories": [Any]()] as [String: Any]
        let restored = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: saved))
        #expect(restored.offersFreshRecovery)
        return restored
    }

    private func failedRow(_ reason: ResultFailureReason?) -> ResultRow {
        ResultRow(path: "DCIM/clip.mov", status: ResultOutcome.failed.statusText, size: 10, checksum: nil,
                  destination: "Backup", failureReason: reason?.rawValue)
    }

    /// Plant: judge a blocked retry by the saved rows alone. A crash leaves none.
    @Test(arguments: [LocalTransferState.interrupted, .cancelled, .failed, .issues])
    func aPartialFileLeadsToReviewInsteadOfRetry(state: LocalTransferState) throws {
        let record = try attempt(state: state)
        let actions = TransferLibraryPresentation.actions(for: record, history: [record])
        #expect(!actions.retry && !actions.retryWithoutASCMHL)
        #expect(actions.reconnect && actions.export)
        #expect(actions.folderConflict == TransferLibraryPresentation.partialFileNotice)
        // The original folders can still be retried, behind the conflict review.
        #expect(TransferLibraryPresentation.reconnectAction(record, stale: [], checkedRevision: 0, history: [record]) == .reviewConflict)
        let guidance = try #require(TransferLibraryPresentation.reconnectGuidance(for: record, stale: []))
        #expect(guidance.contains("new folders") && !guidance.contains("Retry"))
        let remote = RemoteSnapshotBuilder.row(record, history: [record], changed: false)
        #expect(remote.canRetry == false && remote.summary.hasSuffix(TransferLibraryPresentation.remotePartialFileNotice))
    }

    /// The card came out: the half copy was renamed, so Retry copies only what
    /// is missing. Recovering in new folders stays in the review.
    /// Plant: hide Retry whenever a recovery point exists.
    @Test(arguments: [LocalTransferState.cancelled, .failed, .issues])
    func aHalfCopyThatWasMovedAsideKeepsRetry(state: LocalTransferState) throws {
        let record = try attempt(state: state, movedAside: true)
        let actions = TransferLibraryPresentation.actions(for: record, history: [record])
        #expect(actions.retry && actions.folderConflict == nil)
        #expect(!TransferLibraryPresentation.isBlockedByPartialFile(record))
        #expect(TransferLibraryPresentation.reconnectAction(record, stale: [], checkedRevision: 0, history: [record]) == .retry)
        #expect(RemoteSnapshotBuilder.row(record, history: [record], changed: false).canRetry == true)
    }

    /// Plant: count every retry as needing no space.
    @Test func aWaitingRecoveryNeedsSpaceForAnotherFullCopy() throws {
        var saved = try #require(JSONSerialization.jsonObject(
            with: JSONEncoder().encode(attempt(state: .queued, recoverable: false))) as? [String: Any])
        func needed() throws -> Int64? {
            var record = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: saved))
            record.estimatedSourceBytes = 400
            return WaitingCardsSpace.bytesNeeded(by: record)
        }
        #expect(try needed() == 400)
        saved["retryOf"] = UUID().uuidString
        #expect(try needed() == nil)
        saved["recoveryOperation"] = UUID().uuidString
        #expect(try needed() == 400)
    }

    private func queueRow(_ record: LocalTransferRecord) throws -> QueueSessionRow {
        try #require(QueueSessionPresentation.completedRow(for: record, in: [record]))
    }

    /// Plant: hide Retry in the queue without saying where to go.
    @Test(arguments: [LocalTransferState.interrupted, .cancelled, .failed])
    func aStoppedQueueRowKeepsItsReasonAndPointsToRecovery(state: LocalTransferState) throws {
        var record = try attempt(state: state)
        record.summary = "Cancelled by user (Mac)."
        let row = try queueRow(record)
        let outcome = try #require(row.outcome)
        #expect(!outcome.canRetry)
        #expect(row.cause == "Cancelled by user (Mac). " + TransferLibraryPresentation.partialFileNotice)
        #expect(row.metaLine().contains("Review recovery in History"))
        // The expanded row already shows the reason above this line.
        #expect(outcome.verdict.detail.contains("Cancelled by user (Mac)"))
        #expect(row.causeBeyond(outcome.verdict.detail) == TransferLibraryPresentation.partialFileNotice)

        var plain = try attempt(state: state, recoverable: false)
        plain.summary = record.summary
        let plainRow = try queueRow(plain)
        #expect(plainRow.outcome?.canRetry == true && plainRow.cause == record.summary)
    }

    /// Plant: let the partial-file notice replace the drive and its reason.
    @Test func aLostBackupIsStillNamedBesideTheRecoveryPointer() throws {
        var record = try attempt(state: .issues)
        let backup = try #require(record.resultDestinationURLs.first)
        record.results = [ResultRow(
            path: "DCIM/clip.mov", status: ResultOutcome.failed.statusText, size: 10, checksum: nil,
            destination: backup.lastPathComponent, destinationPath: backup.appendingPathComponent("clip.mov").path,
            failureReason: ResultFailureReason.destinationUnavailable.rawValue)]
        let row = try queueRow(record)
        let drive = DestinationIdentityPresentation.title(for: backup)
        let reason = "\(drive) could not be opened or written · 1 file failed"
        #expect(row.cause == reason + ". " + TransferLibraryPresentation.partialFileNotice)
        #expect(row.copySummary.contains(reason))
        #expect(row.outcome?.canRetry == false)
    }

    /// Plant: replace the saved summary, or name a button the paired device lacks.
    @Test func aPairedDeviceKeepsTheReasonAndPointsToTheMac() async throws {
        var record = try attempt(state: .interrupted)
        record.summary = "Backup disconnected"
        let notice = TransferLibraryPresentation.remotePartialFileNotice
        #expect(notice.contains("Keep the card") && notice.contains("on the Mac"))
        #expect(RemoteSnapshotBuilder.row(record, history: [record], changed: false).summary == "Backup disconnected. " + notice)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-remote-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("history.json")
        try JSONEncoder().encode([record]).write(to: file)
        let surface = FakeRemoteSurface(journal: LocalTransferJournal(fileURL: file))
        let host = RemoteHostState(revisions: ResourceRevisions(selection: 1, queue: 2, operation: 1, settings: 1, state: 1))
        let admission = try RemoteAdmissionStore(fileURL: directory.appendingPathComponent("admissions.json"))
        let executor = RemoteCommandExecutor(surface: surface, host: host, admission: admission, safeToErase: { _, _ in false })
        let outcome = await executor.execute(RemoteCommand(
            client: ClientID(), request: RequestID(), session: SessionID(),
            body: .retry(recordID: record.id, queueRevision: 2)))
        #expect(outcome == .rejected(.hostRefused(wording: notice)))
        #expect(surface.calls.isEmpty)
    }

    @Test func anAttemptWithNoPartialFileKeepsRetry() throws {
        let record = try attempt(state: .interrupted, recoverable: false)
        let actions = TransferLibraryPresentation.actions(for: record, history: [record])
        #expect(actions.retry && actions.folderConflict == nil)
        #expect(TransferLibraryPresentation.reconnectAction(record, stale: [], checkedRevision: 0, history: [record]) == .retry)
    }

    /// A conflict named by the saved rows is the more exact warning.
    @Test func aRecordedConflictIsStillNamed() throws {
        let record = try attempt(state: .issues, rows: [failedRow(.existingDestinationConflict)])
        let conflict = try #require(TransferLibraryPresentation.actions(for: record).folderConflict)
        #expect(conflict.contains("conflicts with the card"))
    }

    /// Plant: always show the sentence, or never.
    @Test func recoverySaysTheCardStaysMarkedOnlyWhenItWill() throws {
        let crashed = try attempt(state: .interrupted)
        let unexplained = try attempt(state: .issues, rows: [failedRow(nil)])
        let cardFault = try attempt(state: .issues, rows: [failedRow(.sourceReadFailed)])
        for parent in [crashed, unexplained, cardFault] {
            let notice = try #require(TransferLibraryPresentation.recoveryKeepsCardNotice(for: parent, in: [parent]))
            #expect(notice.contains("keep the card"))
        }
        let cancelled = try attempt(state: .cancelled)
        let lostDrive = try attempt(state: .issues, rows: [failedRow(.destinationUnavailable)])
        for parent in [cancelled, lostDrive] {
            #expect(TransferLibraryPresentation.recoveryKeepsCardNotice(for: parent, in: [parent]) == nil)
        }
    }
}
#endif
