import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

struct TransferRecoverySummaryTests {
    @MainActor @Test func inspectionIsBoundToTheReviewedHistoryAndOneBackup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Card")
        let backups = ["Drive A", "Drive B"].map { root.appendingPathComponent($0) }
        for url in [source] + backups { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: source),
            destinations: try backups.map(LocalTransferResource.init(url:)), verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        record.state = .completed
        record.revision = 3
        record.plannedFileCounts = [1, 1]
        record.results = backups.map { backup in
            ResultRow(path: source.appendingPathComponent("clip.mov").path, status: ResultOutcome.verified.statusText,
                      size: 128, checksum: String(repeating: "a", count: 64), destination: backup.lastPathComponent,
                      destinationPath: backup.appendingPathComponent("Card/clip.mov").path)
        }
        let tool = BackupHistoryTool(record: record, sound: false)
        #expect(tool.isCurrent(in: [record]))
        #expect(!tool.isCurrent(in: []))
        #expect(!tool.isCurrent(in: [record, record]))
        var changed = record
        changed.revision = 4
        #expect(!tool.isCurrent(in: [changed]))
        changed.revision = 3
        changed.state = .interrupted
        #expect(!tool.isCurrent(in: [changed]))
        let plan = try BackupRecoveryPlan(record: record, index: 1)
        let message = BackupInspectionPresentation.checked(plan)
        #expect(message.contains("Backup 2"))
        #expect(message.contains("1 recorded file ("))
        #expect(message.contains("SHA-256") && message.contains("saved transfer"))
        #expect(message.contains("original card wasn’t checked") && !message.contains("safe to erase"))
        #expect(BackupInspectionPresentation.fileCount(2) == "2 recorded files")
    }

    @Test func recoveryAdviceIsBoundToUnambiguousFailedBackups() {
        func summary(reason: ResultFailureReason?, marking: String? = nil, success: Bool = false) -> DestinationResultSummary {
            let row = ResultRow(path: "DCIM/clip.mov",
                status: (success ? ResultOutcome.verified : .failed).statusText, size: 1,
                checksum: success ? "digest" : nil, destination: "Media",
                failedOutputMarking: marking, failureReason: reason?.rawValue)
            return DestinationResultSummary(id: "backup", title: "Media", rows: [row])
        }
        let advice = TransferRecoverySummary.advice
        #expect(advice(summary(reason: .outOfSpace))?.contains("space") == true)
        #expect(advice(summary(reason: .existingDestinationContentDiffers))?.contains("empty folder") == true)
        #expect(advice(summary(reason: .destinationReadbackFailed))?.contains("connection") == true)
        #expect(advice(summary(reason: .sourceReadFailed)) == nil)
        #expect(advice(summary(reason: nil, marking: "exclusiveRenameUnavailable"))?.contains("original name") == true)
        #expect(advice(summary(reason: nil, marking: "marked", success: true)) == nil)
        var ambiguous = summary(reason: .outOfSpace)
        ambiguous.hasKnownBackup = false
        #expect(advice(ambiguous) == nil)
        ambiguous.hasKnownBackup = true
        ambiguous.conflictingPaths = ["DCIM/clip.mov"]
        #expect(advice(ambiguous) == nil)
    }

    /// A clip over the FAT32 limit fails again on the same drive, however well
    /// it is connected. Plant: give it the advice for a lost connection.
    @Test func aClipTooLargeForABackupNeedsAnotherDrive() {
        let row = ResultRow(path: "DCIM/clip.mov", status: ResultOutcome.failed.statusText, size: 5_000_000_000,
                            checksum: nil, destination: "Media", failureReason: "fileTooLargeForBackup")
        let group = DestinationResultSummary(id: "backup", title: "Media", rows: [row])
        let advice = TransferRecoverySummary.advice(for: group)
        #expect(advice?.contains("4 GB") == true)
        #expect(advice?.contains("connection") == false)
        #expect(group.sharedFailureReason?.backupLead("Media").contains("files this large") == true)
    }

    /// Plant: remove the saved mode's Quick check from recovery classification;
    /// a legacy match row must not become a verified copied/reused file.
    @MainActor @Test(arguments: [VerificationMode.quick, .standard, .thorough, .paranoid],
          [LocalTransferState.completed, .cancelled, .interrupted])
    func savedQuickRecoveryCountsRemainUnverified(mode: VerificationMode, state: LocalTransferState) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("quick-recovery-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Card")
        let backups = [root.appendingPathComponent("Backup A"), root.appendingPathComponent("Backup B")]
        for url in [source] + backups { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: source),
            destinations: try backups.map(LocalTransferResource.init(url:)), verificationMode: mode,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), retryOf: UUID())
        record.state = state
        record.plannedFileCounts = [4, 4]
        func row(_ path: String, _ status: String, _ destination: Int, reused: Bool = false) -> ResultRow {
            ResultRow(path: path, status: status, size: 10, checksum: "recorded-digest",
                destination: backups[destination].lastPathComponent,
                destinationPath: backups[destination].appendingPathComponent(path).path, wasReused: reused)
        }
        for index in backups.indices {
            record.results += [row("reused.mov", "✅ Match", index, reused: true),
                row("copied.mov", ResultOutcome.verified.statusText, index),
                row("failed.mov", ResultOutcome.failed.statusText, index),
                row("failed.mov", "✅ Match", index),
                row("._copied.mov", ResultOutcome.excludedAppleDouble.statusText, index)]
        }
        let originalIDs = record.results.map(\.id)
        let originalStatuses = record.results.map(\.status)
        let groups = TransferRecoverySummary.make(record)
        #expect(groups.count == 2)
        for group in groups {
            #expect(group.reused == (mode == .quick ? 0 : 1))
            #expect(group.copied == (mode == .quick ? 0 : 1))
            #expect(group.unverified == (mode == .quick ? 2 : 0))
            #expect(group.failed == 1)
            #expect(group.excluded == 1)
            #expect(group.pending == 1)
        }
        #expect(record.results.map(\.id) == originalIDs)
        #expect(record.results.map(\.status) == originalStatuses)
        #expect(record.results.allSatisfy { $0.checksum == "recorded-digest" })
        #expect(record.state == state)

        // Exercise the actual saved-record replay route. It reconciles the
        // overall verdict before creating the mode-aware per-backup summary.
        let session = QueueSessionPresentation.make(records: [record], sessionIDs: [record.id],
            progress: nil, mountedSourceIDs: [])
        let replay = try #require(session.rows.first?.outcome)
        #expect(replay.safetyState == TransferLibraryPresentation.safetyState(for: record, in: [record]))
        #expect(replay.safetyState != .safeToErase)
        #expect(!replay.canEject)
        if mode == .quick {
            #expect(replay.counts.verified == 0)
            #expect(replay.counts.copiedNotVerified == 6)
            #expect(replay.bytesVerified == nil)
            #expect(replay.destinations.allSatisfy { !$0.detail.contains("files verified before the stop") })
        }
    }

    // Replay a representable JSON value that cannot be converted to Int.
    // Bad timing data must not prevent access to an interrupted attempt.
    @MainActor @Test func replayKeepsRecoveryAvailableWhenSavedTimesAreInvalid() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(),
            source: try LocalTransferResource(url: folders.source),
            destinations: [try LocalTransferResource(url: folders.primary)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), retryOf: nil)
        record.state = .interrupted
        record.startedAt = record.createdAt
        record.endedAt = record.createdAt.addingTimeInterval(-10)
        record.copyDurationSeconds = .greatestFiniteMagnitude
        record.verifyDurationSeconds = 65
        let data = try JSONEncoder().encode(record)
        let saved = try JSONDecoder().decode(LocalTransferRecord.self, from: data)
        let queue = QueueSessionPresentation.make(records: [saved], sessionIDs: [saved.id],
            progress: nil, mountedSourceIDs: [])
        let result = try #require(queue.rows.first?.outcome)
        #expect(result.durationLabel == nil)
        #expect(result.phaseDurationLabel == "Copy unavailable · Verify 1:05")
        #expect(result.safetyState == .interrupted)
        #expect(!result.canEject)
        #expect(saved.copyDurationSeconds == .greatestFiniteMagnitude)
    }

    @MainActor @Test func recoveredCopiesMustAgreeAndHaveTheirOwnOutput() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let backups = [folders.primary, folders.secondary].map { $0.appendingPathComponent("Shoot") }
        for url in backups { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(),
            source: try LocalTransferResource(url: folders.source),
            destinations: try backups.map(LocalTransferResource.init(url:)), verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), retryOf: nil)
        record.state = .interrupted
        record.plannedFileCounts = [2, 2]
        func row(_ source: String, _ backup: Int, output: String? = nil,
                 size: Int64 = 4, digest: String = "abc") -> ResultRow {
            ResultRow(path: source, status: ResultOutcome.verified.statusText, size: size, checksum: digest,
                destination: "Shoot", destinationPath: backups[backup].path + "/" + (output ?? source),
                wasReused: backup == 0)
        }
        let a = row("a", 0)
        let b = row("a", 1, digest: "ABC")
        record.results = [a, a, b]
        var groups = TransferRecoverySummary.make(record)
        #expect(groups.map(\.reused) == [1, 0])
        #expect(groups.map(\.copied) == [0, 1])
        #expect(groups.map(\.pending) == [1, 1])
        #expect(Set(groups.map(\.title)).count == 2)
        #expect(groups.allSatisfy { $0.title.contains("Shoot") && !$0.title.contains(folders.root.path) })

        for other in [row("a", 1, digest: "bad"), row("a", 1, size: 7)] {
            record.results = [a, other]
            groups = TransferRecoverySummary.make(record)
            #expect(groups.allSatisfy { $0.reused + $0.copied == 0 && $0.unverified == 1 })
            let outcome = try #require(QueueSessionPresentation.make(records: [record], sessionIDs: [record.id],
                progress: nil, mountedSourceIDs: []).rows.first?.outcome)
            #expect(Set(outcome.destinations.map(\.title)).count == 2)
            #expect(outcome.destinations.allSatisfy { !$0.detail.contains("1 of 1 files verified") })
            #expect(outcome.counts.verified == 0)
            #expect(outcome.bytesVerified == nil)
            #expect(!outcome.canEject)
        }

        // One output is claimed twice on the first backup. The other
        // backup's two distinct, consistent files still have evidence.
        record.results = [a, row("z", 0, output: "folder/../a"), b, row("z", 1)]
        groups = TransferRecoverySummary.make(record)
        #expect(groups.map(\.reused) == [0, 0])
        #expect(groups.map(\.copied) == [0, 2])
        #expect(groups.map(\.unverified) == [2, 0])
        #expect(groups[0].pending == nil)
        #expect(groups[1].pending == 0)
        #expect(record.results.count == 4)

        // A saved root repeated under two aliases cannot give credit twice.
        for other in [backups[0], backups[0].appendingPathComponent("sub/..")] {
            record.runDestinationURLs = [backups[0], other]
            record.results = [a]
            groups = TransferRecoverySummary.make(record)
            #expect(Set(groups.map(\.id)).count == groups.count)
            #expect(groups.allSatisfy { $0.reused + $0.copied == 0 && $0.pending == nil })
            #expect(groups.map(\.unverified).reduce(0, +) == 1)
        }
        record.runDestinationURLs = nil
        record.results = [ResultRow(path: "a", status: ResultOutcome.verified.statusText, size: 4,
            checksum: "abc", destination: "Shoot")]
        groups = TransferRecoverySummary.make(record)
        #expect(Set(groups.map(\.title)).count == groups.count)
        #expect(groups.allSatisfy { $0.copied == 0 && $0.pending == nil })
        #expect(groups.last?.unverified == 1)
    }

    @Test func savedEvidenceSeparatesDestinationsAndDoesNotInflateDuplicates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-counts-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("Card")
        let backups = [root.appendingPathComponent("Backup A"), root.appendingPathComponent("Backup B")]
        for url in [source] + backups { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: source),
            destinations: try backups.map(LocalTransferResource.init(url:)), verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), retryOf: UUID())
        record.state = .interrupted
        record.plannedFileCounts = [5, 5]
        func row(_ path: String, _ outcome: ResultOutcome, _ destination: Int, reused: Bool = false) -> ResultRow {
            ResultRow(path: path, status: outcome.statusText, size: 1, checksum: outcome.isVerified ? "abc" : nil,
                      destination: backups[destination].lastPathComponent,
                      destinationPath: backups[destination].appendingPathComponent("Card/\(path)").path, wasReused: reused)
        }
        record.results = [row("a", .verified, 0, reused: true), row("a", .verified, 0, reused: true),
                          row("b", .verified, 0), row("c", .failed, 0), row("._a", .excludedAppleDouble, 0),
                          row("a", .copiedUnverified, 1), row("b", .verified, 1), row("b", .checksumMismatch, 1)]
        var groups = TransferRecoverySummary.make(record)
        #expect(groups.count == 2)
        #expect(groups[0].reused == 1)
        #expect(groups[0].copied == 1)
        #expect(groups[0].failed == 1)
        #expect(groups[0].excluded == 1)
        #expect(groups[0].pending == 2)
        #expect(groups[1].reused == 0)
        #expect(groups[1].copied == 0)
        #expect(groups[1].unverified == 1)
        #expect(groups[1].failed == 1)
        #expect(groups[1].pending == 3)
        record.plannedFileCounts = nil
        #expect(TransferRecoverySummary.make(record).allSatisfy { $0.pending == nil })
        record.plannedFileCounts = [1, 5] // Inconsistent evidence cannot fabricate zero pending.
        #expect(TransferRecoverySummary.make(record)[0].pending == nil)
        record.results.append(ResultRow(path: "unknown", status: ResultOutcome.verified.statusText, size: 1,
                                        checksum: "abc", destination: "Unmatched backup"))
        groups = TransferRecoverySummary.make(record)
        #expect(groups.count == 3)
        #expect(groups.allSatisfy { $0.pending == nil })
        // Presentation must not mutate the unsafe terminal state or its underlying evidence.
        #expect(record.state == .interrupted)
        #expect(record.results.count == 9)
    }
}
