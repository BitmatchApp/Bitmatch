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
    private func attempt(state: LocalTransferState, rows: [ResultRow] = [], recoverable: Bool = true) throws -> LocalTransferRecord {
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
        let remote = RemoteSnapshotBuilder.row(record, history: [record])
        #expect(remote.canRetry == false && remote.summary == TransferLibraryPresentation.partialFileNotice)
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
