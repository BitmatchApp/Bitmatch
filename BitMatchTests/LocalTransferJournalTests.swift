import Foundation
import Synchronization
import Testing
@testable import BitMatch
import BitMatchEngine

@MainActor
struct LocalTransferJournalTests {
    @Test func historyRecoveryNeedsConfirmationAndRelaunch() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var seed: LocalTransferJournal? = LocalTransferJournal(fileURL: f.journal)
        let id = try seed!.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                                   verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try seed!.fail(id: id, summary: "Card missing")
        seed = nil
        let data = try Data(contentsOf: f.journal)
        var rows = try #require(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        rows[0]["results"] = "unreadable"
        let original = try JSONSerialization.data(withJSONObject: rows)
        try original.write(to: f.journal)
        var journal: LocalTransferJournal? = LocalTransferJournal(fileURL: f.journal)
        let plan = try #require(journal?.repairPlan)
        #expect(try Data(contentsOf: f.journal) == original)
        await journal?.repairUnreadableResults(plan)
        #expect(journal?.repairPlan == nil)
        #expect(journal?.repairingHistory == false)
        #expect(journal?.persistenceError?.contains("reopen") == true)
        #expect(journal?.historyAvailable == false)
        journal = nil
        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.historyAvailable)
        #expect(restored.records.first?.id == id)
        #expect(restored.records.first?.state == .interrupted)
    }

    @Test func reportHandlingEligibilityIsCachedAcrossRepeatedReads() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let checks = Mutex(0)
        let mainThread = Mutex(false)
        let journal = LocalTransferJournal(fileURL: f.journal, beforeReportHandlingCheck: {
            checks.withLock { $0 += 1 }
            mainThread.withLock { $0 = Thread.isMainThread }
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try journal.markRunning(id: id)
        try journal.interrupt(id: id, summary: "Keep the card", pendingWithdrawalReason: "Unavailable", pendingWithdrawalPaths: [f.destination.appendingPathComponent("Reports/report.json").path])
        for _ in 0..<100 where checks.withLock({ $0 }) == 0 { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<100 { _ = journal.canMarkReportsHandled(id: id) }
        #expect(checks.withLock { $0 } == 1)
        #expect(!mainThread.withLock { $0 })
    }

    // Plant: trust the cached eligibility in markReportsHandled instead of checking disk.
    @Test func markHandledRechecksDiskAndRetriesWhenProofAppears() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let json = f.destination.appendingPathComponent("Reports/report.json")
        let id = try seedPendingWithoutVolumeIdentity(f, path: json.path)
        let retries = Mutex(0)
        let journal = LocalTransferJournal(fileURL: f.journal, beforeWithdrawalRetry: { _ in retries.withLock { $0 += 1 } })
        for _ in 0..<100 where journal.withdrawalRetryIsInFlight(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        retries.withLock { $0 = 0 }
        for _ in 0..<100 where !journal.canMarkReportsHandled(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(journal.canMarkReportsHandled(id: id))
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: ["jobId": id.uuidString, "source": ["path": f.source.path]]).write(to: json)
        do {
            try await journal.markReportsHandled(id: id, displayedPaths: journal.records.first { $0.id == id }?.pendingWithdrawalPaths ?? [], displayedRevision: journal.records.first { $0.id == id }?.revision)
            Issue.record("The action must refuse when ownership proof appears")
        } catch {
            #expect(error.localizedDescription.contains("withdrawn automatically"))
        }
        #expect(retries.withLock { $0 } == 1)
        #expect(journal.records.first(where: { $0.id == id })?.summary.contains("marked handled") == false)
    }

    @Test func retryTriggerAndUnchangedOutcomeInvalidateEligibility() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let path = f.destination.appendingPathComponent("Reports/report.json").path
        let id = try seedPendingWithoutVolumeIdentity(f, path: path)
        let checks = Mutex(0)
        let journal = LocalTransferJournal(fileURL: f.journal, beforeReportHandlingCheck: { checks.withLock { $0 += 1 } })
        for _ in 0..<100 where journal.withdrawalRetryIsInFlight(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<100 where !journal.canMarkReportsHandled(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(journal.canMarkReportsHandled(id: id))
        let previousChecks = checks.withLock { $0 }
        journal.applicationWillEnterForeground()
        #expect(!journal.canMarkReportsHandled(id: id))
        for _ in 0..<100 where journal.withdrawalRetryIsInFlight(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<100 where !journal.canMarkReportsHandled(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(journal.canMarkReportsHandled(id: id))
        #expect(checks.withLock { $0 } > previousChecks)
    }

    // Plant: remove the generation comparison after the off-main check.
    @Test func markHandledRefusesWhenRecordChangesDuringCheck() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let path = f.destination.appendingPathComponent("Reports/report.json").path
        let id = try seedPendingWithoutVolumeIdentity(f, path: path)
        let gate = Mutex((armed: false, entered: false, release: false))
        let journal = LocalTransferJournal(fileURL: f.journal, beforeReportHandlingCheck: {
            let wait = gate.withLock { state in
                if state.armed { state.entered = true; return true }
                return false
            }
            if wait {
                while !gate.withLock({ $0.release }) { Thread.sleep(forTimeInterval: 0.001) }
            }
        })
        defer { gate.withLock { $0.release = true } }
        for _ in 0..<100 where journal.withdrawalRetryIsInFlight(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        for _ in 0..<100 where !journal.canMarkReportsHandled(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(journal.canMarkReportsHandled(id: id))
        gate.withLock { $0.armed = true }
        let action = Task { try await journal.markReportsHandled(id: id, displayedPaths: journal.records.first { $0.id == id }?.pendingWithdrawalPaths ?? [], displayedRevision: journal.records.first { $0.id == id }?.revision) }
        for _ in 0..<100 where !gate.withLock({ $0.entered }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(gate.withLock { $0.entered })
        journal.retainInterruptedOverride(id: id, summary: "Changed record", results: [],
                                          pendingWithdrawalReason: "Still pending", pendingWithdrawalPaths: [path])
        gate.withLock { $0.release = true }
        do {
            try await action.value
            Issue.record("A changed record must not be acknowledged")
        } catch {
            #expect(error.localizedDescription.contains("withdrawn automatically"))
        }
        #expect(journal.records.first(where: { $0.id == id })?.pendingWithdrawalPaths == [path])
    }

    @Test func markHandledRefusesChangedConfirmation() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let oldPath = f.destination.appendingPathComponent("Reports/old.json").path
        let newPath = f.destination.appendingPathComponent("Reports/new.json").path
        let id = try seedPendingWithoutVolumeIdentity(f, path: oldPath)
        let journal = LocalTransferJournal(fileURL: f.journal)
        for _ in 0..<100 where journal.withdrawalRetryIsInFlight(id: id) { try await Task.sleep(for: .milliseconds(10)) }
        let displayed = try #require(journal.records.first { $0.id == id })
        journal.retainInterruptedOverride(id: id, summary: "Changed", results: [], pendingWithdrawalReason: "Pending", pendingWithdrawalPaths: [newPath])
        await #expect(throws: LocalTransferJournal.ReportHandlingError.self) {
            try await journal.markReportsHandled(id: id, displayedPaths: displayed.pendingWithdrawalPaths ?? [], displayedRevision: displayed.revision)
        }
        #expect(journal.records.first { $0.id == id }?.pendingWithdrawalPaths == [newPath])
        let current = try #require(journal.records.first { $0.id == id })
        await #expect(throws: LocalTransferJournal.ReportHandlingError.self) {
            try await journal.markReportsHandled(id: id, displayedPaths: [newPath], displayedRevision: (current.revision ?? 0) &+ 1)
        }
        #expect(journal.records.first { $0.id == id }?.pendingWithdrawalPaths == [newPath])
    }

    private func seedPendingWithoutVolumeIdentity(_ f: (root: URL, source: URL, destination: URL, journal: URL), path: String) throws -> UUID {
        let id: UUID
        do {
            let store = TransferJournal(fileURL: f.journal, recoverReportsOnInit: false)
            id = try store.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                   cameraSettings: .init(), reportSettings: .init())
            try store.markRunning(id: id)
            try store.recordPendingReportPaths(id: id, paths: [path])
            try store.interrupt(id: id, summary: "Keep the card", pendingWithdrawalReason: "Unavailable", pendingWithdrawalPaths: [path])
        }
        var records = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: f.journal)) as? [[String: Any]])
        var destinations = try #require(records[0]["destinations"] as? [[String: Any]])
        destinations[0].removeValue(forKey: "volumeID")
        records[0]["destinations"] = destinations
        try JSONSerialization.data(withJSONObject: records).write(to: f.journal)
        return id
    }

    @Test func reportHandlingIsBlockedDuringWithdrawalRetry() async throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try journal.markRunning(id: id)
        let report = f.destination.appendingPathComponent("Reports/report.json").path
        try journal.interrupt(id: id, summary: "Keep the card", pendingWithdrawalReason: "Unavailable", pendingWithdrawalPaths: [report])
        #expect(!journal.withdrawalRetryIsInFlight(id: id))
        journal.retryPendingReportWithdrawals(id: id)
        #expect(journal.withdrawalRetryIsInFlight(id: id))
        await #expect(throws: LocalTransferJournal.ReportHandlingError.self) { try await journal.markReportsHandled(id: id, displayedPaths: journal.records.first { $0.id == id }?.pendingWithdrawalPaths ?? [], displayedRevision: journal.records.first { $0.id == id }?.revision) }
        #expect(journal.records.first(where: { $0.id == id })?.pendingWithdrawalPaths == [report])
    }

    @Test func fingerprintMatchRequiresVerifiedCompletedHistory() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let fingerprint = "abc123"

        let verifiedID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: verifiedID)
        try journal.recordPlan(id: verifiedID, fileCounts: [1])
        try journal.finish(
            id: verifiedID,
            results: [ResultRow(
                path: "clip.mov", status: "✅ Verified", size: 1, checksum: "abc",
                destination: "Backup", destinationPath: f.destination.appendingPathComponent("clip.mov").path
            )],
            summary: "Done", hadIssues: false, sourceFingerprint: fingerprint
        )
        let match = try #require(journal.matchingVerifiedRecord(sourceFingerprint: fingerprint))
        #expect(match.id == verifiedID)

        let issueID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: issueID)
        try journal.finish(
            id: issueID,
            results: [ResultRow(path: "clip.mov", status: "❌ Failed", size: 1, checksum: nil, destination: "Backup")],
            summary: "Failed", hadIssues: true, sourceFingerprint: "issues"
        )
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "issues") == nil)

        let quickID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .quick,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: quickID)
        try journal.finish(
            id: quickID,
            results: [ResultRow(path: "clip.mov", status: "✅ Copied", size: 1, checksum: nil, destination: "Backup")],
            summary: "Done", hadIssues: false, sourceFingerprint: "quick"
        )
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "quick") == nil)

        let incompleteID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: incompleteID)
        try journal.finish(
            id: incompleteID,
            results: [ResultRow(
                path: "clip.mov", status: "✅ Verified", size: 1, checksum: "abc",
                destination: "Somewhere else", destinationPath: "/missing/clip.mov"
            )],
            summary: "Done", hadIssues: false, sourceFingerprint: "incomplete"
        )
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "incomplete") == nil)
    }

    @Test func fingerprintMatchRejectsIncompleteRecordedPlan() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [2])
        try journal.finish(
            id: id,
            results: [ResultRow(
                path: "clip.mov", status: ResultOutcome.verified.statusText, size: 1,
                checksum: "abc", destination: "Backup",
                destinationPath: f.destination.appendingPathComponent("clip.mov").path
            )],
            summary: "Done", hadIssues: false, sourceFingerprint: "short-plan"
        )

        #expect(journal.records.first?.state == .issues)
        #expect(journal.records.first?.summary == "Transfer results are incomplete. Do not erase the card.")
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "short-plan") == nil)

        let duplicateID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: duplicateID)
        try journal.recordPlan(id: duplicateID, fileCounts: [2])
        let row = ResultRow(
            path: "clip.mov", status: ResultOutcome.verified.statusText, size: 1,
            checksum: "abc", destination: "Backup",
            destinationPath: f.destination.appendingPathComponent("clip.mov").path
        )
        try journal.finish(
            id: duplicateID, results: [row, row], summary: "Done",
            hadIssues: false, sourceFingerprint: "duplicate-plan"
        )
        #expect(journal.records.first?.state == .issues)
        #expect(journal.matchingVerifiedRecord(sourceFingerprint: "duplicate-plan") == nil)
    }

    @Test func reviewedExclusionDoesNotBecomeAnIncompletePlanAlarm() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        let selected = ResultRow(
            path: "clip.mov", status: ResultOutcome.verified.statusText, size: 1,
            checksum: "abc", destination: "Backup",
            destinationPath: f.destination.appendingPathComponent("clip.mov").path
        )
        let excluded = ResultRow(
            path: "._clip.mov", status: ResultOutcome.excludedAppleDouble.statusText, size: 1,
            checksum: nil, destination: "Backup"
        )
        try journal.finish(
            id: id, results: [selected, excluded],
            summary: "Selected files verified; AppleDouble excluded.", hadIssues: true
        )

        #expect(journal.records.first?.state == .issues)
        #expect(journal.records.first?.summary == "Selected files verified; AppleDouble excluded.")
    }

    @Test func standardTransferCannotFinishWithCopiedButUnverifiedResults() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        try journal.finish(
            id: id,
            results: [ResultRow(
                path: "clip.mov", status: ResultOutcome.copiedUnverified.statusText, size: 1,
                checksum: nil, destination: "Backup",
                destinationPath: f.destination.appendingPathComponent("clip.mov").path
            )],
            summary: "All files verified.", hadIssues: false
        )

        #expect(journal.records.first?.state == .issues)
        #expect(journal.records.first?.summary == "Some selected files were not verified. Do not erase the card.")
    }

    @Test func quickReportFailureRemainsAnIssueAfterReload() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        do {
            let journal = LocalTransferJournal(fileURL: f.journal)
            let id = try journal.enqueue(
                sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .quick,
                cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
            )
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1])
            try journal.finish(
                id: id,
                results: [ResultRow(
                    path: "clip.mov", status: ResultOutcome.copiedUnverified.statusText, size: 1,
                    checksum: nil, destination: "Backup",
                    destinationPath: f.destination.appendingPathComponent("clip.mov").path
                )],
                summary: "All selected files copied, but the report could not be saved.",
                hadIssues: true, quickOnlyUnverified: false
            )

            let saved = try #require(journal.records.first)
            #expect(saved.state == .issues)
            #expect(saved.quickOnlyUnverified == false)
            #expect(TransferLibraryPresentation.safetyState(for: saved, in: [saved]) == .needsAttention)
        }

        let restored = try #require(LocalTransferJournal(fileURL: f.journal).records.first)
        #expect(restored.quickOnlyUnverified == false)
        #expect(TransferLibraryPresentation.safetyState(for: restored, in: [restored]) == .needsAttention)
    }

    @Test func oldHistoryJSONDecodesWithoutNewSourceAndDiskFields() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try LocalTransferResource(url: f.source)
        let destination = try LocalTransferResource(url: f.destination)
        let record = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: source, destinations: [destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        var oldSource = try #require(object["source"] as? [String: Any])
        oldSource.removeValue(forKey: "creationDate")
        object["source"] = oldSource
        object.removeValue(forKey: "sourceFingerprint")
        object.removeValue(forKey: "independentDestinationCount")
        object.removeValue(forKey: "quickOnlyUnverified")

        let decoded = try JSONDecoder().decode(
            LocalTransferRecord.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.source.creationDate == nil)
        #expect(decoded.retryOf == nil)
        #expect(decoded.plannedFileCounts == nil)
        #expect(decoded.sourceFingerprint == nil)
        #expect(decoded.independentDestinationCount == nil)
        #expect(decoded.quickOnlyUnverified == nil)
    }

    @Test func recoveryExportsKeepLineageAndCountsWithoutAccessTokens() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: f.source),
            destinations: [try LocalTransferResource(url: f.destination)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), retryOf: UUID())
        record.plannedFileCounts = [2]
        record.results = [ResultRow(path: "a.mov", status: ResultOutcome.verified.statusText, size: 1,
                                   checksum: "abc", destination: "Backup", wasReused: true)]
        let json = try TransferHistoryDocument(record: record, history: [record], asCSV: false)
        let payload = try #require(JSONSerialization.jsonObject(with: json.data) as? [String: Any])
        #expect(payload["retryOf"] as? String == record.retryOf?.uuidString)
        #expect(payload["plannedFileCounts"] as? [Int] == [2])
        #expect(!String(decoding: json.data, as: UTF8.self).contains(record.source.bookmark.base64EncodedString()))
        let csv = String(decoding: try TransferHistoryDocument(record: record, history: [record], asCSV: true).data, as: UTF8.self)
        #expect(csv.contains("client,reused"))
        #expect(csv.contains("\"retryOf\",\"\(try #require(record.retryOf).uuidString)\""))
        #expect(csv.contains("\"plannedFileCounts\",\"2\""))
    }

    @Test func runningAttemptPersistsIndependentDestinationCount() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        do {
            let journal = LocalTransferJournal(fileURL: f.journal)
            let id = try journal.enqueue(
                sourceURL: f.source,
                destinationURLs: [f.destination],
                verificationMode: .standard,
                cameraSettings: CameraLabelSettings(),
                reportSettings: ReportPrefs()
            )
            try journal.markRunning(id: id, independentDestinationCount: 1)
        }

        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.records.first?.independentDestinationCount == 1)
    }
    private func fixture() throws -> (root: URL, source: URL, destination: URL, journal: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Card")
        let destination = root.appendingPathComponent("Backup")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        return (root, source, destination, root.appendingPathComponent("journal.json"))
    }

    /// Plant: delete `recovered[index].endedAt = Date()` from
    /// `TransferJournal.init`; the recovered attempt has no terminal time.
    @Test func runningAttemptBecomesInterruptedOnRelaunch() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        do {
        let journal = LocalTransferJournal(fileURL: f.journal)
        var settings = CameraLabelSettings()
        settings.label = "A001"
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: settings, reportSettings: ReportPrefs(), generateASCMHL: false)
        settings.label = "A002"
        try journal.markRunning(id: id)
        }
        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.records.first?.state == .interrupted)
        #expect(restored.records.first?.cameraSettings.label == "A001")
        #expect(restored.records.first?.generateASCMHL == false)
        #expect(restored.records.first?.results.isEmpty == true)
        #expect(restored.records.first?.endedAt != nil)

    }

    @Test func historyPreservesFullResultsAndRejectsFalseSuccess() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let row = ResultRow(path: "DCIM/file.mov", status: "❌ Checksum mismatch", size: 123, checksum: "abc",
                            destination: "Backup", destinationPath: f.destination.appendingPathComponent("DCIM/file.mov").path)
        do {
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.markRunning(id: id)

        try journal.finish(id: id, results: [row], summary: "Check backup", hadIssues: false)
        }
        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.records.first?.state == .issues)
        #expect(restored.records.first?.results.first?.destinationPath == row.destinationPath)
        #expect(restored.records.first?.results.first?.checksum == "abc")
        #expect(restored.records.first?.results.first?.id == row.id)
    }

    @Test func historyPersistsCopyAndVerifyDurations() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        do {
            let journal = LocalTransferJournal(fileURL: f.journal)
            let id = try journal.enqueue(
                sourceURL: f.source,
                destinationURLs: [f.destination],
                verificationMode: .standard,
                cameraSettings: CameraLabelSettings(),
                reportSettings: ReportPrefs()
            )
            try journal.markRunning(id: id)
            try journal.finish(
                id: id,
                results: [ResultRow(path: "clip.mov", status: "✅ Verified", size: 1,
                                    checksum: "abc", destination: "Backup")],
                summary: "Done",
                hadIssues: false,
                copyDurationSeconds: 252,
                verifyDurationSeconds: 238,
                performanceTelemetry: TransferPerformanceTelemetry(
                    copyDurationSeconds: 252,
                    verifyDurationSeconds: 238,
                    overlapDurationSeconds: 90,
                    copyBytes: 1_000,
                    verifyBytes: 2_000,
                    mhlDurationSeconds: 12,
                    mhlBytes: 1_000
                )
            )
        }

        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.records.first?.copyDurationSeconds == 252)
        #expect(restored.records.first?.verifyDurationSeconds == 238)
        #expect(restored.records.first?.performanceTelemetry?.overlapDurationSeconds == 90)
        #expect(restored.records.first?.performanceTelemetry?.mhlDurationSeconds == 12)
    }

    @Test func oldHistoryJSONDecodesWithoutPhaseDurations() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let source = try LocalTransferResource(url: f.source)
        let destination = try LocalTransferResource(url: f.destination)
        let record = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: source, destinations: [destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs()
        )
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object.removeValue(forKey: "copyDurationSeconds")
        object.removeValue(forKey: "verifyDurationSeconds")
        object.removeValue(forKey: "performanceTelemetry")

        let oldData = try JSONSerialization.data(withJSONObject: object)
        let decoded = try JSONDecoder().decode(LocalTransferRecord.self, from: oldData)
        #expect(decoded.copyDurationSeconds == nil)
        #expect(decoded.verifyDurationSeconds == nil)
        #expect(decoded.performanceTelemetry == nil)
    }

    /// Journals written before the record-level failure reason existed have
    /// no such key; they decode with the reason unknown.
    @Test func recordsWithoutAFailureReasonKeyStillDecode() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        // The journal holds a file lock while it lives; release it before
        // the file is rewritten and reopened.
        var journal: LocalTransferJournal? = LocalTransferJournal(fileURL: f.journal)
        let id = try #require(journal).enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                               cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try #require(journal).fail(id: id, summary: "Try again", reason: .sourceNotConnected)
        journal = nil
        let encoded = try #require(try? Data(contentsOf: f.journal))
        // The journal file is a JSON array of records.
        var records = try #require(try JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        #expect(records[0]["failureReason"] as? String == ResultFailureReason.sourceNotConnected.rawValue)
        records[0].removeValue(forKey: "failureReason")
        let rewritten = try JSONSerialization.data(withJSONObject: records)
        try rewritten.write(to: f.journal)
        // Decode directly first so a decoding error is reported as such.
        let decoded = try JSONDecoder().decode([LocalTransferRecord].self, from: rewritten)
        #expect(decoded.first { $0.id == id }?.failureReason == nil)
        let reloaded = LocalTransferJournal(fileURL: f.journal)
        let record = try #require(reloaded.records.first { $0.id == id })
        #expect(record.state == .failed)
        #expect(record.failureReason == nil)
    }

    @Test func legacyPhaseDurationsDecodeIntoTelemetry() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var record = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: f.source),
            destinations: [try LocalTransferResource(url: f.destination)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        record.copyDurationSeconds = 18
        record.verifyDurationSeconds = 27
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object.removeValue(forKey: "performanceTelemetry")

        let decoded = try JSONDecoder().decode(
            LocalTransferRecord.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
        #expect(decoded.performanceTelemetry?.copyDurationSeconds == 18)
        #expect(decoded.performanceTelemetry?.verifyDurationSeconds == 27)
    }

    @Test func finishWithoutNewTelemetryPreservesLegacySynthesizedTelemetry() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var record = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: f.source),
            destinations: [try LocalTransferResource(url: f.destination)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        record.copyDurationSeconds = 18
        record.verifyDurationSeconds = 27
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(record)) as? [String: Any])
        object.removeValue(forKey: "performanceTelemetry")
        try JSONSerialization.data(withJSONObject: [object]).write(to: f.journal)

        let journal = LocalTransferJournal(fileURL: f.journal)
        try journal.markRunning(id: record.id)
        try journal.finish(
            id: record.id,
            results: [ResultRow(
                path: "clip.mov", status: "✅ Verified", size: 1,
                checksum: "abc", destination: "Backup"
            )],
            summary: "Done",
            hadIssues: false
        )

        let finished = try #require(journal.records.first)
        #expect(finished.copyDurationSeconds == 18)
        #expect(finished.verifyDurationSeconds == 27)
        #expect(finished.performanceTelemetry?.copyDurationSeconds == 18)
        #expect(finished.performanceTelemetry?.verifyDurationSeconds == 27)
    }

    @Test func retryKeepsPreviousAttemptAndChecksResources() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.markRunning(id: id)
        try journal.interrupt(id: id, summary: "Disconnected")
        let retryID = try journal.requeue(id: id)
        #expect(retryID != id)
        #expect(journal.records.count == 2)
        #expect(journal.records.first?.state == .queued)
        #expect(journal.records.last?.state == .interrupted)
        let access = try journal.prepareToRun(id: retryID)
        #expect(access.sourceURL.standardizedFileURL.resolvingSymlinksInPath() == f.source.standardizedFileURL.resolvingSymlinksInPath())
        access.release()
        try FileManager.default.removeItem(at: f.destination)
        #expect(throws: (any Error).self) { try journal.prepareToRun(id: retryID) }
    }

    @Test func staleLocationsAreDetectedWhenFoldersDisappear() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        #expect(try journal.staleResourceIndexes(id: id) == [])
        try FileManager.default.removeItem(at: f.destination)
        #expect(try journal.staleResourceIndexes(id: id) == [1])
    }

    @Test func reauthorizeRejectsADifferentFolder() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try FileManager.default.removeItem(at: f.destination)
        #expect(throws: LocalTransferJournalError.self) {
            try journal.reauthorize(id: id, resourceIndex: 1, newURL: f.source)
        }
        #expect(throws: LocalTransferJournalError.self) {
            try journal.reauthorize(id: id, resourceIndex: 5, newURL: f.source)
        }
        #expect(journal.records.first?.destinations.first?.url == f.destination)
    }

    @Test func reauthorizeRejectsARecreatedImpostorAtTheSamePath() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try FileManager.default.removeItem(at: f.destination)
        try FileManager.default.createDirectory(at: f.destination, withIntermediateDirectories: true)
        // A fresh URL instance, as a folder picker would hand over.
        let repick = URL(fileURLWithPath: f.destination.path)
        do {
            try journal.reauthorize(id: id, resourceIndex: 1, newURL: repick)
            Issue.record("A recreated folder at the same path must be rejected as a replacement")
        } catch let error as LocalTransferJournalError {
            #expect(error.localizedDescription.contains("not the original folder"))
        }
        #expect(try journal.staleResourceIndexes(id: id) == [1])
    }

    @Test func reauthorizeRejectsAResourceWithPartialIdentity() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var id = UUID()
        do {
            var journal: LocalTransferJournal? = LocalTransferJournal(fileURL: f.journal)
            id = try journal!.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
            let record = try #require(journal!.records.first)

            // Simulate a legacy journal that recorded only one identity
            // component. Reauthorization must fail closed instead of treating
            // the missing component as a wildcard.
            var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode([record])) as? [[String: Any]])
            var destinations = try #require(payload[0]["destinations"] as? [[String: Any]])
            destinations[0].removeValue(forKey: "volumeID")
            payload[0]["destinations"] = destinations
            let data = try JSONSerialization.data(withJSONObject: payload)
            try data.write(to: f.journal, options: .atomic)
            journal = nil
        }
        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(try restored.staleResourceIndexes(id: id) == [1])
        #expect(throws: LocalTransferJournalError.self) {
            try restored.reauthorize(id: id, resourceIndex: 1, newURL: f.destination)
        }
    }

    @Test func reauthorizeAcceptsTheOriginalFolderAndKeepsEvidence() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.markRunning(id: id)
        let row = ResultRow(path: "clip.mov", status: "❌ Failed", size: 1, checksum: nil, destination: "Backup")
        try journal.finish(id: id, results: [row], summary: "Interrupted", hadIssues: true)
        try journal.reauthorize(id: id, resourceIndex: 0, newURL: f.source)
        let record = try #require(journal.records.first)
        #expect(record.state == .issues)
        #expect(record.results.count == 1)
        #expect(record.results.first?.id == row.id)
        #expect(record.source.url == f.source)
        #expect(try journal.staleResourceIndexes(id: id) == [])
    }

    @Test func retryCanSkipASCMHLWithoutChangingPreviousAttemptOrDefault() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: true)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        let row = ResultRow(path: "clip.mov", status: "✅ Verified", size: 1, checksum: "abc",
                            destination: "Backup", destinationPath: f.destination.appendingPathComponent("clip.mov").path)
        try journal.finish(id: id, results: [row], summary: "ASC MHL history already exists", hadIssues: true)

        let copyOnlyRetryID = try journal.requeue(id: id, generateASCMHL: false)
        let defaultRetryID = try journal.requeue(id: id)

        let original = try #require(journal.records.first { $0.id == id })
        let copyOnlyRetry = try #require(journal.records.first { $0.id == copyOnlyRetryID })
        let defaultRetry = try #require(journal.records.first { $0.id == defaultRetryID })
        #expect(original.generateASCMHL)
        #expect(original.state == .issues)
        #expect(original.results.first?.id == row.id)
        #expect(original.summary == "ASC MHL history already exists")
        #expect(!copyOnlyRetry.generateASCMHL)
        #expect(copyOnlyRetry.state == .queued)
        #expect(copyOnlyRetry.verificationMode == .standard)
        #expect(copyOnlyRetry.source.bookmark == original.source.bookmark)
        #expect(copyOnlyRetry.destinations.first?.bookmark == original.destinations.first?.bookmark)
        #expect(defaultRetry.generateASCMHL)
        let onDisk = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journal))
        #expect(onDisk.first(where: { $0.id == copyOnlyRetryID })?.generateASCMHL == false)
        #expect(onDisk.first(where: { $0.id == id })?.generateASCMHL == true)
    }

    @Test func projectAttemptCannotBeRetriedAsUntrackedCopy() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let projectID = UUID()
        let projectCardID = UUID()
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
                                     projectID: projectID, projectCardID: projectCardID)
        try journal.markRunning(id: id)
        try journal.interrupt(id: id, summary: "Interrupted")
        #expect(journal.records.first?.canRetry == false)
        #expect(throws: LocalTransferJournalError.self) { try journal.requeue(id: id) }
        // A second journal instance cannot open live history (it is locked
        // while this one is alive), so read what was written to disk.
        let saved = try String(contentsOf: f.journal, encoding: .utf8)
        #expect(saved.contains(projectID.uuidString))
        #expect(saved.contains(projectCardID.uuidString))
    }

    @Test func corruptHistoryIsNotSilentlyOverwritten() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let original = Data("not valid JSON".utf8)
        try original.write(to: f.journal)
        let journal = LocalTransferJournal(fileURL: f.journal)
        #expect(journal.persistenceError != nil)
        #expect(throws: LocalTransferJournalError.self) {
            try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        }
        #expect(try Data(contentsOf: f.journal) == original)
        #expect(journal.records.isEmpty)
    }

    @Test func persistenceFailureDoesNotPublishQueuedWork() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let blockingFile = f.root.appendingPathComponent("not-a-directory")
        try Data().write(to: blockingFile)
        let journal = LocalTransferJournal(fileURL: blockingFile.appendingPathComponent("journal.json"))
        #expect(throws: (any Error).self) {
            try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        }
        #expect(journal.records.isEmpty)
        #expect(journal.persistenceError != nil)
    }

    @Test func secondInstanceCannotOverwriteLiveHistory() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let first = LocalTransferJournal(fileURL: f.journal)
        let id = try first.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                   cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try first.markRunning(id: id)
        let second = LocalTransferJournal(fileURL: f.journal)
        #expect(second.persistenceError?.contains("already open") == true)
        #expect(throws: LocalTransferJournalError.self) {
            try second.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                               cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        }
        let onDisk = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journal))
        #expect(onDisk.first?.state == .running)
        #expect(first.records.first?.state == .running)
    }

    @Test func quickCopyNeverClaimsVerifiedCompletion() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .quick,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.markRunning(id: id)
        try journal.finish(id: id, results: [ResultRow(path: "file", status: "✅ Copied", size: 1, checksum: nil, destination: "Backup")],
                           summary: "Done", hadIssues: false)
        #expect(journal.records.first?.state == .issues)
        #expect(journal.records.first?.summary.contains("Quick mode only compares file sizes") == true)
    }

    @Test func exportedHistoryPreservesUnverifiedVerdictWithoutBookmarks() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .quick,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.markRunning(id: id)
        try journal.finish(id: id, results: [ResultRow(path: "file", status: "✅ Match", size: 1, checksum: nil, destination: "Backup")],
                           summary: "Done", hadIssues: false)
        let record = try #require(journal.records.first)
        #expect(record.results.first?.status == "✅ Match")
        let csv = try TransferHistoryDocument(record: record, history: [record], asCSV: true)
        let csvText = String(decoding: csv.data, as: UTF8.self)
        #expect(csvText.contains("verification,transfer_state,transfer_summary"))
        #expect(csvText.contains("\"Quick\",\"issues\""))
        #expect(csvText.contains("Quick mode only compares file sizes"))
        #expect(csvText.contains("reused,recorded_status"))
        #expect(csvText.contains("\"Copied · contents not verified\""))
        #expect(csvText.contains("\"✅ Match\""))
        let json = try TransferHistoryDocument(record: record, history: [record], asCSV: false)
        let payload = try #require(JSONSerialization.jsonObject(with: json.data) as? [String: Any])
        #expect(payload["state"] as? String == "issues")
        let exportedRow = try #require((payload["results"] as? [[String: Any]])?.first)
        #expect(exportedRow["status"] as? String == "Copied · contents not verified")
        #expect(exportedRow["recordedStatus"] as? String == "✅ Match")
        #expect(payload["source"] as? String == f.source.path)
        #expect(payload["bookmark"] == nil)
        #expect(!String(decoding: json.data, as: UTF8.self).contains(record.source.bookmark.base64EncodedString()))
    }

    @Test func exportedHistoryCarriesProjectProvenanceAndASCMHLRequest() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let journal = LocalTransferJournal(fileURL: f.journal)
        var reportSettings = ReportPrefs()
        reportSettings.projectName = "Venice Shoot"
        reportSettings.clientName = "Studio"
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: reportSettings, generateASCMHL: true)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        try journal.finish(id: id, results: [ResultRow(path: "clip.mov", status: "✅ Verified", size: 1, checksum: "abc",
                                                     destination: "Backup", destinationPath: f.destination.appendingPathComponent("clip.mov").path)],
                           summary: "Done", hadIssues: false)
        let record = try #require(journal.records.first)

        let json = try TransferHistoryDocument(record: record, history: [record], asCSV: false)
        let payload = try #require(JSONSerialization.jsonObject(with: json.data) as? [String: Any])
        #expect(payload["projectName"] as? String == "Venice Shoot")
        #expect(payload["clientName"] as? String == "Studio")
        #expect(payload["ascMHLRequested"] as? Bool == true)
        #expect((payload["results"] as? [[String: Any]])?.count == 1)
        #expect((payload["results"] as? [[String: Any]])?.first?["recordedStatus"] == nil)

        let csv = try TransferHistoryDocument(record: record, history: [record], asCSV: true)
        let csvText = String(decoding: csv.data, as: UTF8.self)
        #expect(csvText.contains("transfer_summary,project,asc_mhl"))
        #expect(csvText.contains("\"Done\",\"Venice Shoot\",\"requested\""))
        #expect(csvText.contains("\"requested\",\"Studio\""))
    }

    @Test func onlyWaitingAndRunningTransfersStayVisibleInQueue() {
        #expect(LocalTransferState.cancelled.canRetry)
        #expect(!LocalTransferState.cancelled.showsInQueue)
        #expect(LocalTransferState.queued.showsInQueue)
        #expect(LocalTransferState.running.showsInQueue)
        #expect(!LocalTransferState.interrupted.showsInQueue)
        #expect(!LocalTransferState.issues.showsInQueue)
        #expect(!LocalTransferState.failed.showsInQueue)
        #expect(!LocalTransferState.completed.showsInQueue)
    }

    @Test func failAcceptsOnlyQueuedOrRunningAndPersists() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var journal: LocalTransferJournal? = LocalTransferJournal(fileURL: f.journal)
        let failedID = try journal!.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal!.fail(id: failedID, summary: "Card missing")
        #expect(journal!.records.first?.state == .failed)
        #expect(journal!.records.first?.summary == "Card missing")
        #expect(throws: LocalTransferJournalError.self) {
            try journal!.fail(id: failedID, summary: "Again")
        }
        journal = nil
        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.records.first?.id == failedID)
        #expect(restored.records.first?.state == .failed)
        #expect(restored.records.first?.endedAt != nil)
    }

    @Test func removeQueuedRejectsTerminalRecordsAndPersistsRemoval() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var journal: LocalTransferJournal? = LocalTransferJournal(fileURL: f.journal)
        let removedID = try journal!.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        let terminalID = try journal!.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal!.fail(id: terminalID, summary: "Failed")
        try journal!.removeQueued(id: removedID)
        #expect(throws: LocalTransferJournalError.self) { try journal!.removeQueued(id: terminalID) }
        #expect(journal!.records.map(\.id) == [terminalID])
        journal = nil
        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.records.map(\.id) == [terminalID])
    }

    @Test func moveQueuedToTopRejectsTerminalRecordsAndPersistsOrder() throws {
        let f = try fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var journal: LocalTransferJournal? = LocalTransferJournal(fileURL: f.journal)
        let firstID = try journal!.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        let secondID = try journal!.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        let terminalID = try journal!.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal!.fail(id: terminalID, summary: "Failed")
        try journal!.moveQueuedToTop(id: secondID)
        #expect(journal!.records.map(\.id) == [terminalID, firstID, secondID])
        #expect(throws: LocalTransferJournalError.self) { try journal!.moveQueuedToTop(id: terminalID) }
        journal = nil
        let restored = LocalTransferJournal(fileURL: f.journal)
        #expect(restored.records.map(\.id) == [terminalID, firstID, secondID])
        #expect(restored.records.last?.id == secondID)
    }
}
