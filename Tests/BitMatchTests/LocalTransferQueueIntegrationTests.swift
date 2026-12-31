import AppKit
import Foundation
import XCTest
import CryptoKit
import PDFKit
import Combine
import Testing
import Synchronization
@testable import BitMatch
@testable import BitMatchEngine

@MainActor
final class LocalTransferQueueIntegrationTests: XCTestCase {
    func testUSBHistoryUsesRunningBackupAndDropsPausedCopies() async throws {
        struct ReportedUSB: DriveConnectionInfoProviding {
            let backup: URL
            func connectionInfo(for url: URL) -> DriveConnectionInfo? {
                url.standardizedFileURL == backup.standardizedFileURL ? .usb2HighSpeed : nil
            }
        }
        for pause in [false, true] {
            let f = try QueueFixture(); defer { f.cleanup() }
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false),
                generateASCMHL: false)
            let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
            let operations = GatedRealQueueOperations(pipeline: pipeline)
            let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
                transferJournal: journal, defaults: f.defaults, connectionProvider: ReportedUSB(backup: f.destination))
            coordinator.startQueue()
            let started = await waitUntil(timeout: .seconds(10)) { await operations.starts.count == 1 }
            if started && pause {
                await coordinator.pauseOperation()
                XCTAssertTrue(coordinator.isPaused)
                await coordinator.resumeOperation()
            }
            await operations.release()
            XCTAssertTrue(started)
            let ended = await waitUntil(timeout: .seconds(10)) {
                journal.storedRecord(id: id)?.state == .completed && !coordinator.isOperationInProgress
            }
            XCTAssertTrue(ended)
            let data = try Data(contentsOf: f.journalURL)
            let record = try XCTUnwrap(JSONDecoder().decode([LocalTransferRecord].self, from: data).first)
            XCTAssertEqual(record.performanceTelemetry?.copyBytes, 4)
            XCTAssertEqual(record.copyUSBLinkRate, pause ? nil : 480_000_000)
            XCTAssertEqual(record.state, .completed)
        }
    }

    func testThreeBackupWriteClocksSurviveARealQueueRunWithAnUnknownMiddleLink() async throws {
        struct ReportedLinks: DriveConnectionInfoProviding {
            func connectionInfo(for url: URL) -> DriveConnectionInfo? {
                switch url.lastPathComponent {
                case "backup": .usbLink(rate: 10_000_000_000, devices: [1, 9])
                case "third": .usbLink(rate: 5_000_000_000, devices: [3, 9])
                default: nil
                }
            }
        }

        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let backups = [f.destination, f.root.appendingPathComponent("unknown"), f.root.appendingPathComponent("third")]
        for backup in backups.dropFirst() {
            try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        }
        let bytes = 4 * 1024 * 1024 + 19
        try Data(repeating: 0x37, count: bytes).write(to: f.source.appendingPathComponent("second.mov"))
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: backups, verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init(makeReport: false), generateASCMHL: false)
        let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: pipeline),
            transferJournal: journal, defaults: f.defaults, connectionProvider: ReportedLinks())
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(30)) {
            journal.storedRecord(id: id)?.state == .completed && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let data = try Data(contentsOf: f.journalURL)
        let record = try XCTUnwrap(JSONDecoder().decode([LocalTransferRecord].self, from: data).first)
        XCTAssertNil(record.copyUSBLinkRate)
        XCTAssertEqual(record.results.count, 6)
        XCTAssertTrue(record.results.allSatisfy(\.hasVerifiedCopyEvidence))
        let writes = try XCTUnwrap(record.backupWrites)
        XCTAssertEqual(writes.map(\.bytes), Array(repeating: Int64(bytes + 4), count: 3))
        XCTAssertTrue(writes.allSatisfy { $0.seconds > 0 && $0.seconds.isFinite })
        XCTAssertEqual(writes.map(\.usbLinkRate), [10_000_000_000, nil, 5_000_000_000])
        XCTAssertEqual(writes.map(\.sharedUSBPath), [true, false, true])
        XCTAssertTrue(TransferHistoryMetrics.activeWrites(record).isEmpty, "Tiny transfers cannot teach a rate")
    }

    func testCancellationAfterFreshSettlementPublicationTracksEveryStem() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: true), generateASCMHL: false)
        weak var activeCoordinator: SharedAppCoordinator?
        var freshPaths: [String] = []
        var freshWasSafe: Bool?
        var stagingAfterPublication: String?
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeFinalReportSettlement: {
                let path = try XCTUnwrap(journal.records.first { $0.id == id }?.pendingReportPaths?.first { $0.hasSuffix(".json") })
                try Data("foreign file".utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            },
            afterFreshSettlementReportPublished: { files in
                freshPaths = files.map(\.path)
                stagingAfterPublication = journal.storedRecord(id: id)?.reportStagingPath
                if let json = files.first(where: { $0.pathExtension == "json" }),
                   let data = try? Data(contentsOf: json),
                   let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                    freshWasSafe = object["safeToErase"] as? Bool
                }
                activeCoordinator?.cancelOperation()
            })
        activeCoordinator = coordinator
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(30)) {
            journal.records.first(where: { $0.id == id })?.state == .cancelled && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        XCTAssertTrue(freshPaths.contains { $0.hasSuffix(".json") })
        XCTAssertNil(stagingAfterPublication)
        XCTAssertEqual(freshWasSafe, true)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(Set(freshPaths).isSubset(of: Set(record.pendingReportPaths ?? [])))
        let persisted = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        let saved = try XCTUnwrap(persisted.first { $0.id == id })
        XCTAssertEqual(saved.state, .cancelled)
        XCTAssertEqual(Set(saved.pendingWithdrawalPaths ?? []), Set(record.pendingWithdrawalPaths ?? []))
        let scan = await EvidenceReader.scanReports(at: f.destination)
        XCTAssertTrue(scan.reports.allSatisfy { $0.snapshot.safeToErase == false })
        let freshJSON = try XCTUnwrap(freshPaths.first { $0.hasSuffix(".json") })
        let replacement = scan.reports.first { $0.url.path == freshJSON }
        for path in freshPaths {
            XCTAssertTrue((record.pendingWithdrawalPaths ?? []).contains(path) ||
                (FileManager.default.fileExists(atPath: path) && replacement?.snapshot.safeToErase == false), path)
        }
    }

    func testFailedFinishAndWarningRollbackTracksStagingForRetry() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in throw NSError(domain: "Finish", code: 1) })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeRecoveryReportPublish: { if $0.pathExtension == "json" { throw NSError(domain: "Publish", code: 1) } },
            beforeRecoveryReportRestore: { _ in throw NSError(domain: "Restore", code: 1) },
            beforeReportWithdrawal: { throw NSError(domain: "Withdrawal", code: 1) })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(30)) { !coordinator.isOperationInProgress && journal.records.first { $0.id == id }?.state == .interrupted }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        let staged = try XCTUnwrap(record.pendingWithdrawalPaths?.filter { $0.contains(".bitmatch-staging-") })
        XCTAssertFalse(staged.isEmpty)
        XCTAssertTrue(record.summary.contains("unsettled"))
        XCTAssertFalse(record.summary.contains("Original reports retained"))
        journal.historyAppeared()
        let withdrawn = await waitUntil(timeout: .seconds(20)) { journal.records.first { $0.id == id }?.pendingWithdrawalPaths == nil }
        XCTAssertTrue(withdrawn)
        XCTAssertTrue(staged.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
    }
    func testForeignReportOccupantSurvivesSettlementAndReplacementUsesFreshStem() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: true), generateASCMHL: false)
        var foreign: URL?
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                XCTAssertNil(journal.storedRecord(id: id)?.reportStagingPath)
                let path = try XCTUnwrap(journal.records.first { $0.id == id }?.pendingReportPaths?.first { $0.hasSuffix(".json") })
                let url = URL(fileURLWithPath: path)
                try Data("foreign file".utf8).write(to: url, options: .atomic)
                foreign = url
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(30)) {
            guard let state = journal.records.first(where: { $0.id == id })?.state else { return false }
            return state != .queued && state != .running && !coordinator.isOperationInProgress
        }
        guard ended else { XCTFail("The queued transfer did not finish"); return }
        let url = try XCTUnwrap(foreign)
        XCTAssertEqual(try Data(contentsOf: url), Data("foreign file".utf8))
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(record.summary.contains("could not be verified"))
        XCTAssertTrue(record.summary.contains(url.path))
        XCTAssertTrue(record.pendingWithdrawalPaths?.contains(url.path) == true)
        let replacement = try XCTUnwrap(record.pendingReportPaths?.first { $0.hasSuffix(".json") && $0 != url.path })
        XCTAssertNotEqual(replacement, url.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: replacement))
    }
    func testForeignPDFIsLeftInPlaceAndSettlementUsesFreshStem() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init(makeReport: true), generateASCMHL: false)
        var foreign: URL?
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                let path = try XCTUnwrap(journal.records.first { $0.id == id }?.pendingReportPaths?.first { $0.hasSuffix(".pdf") })
                foreign = URL(fileURLWithPath: path)
                try Data("foreign PDF".utf8).write(to: try XCTUnwrap(foreign), options: .atomic)
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(30)) {
            guard let state = journal.records.first(where: { $0.id == id })?.state else { return false }
            return state != .queued && state != .running && !coordinator.isOperationInProgress
        }
        guard ended else { XCTFail("The queued transfer did not finish"); return }
        let url = try XCTUnwrap(foreign)
        XCTAssertEqual(try Data(contentsOf: url), Data("foreign PDF".utf8))
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(record.summary.contains("changed by something else"))
        XCTAssertTrue(record.summary.contains(url.path))
        XCTAssertTrue(record.pendingReportPaths?.contains(where: { $0.hasSuffix(".pdf") && $0 != url.path }) == true)
    }

    func testFailedCancellationOverrideWithoutReportsRetriesPersistence() throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let gate = JournalFlushGate()
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeCancel: { _ in
            throw NSError(domain: "Cancel", code: 1)
        }, afterJournalRename: { if gate.shouldFail { throw NSError(domain: "Flush", code: 1) } })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        try journal.markRunning(id: id)
        XCTAssertThrowsError(try journal.cancel(id: id))
        journal.retainInterruptedOverride(id: id, summary: "Cancelled", results: [], pendingCancellation: true)
        XCTAssertEqual(journal.records.first { $0.id == id }?.state, .interrupted)
        XCTAssertEqual(journal.storedRecord(id: id)?.state, .running)
        gate.setFailure(true)
        journal.historyAppeared()
        XCTAssertEqual(journal.records.first { $0.id == id }?.state, .interrupted)
        XCTAssertNotNil(journal.persistenceError)
        gate.setFailure(false)
        journal.historyAppeared()
        XCTAssertEqual(journal.records.first { $0.id == id }?.state, .interrupted)
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(saved.first { $0.id == id }?.state, .interrupted)
    }
    func testAdvancedCompletionDiscardsFailedCancellationOverride() throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeCancel: { _ in
            throw NSError(domain: "Cancel", code: 1)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        XCTAssertThrowsError(try journal.cancel(id: id))
        journal.retainInterruptedOverride(id: id, summary: "Old cancellation", results: [], pendingCancellation: true)
        let row = ResultRow(path: "clip.mov", status: ResultOutcome.verified.statusText, size: 4,
            checksum: "abc", destination: "backup", destinationPath: f.destination.appendingPathComponent("clip.mov").path)
        try journal.finish(id: id, results: [row], summary: "Later completion", hadIssues: false)
        journal.historyAppeared()
        XCTAssertEqual(journal.records.first { $0.id == id }?.state, .completed)
        XCTAssertEqual(journal.records.first { $0.id == id }?.summary, "Later completion")
    }

    func testFailedReplacementFactsPromotionWithdrawsOrReplacesSafeReports() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let promotions = Mutex(0)
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeReportFactsPromotion: { _ in
            let count = promotions.withLock { count in count += 1; return count }
            if count == 2 { throw NSError(domain: "FactsPromotion", code: 1) }
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(30)) {
            guard let state = journal.records.first(where: { $0.id == id })?.state else { return false }
            return state != .queued && state != .running && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        XCTAssertGreaterThanOrEqual(promotions.withLock { $0 }, 2)
        let reports = await EvidenceReader.scanReports(at: f.destination)
        XCTAssertFalse(reports.reports.contains { $0.snapshot.safeToErase == true })
        XCTAssertNotEqual(journal.records.first { $0.id == id }?.state, .completed)
    }

    func testFailedPostPublicationFactsUpdateReplacesSafeReports() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        var calls = 0
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeRecordReportPaths: { _ in
            calls += 1
            if calls == 2 { throw NSError(domain: "FactsUpdate", code: 1) }
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(30)) {
            journal.records.first(where: { $0.id == id })?.state == .issues && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(calls, 2)
        let reports = await EvidenceReader.scanReports(at: f.destination)
        XCTAssertEqual(reports.reports.count, 1)
        XCTAssertEqual(reports.reports.first?.snapshot.safeToErase, false)
        XCTAssertNil(journal.records.first { $0.id == id }?.pendingWithdrawalPaths)
    }

    /// No view exists here. Plant: decide automatic eject from a view, or
    /// only at the instant the verdict is saved, before the mount is known.
    func testAutoEjectRunsOnceWithoutTheQueueOnScreen() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in true })
        let ejected = Mutex<[String]>([])
        coordinator.autoEjector = { url in ejected.withLock { $0.append(url.lastPathComponent) }; return "The card is in use." }
        coordinator.autoEjectWhenSafe = true
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        coordinator.startQueue()
        let ran = await waitUntil(timeout: .seconds(30)) { !ejected.withLock { $0.isEmpty } && !coordinator.isOperationInProgress }
        XCTAssertTrue(ran)
        XCTAssertEqual(journal.records.first { $0.id == id }?.state, .completed)
        // A refused eject, a reconnect or a recheck must not try again.
        coordinator.refreshSourceAvailability()
        _ = await waitUntil(timeout: .seconds(5)) { coordinator.queuePresentation.ejectableCardIDs.contains(id) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(ejected.withLock { $0 }, ["source"])
    }

    private func hdiutil(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        do { try process.run() } catch { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Two cards on their own volumes, one backup. Plant: let the next
    /// card's start cancel or replace the first card's eject.
    func testAutoEjectCoversEveryCardInAQueueToOneBackup() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        var cards: [URL] = []
        defer { for card in cards { _ = hdiutil(["detach", "-quiet", "-force", card.path]) } }
        for name in ["card-1", "card-2"] {
            let image = f.root.appendingPathComponent("\(name).dmg"), mount = f.root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
            guard hdiutil(["create", "-quiet", "-size", "8m", "-fs", "HFS+", "-volname", name, image.path]) == 0,
                  hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path]) == 0 else {
                throw XCTSkip("hdiutil could not mount a test card")
            }
            cards.append(mount)
            try Data(name.utf8).write(to: mount.appendingPathComponent("clip.mov"))
        }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in true })
        let ejected = Mutex<[String]>([])
        coordinator.autoEjector = { url in ejected.withLock { $0.append(url.lastPathComponent) }; return nil }
        coordinator.autoEjectWhenSafe = true
        let ids = try cards.map { try coordinator.enqueue(source: $0, destinations: [f.destination]) }
        coordinator.startQueue()
        let done = await waitUntil(timeout: .seconds(30)) { coordinator.ejectedQueueSourceIDs.isSuperset(of: ids) }
        let states = journal.records.map { "\($0.state) \($0.summary)" }
        XCTAssertTrue(done, "ejected \(ejected.withLock { $0 }); \(coordinator.autoEjectFailure ?? "no error"); \(states)")
        XCTAssertEqual(ejected.withLock { $0.sorted() }, ["card-1", "card-2"])
    }

    /// Two folders on one card. Plant: drop the busy-volume check, which
    /// would pull the card out from under the second transfer.
    func testAutoEjectWaitsForTheLastTransferFromTheSameCard() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let second = f.root.appendingPathComponent("source-2")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("second folder".utf8).write(to: second.appendingPathComponent("clip.mov"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in true })
        let ejected = Mutex<[String]>([])
        coordinator.autoEjector = { url in ejected.withLock { $0.append(url.lastPathComponent) }; return nil }
        coordinator.autoEjectWhenSafe = true
        _ = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        let last = try coordinator.enqueue(source: second, destinations: [f.destination])
        coordinator.startQueue()
        let done = await waitUntil(timeout: .seconds(30)) { coordinator.ejectedQueueSourceIDs.contains(last) }
        XCTAssertTrue(done, coordinator.autoEjectFailure ?? "no error")
        XCTAssertEqual(journal.records.filter { $0.state == .completed }.count, 2)
        XCTAssertEqual(ejected.withLock { $0 }, ["source-2"])
    }

    /// Plant: read the setting only once, before the files are checked.
    func testTurningAutoEjectOffDuringTheCheckKeepsTheCard() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        // Once the eject has begun, answers wait until the test lets go. The
        // finish screen may ask too.
        let gate = Mutex((begun: false, asked: false, open: false))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in
                guard gate.withLock({ $0.begun }) else { return true }
                gate.withLock { $0.asked = true }
                for _ in 0..<1_000 where !gate.withLock({ $0.open }) { usleep(10_000) }
                return true
            })
        let subscription = coordinator.$ejectingQueueSourceIDs.sink { ids in
            if !ids.isEmpty { gate.withLock { $0.begun = true } }
        }
        defer { subscription.cancel() }
        let calls = Mutex(0)
        coordinator.autoEjector = { _ in calls.withLock { $0 += 1 }; return nil }
        coordinator.autoEjectWhenSafe = true
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        coordinator.startQueue()
        let asked = await waitUntil(timeout: .seconds(30)) {
            gate.withLock { $0.asked } && coordinator.ejectingQueueSourceIDs.contains(id)
        }
        XCTAssertTrue(asked)
        coordinator.autoEjectWhenSafe = false
        gate.withLock { $0.open = true }
        let settled = await waitUntil(timeout: .seconds(30)) { coordinator.ejectingQueueSourceIDs.isEmpty }
        XCTAssertTrue(settled)
        XCTAssertEqual(calls.withLock { $0 }, 0)
        XCTAssertFalse(coordinator.ejectedQueueSourceIDs.contains(id))
    }

    /// Plant: ask whether it is a card only after its row says "Ejecting…"
    /// and its files are being checked. A plain folder must see neither.
    func testAutoEjectLeavesAFolderThatIsNotACard() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let probed = Mutex(0)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in probed.withLock { $0 += 1 }; return false })
        let calls = Mutex(0)
        coordinator.autoEjector = { _ in calls.withLock { $0 += 1 }; return nil }
        coordinator.autoEjectWhenSafe = true
        var shownEjecting = Set<UUID>()
        let subscription = coordinator.$ejectingQueueSourceIDs.sink { shownEjecting.formUnion($0) }
        defer { subscription.cancel() }
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        coordinator.startQueue()
        let done = await waitUntil(timeout: .seconds(30)) {
            journal.records.first { $0.id == id }?.state == .completed && !coordinator.isOperationInProgress
                && probed.withLock { $0 } > 0 && coordinator.ejectingQueueSourceIDs.isEmpty
        }
        XCTAssertTrue(done)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.withLock { $0 }, 0)
        XCTAssertFalse(coordinator.ejectedQueueSourceIDs.contains(id))
        XCTAssertFalse(shownEjecting.contains(id))
        XCTAssertNil(coordinator.autoEjectFailure)
    }

    /// The Eject button still works while BitMatch asks whether the source is
    /// a card. Plant: after that question, do not look for an eject by hand.
    func testAutoEjectLeavesACardThatWasEjectedByHandMeanwhile() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        // Once the card is verified, answers wait until the test lets go. The
        // finish screen may ask too.
        let gate = Mutex((verified: false, asked: false, open: false))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in
                guard gate.withLock({ $0.verified }) else { return true }
                gate.withLock { $0.asked = true }
                for _ in 0..<1_000 where !gate.withLock({ $0.open }) { usleep(10_000) }
                return true
            })
        let subscription = journal.$records.sink { records in
            if records.contains(where: { $0.state == .completed }) { gate.withLock { $0.verified = true } }
        }
        defer { subscription.cancel() }
        let calls = Mutex(0)
        coordinator.autoEjector = { _ in calls.withLock { $0 += 1 }; return nil }
        coordinator.autoEjectWhenSafe = true
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        coordinator.startQueue()
        let asked = await waitUntil(timeout: .seconds(30)) {
            gate.withLock { $0.asked } && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(asked)
        coordinator.markQueueSourceEjected(id)
        gate.withLock { $0.open = true }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(calls.withLock { $0 }, 0)
        XCTAssertNil(coordinator.autoEjectFailure)
    }

    func testAutoEjectStaysOffUnlessChosen() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in true })
        let calls = Mutex(0)
        coordinator.autoEjector = { _ in calls.withLock { $0 += 1 }; return nil }
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        coordinator.startQueue()
        let ready = await waitUntil(timeout: .seconds(30)) { coordinator.queuePresentation.ejectableCardIDs.contains(id) }
        XCTAssertTrue(ready)
        // Turning it on later applies to the next card, not this one.
        coordinator.autoEjectWhenSafe = true
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(calls.withLock { $0 }, 0)
    }

    /// Plant: fail the queued record without a reason. The next verified
    /// retry then says the earlier attempt is unexplained.
    func testRetryWithABackupStillUnpluggedIsExplained() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults)
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        try FileManager.default.removeItem(at: f.destination)
        coordinator.startQueue()
        let failed = await waitUntil(timeout: .seconds(30)) { journal.records.first { $0.id == id }?.state == .failed }
        XCTAssertTrue(failed)
        XCTAssertEqual(journal.records.first { $0.id == id }?.failureReason, ResultFailureReason.destinationUnavailable.rawValue)
    }

    /// Plant: blame the backup whenever one was missing at the first look.
    func testACardThatAlsoWentMissingIsNotBlamedOnTheBackup() {
        XCTAssertEqual(SharedAppCoordinator.missingDriveReason([1]), .destinationUnavailable)
        XCTAssertEqual(SharedAppCoordinator.missingDriveReason([0, 1]), .sourceNotConnected)
        XCTAssertNil(SharedAppCoordinator.missingDriveReason([]))
        XCTAssertNil(SharedAppCoordinator.missingDriveReason(nil))
    }

    func testUnflushedFinishNeverPublishesSafeOrEnablesAutoEject() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let failFlush = JournalFlushGate()
        let recoveryGate = RecoverySettlementGate()
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            failFlush.setFailure(true)
        }, afterJournalRename: {
            if failFlush.shouldFail { throw NSError(domain: "Flush", code: 1) }
        })
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, sourceEjectability: { _ in true },
            beforeRecoveryReportSettlementAsync: { await recoveryGate.wait() })
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        var publishedCompleted = false
        let subscription = journal.$records.sink { records in
            if records.contains(where: { $0.id == id && $0.state == .completed }) { publishedCompleted = true }
        }
        defer { subscription.cancel() }
        coordinator.autoEjectWhenSafe = true
        coordinator.startQueue()
        let reachedRecovery = await waitUntil(timeout: .seconds(30)) { await recoveryGate.entered }
        XCTAssertTrue(reachedRecovery)
        XCTAssertFalse(publishedCompleted)
        if let row = coordinator.queuePresentation.rows.first(where: { $0.id == id }) {
            XCTAssertFalse(QueueEjectPolicy.shouldAutoEject(row: row, platformSupportsEject: true, preferenceEnabled: true))
        } else {
            XCTFail("The active queue row must be visible")
        }
        failFlush.setFailure(false)
        await recoveryGate.release()
        _ = await waitUntil(timeout: .seconds(20)) { !coordinator.isOperationInProgress }
        XCTAssertFalse(publishedCompleted)
    }
    func testWithdrawalOutcomeSurvivesRefreshWhileDetachedIOIsBlocked() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let entered = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeWithdrawalIO: {
            entered.signal(); resume.wait()
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try journal.markRunning(id: id)
        let reports = f.destination.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let json = reports.appendingPathComponent("report.json")
        let sourcePath = try XCTUnwrap(journal.records.first { $0.id == id }?.runSourceURL?.path)
        try JSONSerialization.data(withJSONObject: ["jobId": id.uuidString, "source": ["path": sourcePath]]).write(to: json)
        try journal.recordPendingReportPaths(id: id, paths: [json.path], publicationID: id)
        journal.retainInterruptedOverride(id: id, summary: "Keep the card", results: [],
            pendingWithdrawalReason: "Unavailable", pendingWithdrawalPaths: [json.path])
        journal.retryPendingReportWithdrawals(id: id)
        let started = await waitUntil(timeout: .seconds(10)) { Self.semaphoreWasSignalled(entered) }
        guard started else { resume.signal(); return XCTFail("Withdrawal did not start") }
        defer { resume.signal() }
        _ = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        let before = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(before.first { $0.id == id }?.pendingWithdrawalPaths, [json.path])
        resume.signal()
        let finished = await waitUntil(timeout: .seconds(10)) { !journal.withdrawalRetryIsInFlight(id: id) }
        XCTAssertTrue(finished)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertNil(record.pendingWithdrawalPaths)
        XCTAssertTrue(record.summary.contains("withdrawn"), record.summary)
        XCTAssertFalse(record.summary.contains("found absent"), record.summary)
        XCTAssertFalse(FileManager.default.fileExists(atPath: json.path))
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertNil(saved.first { $0.id == id }?.pendingWithdrawalPaths)
        XCTAssertTrue(saved.first { $0.id == id }?.summary.contains("withdrawn") == true)
    }
    func testEarlyStopBeforeWritingHistoryIsRetriedWithoutRunningAnotherCopy() throws {
        for cancelled in [false, true] {
            let f = try QueueFixture(); defer { f.cleanup() }
            let id: UUID
            do {
                let journal = LocalTransferJournal(fileURL: f.journalURL,
                    beforeCancel: { _ in throw NSError(domain: "Cancel", code: 1) },
                    beforeInterrupt: { _ in throw NSError(domain: "Interrupt", code: 1) })
                id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                    verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
                try journal.markRunning(id: id)
                let summary = cancelled ? "Cancelled by user" : "Backup rejected"
                XCTAssertThrowsError(try journal.stopBeforeCopy(id: id, summary: summary,
                    cancelled: cancelled, reason: cancelled ? nil : .backupRefused))
                XCTAssertEqual(journal.storedRecord(id: id)?.state, .running)
                XCTAssertTrue(journal.hasStoredRunningRecord)
                XCTAssertEqual(journal.records.first?.state, .interrupted)
                XCTAssertTrue(journal.records.first?.summary.contains(summary) == true)
                journal.historyAppeared()
                XCTAssertFalse(journal.hasStoredRunningRecord)
                XCTAssertEqual(journal.storedRecord(id: id)?.state, .interrupted)
            }
            let saved = try XCTUnwrap(TransferJournal(fileURL: f.journalURL).records.first)
            XCTAssertEqual(saved.id, id)
            XCTAssertEqual(saved.state, .interrupted)
            XCTAssertEqual(saved.failureReason, cancelled ? nil : ResultFailureReason.backupRefused.rawValue)
        }
    }

    func testFailedAdmissionWithTwoWriteErrorsDoesNotStayRunning() throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let gate = JournalFlushGate()
        let journal = LocalTransferJournal(fileURL: f.journalURL, afterJournalRename: {
            if gate.shouldFail { throw NSError(domain: "Flush", code: 1) }
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        gate.setFailure(true)
        XCTAssertThrowsError(try journal.markRunning(id: id))
        XCTAssertTrue(journal.hasStoredRunningRecord)
        gate.setFailure(false)

        // Block only the fixture's next atomic replacement, before rename.
        let saved = f.root.appendingPathComponent("held-history.json")
        try FileManager.default.moveItem(at: f.journalURL, to: saved)
        try FileManager.default.createDirectory(at: f.journalURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try journal.fail(id: id, summary: "Admission failed", reason: .sourceReadFailed))
        XCTAssertEqual(journal.records.first?.state, .interrupted)
        XCTAssertTrue(journal.hasStoredRunningRecord)
        try FileManager.default.removeItem(at: f.journalURL)
        try FileManager.default.moveItem(at: saved, to: f.journalURL)

        journal.historyAppeared()
        XCTAssertFalse(journal.hasStoredRunningRecord)
        let records = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(records.first?.state, .interrupted)
        XCTAssertEqual(records.first?.failureReason, ResultFailureReason.sourceReadFailed.rawValue)
    }

    func testCancelledCopySurvivesFlushFailureAfterJournalRename() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let gate = JournalFlushGate()
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeCancel: { _ in
            gate.setFailure(true)
        }, afterJournalRename: {
            if gate.shouldFail { throw NSError(domain: "Flush", code: 1) }
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: .init(makeReport: true), generateASCMHL: false)
        weak var activeCoordinator: SharedAppCoordinator?
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeFinalReportSettlement: { activeCoordinator?.cancelOperation() })
        activeCoordinator = coordinator
        coordinator.startQueue()
        let stopped = await waitUntil(timeout: .seconds(30)) {
            gate.shouldFail && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(stopped)
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertNotNil(journal.persistenceError)
        let published = try XCTUnwrap(journal.storedRecord(id: id))
        XCTAssertEqual(published.state, .cancelled)
        XCTAssertFalse(published.results.isEmpty)
        gate.setFailure(false)
        journal.historyAppeared()
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        let restored = try XCTUnwrap(saved.first { $0.id == id })
        XCTAssertEqual(restored.state, .cancelled)
        XCTAssertEqual(restored.revision, published.revision)
        XCTAssertEqual(restored.results.count, published.results.count)
        XCTAssertEqual(restored.pendingWithdrawalPaths, published.pendingWithdrawalPaths)
        let retryID = try journal.requeue(id: id)
        let retry = try XCTUnwrap(journal.storedRecord(id: retryID))
        XCTAssertEqual(SourceFaultLineage.assess(for: retry, in: journal.records), .noFaultObserved)
    }

    func testEarlyStopAfterPublicationDoesNotReplaceTheStoredDecision() throws {
        for cancelled in [false, true] {
            let f = try QueueFixture(); defer { f.cleanup() }
            let gate = JournalFlushGate()
            let journal = LocalTransferJournal(fileURL: f.journalURL, afterJournalRename: {
                if gate.shouldFail { throw NSError(domain: "Flush", code: 1) }
            })
            let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
            try journal.markRunning(id: id)
            gate.setFailure(true)
            XCTAssertThrowsError(try journal.stopBeforeCopy(id: id, summary: "Stopped", cancelled: cancelled))
            let state: LocalTransferState = cancelled ? .cancelled : .interrupted
            let revision = journal.storedRecord(id: id)?.revision
            XCTAssertEqual(journal.storedRecord(id: id)?.state, state)
            gate.setFailure(false)
            journal.historyAppeared()
            XCTAssertEqual(journal.records.first?.state, state)
            XCTAssertEqual(journal.storedRecord(id: id)?.revision, revision)
        }
    }

    func testEarlyStopCannotReplaceASettledFailure() throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        try journal.markRunning(id: id)
        try journal.fail(id: id, summary: "Read failed", reason: .sourceReadFailed)
        XCTAssertThrowsError(try journal.stopBeforeCopy(id: id, summary: "Cancelled", cancelled: true))
        journal.historyAppeared()
        XCTAssertEqual(journal.records.first?.state, .failed)
        XCTAssertEqual(journal.records.first?.failureReason, ResultFailureReason.sourceReadFailed.rawValue)
        XCTAssertEqual(journal.records.first?.summary, "Read failed")
    }

    func testFailedInterruptionWritesRetainTheOriginalSourceFaultOnForeground() throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeInterrupt: { _ in
            throw NSError(domain: "Interrupt", code: 1)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        try journal.markRunning(id: id)
        for _ in 0..<2 {
            XCTAssertThrowsError(try journal.interrupt(id: id, summary: "Read failed", reason: .sourceUnstable))
        }
        journal.retainInterruptedOverride(id: id, summary: "Read failed", results: [], reason: .sourceUnstable)
        XCTAssertEqual(journal.records.first?.failureReason, ResultFailureReason.sourceUnstable.rawValue)
        journal.applicationWillEnterForeground()
        XCTAssertEqual(journal.storedRecord(id: id)?.state, .interrupted)
        XCTAssertEqual(journal.storedRecord(id: id)?.failureReason, ResultFailureReason.sourceUnstable.rawValue)
    }

    func testHistoryPersistsInterruptedOverrideWithoutPendingReports() throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        try journal.markRunning(id: id)
        let row = ResultRow(path: "clip.mov", status: ResultOutcome.verified.statusText, size: 4,
                            checksum: "abc", destination: f.destination.lastPathComponent,
                            destinationPath: f.destination.appendingPathComponent("clip.mov").path)
        journal.retainInterruptedOverride(id: id, summary: "Keep the card", results: [row])
        journal.historyAppeared()
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(saved.first { $0.id == id }?.state, .interrupted)
        XCTAssertEqual(saved.first { $0.id == id }?.results.count, 1)
    }

    func testHistoryRetriesFailedTerminalWritesWithReportsDisabled() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let failFlush = JournalFlushGate()
        var interrupts = 0
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            failFlush.setFailure(true)
        }, beforeInterrupt: { _ in
            interrupts += 1
        }, afterJournalRename: {
            if failFlush.shouldFail { throw NSError(domain: "Flush", code: 1) }
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let failed = await waitUntil(timeout: .seconds(30)) {
            interrupts == 2 && journal.records.first { $0.id == id }?.state == .interrupted
        }
        XCTAssertTrue(failed)
        XCTAssertNil(journal.records.first { $0.id == id }?.pendingWithdrawalPaths)
        XCTAssertNotNil(journal.persistenceError)
        let before = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertFalse(before.first { $0.id == id }?.summary.contains("Could not save transfer results") == true)
        let rows = journal.records.first { $0.id == id }?.results.count
        XCTAssertGreaterThan(rows ?? 0, 0)
        failFlush.setFailure(false)
        journal.historyAppeared()
        let after = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(after.first { $0.id == id }?.state, .interrupted)
        XCTAssertEqual(after.first { $0.id == id }?.results.count, rows)
        XCTAssertTrue(after.first { $0.id == id }?.summary.contains("Could not save transfer results") == true)
    }
    func testRepeatedHistoryRowsDoNotRetryOrPublishUnchangedWithdrawal() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        var attempts = 0
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeWithdrawalRetry: { _ in attempts += 1 })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try journal.markRunning(id: id)
        let path = f.destination.appendingPathComponent("missing/report.json").path
        try journal.recordPendingReportPaths(id: id, paths: [path])
        try journal.interrupt(id: id, summary: "Keep the card", pendingWithdrawalReason: "Unavailable", pendingWithdrawalPaths: [path])
        let now = Date()
        journal.retryPendingReportWithdrawalsFromView(id: id, now: now)
        _ = await waitUntil(timeout: .seconds(10)) { attempts == 1 && journal.withdrawalRetryIsInFlight(id: id) == false }
        var publications = 0
        let subscription = journal.$records.dropFirst().sink { _ in publications += 1 }
        defer { subscription.cancel() }
        for _ in 0..<10 { journal.retryPendingReportWithdrawalsFromView(id: id, now: now.addingTimeInterval(29)) }
        await Task.yield()
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(publications, 0)
        journal.retryPendingReportWithdrawals(id: id)
        _ = await waitUntil(timeout: .seconds(10)) { attempts == 2 && journal.withdrawalRetryIsInFlight(id: id) == false }
        XCTAssertEqual(publications, 0, "An unchanged explicit retry must not republish History")
        journal.retryPendingReportWithdrawalsFromView(id: id, now: now.addingTimeInterval(30))
        _ = await waitUntil(timeout: .seconds(10)) { attempts == 3 && journal.withdrawalRetryIsInFlight(id: id) == false }
        XCTAssertEqual(publications, 0)
    }

    /// Plant: in `reportUnsavedResult`, only pause the queue.
    func testAResultThatCannotBeSavedAsksToKeepTheCard() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            throw NSError(domain: "Finish", code: 1)
        }, beforeInterrupt: { _ in throw NSError(domain: "Interrupt", code: 1) })
        _ = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults)
        let heard = HeardAnnouncements(coordinator)
        coordinator.startQueue()
        try await heard.settle()
        XCTAssertEqual(heard.signals, [.attention])
        XCTAssertEqual(heard.notices, [.resultNotSaved(id: journal.records[0].id, card: journal.records[0].title)])
    }

    func testFailedTerminalWritesRetainWithdrawalForHistoryRetry() async throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let reports = f.destination.appendingPathComponent("Reports")
        let offline = f.destination.appendingPathComponent("offline-reports")
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            throw NSError(domain: "Finish", code: 1)
        }, beforeInterrupt: { _ in throw NSError(domain: "Interrupt", code: 1) })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: true))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeRecoveryReportSettlement: {
                try FileManager.default.moveItem(at: reports, to: offline)
                throw NSError(domain: "Offline", code: 1)
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { !coordinator.isOperationInProgress && coordinator.operationState == .failed }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        let paths = try XCTUnwrap(record.pendingWithdrawalPaths)
        XCTAssertFalse(paths.isEmpty)
        XCTAssertNotNil(record.withdrawalReason)
        try FileManager.default.moveItem(at: offline, to: reports)
        journal.historyAppeared()
        let withdrawn = await waitUntil(timeout: .seconds(20)) { journal.records.first { $0.id == id }?.pendingWithdrawalPaths == nil }
        XCTAssertTrue(withdrawn)
        XCTAssertTrue(paths.allSatisfy { !FileManager.default.fileExists(atPath: $0) })
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(saved.first { $0.id == id }?.state, .interrupted)
        XCTAssertNil(saved.first { $0.id == id }?.pendingWithdrawalPaths)
    }
    func testReviewLegacyCompletedRecordUsesDerivedCautionWithoutChangingSavedSummary() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        var oldRecord = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: f.source),
            destinations: [try LocalTransferResource(url: f.destination)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(makeReport: false)
        )
        oldRecord.state = .completed
        oldRecord.summary = "Selected files verified"
        oldRecord.results = [ResultRow(
            path: f.source.appendingPathComponent("clip.mov").path,
            status: ResultOutcome.verified.statusText, size: 4, checksum: "fixture",
            destination: f.destination.lastPathComponent,
            destinationPath: f.destination.appendingPathComponent("clip.mov").path
        )]
        var plannedRecord = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: oldRecord.source,
            destinations: oldRecord.destinations, verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(makeReport: false)
        )
        plannedRecord.state = .completed
        plannedRecord.summary = "Selected files verified"
        plannedRecord.results = oldRecord.results
        plannedRecord.plannedFileCounts = [1]
        try JSONEncoder().encode([oldRecord, plannedRecord]).write(to: f.journalURL)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults
        )

        coordinator.reviewQueuedTransfer(oldRecord.id)

        guard case .completed(let info) = coordinator.operationState else {
            return XCTFail("Expected a review outcome")
        }
        XCTAssertFalse(info.success)
        XCTAssertTrue(info.message.contains("Original selected-file plan was not saved"))
        XCTAssertFalse(info.message.contains("Selected files verified"))
        XCTAssertEqual(coordinator.outcomeRecord?.summary, "Selected files verified")
        XCTAssertEqual(DockTileState.makeTransfer(coordinator: coordinator), .needsReview)

        coordinator.reviewQueuedTransfer(plannedRecord.id)
        XCTAssertNil(coordinator.activeRunContext)
        XCTAssertEqual(coordinator.outcomeRecord?.id, plannedRecord.id)
        // A saved plan supports historical verification, never a fresh Dock claim by itself.
        XCTAssertEqual(DockTileState.makeTransfer(coordinator: coordinator), .needsReview)
        journal.liveChecks[plannedRecord.id] = LiveCardCheck { _, _ in true }
        XCTAssertEqual(DockTileState.makeTransfer(coordinator: coordinator), .verified)
        journal.pendingChecks[plannedRecord.id] = UUID()
        XCTAssertEqual(DockTileState.current(coordinator), .appIcon)
        journal.retireCheck(plannedRecord.id)
        for mode in [AppMode.copyAndVerify, .compareFolders, .masterReport] {
            coordinator.switchMode(to: mode)
            XCTAssertEqual(DockTileState.current(coordinator), .needsReview)
        }
    }

    func testFailedPlanWriteBlocksAutomaticReportHandoff() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeRecordPlan: { _ in
            throw NSError(domain: "BitMatchTestPlanWrite", code: 78)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults)

        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(15)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted
                && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertNil(record.plannedFileCounts)
        XCTAssertEqual(record.results.count, 1)
        XCTAssertEqual(coordinator.operationState, .failed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.appendingPathComponent("Reports").path))
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .safeToErase)
    }

    /// The disk was full for a moment when the plan was saved.
    /// Plant: remove the `savePlan(force: true)` call in the coordinator.
    func testAPlanThatCouldNotBeSavedAtFirstIsSavedLater() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        var saves = 0
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeRecordPlan: { _ in
            saves += 1
            if saves == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults)

        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(15)) {
            journal.records.first?.endedAt != nil && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertEqual(saves, 2)
        XCTAssertEqual(record.plannedFileCounts, [1])
        XCTAssertEqual(record.state, .completed, record.summary)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .safeToErase)
    }

    /// The backup matches the card, but the card no longer matches its own
    /// record. Turning ASC MHL off and trying again does not settle that.
    func testCardThatDisagreesWithItsOwnRecordIsNeverSafeToEraseLater() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let clip = f.source.appendingPathComponent("clip.mov")
        let recorded = SHA256.hash(data: try Data(contentsOf: clip)).map { String(format: "%02x", $0) }.joined()
        _ = try ASCMHLGenerator.generateInitialHistory(destinationURL: f.source,
            files: [.init(relativePath: "clip.mov", size: 4, expectedSHA256: recorded)], startTime: Date(), toolVersion: "first")
        try Data("CARD".utf8).write(to: clip)

        @discardableResult
        func run(_ journal: LocalTransferJournal, retrying id: UUID? = nil) async throws -> UUID? {
            let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(
                fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
                transferJournal: journal, defaults: f.defaults)
            var retryID: UUID?
            if let id {
                // The button the results offer: "Retry without ASC MHL".
                retryID = await coordinator.retryTransferPrepared(id, generateASCMHL: false)
                XCTAssertNotNil(retryID, coordinator.queueMessage ?? "")
            }
            if !coordinator.queueIsRunning { coordinator.startQueue() }
            let finished = await waitUntil(timeout: .seconds(20)) { @MainActor in
                !coordinator.queueIsRunning && !coordinator.isOperationInProgress
            }
            XCTAssertTrue(finished, coordinator.queueMessage ?? "Queue did not finish")
            return retryID
        }
        func safeInReports() throws -> [Bool?] {
            let folder = f.destination.appendingPathComponent("Reports")
            return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "json" }
                .map { (try JSONSerialization.jsonObject(with: Data(contentsOf: $0)) as? [String: Any])?["safeToErase"] as? Bool }
        }

        let id: UUID
        weak var closed: LocalTransferJournal?
        do {
            let first = LocalTransferJournal(fileURL: f.journalURL)
            closed = first
            id = try first.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                cameraSettings: .init(), reportSettings: ReportPrefs(makeReport: true), generateASCMHL: true)
            try await run(first)
            let failed = try XCTUnwrap(first.storedRecord(id: id))
            XCTAssertEqual(failed.state, .issues)
            XCTAssertTrue(failed.results.allSatisfy(\.isSuccessStatus), "the copy itself is good")
            XCTAssertTrue(failed.sourceMediaConcern?.contains("clip.mov") == true, failed.summary)
        }
        let released = await waitUntil(timeout: .seconds(10)) { closed == nil }
        XCTAssertTrue(released, "the first run still has History open")

        let reopened = LocalTransferJournal(fileURL: f.journalURL)
        XCTAssertNil(reopened.persistenceError)
        XCTAssertEqual(reopened.records.map(\.id), [id])
        let retried = try await run(reopened, retrying: id)
        let retryID = try XCTUnwrap(retried)
        let retry = try XCTUnwrap(reopened.storedRecord(id: retryID))
        XCTAssertFalse(retry.results.isEmpty)
        XCTAssertTrue(retry.results.allSatisfy(\.isSuccessStatus))
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: retry, in: reopened.records), .safeToErase)
        XCTAssertTrue(SourceFaultLineage.mediaConcern(for: retry, in: reopened.records)?.contains("clip.mov") == true)
        let safe = try safeInReports()
        XCTAssertFalse(safe.isEmpty)
        XCTAssertFalse(safe.contains(true), "\(safe)")
    }

    /// One backup finishes and gets its ASC MHL record, the other drops out.
    /// The retry finds everything in place on both.
    /// Plant: refuse the record the first attempt wrote.
    func testRetryAfterABackupDroppedOutIsSafeToEraseWithASCMHL() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let second = f.root.appendingPathComponent("shuttle")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        // As on an exFAT card that Finder has opened.
        try CopyVerifyExecutorIntegrityTests.finderViewFile().write(to: f.source.appendingPathComponent(".DS_Store"))
        try AppleDoubleReviewModelTests.companion.write(to: f.source.appendingPathComponent("._.DS_Store"))
        var settings = CameraLabelSettings()
        settings.excludedAppleDoublePaths = []
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination, second], verificationMode: .standard,
            cameraSettings: settings.reviewingAppleDoubles(on: f.source), reportSettings: ReportPrefs(makeReport: true), generateASCMHL: true)
        // The second backup is gone while the first attempt checks its copy.
        let gone = Mutex(true)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(
            fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared,
                fanOutHooks: .init(beforeDestinationRead: { backup, _ in
                    if backup == 1, gone.withLock({ $0 }) { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENXIO)) }
                }))),
            transferJournal: journal, defaults: f.defaults)
        func finish() async -> Bool {
            await waitUntil(timeout: .seconds(20)) { @MainActor in !coordinator.queueIsRunning && !coordinator.isOperationInProgress }
        }
        coordinator.startQueue()
        let first = await finish()
        gone.withLock { $0 = false }
        XCTAssertTrue(first)
        let failed = try XCTUnwrap(journal.storedRecord(id: id))
        XCTAssertNotEqual(failed.state, .completed)
        let history = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: f.destination, settings: .init())
            .appendingPathComponent("ascmhl")
        let before = try FileManager.default.contentsOfDirectory(atPath: history.path).sorted()
        XCTAssertEqual(before.count, 2, failed.summary)

        let retried = await coordinator.retryTransferPrepared(id)
        let retryID = try XCTUnwrap(retried, coordinator.queueMessage ?? "")
        if !coordinator.queueIsRunning { coordinator.startQueue() }
        let done = await finish()
        XCTAssertTrue(done)
        let retry = try XCTUnwrap(journal.storedRecord(id: retryID))
        XCTAssertEqual(retry.state, .completed, retry.summary)
        XCTAssertTrue(retry.generateASCMHL)
        XCTAssertEqual(retry.skippedFinderMetadataPaths?.sorted(), ["._.DS_Store", ".DS_Store"].sorted())
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: retry, in: journal.records), .safeToErase)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: history.path).sorted(), before)
        XCTAssertTrue(FileManager.default.fileExists(atPath: SafetyValidator.resolvedDestinationRoot(
            source: f.source, destination: second, settings: .init()).appendingPathComponent("ascmhl/ascmhl_chain.xml").path))
    }

    func testSecondaryRebuildsHistoryAfterLosingFirstDriveAndCard() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let second = f.root.appendingPathComponent("shuttle")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination, second],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: true)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let finished = await waitUntil(timeout: .seconds(20)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(journal.storedRecord(id: id)?.state, .completed)
        XCTAssertNil(coordinator.receiptNotices[id])
        try FileManager.default.removeItem(at: f.source)
        try FileManager.default.removeItem(at: f.destination)
        let cleanProfile = f.root.appendingPathComponent("new-machine/history.json")
        XCTAssertEqual(try ImportedBackup.scan(second, journal: cleanProfile).added, 1)
        let item = try XCTUnwrap(ImportedBackup.load(journal: cleanProfile).items.first)
        XCTAssertEqual(item.index, 1)
        XCTAssertEqual(item.transferID, id)
        try item.plan().check()
        XCTAssertFalse(FileManager.default.fileExists(atPath: cleanProfile.path))
        let relative = item.firstFile
        try Data("xxxx".utf8).write(to: second.appendingPathComponent(relative))
        XCTAssertThrowsError(try item.plan().check())
    }

    func testSuccessfulJournalFinishPublishesOneDiscoverableSafeReport() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .completed && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let scan = await EvidenceReader.scanReports(at: f.destination)
        XCTAssertEqual(scan.reports.count, 1)
        let url = try XCTUnwrap(scan.reports.first?.url)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertEqual(object["safeToErase"] as? Bool, true)
        XCTAssertEqual(object["jobId"] as? String, id.uuidString)
        XCTAssertEqual(url.deletingLastPathComponent().lastPathComponent, "Reports")
        XCTAssertNil(coordinator.receiptNotices[id])
        let newJournal = f.root.appendingPathComponent("clean-profile/history.json")
        XCTAssertEqual(try ImportedBackup.scan(f.destination, journal: newJournal).added, 1)
        let reloaded = try ImportedBackup.load(journal: newJournal)
        let imported = try XCTUnwrap(reloaded.items.first)
        XCTAssertEqual(imported.transferID, id)
        try imported.plan().check()
        XCTAssertFalse(FileManager.default.fileExists(atPath: newJournal.path))
        let siblings = try FileManager.default.contentsOfDirectory(at: f.destination, includingPropertiesForKeys: nil)
        XCTAssertFalse(siblings.contains { $0.lastPathComponent.hasPrefix(".BitMatch-report-staging-") })
    }

    func testFinalJournalFailureLeavesOnlyUnsafeReports() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        var safeBeforeFinish = false
        var sawProvisional = false
        var publishedPDF: URL?
        let reports = f.destination.appendingPathComponent("Reports", isDirectory: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            let urls = (try? FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for url in urls where url.pathExtension == "json" {
                sawProvisional = true
                if let data = try? Data(contentsOf: url),
                   let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                   object["safeToErase"] as? Bool == true { safeBeforeFinish = true }
            }
            if let pdf = urls.first(where: { $0.pathExtension == "pdf" }) {
                publishedPDF = pdf
            }
            throw NSError(domain: "BitMatchTestJournalFinish", code: 79)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        XCTAssertTrue(sawProvisional)
        XCTAssertTrue(safeBeforeFinish, "Final reports must settle before the completed journal write")
        let files = try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let jsonURL = try XCTUnwrap(files.first { $0.pathExtension == "json" })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any])
        XCTAssertEqual(object["safeToErase"] as? Bool, false)
        XCTAssertTrue(String(decoding: try Data(contentsOf: jsonURL), as: UTF8.self).localizedCaseInsensitiveContains("history"))
        let pdfURL = try XCTUnwrap(files.first { $0.pathExtension == "pdf" })
        XCTAssertEqual(pdfURL, publishedPDF)
        XCTAssertEqual(files.filter { $0.pathExtension == "json" }.count, 1)
        let pdf = try XCTUnwrap(PDFDocument(url: pdfURL))
        XCTAssertTrue(try XCTUnwrap(pdf.string).contains("NOT SAFE TO ERASE"))
        XCTAssertTrue(try XCTUnwrap(pdf.string).localizedCaseInsensitiveContains("history"))
        let scan = await EvidenceReader.scanReports(at: f.destination)
        XCTAssertFalse(scan.reports.isEmpty)
    }

    func testFinalJournalFailurePreservesChangedPDFAndWritesWarningAlongsideIt() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let reports = f.destination.appendingPathComponent("Reports", isDirectory: true)
        var changedPDF: URL?
        var changedBytes: Data?
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            let urls = try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            let pdf = try XCTUnwrap(urls.first { $0.pathExtension == "pdf" })
            var bytes = try Data(contentsOf: pdf)
            bytes.append(Data("\n% Changed by another writer\n".utf8))
            try bytes.write(to: pdf, options: .atomic)
            changedPDF = pdf
            changedBytes = bytes
            throw NSError(domain: "BitMatchTestJournalFinish", code: 79)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let foreignPDF = try XCTUnwrap(changedPDF)
        XCTAssertEqual(try Data(contentsOf: foreignPDF), try XCTUnwrap(changedBytes))
        let files = try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let warningJSON = try XCTUnwrap(files.first { url in
            guard url.pathExtension == "json", let data = try? Data(contentsOf: url),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
            return object["safeToErase"] as? Bool == false
        })
        let warningPDF = warningJSON.deletingPathExtension().appendingPathExtension("pdf")
        XCTAssertNotEqual(warningPDF, foreignPDF)
        let document = try XCTUnwrap(PDFDocument(url: warningPDF))
        XCTAssertTrue(try XCTUnwrap(document.string).contains("NOT SAFE TO ERASE"))
    }

    func testFailedHistoryAndWarningExportDeletePublishedReports() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            throw NSError(domain: "BitMatchTestFinish", code: 1)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeRecoveryReportSettlement: { throw NSError(domain: "BitMatchTestWarningExport", code: 2) })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(record.summary.contains("reports were withdrawn"))
        let paths = try XCTUnwrap(record.pendingReportPaths)
        XCTAssertFalse(paths.isEmpty)
        for path in paths { XCTAssertFalse(FileManager.default.fileExists(atPath: path), path) }
    }

    func testForegroundRetryRechecksPendingWithdrawal() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let reports = f.destination.appendingPathComponent("Reports")
        let offline = f.destination.appendingPathComponent("offline-reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try journal.markRunning(id: id)
        let json = reports.appendingPathComponent("report.json")
        try JSONSerialization.data(withJSONObject: ["jobId": id.uuidString, "source": ["path": f.source.path]]).write(to: json)
        try journal.recordPendingReportPaths(id: id, paths: [json.path])
        try FileManager.default.moveItem(at: reports, to: offline)
        try journal.interrupt(id: id, summary: "Keep the card", pendingWithdrawalReason: "Unavailable")
        try FileManager.default.moveItem(at: offline, to: reports)
        journal.applicationWillEnterForeground()
        let withdrawn = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.pendingWithdrawalPaths == nil
        }
        XCTAssertTrue(withdrawn)
        XCTAssertFalse(FileManager.default.fileExists(atPath: json.path))
    }

    func testFailedFinishNeverTouchesReplacementDestinationReports() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let offline = f.root.appendingPathComponent("offline-backup")
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            throw NSError(domain: "BitMatchTestFinish", code: 1)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeRecoveryReportSettlement: {
                try FileManager.default.moveItem(at: f.destination, to: offline)
                let replacement = f.destination.appendingPathComponent("Reports")
                try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
                let originalReports = offline.appendingPathComponent("Reports")
                for name in try FileManager.default.contentsOfDirectory(atPath: originalReports.path) where !name.hasPrefix(".") {
                    try Data("replacement".utf8).write(to: replacement.appendingPathComponent(name))
                }
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first(where: { $0.id == id }))
        let paths = try XCTUnwrap(record.pendingReportPaths).filter { !URL(fileURLWithPath: $0).lastPathComponent.hasPrefix(".") }
        XCTAssertFalse(paths.isEmpty)
        for path in paths {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("replacement".utf8))
        }
        XCTAssertFalse((record.pendingWithdrawalPaths ?? []).isEmpty)
        XCTAssertNotNil(record.withdrawalReason)
        XCTAssertTrue(record.summary.contains("reports could not be replaced"))
    }

    /// The backup is unplugged after every file was verified, before the last
    /// look. The card was fine, so a later full retry may say it is safe.
    /// Plant: in `LiveTransferEvidence.backupsAreUnchanged`, rethrow the backup's error as it is.
    func testRetryAfterABackupLeftAtTheEndCanBeSafe() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let copies = f.root.appendingPathComponent("copies")
        var unplugs = true
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let first = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                guard unplugs else { return }
                unplugs = false
                // It comes back as the same folder for the retry.
                try FileManager.default.moveItem(at: f.destination, to: copies)
            })
        coordinator.startQueue()
        let stopped = await waitUntil(timeout: .seconds(20)) {
            journal.records.first(where: { $0.id == first })?.state == .interrupted
                && !coordinator.isOperationInProgress && !coordinator.queueIsRunning
        }
        XCTAssertTrue(stopped)
        let interrupted = try XCTUnwrap(journal.records.first { $0.id == first })
        XCTAssertEqual(interrupted.failureReason, ResultFailureReason.destinationUnavailable.rawValue, interrupted.summary)

        XCTAssertFalse(FileManager.default.fileExists(atPath: f.destination.path))
        try FileManager.default.moveItem(at: copies, to: f.destination)
        coordinator.retryTransfer(first)
        let finished = await waitUntil(timeout: .seconds(25)) {
            journal.records.contains { $0.retryOf == first && $0.state == .completed } && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished, coordinator.queueMessage ?? "")
        let retry = try XCTUnwrap(journal.records.first { $0.retryOf == first })
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: retry, in: journal.records), .safeToErase)
    }

    /// Something deletes a copy just before the last look of the first attempt.
    /// The card was fine. A file added to the card at the end of the retry is
    /// a change of the card. It read fine, so it does not hold a new retry.
    /// Plant: in `startOperation`, save the last check's finding without its
    /// reason.
    func testTheLastLookNamesTheSideThatChanged() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let output = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: f.destination, settings: .init())
        let late = f.source.appendingPathComponent("late.mov")
        var looks = 0
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let first = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                looks += 1
                if looks == 1 { try FileManager.default.removeItem(at: output.appendingPathComponent("clip.mov")) }
                if looks == 2 { try Data("late".utf8).write(to: late) }
            })
        coordinator.startQueue()
        let stopped = await waitUntil(timeout: .seconds(20)) {
            journal.records.first(where: { $0.id == first })?.state == .interrupted
                && !coordinator.isOperationInProgress && !coordinator.queueIsRunning
        }
        XCTAssertTrue(stopped)
        XCTAssertEqual(journal.records.first { $0.id == first }?.failureReason,
                       ResultFailureReason.destinationChangedAfterCheck.rawValue)

        coordinator.retryTransfer(first)
        let stoppedAgain = await waitUntil(timeout: .seconds(25)) {
            journal.records.contains { $0.retryOf == first && $0.state == .interrupted }
                && !coordinator.isOperationInProgress && !coordinator.queueIsRunning
        }
        XCTAssertTrue(stoppedAgain, coordinator.queueMessage ?? "")
        let retry = try XCTUnwrap(journal.records.first { $0.retryOf == first })
        // The first attempt alone did not hold this one.
        XCTAssertEqual(SourceFaultLineage.assess(for: retry, in: journal.records), .noFaultObserved)
        XCTAssertEqual(retry.failureReason, ResultFailureReason.sourceUnstable.rawValue)

        try FileManager.default.removeItem(at: late)
        let again = try journal.requeue(id: first)
        let sibling = try XCTUnwrap(journal.records.first { $0.id == again })
        XCTAssertEqual(SourceFaultLineage.assess(for: sibling, in: journal.records), .noFaultObserved)
    }

    func testReportsLeftOnAnUnpluggedBackupNameTheBackup() {
        XCTAssertEqual(SharedAppCoordinator.taggedFailureReason(
            of: ReportExportError.unsettledReports("Drive left", ["/Volumes/Backup/Reports/a.pdf"])), .destinationUnavailable)
        XCTAssertNil(SharedAppCoordinator.taggedFailureReason(of: ReportExportError.replacementFilesChanged))
    }

    func testFinalReportSettlementDoesNotPublishToReplacementDestination() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let offline = f.root.appendingPathComponent("offline-backup")
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                try FileManager.default.moveItem(at: f.destination, to: offline)
                let replacement = f.destination.appendingPathComponent("Reports")
                try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
                for name in try FileManager.default.contentsOfDirectory(atPath: offline.appendingPathComponent("Reports").path) where !name.hasPrefix(".") {
                    try Data("replacement".utf8).write(to: replacement.appendingPathComponent(name))
                }
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .issues && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first(where: { $0.id == id }))
        let paths = try XCTUnwrap(record.pendingReportPaths).filter { !URL(fileURLWithPath: $0).lastPathComponent.hasPrefix(".") }
        XCTAssertFalse(paths.isEmpty)
        for path in paths {
            XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), Data("replacement".utf8))
        }
        XCTAssertFalse((record.pendingWithdrawalPaths ?? []).isEmpty)
        XCTAssertNotNil(record.withdrawalReason)
        XCTAssertTrue(record.summary.contains("report export failed"))
    }
    /// Polls a semaphore without blocking; `wait` itself is unavailable from async contexts.
    nonisolated static func semaphoreWasSignalled(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now()) == .success
    }


    func testUnavailableReportsAfterFailedFinishRemainPendingUntilRetry() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let reports = f.destination.appendingPathComponent("Reports")
        let offline = f.destination.appendingPathComponent("offline-reports")
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            throw NSError(domain: "BitMatchTestFinish", code: 1)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeRecoveryReportSettlement: {
                try FileManager.default.moveItem(at: reports, to: offline)
                throw NSError(domain: "BitMatchTestOffline", code: 2)
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertFalse(record.pendingWithdrawalPaths?.isEmpty ?? true)
        XCTAssertNotNil(record.withdrawalReason)
        let pendingNames = Set((record.pendingWithdrawalPaths ?? []).map { URL(fileURLWithPath: $0).lastPathComponent }.filter { !$0.hasPrefix(".") })
        let publishedNames = Set(try FileManager.default.contentsOfDirectory(atPath: offline.path).filter { !$0.hasPrefix(".") })
        XCTAssertEqual(pendingNames, publishedNames)
        for ext in ["csv", "json", "pdf", "txt"] {
            XCTAssertTrue(publishedNames.contains { $0.hasSuffix(".\(ext)") }, ext)
        }
        try FileManager.default.moveItem(at: offline, to: reports)
        // Opening History schedules the retry without requiring an app restart.
        journal.historyAppeared()
        journal.historyAppeared()
        let withdrawn = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.pendingWithdrawalPaths == nil
        }
        let reason = journal.records.first(where: { $0.id == id })?.withdrawalReason ?? "No withdrawal reason"
        XCTAssertTrue(withdrawn, reason)
        for path in record.pendingWithdrawalPaths ?? [] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: path), "\(path): \(reason)")
        }
    }

    func testReportReplacementFailureFinishesHistoryWithIssues() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .running)
                throw NSError(domain: "BitMatchTestReportReplacement", code: 80)
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .issues && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first(where: { $0.id == id }))
        XCTAssertTrue(record.summary.contains("report export failed"))
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: record, in: journal.records), .safeToErase)
        let scan = await EvidenceReader.scanReports(at: f.destination)
        let report = try XCTUnwrap(scan.reports.first)
        XCTAssertEqual(report.snapshot.safeToErase, false)
        XCTAssertEqual(coordinator.queuePresentation.tally.safeToErase, 0)
    }

    /// A Quick copy is saved as `.issues` either way, so only its own mark
    /// tells a clean copy from one whose report could not be finished.
    /// Plant: in `startOperation`, pass `info.copiedNotVerified` alone.
    func testQuickCopyWithAFailedReportNeedsAttentionAndPausesTheQueue() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let second = f.root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("two".utf8).write(to: second.appendingPathComponent("clip.mov"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QuickQueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                throw NSError(domain: "BitMatchTestReportReplacement", code: 80)
            })
        let firstID = try coordinator.enqueue(source: f.source, destinations: [f.destination], verificationMode: .quick,
            generateASCMHL: false, reportSettings: ReportPrefs(makeReport: true))
        let nextID = try coordinator.enqueue(source: second, destinations: [f.destination], verificationMode: .quick,
            generateASCMHL: false, reportSettings: ReportPrefs(makeReport: false))
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            !coordinator.isOperationInProgress
                && (coordinator.queuePausedRecordID != nil || coordinator.queueSessionEnded)
        }
        XCTAssertTrue(ended)
        let first = try XCTUnwrap(journal.records.first { $0.id == firstID })
        XCTAssertTrue(first.summary.contains("report export failed"))
        XCTAssertEqual(first.quickOnlyUnverified, false)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: first, in: journal.records), .needsAttention)
        XCTAssertEqual(coordinator.queuePausedRecordID, firstID)
        XCTAssertEqual(journal.records.first { $0.id == nextID }?.state, .queued)
    }

    func testReportReplacementAndJournalFailureNeverPublishCompletedHistory() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        var finishAttempts = 0
        var interruptAttempts = 0
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            finishAttempts += 1
            throw NSError(domain: "BitMatchTestJournalFinish", code: 79)
        }, beforeInterrupt: { _ in
            interruptAttempts += 1
            throw NSError(domain: "BitMatchTestJournalInterrupt", code: 81)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                throw NSError(domain: "BitMatchTestReportReplacement", code: 80)
            })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            !coordinator.isOperationInProgress && coordinator.operationState == .failed
        }
        XCTAssertTrue(ended)
        XCTAssertEqual(finishAttempts, 1, "The failed publication must be saved as issues in one finish attempt")
        XCTAssertEqual(interruptAttempts, 2, "The interrupted write is retried once")
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertEqual(record.state, .interrupted)
        XCTAssertTrue(TransferLibraryPresentation.isVisible(state: record.state, showHistory: true))
        XCTAssertTrue(record.summary.contains("Could not save transfer results"))
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: record, in: journal.records), .safeToErase)
        let persisted = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertNotEqual(persisted.first(where: { $0.id == id })?.state, .completed)
        XCTAssertEqual(coordinator.queuePresentation.tally.safeToErase, 0)
    }

    func testSettlementCancellationIsRecordedAsInterruption() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: { throw CancellationError() })
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(record.summary.localizedCaseInsensitiveContains("interrupt"))
        XCTAssertFalse(record.summary.contains("report export failed"))
        let scan = await EvidenceReader.scanReports(at: f.destination)
        XCTAssertTrue(scan.reports.allSatisfy { $0.snapshot.safeToErase == false })
    }

    func testUserCancellationDuringReportSettlementIsSavedAsCancelled() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        weak var activeCoordinator: SharedAppCoordinator?
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeFinalReportSettlement: { activeCoordinator?.cancelOperation() })
        activeCoordinator = coordinator
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .cancelled && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertTrue(record.summary.hasPrefix("You cancelled this transfer."), record.summary)
        XCTAssertFalse(record.summary.contains("report export failed"))
        let scan = await EvidenceReader.scanReports(at: f.destination)
        XCTAssertTrue(scan.reports.allSatisfy { $0.snapshot.safeToErase == false })
    }

    func testCancellationWriteFailureRetainsWithdrawalRetryUntilHistoryAppears() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let offline = f.root.appendingPathComponent("offline-reports")
        let reports = f.destination.appendingPathComponent("Reports")
        weak var activeCoordinator: SharedAppCoordinator?
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeCancel: { _ in
            throw NSError(domain: "CancelWrite", code: 1)
        }, beforeFinish: { _ in
            activeCoordinator?.cancelOperation()
            throw NSError(domain: "FinishCancelled", code: 1)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(),
            reportSettings: ReportPrefs(makeReport: true), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults,
            beforeRecoveryReportSettlement: {
                try FileManager.default.moveItem(at: reports, to: offline)
                throw NSError(domain: "Offline", code: 1)
            })
        activeCoordinator = coordinator
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
            !coordinator.isOperationInProgress && journal.records.first(where: { $0.id == id })?.pendingWithdrawalPaths != nil
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        let paths = try XCTUnwrap(record.pendingWithdrawalPaths)
        XCTAssertFalse(paths.isEmpty)
        XCTAssertNotNil(record.withdrawalReason)
        try FileManager.default.moveItem(at: offline, to: reports)
        journal.historyAppeared()
        let withdrawn = await waitUntil(timeout: .seconds(20)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.pendingWithdrawalPaths == nil
        }
        XCTAssertTrue(withdrawn)
        for path in paths { XCTAssertFalse(FileManager.default.fileExists(atPath: path)) }
    }

    func testLateJournalFinishFailureNeverEmitsASafeLiveVerdict() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            throw NSError(domain: "BitMatchTestJournalFinish", code: 79)
        })
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults)
        var safeSignals = 0
        let subscription = coordinator.transferSignals.sink { signal in
            if case .safeToErase = signal { safeSignals += 1 }
        }
        defer { subscription.cancel() }

        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(15)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted
                && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertEqual(record.plannedFileCounts, [1])
        XCTAssertEqual(record.results.count, 1)
        XCTAssertEqual(coordinator.operationState, .failed)
        XCTAssertEqual(safeSignals, 0)
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .safeToErase)
    }

    func testCancelAfterProjectSettlementCannotRewriteTheVerifiedCard() async throws {
        let f = try CoordinatorFolders(); defer { f.cleanup() }
        let store = InMemoryPhotographerJobStore()
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, projectStore: store, defaults: f.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks())
        coordinator.destinationURLs = [f.primary, f.secondary]
        coordinator.sourceURL = f.source
        coordinator.generateASCMHL = false
        coordinator.reportSettings.makeReport = true
        let scanned = await waitUntil(timeout: .seconds(30)) {
            coordinator.sourceFolderInfo?.url == f.source && !coordinator.isFolderInfoLoading(for: f.source)
                && !coordinator.appleDoubleSelection.isReviewing && !coordinator.isAnalysingSource && coordinator.transferReadiness.isReady
        }
        guard scanned else { return XCTFail("Source analysis did not settle") }
        let jobs = coordinator.photographerJobViewModel
        jobs.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: Date(timeIntervalSince1970: 100))
        try jobs.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", sourceURL: f.source,
            setupSignature: PhotographerSetupSignature(clientName: "Smith", jobName: "Smith Wedding", eventDate: Date(timeIntervalSince1970: 100),
                photographerName: "Mike", cameraName: "Sony A7 IV", cardNumber: 1, recipe: .wedding),
            analysis: CardAnalysis(fingerprint: "preliminary", fileCount: 1, totalBytes: 4,
                companionGroups: [], sourcePaths: [f.source.appendingPathComponent("A.ARW").path]))
        let started = await coordinator.startProjectOperation()
        XCTAssertTrue(started)
        let card = try XCTUnwrap(jobs.activeCard)
        XCTAssertEqual(card.localState, .locallySafe)
        XCTAssertNil(coordinator.activeRunContext)
        coordinator.currentMode = .compareFolders
        coordinator.cancelOperation()
        XCTAssertEqual(jobs.activeCard, card)
        XCTAssertEqual(store.storedJobs.first?.cardIngests.first, card)
        XCTAssertEqual(journal.records.first?.state, .completed)
    }

    func testProjectCardCommitFailureWritesIssuesOnceAndKeepCardReports() async throws {
        let f = try CoordinatorFolders(); defer { f.cleanup() }
        let store = InMemoryPhotographerJobStore()
        var finishes = 0
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in finishes += 1 })
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, projectStore: store, defaults: f.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(),
            beforeProjectCardCommit: { throw NSError(domain: "CardCommit", code: 1) })
        coordinator.destinationURLs = [f.primary, f.secondary]
        coordinator.sourceURL = f.source
        coordinator.generateASCMHL = false
        coordinator.reportSettings.makeReport = true
        let scanned = await waitUntil(timeout: .seconds(30)) {
            coordinator.sourceFolderInfo?.url == f.source && !coordinator.isFolderInfoLoading(for: f.source)
                && !coordinator.appleDoubleSelection.isReviewing && !coordinator.isAnalysingSource && coordinator.transferReadiness.isReady
        }
        guard scanned else { return XCTFail("Source analysis did not settle") }
        let jobs = coordinator.photographerJobViewModel
        jobs.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: Date(timeIntervalSince1970: 100))
        try jobs.prepareCard(photographerName: "Mike", cameraName: "Sony A7 IV", sourceURL: f.source,
            setupSignature: PhotographerSetupSignature(clientName: "Smith", jobName: "Smith Wedding", eventDate: Date(timeIntervalSince1970: 100),
                photographerName: "Mike", cameraName: "Sony A7 IV", cardNumber: 1, recipe: .wedding),
            analysis: CardAnalysis(fingerprint: "preliminary", fileCount: 1, totalBytes: 4,
                companionGroups: [], sourcePaths: [f.source.appendingPathComponent("A.ARW").path]))
        let started = await coordinator.startProjectOperation()
        XCTAssertTrue(started)
        XCTAssertEqual(finishes, 1)
        XCTAssertEqual(journal.records.first?.state, .issues)
        let scan = await EvidenceReader.scanReports(at: f.primary)
        XCTAssertFalse(scan.reports.isEmpty)
        XCTAssertTrue(scan.reports.allSatisfy { $0.snapshot.safeToErase == false })
    }

    func testProjectCardDowngradesWhenFinalJournalWriteFails() async throws {
        let f = try CoordinatorFolders()
        defer { f.cleanup() }
        let store = InMemoryPhotographerJobStore()
        var project: PhotographerJobViewModel?
        var cardWasSafeAtFinish = false
        var cardWasUnconfirmedAtFinish = false
        var cardWasSafeAtReportSettlement = false
        var reportSettlementPending = false
        var observedSafeWhileReportPending = false
        var cardSafeAtRecovery = true
        var verdictFailedAtRecovery = false
        weak var recoveryCoordinator: SharedAppCoordinator?
        let recoveryGate = RecoverySettlementGate()
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { _ in
            reportSettlementPending = false
            cardWasSafeAtFinish = project?.activeCard?.localState == .locallySafe
            cardWasUnconfirmedAtFinish = project?.activeCard?.historySettled == false
            throw NSError(domain: "BitMatchTestJournalFinish", code: 79)
        })
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: journal, projectStore: store, defaults: f.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(),
            beforeFinalReportSettlement: {
                reportSettlementPending = true
                cardWasSafeAtReportSettlement = project?.activeCard?.localState == .locallySafe
            }, beforeRecoveryReportSettlement: {
                cardSafeAtRecovery = project?.activeCard?.localState == .locallySafe
                verdictFailedAtRecovery = recoveryCoordinator?.operationState == .failed
            }, beforeRecoveryReportSettlementAsync: { await recoveryGate.wait() },
            beforeProjectCardCommit: { reportSettlementPending = false })
        recoveryCoordinator = coordinator
        let jobs = coordinator.photographerJobViewModel
        let subscription = jobs.$activeCardDraft.sink { card in
            if reportSettlementPending && card?.localState == .locallySafe { observedSafeWhileReportPending = true }
        }
        defer { subscription.cancel() }
        project = jobs
        coordinator.destinationURLs = [f.primary, f.secondary]
        coordinator.sourceURL = f.source
        coordinator.generateASCMHL = false
        coordinator.reportSettings.makeReport = true
        let scanned = await waitUntil(timeout: .seconds(30)) {
            coordinator.sourceFolderInfo?.url == f.source
                && !coordinator.isFolderInfoLoading(for: f.source)
                && !coordinator.appleDoubleSelection.isReviewing
                && !coordinator.isAnalysingSource
                && coordinator.transferReadiness.isReady
        }
        guard scanned else { return XCTFail("Fixture source analysis did not settle before setup.") }
        jobs.createWeddingJob(clientName: "Smith", jobName: "Smith Wedding", eventDate: Date(timeIntervalSince1970: 100))
        try jobs.prepareCard(
            photographerName: "Mike", cameraName: "Sony A7 IV", sourceURL: f.source,
            setupSignature: PhotographerSetupSignature(
                clientName: "Smith", jobName: "Smith Wedding", eventDate: Date(timeIntervalSince1970: 100),
                photographerName: "Mike", cameraName: "Sony A7 IV", cardNumber: 1, recipe: .wedding
            ),
            analysis: CardAnalysis(fingerprint: "preliminary", fileCount: 1, totalBytes: 4,
                                   companionGroups: [], sourcePaths: [f.source.appendingPathComponent("A.ARW").path])
        )
        let jobID = try XCTUnwrap(jobs.activeJob?.id)
        let cardID = try XCTUnwrap(jobs.activeCard?.id)
        let task = Task { await coordinator.startProjectOperation() }
        let reachedRecovery = await waitUntil(timeout: .seconds(30)) { await recoveryGate.entered }
        XCTAssertTrue(reachedRecovery)
        XCTAssertNotEqual(jobs.activeCard?.localState, .locallySafe)
        XCTAssertEqual(coordinator.operationState, .failed)
        await recoveryGate.release()
        let started = await task.value
        XCTAssertTrue(started)
        let idle = await waitUntil(timeout: .seconds(10)) { !coordinator.isOperationInProgress }
        XCTAssertTrue(idle)
        XCTAssertFalse(cardWasSafeAtReportSettlement, "The card must stay in progress while reports are pending")
        XCTAssertFalse(observedSafeWhileReportPending, "No Locally Safe card may be published while report settlement is pending")
        XCTAssertTrue(cardWasSafeAtFinish, "The card must be committed before the terminal History write")
        XCTAssertTrue(cardWasUnconfirmedAtFinish, "A committed card must remain unconfirmed until History settles")
        XCTAssertFalse(cardSafeAtRecovery, "The card must be downgraded before report recovery starts")
        XCTAssertTrue(verdictFailedAtRecovery, "The live verdict must be downgraded before report recovery starts")
        XCTAssertEqual(journal.records.first?.state, .interrupted)
        XCTAssertEqual(jobs.activeCard?.localState, .issues)
        XCTAssertNil(jobs.activeCard?.locallySafeAt)
        XCTAssertEqual(jobs.projectCardState(jobID: jobID, cardID: cardID), .issues)
        let savedJob = try XCTUnwrap(store.storedJobs.first { $0.id == jobID })
        let savedCard = try XCTUnwrap(savedJob.cardIngests.first { $0.id == cardID })
        XCTAssertEqual(savedCard.localState, .issues)
        XCTAssertNil(savedCard.locallySafeAt)
        let reports = try FileManager.default.contentsOfDirectory(at: f.primary.appendingPathComponent("Reports"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let json = try XCTUnwrap(reports.first { $0.pathExtension == "json" })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        XCTAssertEqual(object["safeToErase"] as? Bool, false)
        XCTAssertNotNil(object["photographyJob"], "Unsafe evidence must retain project provenance")
    }

    func testLateCancelPreservesSourceFaultDuringReportSettlement() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: ReportPrefs(makeReport: false),
            generateASCMHL: false)
        weak var owner: SharedAppCoordinator?
        let failure = NSError(domain: "BitMatchTest", code: 1, userInfo: [
            ResultFailureReason.userInfoKey: ResultFailureReason.sourceReadFailed.rawValue])
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: UnexpectedCancellationOperations(error: failure)),
            transferJournal: journal, defaults: f.defaults,
            beforeRecoveryReportSettlement: { owner?.cancelOperation() })
        owner = coordinator
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(5)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.endedAt != nil && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        let record = try XCTUnwrap(saved.first { $0.id == id })
        XCTAssertEqual(record.state, .interrupted)
        XCTAssertEqual(record.failureReason, ResultFailureReason.sourceReadFailed.rawValue)
        XCTAssertNil(coordinator.activeRunContext)
        XCTAssertFalse(coordinator.queueIsRunning)
    }

    func testUnexpectedCancellationErrorPersistsInterruptedRatherThanCancelled() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = false
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: UnexpectedCancellationOperations()),
                                               transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(5)) { @MainActor in
            journal.records.first(where: { $0.id == id })?.state == .interrupted && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(ended)
        let persisted = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(persisted.first?.state, .interrupted)
        XCTAssertTrue(persisted.first?.summary.contains("unexpectedly") == true)
        XCTAssertFalse(coordinator.queueIsRunning)
    }

    func testInspectionBlocksQueueThenRechecksRealJournalWithoutTheCard() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                                     verificationMode: .standard, cameraSettings: .init(),
                                     reportSettings: .init(makeReport: false), generateASCMHL: false)
        let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: pipeline),
                                               transferJournal: journal, defaults: f.defaults)
        XCTAssertTrue(coordinator.beginBackupInspection())
        XCTAssertFalse(coordinator.beginBackupInspection())
        coordinator.startQueue()
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertThrowsError(try coordinator.startSetupTransfers())
        XCTAssertFalse(coordinator.canStartOperation)
        XCTAssertTrue(coordinator.isModeSwitchLocked)
        coordinator.endBackupInspection()
        coordinator.startQueue()
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished)
        let before = try Data(contentsOf: f.journalURL)
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: before)
        let record = try XCTUnwrap(saved.first { $0.id == id })
        XCTAssertEqual(record.state, .completed, record.summary)
        try FileManager.default.removeItem(at: f.source)
        let plan = try BackupRecoveryPlan(record: record, index: 0)
        try plan.check()
        XCTAssertEqual(plan.files.map(\.path), ["clip.mov"])
        XCTAssertEqual(try Data(contentsOf: f.journalURL), before)
        let path = try XCTUnwrap(record.results.first?.destinationPath)
        try Data("card".utf8.reversed()).write(to: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try plan.check())
    }

    func testRealTwoCardQueueCopiesVerifiesAndPersistsBothAttempts() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let secondSource = f.root.appendingPathComponent("second-card")
        try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: true)
        try Data("second card has different contents".utf8).write(to: secondSource.appendingPathComponent("clip.mov"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = false
        let firstID = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                          cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false)
        let secondID = try journal.enqueue(sourceURL: secondSource, destinationURLs: [f.destination], verificationMode: .standard,
                                           cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations), transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        if !finished {
            coordinator.cancelOperation()
            _ = await waitUntil(timeout: .seconds(5)) { @MainActor in !coordinator.isOperationInProgress }
        }
        XCTAssertTrue(finished, coordinator.queueMessage ?? "Queue did not finish")
        let first = try XCTUnwrap(journal.records.first { $0.id == firstID })
        let second = try XCTUnwrap(journal.records.first { $0.id == secondID })
        XCTAssertEqual(first.state, .completed, first.summary)
        XCTAssertEqual(second.state, .completed, second.summary)
        XCTAssertEqual(first.results.count, 1)
        XCTAssertEqual(second.results.count, 1)
        XCTAssertLessThanOrEqual(try XCTUnwrap(first.endedAt), try XCTUnwrap(second.startedAt))
        for record in [first, second] {
            let row = try XCTUnwrap(record.results.first)
            XCTAssertTrue(row.isSuccessStatus)
            XCTAssertEqual(record.plannedFileCounts, [1])
            let sourceData = try Data(contentsOf: URL(fileURLWithPath: row.path))
            let copiedData = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(row.destinationPath)))
            XCTAssertEqual(sourceData, copiedData)
            let digest = SHA256.hash(data: copiedData).map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(row.checksum?.lowercased(), digest)
        }
        let onDisk = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(onDisk.count, 2)
        XCTAssertTrue(onDisk.allSatisfy { $0.state == .completed && $0.results.count == 1 })
    }

    func testRealRecoveryMatrixRetainsConflictsAndCountsReusedAndNewCopies() async throws {
        for mode in [VerificationMode.standard, .thorough, .paranoid] {
            let f = try QueueFixture()
            defer { f.cleanup() }
            let secondBackup = f.root.appendingPathComponent("Backup B")
            let output = f.destination.appendingPathComponent(f.source.lastPathComponent)
            try FileManager.default.createDirectory(at: secondBackup, withIntermediateDirectories: true)
            let existing = try Data(contentsOf: f.source.appendingPathComponent("clip.mov"))
            try Data("new file".utf8).write(to: f.source.appendingPathComponent("new.bin"))
            try Data("original source contents".utf8).write(to: f.source.appendingPathComponent("conflict.bin"))
            let conflict = Data("pre-existing contents must survive".utf8)
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            let original = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination, secondBackup],
                verificationMode: mode, cameraSettings: CameraLabelSettings(),
                reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
            _ = try await journal.reserveAndStart(id: original, independentDestinationCount: 1, source: f.source,
                destinations: [f.destination, secondBackup], sessionIDs: [], operationID: UUID(), projectRetryID: nil,
                using: DriveAccessWorker(), jobKey: "recovery-fixture")
            try existing.write(to: output.appendingPathComponent("clip.mov"))
            try conflict.write(to: output.appendingPathComponent("conflict.bin"))
            try journal.recordPlan(id: original, fileCounts: [3, 3])
            try journal.interrupt(id: original, summary: "Previous interrupted attempt", results: [])
            let retry = try journal.requeue(id: original)
            let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
            let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
                transferJournal: journal, defaults: f.defaults)
            coordinator.startQueue()
            let ended = await waitUntil(timeout: .seconds(20)) { @MainActor in
                journal.records.first { $0.id == retry }?.state == .issues && !coordinator.isOperationInProgress
            }
            XCTAssertTrue(ended, coordinator.queueMessage ?? "Recovery did not settle")
            let record = try XCTUnwrap(journal.records.first { $0.id == retry })
            XCTAssertEqual(record.retryOf, original)
            XCTAssertEqual(record.plannedFileCounts, [3, 3])
            let counts = TransferRecoverySummary.make(record)
            XCTAssertEqual(counts.count, 2)
            XCTAssertEqual(counts[0].reused, 1)
            XCTAssertEqual(counts[0].copied, 1)
            XCTAssertEqual(counts[0].failed, 1)
            XCTAssertEqual(counts[0].pending, 0)
            XCTAssertEqual(counts[1].copied, 3)
            XCTAssertEqual(counts[1].failed, 0)
            XCTAssertEqual(counts[1].pending, 0)
            XCTAssertEqual(try Data(contentsOf: output.appendingPathComponent("conflict.bin")), conflict)
            XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent("clip.mov")), existing)
            XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent("conflict.bin")), Data("original source contents".utf8))
            XCTAssertEqual(journal.records.first { $0.id == original }?.state, .interrupted)
            XCTAssertTrue(journal.records.first { $0.id == original }?.results.isEmpty == true)
        }
    }

    func testQueuedEmptySourceIsRejectedAndNeverLooksComplete() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.source.appendingPathComponent("clip.mov"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: false
        )
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: operations), transferJournal: journal, defaults: f.defaults
        )

        coordinator.startQueue()
        let finished = await waitUntil(timeout: .seconds(5)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertNotEqual(record.state, .completed)
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .safeToErase)
        XCTAssertTrue(record.summary.contains("Source folder is empty"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.destination.path).isEmpty)
    }

    // Plant: tag the refusal as a card that could not be read.
    func testQueuedHDEVolumeIsRefusedWithoutBlamingTheCard() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.source.appendingPathComponent("clip.mov"))
        let clip = f.source.appendingPathComponent("A001C001.mxf")
        try Data().write(to: clip)
        XCTAssertEqual(setxattr(clip.path, "codex.decodedSize", "9", 1, 0, 0), 0)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: false
        )
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: operations), transferJournal: journal, defaults: f.defaults
        )

        coordinator.startQueue()
        let finished = await waitUntil(timeout: .seconds(5)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertNotEqual(record.state, .completed)
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .safeToErase)
        XCTAssertTrue(record.summary.contains("CODEX HDE"), record.summary)
        XCTAssertNil(record.failureReason)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: f.destination.path).isEmpty)
    }

    func testCompletionExportUsesRetainedRecordWithProvenance() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.projectName = "Venice Shoot"
        reports.makeReport = false
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: true)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations), transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished, coordinator.queueMessage ?? "Queue did not finish")
        XCTAssertEqual(journal.records.first { $0.id == id }?.state, .completed)

        let json = try coordinator.completionExportDocument(asCSV: false)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: json.data) as? [String: Any])
        XCTAssertEqual(payload["projectName"] as? String, "Venice Shoot")
        XCTAssertEqual(payload["ascMHLRequested"] as? Bool, true)
        XCTAssertEqual((payload["results"] as? [[String: Any]])?.count, 1)

        let csv = try coordinator.completionExportDocument(asCSV: true)
        XCTAssertTrue(String(decoding: csv.data, as: UTF8.self).contains("\"Venice Shoot\",\"requested\""))
    }

    func testRunSnapshotIsolatedFromComposerAndQueuedReplay() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let composerSource = f.root.appendingPathComponent("next-composer-card", isDirectory: true)
        let composerDestination = f.root.appendingPathComponent("next-composer-backup", isDirectory: true)
        let queuedSource = f.root.appendingPathComponent("queued-card", isDirectory: true)
        let queuedDestination = f.root.appendingPathComponent("queued-backup", isDirectory: true)
        for directory in [composerSource, composerDestination, queuedSource, queuedDestination] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try Data("next".utf8).write(to: composerSource.appendingPathComponent("clip.mov"))
        try Data("queued".utf8).write(to: queuedSource.appendingPathComponent("clip.mov"))

        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let operations = SnapshotIsolationOperations()
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        coordinator.verificationMode = .standard
        coordinator.cameraLabelSettings = CameraLabelSettings(label: "Direct")
        coordinator.reportSettings = ReportPrefs(makeReport: true)
        coordinator.generateASCMHL = false

        let setupReady = await waitUntil(timeout: .seconds(5)) { @MainActor in
            coordinator.sourceFolderInfo?.url == f.source
                && !coordinator.isFolderInfoLoading(for: f.source)
                && !coordinator.isAnalysingSource
                && !coordinator.isPreparingTransferSetup
                && coordinator.transferReadiness.isReady
        }
        XCTAssertTrue(setupReady, "The selected source scan and transfer setup must finish before the direct run starts")

        let directTask = Task { await coordinator.startOperation() }
        let directStarted = await waitUntil(timeout: .seconds(5)) { await operations.starts.count == 1 }
        XCTAssertTrue(directStarted)
        let directID = try XCTUnwrap(coordinator.activeRunContext?.journalRecordID)

        coordinator.sourceURL = composerSource
        coordinator.destinationURLs = [composerDestination]
        coordinator.verificationMode = .paranoid
        coordinator.cameraLabelSettings = CameraLabelSettings(label: "Composer")
        coordinator.reportSettings = ReportPrefs(makeReport: false)
        coordinator.generateASCMHL = true
        XCTAssertEqual(coordinator.presentedSourceURL?.resolvingSymlinksInPath(), f.source.resolvingSymlinksInPath())
        XCTAssertEqual(
            coordinator.presentedDestinationURLs.map { $0.resolvingSymlinksInPath() },
            [f.destination.resolvingSymlinksInPath()]
        )

        var queuedReports = ReportPrefs()
        queuedReports.makeReport = false
        let queuedID = try coordinator.enqueue(
            source: queuedSource,
            destinations: [queuedDestination],
            verificationMode: .quick,
            cameraSettings: CameraLabelSettings(label: "Queued"),
            generateASCMHL: false,
            reportSettings: queuedReports
        )
        await operations.releaseNext()
        await directTask.value
        XCTAssertFalse(coordinator.isOperationInProgress)
        guard case .completed(let directCompletion) = coordinator.operationState else {
            XCTFail("The direct transfer did not publish a completion verdict")
            return
        }
        XCTAssertTrue(directCompletion.success, directCompletion.message)

        let directRecord = try XCTUnwrap(journal.records.first { $0.id == directID })
        XCTAssertEqual(directRecord.state, .completed, directRecord.summary)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: directRecord, in: [directRecord]), .safeToErase)
        XCTAssertTrue(directRecord.reportSettings.makeReport)
        XCTAssertFalse(directRecord.generateASCMHL)
        XCTAssertEqual(
            directRecord.results.compactMap(\.destinationPath),
            [SafetyValidator.resolvedDestinationRoot(
                source: f.source, destination: f.destination, settings: CameraLabelSettings(label: "Direct")
            ).appendingPathComponent("clip.mov").path]
        )

        let reports = f.destination.appendingPathComponent("Reports", isDirectory: true)
        let jsonURL = try XCTUnwrap(try FileManager.default
            .contentsOfDirectory(at: reports, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            .first { $0.pathExtension == "json" })
        let report = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: jsonURL)) as? [String: Any]
        )
        let reportDestinations = try XCTUnwrap(report["destinations"] as? [[String: Any]])
        XCTAssertEqual(reportDestinations.compactMap { $0["path"] as? String }, [f.destination.path])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: composerDestination.appendingPathComponent("Reports").path
        ))

        coordinator.startQueue()
        let queuedStarted = await waitUntil(timeout: .seconds(5)) { await operations.starts.count == 2 }
        XCTAssertTrue(queuedStarted)

        let starts = await operations.starts
        guard starts.count == 2 else {
            coordinator.cancelOperation()
            return
        }
        XCTAssertEqual(starts[0].source.resolvingSymlinksInPath(), f.source.resolvingSymlinksInPath())
        XCTAssertEqual(starts[0].destinations.map { $0.resolvingSymlinksInPath() }, [f.destination.resolvingSymlinksInPath()])
        XCTAssertEqual(starts[0].mode, .standard)
        XCTAssertEqual(starts[0].label, "Direct")
        XCTAssertEqual(starts[1].source.resolvingSymlinksInPath(), queuedSource.resolvingSymlinksInPath())
        XCTAssertEqual(starts[1].destinations.map { $0.resolvingSymlinksInPath() }, [queuedDestination.resolvingSymlinksInPath()])
        XCTAssertEqual(starts[1].mode, .quick)
        XCTAssertEqual(starts[1].label, "Queued")
        XCTAssertEqual(coordinator.presentedSourceURL?.resolvingSymlinksInPath(), queuedSource.resolvingSymlinksInPath())
        XCTAssertEqual(
            coordinator.presentedDestinationURLs.map { $0.resolvingSymlinksInPath() },
            [queuedDestination.resolvingSymlinksInPath()]
        )

        XCTAssertEqual(coordinator.sourceURL, composerSource)
        XCTAssertEqual(coordinator.destinationURLs, [composerDestination])
        XCTAssertEqual(coordinator.verificationMode, .paranoid)
        XCTAssertEqual(coordinator.cameraLabelSettings.label, "Composer")
        XCTAssertFalse(coordinator.reportSettings.makeReport)
        XCTAssertTrue(coordinator.generateASCMHL)

        await operations.releaseNext()
        let queueFinished = await waitUntil(timeout: .seconds(5)) {
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(queueFinished)

        let queuedRecord = try XCTUnwrap(journal.records.first { $0.id == queuedID })
        XCTAssertEqual(queuedRecord.verificationMode, .quick)
        XCTAssertEqual(queuedRecord.state, .issues)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: queuedRecord, in: [queuedRecord]), .copiedNotVerified)
        XCTAssertEqual(coordinator.sourceURL, composerSource)
        XCTAssertEqual(coordinator.destinationURLs, [composerDestination])
        XCTAssertEqual(coordinator.verificationMode, .paranoid)
        XCTAssertEqual(coordinator.cameraLabelSettings.label, "Composer")
        XCTAssertFalse(coordinator.reportSettings.makeReport)
        XCTAssertTrue(coordinator.generateASCMHL)
    }

    /// Plant: use `sourceFolderInfo` (the next composer card) when creating a
    /// queued run context instead of scanning the queued record's source.
    func testQueuedRunPlansBytesFromItsOwnSource() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let secondDestination = f.root.appendingPathComponent("backup-2")
        let composerSource = f.root.appendingPathComponent("next-card")
        try FileManager.default.createDirectory(at: secondDestination, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: composerSource, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 101).write(to: composerSource.appendingPathComponent("large.mov"))

        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(
            sourceURL: f.source,
            destinationURLs: [f.destination, secondDestination],
            verificationMode: .standard,
            cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: false),
            generateASCMHL: false
        )
        let operations = QueueRecordingOperations(blocked: true)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.sourceURL = composerSource
        coordinator.destinationURLs = [f.destination]
        coordinator.startQueue()
        let waited1 = await waitUntil { await operations.starts.count == 1 }
        XCTAssertTrue(waited1)
        XCTAssertEqual(coordinator.activeRunContext?.journalRecordID, id)
        XCTAssertEqual(coordinator.activeRunContext?.estimatedFiles, 1)
        XCTAssertEqual(coordinator.activeRunContext?.estimatedBytes, 4)
        XCTAssertEqual(coordinator.activeRunContext?.plannedTotalBytes, 8)

        coordinator.cancelOperation()
        await operations.release()
        let waited2 = await waitUntil { @MainActor in !coordinator.isOperationInProgress }
        XCTAssertTrue(waited2)
    }

    /// A Review action cannot replace the active run's journal identity or
    /// result rows while that run is still producing its own evidence.
    /// Plant: remove the running guard from `reviewQueuedTransfer`.
    func testReviewDuringRunCannotOverwriteRunEvidenceState() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let reviewedID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(makeReport: false),
            generateASCMHL: false
        )
        let reviewedRow = ResultRow(
            path: f.source.appendingPathComponent("old.mov").path,
            status: ResultOutcome.failed.statusText,
            size: 99,
            checksum: nil,
            destination: f.destination.lastPathComponent,
            destinationPath: f.destination.appendingPathComponent("old.mov").path
        )
        try journal.markRunning(id: reviewedID)
        try journal.finish(id: reviewedID, results: [reviewedRow], summary: "Old issue", hadIssues: true)

        let currentSource = f.root.appendingPathComponent("current-card")
        try FileManager.default.createDirectory(at: currentSource, withIntermediateDirectories: true)
        try Data("current".utf8).write(to: currentSource.appendingPathComponent("clip.mov"))
        let operations = SnapshotIsolationOperations()
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.sourceURL = currentSource
        coordinator.destinationURLs = [f.destination]
        coordinator.reportSettings.makeReport = false
        let run = Task { await coordinator.startOperation() }
        let started = await waitUntil(timeout: .seconds(15)) { await operations.starts.count == 1 }
        guard started, let runningID = coordinator.activeRunContext?.journalRecordID else {
            run.cancel()
            await operations.releaseNext()
            await run.value
            return XCTFail("The current transfer never reached the blocked copy with a journal record")
        }

        coordinator.reviewQueuedTransfer(reviewedID)

        XCTAssertEqual(coordinator.outcomeRecord?.id, runningID)
        XCTAssertTrue(coordinator.results.isEmpty)
        await operations.releaseNext()
        _ = await run.value
    }

    /// The journal consumes the run-owned authoritative rows even if shared
    /// review state changes after the engine publishes those rows.
    /// Plant: pass coordinator `results` to `transferJournal.finish`.
    func testJournalFinishUsesRunOwnedAuthoritativeResults() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let operations = SnapshotIsolationOperations()
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        coordinator.reportSettings.makeReport = false
        let foreignRow = ResultRow(
            path: "/reviewed/other.mov",
            status: ResultOutcome.failed.statusText,
            size: 999,
            checksum: nil,
            destination: "Other",
            destinationPath: "/reviewed-backup/other.mov"
        )
        coordinator.photographerReportFinalizer = { _, _ in
            coordinator.results = [foreignRow]
            return PhotographerFinalizationResult(context: nil, locallySafe: true)
        }

        let run = Task { await coordinator.startOperation() }
        let waited4 = await waitUntil { await operations.starts.count == 1 }
        XCTAssertTrue(waited4)
        let recordID = try XCTUnwrap(coordinator.activeRunContext?.journalRecordID)
        await operations.releaseNext()
        _ = await run.value
        coordinator.photographerReportFinalizer = nil

        let record = try XCTUnwrap(journal.records.first { $0.id == recordID })
        XCTAssertEqual(record.results.count, 1)
        XCTAssertEqual(record.results.first?.path, f.source.appendingPathComponent("clip.mov").path)
        XCTAssertEqual(record.results.first?.size, 4)
        XCTAssertNotEqual(record.results.first?.path, foreignRow.path)
    }

    func testFailedRequestedReportKeepsIssuesHistoryAndStopsQueue() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        // A file where the Reports folder belongs makes the requested export fail
        // while the media copy itself verifies.
        try Data("block".utf8).write(to: f.destination.appendingPathComponent("Reports"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = true
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false)
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations), transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished, coordinator.queueMessage ?? "Queue did not finish")
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertEqual(record.state, .issues)
        XCTAssertTrue(record.results.first?.isSuccessStatus == true)
        XCTAssertTrue(record.summary.contains("All files copied and verified"))
        XCTAssertTrue(record.summary.contains("the report could not be saved"))
        XCTAssertFalse(coordinator.queueIsRunning)
    }

    func testCompletionExportWithoutFinishedTransferExplainsNextStep() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)
        XCTAssertThrowsError(try coordinator.completionExportDocument(asCSV: false)) { error in
            XCTAssertTrue(error.localizedDescription.contains("No finished transfer"))
        }
    }

    func testStartingQueueDuringComparisonExplainsHowToContinue() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)
        coordinator.currentMode = .compareFolders
        coordinator.isOperationInProgress = true
        coordinator.startQueue()
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertEqual(coordinator.queueMessage, "Finish or cancel the folder comparison, then choose Resume Queue.")
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        coordinator.isOperationInProgress = false
    }

    func testAnalyzedEmptySourceCannotStartOrEnterTheQueue() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        try FileManager.default.removeItem(at: f.source.appendingPathComponent("clip.mov"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: service),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        let sourceScanned = await waitUntil { @MainActor in
            !coordinator.isAnalysingSource && coordinator.isSelectedSourceKnownEmpty
        }
        XCTAssertTrue(sourceScanned)

        XCTAssertFalse(coordinator.canStartOperation)
        XCTAssertFalse(coordinator.canEnqueueSelection)
        XCTAssertThrowsError(try coordinator.enqueueSelection())
        XCTAssertThrowsError(try coordinator.enqueue(source: f.source, destinations: [f.destination])) { error in
            XCTAssertTrue(error.localizedDescription.contains("Source folder is empty"))
        }
        await coordinator.startCurrentMode()
        await coordinator.startOperation()
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        XCTAssertTrue(journal.records.isEmpty)
    }

    func testInlineEditorUsesValidatedEnqueueAndKeepsPerCardOptions() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )

        try coordinator.enqueueInlineCard(
            source: f.source,
            destinations: [f.destination],
            verificationMode: .thorough,
            generateASCMHL: false
        )

        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(record.source.url.resolvingSymlinksInPath(), f.source.resolvingSymlinksInPath())
        XCTAssertEqual(record.destinations.map { $0.url.resolvingSymlinksInPath() }, [f.destination.resolvingSymlinksInPath()])
        XCTAssertEqual(record.verificationMode, .thorough)
        XCTAssertFalse(record.generateASCMHL)
        XCTAssertEqual(record.state, .queued)
        XCTAssertThrowsError(try coordinator.enqueueInlineCard(
            source: f.source,
            destinations: [f.source],
            verificationMode: .standard,
            generateASCMHL: true
        ))
    }

    func testQueueUsesSavedSnapshotAndStopsWhenResultsAreEmpty() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var camera = CameraLabelSettings()
        camera.label = "Saved A001"
        var reports = ReportPrefs()
        reports.makeReport = false
        let firstID = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                          cameraSettings: camera, reportSettings: reports, generateASCMHL: false)
        let secondID = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                           cameraSettings: camera, reportSettings: reports, generateASCMHL: false)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)
        coordinator.cameraLabelSettings.label = "Unsaved changed label"
        coordinator.verificationMode = .quick
        coordinator.sourceURL = f.destination
        coordinator.destinationURLs = [f.source]
        coordinator.startQueue()
        let finished = await waitUntil { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished)
        let starts = await service.starts
        XCTAssertEqual(starts.count, 1, "An empty/unverified result must stop the queue")
        XCTAssertEqual(starts.first?.label, "Saved A001")
        XCTAssertEqual(starts.first?.mode, .standard)
        XCTAssertEqual(starts.first?.source.resolvingSymlinksInPath(), f.source.resolvingSymlinksInPath())
        XCTAssertEqual(starts.first?.destinations.map { $0.resolvingSymlinksInPath() }, [f.destination.resolvingSymlinksInPath()])
        XCTAssertEqual(journal.records.first(where: { $0.id == firstID })?.state, .issues)
        XCTAssertEqual(journal.records.first(where: { $0.id == secondID })?.state, .queued)
    }

    func testPersistenceFailureNeverStartsFileOperation() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        try Data("corrupt history".utf8).write(to: f.journalURL)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        await coordinator.startOperation()
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        XCTAssertFalse(coordinator.isOperationInProgress)
        XCTAssertNotNil(coordinator.queueMessage)
        XCTAssertEqual(try String(contentsOf: f.journalURL, encoding: .utf8), "corrupt history")
    }

    func testCancellationStopsQueueUntilUserStartsItAgain() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = false
        let firstID = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                          cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false)
        let secondID = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                           cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false)
        let service = QueueRecordingOperations(blocked: true)
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let started = await waitUntil { await service.starts.count == 1 }
        XCTAssertTrue(started)
        XCTAssertThrowsError(try coordinator.completionExportDocument(asCSV: false),
                             "A running journal record is not a finished report")
        coordinator.cancelOperation()
        XCTAssertTrue(coordinator.isOperationInProgress, "Restart must stay disabled until cancellation unwinds")
        await service.release()
        let finished = await waitUntil { @MainActor in !coordinator.isOperationInProgress }
        XCTAssertTrue(finished)
        XCTAssertFalse(coordinator.queueIsRunning)
        let starts = await service.starts
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(journal.records.first(where: { $0.id == firstID })?.state, .cancelled)
        XCTAssertEqual(journal.records.first(where: { $0.id == secondID })?.state, .queued)
    }

    func testQuitWhileCheckingDrivesCannotStartALateTransfer() async throws {
        for fromSetup in [false, true] {
            let f = try QueueFixture()
            defer { f.cleanup() }
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            let service = QueueRecordingOperations()
            let worker = DriveAccessWorker(maxConcurrent: 1, maxQueued: 8, useBlockingThreads: true)
            let coordinator = SharedAppCoordinator(
                platformManager: QueuePlatformManager(fileOperations: service),
                transferJournal: journal, defaults: f.defaults, driveAccessWorker: worker)
            coordinator.sourceURL = f.source
            coordinator.destinationURLs = [f.destination]
            let ready = await waitUntil(timeout: .seconds(15)) {
                coordinator.transferReadiness.isReady && !coordinator.isAnalysingSource && worker.queuedCount == 0
            }
            XCTAssertTrue(ready)
            let gate = QueuePreparationIdentityGate()
            defer { gate.release() }
            let drive = Task {
                try await worker.perform(mountKey: "/held", jobKey: "test.quit-admission") {
                    gate.physicalDiskIdentity(for: URL(fileURLWithPath: "/held"))
                }
            }
            let held = await waitUntil { gate.hasEntered }
            XCTAssertTrue(held)
            let start = Task {
                if fromSetup {
                    do { _ = try await coordinator.startSetupTransfersPrepared() }
                    catch is CancellationError { }
                    catch { XCTFail("Unexpected preparation error: \(error)") }
                } else {
                    await coordinator.startOperation()
                }
            }
            // Background folder scans can also queue work on this worker.
            let preparing = await waitUntil { coordinator.isPreparingTransferStart && worker.queuedCount > 0 }
            XCTAssertTrue(preparing)
            XCTAssertTrue(journal.records.isEmpty)
            let settled = Locked(false)
            let quit = Task {
                try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
                settled.set(true)
            }
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertFalse(settled.value, "Quit must wait for the pending Start to unwind")
            gate.release()
            _ = try await drive.value
            try await quit.value
            await start.value
            let starts = await service.starts
            XCTAssertTrue(starts.isEmpty, "No late engine start after Quit")
            XCTAssertTrue(journal.records.isEmpty, "Cancellation before admission must leave no transfer")
            XCTAssertFalse(coordinator.isPreparingTransferStart)
            XCTAssertFalse(coordinator.queueIsRunning)
            XCTAssertFalse(coordinator.isOperationInProgress)
            // Drain any work from a failing build before deleting the fixture.
            try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
            XCTAssertFalse(gate.didTimeOut)
        }
    }

    func testQuitDuringSetupCommitKeepsTheSavedCardWaiting() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let gate = QueuePreparationIdentityGate()
        defer { gate.release() }
        let path = f.journalURL
        let journal = LocalTransferJournal(fileURL: path, afterJournalRename: {
            _ = gate.physicalDiskIdentity(for: path)
        })
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service),
            transferJournal: journal, defaults: f.defaults)
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        let ready = await waitUntil(timeout: .seconds(15)) {
            coordinator.transferReadiness.isReady && !coordinator.isAnalysingSource
        }
        XCTAssertTrue(ready)
        let start = Task { try await coordinator.startSetupTransfersPrepared() }
        let saving = await waitUntil(timeout: .seconds(10)) { gate.hasEntered }
        XCTAssertTrue(saving)
        let settled = Locked(false)
        let quit = Task {
            try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
            settled.set(true)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(settled.value)
        gate.release()
        try await quit.value
        // The live journal still owns its single-writer lock. Check the
        // exact bytes present when Quit returned without opening a writer.
        let settledBytes = try Data(contentsOf: path)
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: settledBytes)
        do {
            _ = try await start.value
            XCTFail("Quit must prevent Start from running a newly saved card")
        } catch is CancellationError { }
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertFalse(coordinator.isPreparingTransferStart)
        XCTAssertEqual(journal.records.map(\.state), [.queued])
        XCTAssertEqual(saved.map(\.id), journal.records.map(\.id))
        XCTAssertEqual(saved.map(\.state), [.queued])
        XCTAssertEqual(try Data(contentsOf: path), settledBytes)
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        XCTAssertFalse(gate.didTimeOut)
    }

    /// Plant: in `prepareAndStartOperation`, show the error whoever started.
    func testAProjectThatCannotStartAnswersTheRemoteWithoutTheMacAlert() async throws {
        let fixture = try await SharedProjectFixture.make()
        defer { fixture.folders.cleanup() }
        let alerts = Locked(0)
        fixture.platform.alert.withLock {
            $0 = {
                alerts.set(alerts.value + 1)
                try? await Task.sleep(for: .seconds(30)) // nobody is at the Mac
            }
        }
        // Another folder in its place: the prepared card is not this one.
        let source = fixture.folders.source
        try FileManager.default.moveItem(at: source, to: source.appendingPathExtension("old"))
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: source.appendingPathComponent("B.ARW"))
        var accepted: Bool?
        let start = Task { accepted = await fixture.coordinator.startRemoteProject() }
        let answered = await waitUntil { accepted != nil }
        XCTAssertTrue(answered)
        XCTAssertEqual(accepted, false)
        XCTAssertEqual(alerts.value, 0)
        XCTAssertNotNil(fixture.coordinator.remoteStartProblem)
        XCTAssertFalse(fixture.coordinator.startsForRemote)
        start.cancel()
    }

    func testQuitWhilePreparingARemoteProjectLeavesTheCardReadyForAnExplicitStart() async throws {
        let fixture = try await SharedProjectFixture.make()
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        let gate = QueuePreparationIdentityGate()
        defer { gate.release() }
        let worker = coordinator.selectionWorker
        let key = DriveAccessWorker.mountKey(for: fixture.folders.primary)
        let drive = Task {
            try await worker.perform(mountKey: key, jobKey: "test.quit-project") {
                gate.physicalDiskIdentity(for: URL(fileURLWithPath: "/held"))
            }
        }
        let held = await waitUntil { gate.hasEntered }
        XCTAssertTrue(held)
        let start = Task { await coordinator.startRemoteProject() }
        let preparing = await waitUntil { coordinator.isPreparingTransferStart && worker.queuedCount > 0 }
        XCTAssertTrue(preparing)
        coordinator.startQueue()
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertTrue(coordinator.queueMessage?.contains("setup") == true)
        do {
            try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit, preparationTimeout: .milliseconds(30))
            XCTFail("Quit must be refused while the worker still owns preparation")
        } catch let error as SharedAppCoordinator.CancellationSettlementError {
            XCTAssertEqual(error, .preparationPending)
        }
        XCTAssertTrue(coordinator.isPreparingTransferStart)
        let settled = Locked(false)
        let quit = Task {
            try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
            settled.set(true)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(settled.value)
        gate.release()
        _ = try await drive.value
        try await quit.value
        let accepted = await start.value
        XCTAssertFalse(accepted)
        XCTAssertFalse(coordinator.isPreparingTransferStart)
        XCTAssertTrue(coordinator.transferJournal.records.isEmpty)
        XCTAssertTrue(fixture.jobs.hasPreparedIngestAwaitingStart)
        let starts = await fixture.operations.starts
        XCTAssertTrue(starts.isEmpty)
        XCTAssertFalse(gate.didTimeOut)

        let restarted = await coordinator.startProjectOperation()
        XCTAssertTrue(restarted)
        let afterRestart = await fixture.operations.starts
        XCTAssertEqual(afterRestart.count, 1)
    }

    func testExitCancellationWaitsForJournalSettlementAndLeavesNoLaterWrites() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let service = QueueRecordingOperations(blocked: true)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: service),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        let run = Task { await coordinator.startOperation() }
        let operationStarted = await waitUntil(timeout: .seconds(15)) { await service.starts.count == 1 }
        XCTAssertTrue(operationStarted)

        let settlement = Task { try await coordinator.cancelOperationAndWaitForSettlement() }
        await Task.yield()
        XCTAssertTrue(coordinator.isOperationInProgress, "Exit must wait while the executor is still unwinding")
        await service.release()
        try await settlement.value
        await run.value

        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(record.state, .cancelled)
        let settledData = try Data(contentsOf: f.journalURL)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(try Data(contentsOf: f.journalURL), settledData, "No journal write may trail the exit reply")
    }

    /// Plant: restore the early return from settlement while queue metadata
    /// preparation still owns its resource lease. This gate proves preparation
    /// has started; the stopped flag is observed on the same main actor, with
    /// no fixed sleep used to infer whether settlement ran.
    func testExitCancellationWaitsForQueuedPreparationAndPreventsLateStart() async throws {
        try await withGatedQueuePreparation { f, journal, id, identities, service, coordinator in
            let queuedJSON = try Data(contentsOf: f.journalURL)
            let settled = Locked(false)
            let settlement = Task { @MainActor in
                try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
                settled.set(true)
            }
            let stopped = await waitUntil { @MainActor in !coordinator.queueIsRunning }
            XCTAssertTrue(stopped, "Settlement must first request the queue stop")
            let returnedBeforeRelease = settled.value
            XCTAssertFalse(returnedBeforeRelease, "Exit must wait while queued preparation owns its resource scope")
            identities.release()
            try await settlement.value
            if returnedBeforeRelease {
                // Drain the demonstrated baseline bug before removing its
                // disposable source; this wait is cleanup, not the assertion.
                let unwound = await waitUntil { @MainActor in
                    let starts = await service.starts
                    return !starts.isEmpty && !coordinator.isOperationInProgress
                }
                XCTAssertTrue(unwound, "The old preparation must be drained before fixture cleanup")
            }
            let starts = await service.starts
            XCTAssertTrue(starts.isEmpty, "A cancelled preparation must never reach the copy engine")
            XCTAssertFalse(coordinator.isOperationInProgress)
            XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .queued,
                           "No attempt started, so explicit cancellation must not save a failed transfer")
            XCTAssertEqual(try Data(contentsOf: f.journalURL), queuedJSON,
                           "Pre-start cancellation must preserve the journal and its saved bookmarks")
            XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent("clip.mov")), Data("card".utf8))
        }
    }

    /// Plant: replace the explicit cancelled-invocation admission guard with
    /// only queueIsRunning. A restart must not revive stale preparation.
    func testRestartCannotReviveCancelledQueuedPreparation() async throws {
        try await withGatedQueuePreparation { _, journal, id, identities, service, coordinator in
            let settled = Locked(false)
            let settlement = Task { @MainActor in
                try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
                settled.set(true)
            }
            let stopped = await waitUntil { @MainActor in !coordinator.queueIsRunning }
            XCTAssertTrue(stopped)
            let returnedBeforeRelease = settled.value
            XCTAssertFalse(returnedBeforeRelease)
            coordinator.startQueue()
            XCTAssertFalse(coordinator.queueIsRunning, "Restart waits until the cancelled preparation unwinds")
            identities.release()
            try await settlement.value
            if returnedBeforeRelease {
                _ = await waitUntil { @MainActor in
                    let starts = await service.starts
                    return !starts.isEmpty && !coordinator.isOperationInProgress
                }
            }
            let beforeRestart = await service.starts
            XCTAssertTrue(beforeRestart.isEmpty, "The old captured preparation must not be admitted")
            XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .queued)
            coordinator.startQueue()
            let restarted = await waitUntil { @MainActor in
                let starts = await service.starts
                return starts.count == 1 && !coordinator.isOperationInProgress
            }
            XCTAssertTrue(restarted, "A new explicit start must work after settlement")
            let afterRestart = await service.starts
            XCTAssertEqual(afterRestart.count, 1)
        }
    }

    func testPreparingCardCannotBeRemovedEditedOrOvertakenBeforeEngineStart() async throws {
        try await withGatedQueuePreparation { f, journal, id, _, _, coordinator in
            let next = f.root.appendingPathComponent("B002", isDirectory: true)
            try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
            try Data("sample".utf8).write(to: next.appendingPathComponent("clip.mov"))
            let nextID = try coordinator.enqueue(source: next, destinations: [f.destination])

            XCTAssertThrowsError(try coordinator.moveQueuedTransfer(id: nextID, to: 0))
            do {
                try await coordinator.editSetupTransferPrepared(id: id)
                XCTFail("The prepared editor opened for the card already being scanned")
            } catch is FileOperationError {}
            XCTAssertThrowsError(try coordinator.editSetupTransfer(id))
            XCTAssertThrowsError(try coordinator.removeQueuedTransfer(id))
            XCTAssertNil(coordinator.editingSetupTransferID)
            XCTAssertEqual(coordinator.queueSessionRecordOrder, [id, nextID])
            XCTAssertEqual(journal.loadQueueSession()?.recordIDs, [id, nextID])
            XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .queued)

            let last = f.root.appendingPathComponent("C003", isDirectory: true)
            try FileManager.default.createDirectory(at: last, withIntermediateDirectories: true)
            try Data("sample".utf8).write(to: last.appendingPathComponent("clip.mov"))
            let lastID = try coordinator.enqueue(source: last, destinations: [f.destination])
            try coordinator.moveQueuedTransfer(id: lastID, to: 1)
            XCTAssertEqual(journal.loadQueueSession()?.recordIDs, [id, lastID, nextID])
            try coordinator.removeQueuedTransfer(lastID)
            XCTAssertEqual(coordinator.queueSessionRecordOrder, [id, nextID])
        }
    }

    func testQueueDoesNotStartWhileTheNextCardHasUncommittedEdits() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let service = QueueRecordingOperations()
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let app = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service),
                                       transferJournal: journal, defaults: f.defaults)
        let id = try app.enqueue(source: f.source, destinations: [f.destination])
        try app.editSetupTransfer(id)
        app.startQueue()
        let stopped = await waitUntil { @MainActor in !app.queueIsRunning }
        XCTAssertTrue(stopped)
        XCTAssertEqual(app.editingSetupTransferID, id)
        XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .queued)
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        app.cancelSetupTransferEdit()
    }

    /// Stop after current includes a card already being prepared. It is not
    /// exit cancellation, and must not acquire the new invalidation semantics.
    func testStopAfterCurrentStillRunsTheAlreadyPreparingCard() async throws {
        try await withGatedQueuePreparation { _, journal, id, identities, service, coordinator in
            coordinator.stopQueueAfterCurrentTransfer()
            XCTAssertFalse(coordinator.queueIsRunning)
            identities.release()
            let finished = await waitUntil { @MainActor in
                let starts = await service.starts
                return starts.count == 1 && !coordinator.isOperationInProgress
            }
            XCTAssertTrue(finished)
            let starts = await service.starts
            XCTAssertEqual(starts.count, 1)
            XCTAssertNotEqual(journal.records.first(where: { $0.id == id })?.state, .queued)
            XCTAssertNotEqual(journal.records.first(where: { $0.id == id })?.state, .cancelled)
            XCTAssertFalse(coordinator.queueIsRunning)
        }
    }

    private func withGatedQueuePreparation(
        _ body: @MainActor (QueueFixture, LocalTransferJournal, UUID, QueuePreparationIdentityGate,
                 QueueRecordingOperations, SharedAppCoordinator) async throws -> Void
    ) async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let identities = QueuePreparationIdentityGate()
        defer { identities.release() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        let service = QueueRecordingOperations()
        let diagnostics = TransferDiagnosticStore(directory: f.root.appendingPathComponent("diagnostics"))
        try await TransferDiagnostics.$recordingStoreOverride.withValue(diagnostics) {
            let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service),
                transferJournal: journal, defaults: f.defaults, physicalDiskIdentityProvider: identities)
            coordinator.startQueue()
            let entered = await waitUntil { identities.hasEntered }
            XCTAssertTrue(entered, "The provider must have started inside queued preparation")
            guard entered else {
                identities.release()
                try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
                return
            }
            XCTAssertTrue(coordinator.queueIsRunning)
            XCTAssertFalse(coordinator.isOperationInProgress)
            let starts = await service.starts
            XCTAssertTrue(starts.isEmpty)
            var bodyError: Error?
            do { try await body(f, journal, id, identities, service, coordinator) }
            catch { bodyError = error }
            // Assertions above describe the requested behavior. Only afterward
            // settle any final queue unwind before deleting its owned fixture.
            identities.release()
            try await coordinator.cancelOperationAndWaitForSettlement(origin: .appQuit)
            XCTAssertFalse(identities.didTimeOut, "The provider gate must be explicitly released, not time out")
            if let bodyError { throw bodyError }
        }
    }

    func testExitCancellationReportsPersistenceFailureAndKeepsExitBlocked() async throws {
        struct SaveFailed: Error {}
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeCancel: { _ in throw SaveFailed() })
        let service = QueueRecordingOperations(blocked: true)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: service),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        let run = Task { await coordinator.startOperation() }
        let operationStarted = await waitUntil(timeout: .seconds(15)) { await service.starts.count == 1 }
        XCTAssertTrue(operationStarted)

        let settlement = Task { try await coordinator.cancelOperationAndWaitForSettlement() }
        await service.release()
        do {
            try await settlement.value
            XCTFail("Exit must stay open when the interrupted state could not be persisted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("could not save it as interrupted"))
        }
        await run.value
        XCTAssertEqual(journal.records.first?.state, .interrupted)
        XCTAssertEqual(journal.storedRecord(id: try XCTUnwrap(journal.records.first?.id))?.state, .running)
        XCTAssertNotNil(coordinator.queueMessage)
    }

    func testExitSettlementDoesNotCancelATransferThatFinishedNaturally() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        await coordinator.startOperation()
        let stateBeforeExitRequest = try XCTUnwrap(journal.records.first?.state)

        try await coordinator.cancelOperationAndWaitForSettlement()

        XCTAssertEqual(journal.records.first?.state, stateBeforeExitRequest)
        XCTAssertFalse(coordinator.isOperationInProgress)
    }

    func testQueueDoesNotReplayProjectRecord() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), projectID: UUID())
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let stopped = await waitUntil { @MainActor in !coordinator.queueIsRunning }
        XCTAssertTrue(stopped)
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .queued)
    }

    func testDisconnectedQueuedDestinationDoesNotFallThroughToNextCard() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try FileManager.default.removeItem(at: f.destination)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)
        coordinator.startQueue()
        let stopped = await waitUntil { @MainActor in !coordinator.queueIsRunning }
        XCTAssertTrue(stopped)
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .failed)
        XCTAssertNotNil(coordinator.queueMessage)
    }

    func testDisconnectedQueuedSourceFailsWithConnectedMessageAndPauses() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try FileManager.default.removeItem(at: f.source)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)

        coordinator.startQueue()
        let stopped = await waitUntil { @MainActor in !coordinator.queueIsRunning }
        XCTAssertTrue(stopped)

        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
        XCTAssertEqual(journal.records.first(where: { $0.id == id })?.state, .failed)
        XCTAssertEqual(coordinator.queueMessage, "source is not connected")
        XCTAssertEqual(coordinator.queuePausedRecordID, id)
    }

    func testSkipKeepsFailedCardAndRunsTheNextWaitingCard() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let missing = f.root.appendingPathComponent("missing-card")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        try Data("missing".utf8).write(to: missing.appendingPathComponent("clip.mov"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = false
        let missingID = try journal.enqueue(
            sourceURL: missing, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false
        )
        let nextID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false
        )
        try journal.moveQueuedToTop(id: missingID)
        try FileManager.default.removeItem(at: missing)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults)

        coordinator.startQueue()
        let paused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == missingID }
        XCTAssertTrue(paused)
        coordinator.skipPausedCardAndContinue(missingID)
        let finished = await waitUntil { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished)

        XCTAssertEqual(journal.records.first(where: { $0.id == missingID })?.state, .failed)
        XCTAssertEqual(journal.records.first(where: { $0.id == nextID })?.state, .issues)
        let startCount = await service.starts.count
        XCTAssertEqual(startCount, 1)
    }

    func testSkipValidatesPausedIDAndNextFailureOwnsBanner() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let a001 = f.root.appendingPathComponent("A001")
        let a002 = f.root.appendingPathComponent("A002")
        try FileManager.default.createDirectory(at: a001, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: a002, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let firstID = try journal.enqueue(sourceURL: a001, destinationURLs: [f.destination], verificationMode: .standard,
                                          cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        let secondID = try journal.enqueue(sourceURL: a002, destinationURLs: [f.destination], verificationMode: .standard,
                                           cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        try journal.moveQueuedToTop(id: firstID)
        try FileManager.default.removeItem(at: a001)
        try FileManager.default.removeItem(at: a002)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()), transferJournal: journal, defaults: f.defaults
        )

        coordinator.startQueue()
        let firstPaused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == firstID }
        XCTAssertTrue(firstPaused)
        coordinator.skipPausedCardAndContinue(secondID)
        XCTAssertEqual(coordinator.queuePausedRecordID, firstID)
        coordinator.skipPausedCardAndContinue(firstID)
        let secondPaused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == secondID }
        XCTAssertTrue(secondPaused)
        XCTAssertEqual(coordinator.queuePresentation.pausedTitle, "Queue paused — A002 failed")
        coordinator.skipPausedCardAndContinue(firstID)
        XCTAssertEqual(coordinator.queuePausedRecordID, secondID)
        coordinator.skipPausedCardAndContinue(secondID)
        XCTAssertNil(coordinator.queuePausedRecordID)
    }

    func testRelaunchKeepsTheInterruptedAttemptVisibleWithinItsOwnSession() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let unrelated: UUID, interrupted: UUID, waiting: UUID
        do {
            let writer = TransferJournal(fileURL: f.journalURL)
            func enqueue() throws -> UUID {
                try writer.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                                   verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
            }
            unrelated = try enqueue()
            try writer.fail(id: unrelated, summary: "Earlier session failed")
            interrupted = try enqueue()
            waiting = try enqueue()
            try writer.markRunning(id: interrupted)
        }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        XCTAssertNil(journal.persistenceError)
        try journal.saveQueueSession(PersistedQueueSession(
            recordIDs: [interrupted, waiting, waiting, UUID()], skippedRecordIDs: [UUID()],
            pausedRecordID: unrelated, ended: false, started: true
        ))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults
        )
        XCTAssertEqual(journal.records.count, 3)
        XCTAssertEqual(journal.records.first { $0.id == interrupted }?.state, .interrupted)
        XCTAssertEqual(coordinator.queueSessionRecordOrder, [interrupted, waiting])
        XCTAssertEqual(coordinator.queuePausedRecordID, interrupted)
        XCTAssertEqual(coordinator.queuePresentation.pausedCardID, interrupted)
        XCTAssertEqual(coordinator.queuePresentation.rows.map(\.id), [interrupted, waiting])
        XCTAssertTrue(coordinator.hasUnresolvedQueueRecords)
        XCTAssertFalse(coordinator.queueRunCommandEnabled)
        XCTAssertFalse(coordinator.queueIsRunning)
    }

    func testRelaunchRemembersReviewButNeverAppliesItToTheNextFailure() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        func enqueue() throws -> UUID {
            try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        }
        let failed = try enqueue()
        try journal.fail(id: failed, summary: "Card failed")
        let next = try enqueue()
        try journal.saveQueueSession(PersistedQueueSession(
            recordIDs: [failed, next], skippedRecordIDs: [], pausedRecordID: failed, ended: false
        ))
        func restore() -> SharedAppCoordinator {
            SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
                                 transferJournal: journal, defaults: f.defaults)
        }
        let first = restore()
        XCTAssertTrue(first.hasUnresolvedQueueRecords)
        first.markQueueTransferReviewed(failed)
        XCTAssertEqual(journal.loadQueueSession()?.reviewedRecordIDs, [failed])
        let reviewed = restore()
        XCTAssertNil(reviewed.queuePausedRecordID)
        XCTAssertTrue(reviewed.queueRunCommandEnabled)
        XCTAssertFalse(reviewed.queueIsRunning)
        XCTAssertEqual(journal.records.first { $0.id == failed }?.state, .failed)

        try journal.markRunning(id: next)
        try journal.fail(id: next, summary: "Second attempt failed")
        let stopped = restore()
        XCTAssertEqual(stopped.queuePausedRecordID, next)
        XCTAssertTrue(stopped.hasUnresolvedQueueRecords)
        XCTAssertFalse(stopped.queueIsRunning)
    }

    /// Plant: restore the no-session journal fallback in
    /// `SharedAppCoordinator.init`; the old interrupted record pauses Setup.
    func testRelaunchWithoutSessionKeepsInterruptedHistoryOutOfQueue() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let next = f.root.appendingPathComponent("A002")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        var interruptedID = UUID()
        var waitingID = UUID()
        do {
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            interruptedID = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                                  cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
            waitingID = try journal.enqueue(sourceURL: next, destinationURLs: [f.destination], verificationMode: .standard,
                                             cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
            try journal.markRunning(id: interruptedID)
        }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()), transferJournal: journal, defaults: f.defaults
        )
        XCTAssertNil(coordinator.queuePausedRecordID)
        XCTAssertFalse(coordinator.hasUnresolvedQueueRecords)
        XCTAssertEqual(coordinator.queueSessionRecordIDs, [waitingID])
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertEqual(journal.records.first(where: { $0.id == interruptedID })?.state, .interrupted)
        XCTAssertNotNil(journal.records.first(where: { $0.id == interruptedID })?.endedAt)
        XCTAssertEqual(journal.records.first(where: { $0.id == waitingID })?.state, .queued)
    }

    /// Plant: in `restoredQueueSession`, return `saved?.restored(against:)`.
    func testRelaunchShowsAWaitingCardTheQueueFileLost() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        func enqueue(project: UUID? = nil) throws -> UUID {
            try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                cameraSettings: .init(), reportSettings: .init(), projectID: project)
        }
        let kept = try enqueue(), lostFirst = try enqueue(), lostSecond = try enqueue()
        let project = try enqueue(project: UUID())
        // The queue ended with `kept`, and the last two saves never landed.
        try journal.fail(id: kept, summary: "Card failed")
        try journal.saveQueueSession(PersistedQueueSession(
            recordIDs: [kept], skippedRecordIDs: [kept], pausedRecordID: nil, ended: true, started: true))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults)

        XCTAssertEqual(coordinator.queueSessionRecordOrder, [kept, lostFirst, lostSecond])
        XCTAssertEqual(coordinator.stagedSetupTransfers.map(\.id), [lostFirst, lostSecond])
        XCTAssertFalse(coordinator.queueSessionEnded)
        XCTAssertFalse(coordinator.queueIsRunning)
        // It can be removed again, and a project card stays out.
        try coordinator.removeQueuedTransfer(lostFirst)
        XCTAssertFalse(journal.records.contains { $0.id == lostFirst })
        XCTAssertFalse(coordinator.queueSessionRecordIDs.contains(project))
    }

    func testRelaunchPutsALostRetryInPlaceOfItsFirstAttempt() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let failed = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                         cameraSettings: .init(), reportSettings: .init())
        try journal.fail(id: failed, summary: "Card failed")
        let retry = try journal.requeue(id: failed)
        try journal.saveQueueSession(PersistedQueueSession(
            recordIDs: [failed], skippedRecordIDs: [], pausedRecordID: failed, ended: false, started: true))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults)
        XCTAssertEqual(coordinator.queueSessionRecordOrder, [retry])
        XCTAssertNil(coordinator.queuePausedRecordID)
        XCTAssertTrue(coordinator.queueRunCommandEnabled)
    }

    /// Without the failed card the queue could say that every card is safe.
    /// Plant: in `putBackAttempt`, return at once, or do not mark it reviewed.
    func testRemovingAWaitingRetryPutsTheFailedCardBack() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let next = f.root.appendingPathComponent("A002")
        try FileManager.default.createDirectory(at: next, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let failed = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                         cameraSettings: .init(), reportSettings: .init())
        try journal.fail(id: failed, summary: "Card failed")
        let retry = try journal.requeue(id: failed)
        let last = try journal.enqueue(sourceURL: next, destinationURLs: [f.destination], verificationMode: .standard,
                                       cameraSettings: .init(), reportSettings: .init())
        try journal.saveQueueSession(PersistedQueueSession(
            recordIDs: [retry, last], skippedRecordIDs: [], pausedRecordID: nil, ended: false, started: true))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults)
        XCTAssertEqual(coordinator.queueSessionRecordOrder, [retry, last])

        try coordinator.removeQueuedTransfer(retry)

        XCTAssertEqual(coordinator.queueSessionRecordOrder, [failed, last])
        XCTAssertEqual(coordinator.queuePresentation.rows.map(\.id), [failed, last])
        XCTAssertEqual(coordinator.queuePresentation.rows.first?.safetyState, .failed)
        XCTAssertEqual(journal.loadQueueSession()?.recordIDs, [failed, last])
        // The person already chose what to do about it, so it does not stop
        // the others, also after a relaunch.
        XCTAssertFalse(coordinator.hasUnresolvedQueueRecords)
        let reopened = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults)
        XCTAssertEqual(reopened.queueSessionRecordOrder, [failed, last])
        XCTAssertNil(reopened.queuePausedRecordID)
        XCTAssertEqual(reopened.queuePresentation.rows.first?.safetyState, .failed)
    }

    func testOldInterruptedCardNeedsNoRemovalAndKeepsHistoryEvidence() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let interruptedID: UUID
        do {
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            interruptedID = try journal.enqueue(
                sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
            )
            try journal.markRunning(id: interruptedID)
        }

        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )
        XCTAssertNil(coordinator.queuePausedRecordID)
        XCTAssertTrue(coordinator.queuePresentation.rows.isEmpty)
        XCTAssertNotNil(journal.records.first(where: { $0.id == interruptedID }))
        XCTAssertEqual(journal.records.first(where: { $0.id == interruptedID })?.state, .interrupted)
    }

    /// Plant: make `hasUnresolvedQueueRecords` scan every terminal session
    /// record instead of the visible paused record; removing this card then
    /// leaves Setup disabled with no pause banner.
    func testRemovingPausedCardCannotLeaveHiddenRecordBlockingStart() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let other = f.root.appendingPathComponent("other")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let first = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        let second = try journal.enqueue(
            sourceURL: other, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.fail(id: first, summary: "First failed")
        try journal.fail(id: second, summary: "Second failed")
        try journal.saveQueueSession(PersistedQueueSession(
            recordIDs: [first, second], skippedRecordIDs: [], pausedRecordID: first, ended: false
        ))
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )

        try coordinator.removePausedCardFromQueue(first)

        XCTAssertNil(coordinator.queuePausedRecordID)
        XCTAssertFalse(coordinator.hasUnresolvedQueueRecords)
        XCTAssertNotNil(journal.records.first(where: { $0.id == first }))
        XCTAssertNotNil(journal.records.first(where: { $0.id == second }))
    }

    func testCleanRelaunchRestoresEndedFailureRowAndSkipGate() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let missing = f.root.appendingPathComponent("removed-card")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let failedID: UUID
        weak var previousJournal: LocalTransferJournal?
        do {
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            previousJournal = journal
            failedID = try journal.enqueue(
                sourceURL: missing, destinationURLs: [f.destination], verificationMode: .standard,
                cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
            )
            try FileManager.default.removeItem(at: missing)
            let coordinator = SharedAppCoordinator(
                platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
                transferJournal: journal,
                defaults: f.defaults
            )
            coordinator.startQueue()
            let paused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == failedID }
            XCTAssertTrue(paused)
            XCTAssertNotNil(journal.records.first(where: { $0.id == failedID })?.endedAt)
        }

        // The pause is visible before the queue task necessarily returns.
        // Model a clean exit by letting the previous journal release its lock.
        let exited = await waitUntil(timeout: .seconds(10)) { previousJournal == nil }
        XCTAssertTrue(exited, "The previous queue still owns the journal")
        let relaunchedJournal = await reopenJournal(at: f.journalURL)
        XCTAssertNil(relaunchedJournal.persistenceError)
        let relaunched = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: relaunchedJournal,
            defaults: f.defaults
        )
        XCTAssertEqual(relaunched.queuePausedRecordID, failedID)
        XCTAssertTrue(relaunched.hasUnresolvedQueueRecords)
        XCTAssertFalse(relaunched.queueRunCommandEnabled)
        XCTAssertEqual(relaunched.queuePresentation.rows.map(\.id), [failedID])

        // Opening the problem counts as dealing with it: the card stays in
        // the list as failed, but it no longer holds Start.
        relaunched.markQueueTransferReviewed(failedID)
        XCTAssertFalse(relaunched.hasUnresolvedQueueRecords)
        XCTAssertEqual(relaunched.queuePausedRecordID, failedID)
        XCTAssertFalse(relaunched.queueIsRunning, "review must not start anything by itself")

        relaunched.skipPausedCardAndContinue(failedID)
        XCTAssertNil(relaunched.queuePausedRecordID)
        XCTAssertFalse(relaunched.hasUnresolvedQueueRecords)
        XCTAssertTrue(relaunched.queueSessionEnded)
    }

    func testFinishedCardVolumeIdentityRemainsSeenAfterCleanRelaunch() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let finishedID: UUID
        let sourceVolumeID: String
        do {
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            let coordinator = SharedAppCoordinator(
                platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
                transferJournal: journal,
                defaults: f.defaults
            )
            finishedID = try coordinator.enqueue(source: f.source, destinations: [f.destination])
            sourceVolumeID = try XCTUnwrap(journal.records.first(where: { $0.id == finishedID })?.source.volumeID)
            try journal.markRunning(id: finishedID)
            try journal.finish(
                id: finishedID,
                results: [ResultRow(path: "clip.mov", status: "✅ Verified", size: 4, checksum: "abc", destination: "backup")],
                summary: "Verified", hadIssues: false
            )
        }

        let relaunchedJournal = LocalTransferJournal(fileURL: f.journalURL)
        let relaunched = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: relaunchedJournal,
            defaults: f.defaults
        )
        let volume = ConnectedDrivesPresentation.Volume(
            name: "Same card", url: f.source, totalBytes: 64, freeBytes: 32,
            isRemovable: true, isInternal: false, volumeID: sourceVolumeID, cameraName: "Camera"
        )
        let rows = ConnectedDrivesPresentation.make(volumes: [volume], sourceURL: nil, destinationURLs: [])
        XCTAssertEqual(relaunched.queuePresentation.rows.map(\.id), [finishedID])
        XCTAssertTrue(relaunched.autoQueueSeenVolumeIDs.contains(sourceVolumeID))
        XCTAssertTrue(AutoQueuePolicy.candidates(
            eligibleRows: rows,
            seenVolumeIDs: relaunched.autoQueueSeenVolumeIDs,
            activeDestinationVolumeIDs: []
        ).isEmpty)
    }

    func testReplacementAfterPreflightNeverReachesTheCopyExecutor() async throws {
        for replaceSource in [true, false] {
            let f = try QueueFixture()
            defer { f.cleanup() }
            let selected = replaceSource ? f.source : f.destination
            let journal = LocalTransferJournal(fileURL: f.journalURL) { _ in
                try FileManager.default.moveItem(at: selected, to: f.root.appendingPathComponent("original-moved"))
                try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: true)
                try Data("replacement".utf8).write(to: selected.appendingPathComponent("different.mov"))
            }
            let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
                verificationMode: .standard, cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
            let operations = QueueRecordingOperations()
            let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
                transferJournal: journal, defaults: f.defaults)
            coordinator.startQueue()
            let paused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == id }
            XCTAssertTrue(paused)
            let starts = await operations.starts
            XCTAssertTrue(starts.isEmpty)
            XCTAssertEqual(journal.records.first?.state, .failed)
            XCTAssertNil(journal.records.first?.startedAt)
            XCTAssertTrue(journal.records.first?.results.isEmpty == true)
            // A replaced card stays unexplained.
            XCTAssertEqual(journal.records.first?.failureReason,
                           replaceSource ? nil : ResultFailureReason.destinationUnavailable.rawValue)
        }
    }

    /// Plant: in `executeOperation`, save a failed start without its reason.
    func testRetryAfterABackupWasMissingAtTheStartCanBeSafe() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let away = f.root.appendingPathComponent("unplugged")
        var unplugs = true
        let journal = LocalTransferJournal(fileURL: f.journalURL) { _ in
            // Another folder sits at the path, as after a wrong drive mounted.
            guard unplugs else { return }
            unplugs = false
            try FileManager.default.moveItem(at: f.destination, to: away)
            try FileManager.default.createDirectory(at: f.destination, withIntermediateDirectories: true)
        }
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults)
        let first = try coordinator.enqueue(source: f.source, destinations: [f.destination], verificationMode: .standard,
                                            generateASCMHL: false, reportSettings: ReportPrefs(makeReport: false))
        coordinator.startQueue()
        let paused = await waitUntil(timeout: .seconds(15)) {
            coordinator.queuePausedRecordID == first && !coordinator.isOperationInProgress && !coordinator.queueIsRunning
        }
        XCTAssertTrue(paused)
        XCTAssertEqual(journal.records.first?.failureReason, ResultFailureReason.destinationUnavailable.rawValue)

        try FileManager.default.removeItem(at: f.destination)
        try FileManager.default.moveItem(at: away, to: f.destination)
        coordinator.retryTransfer(first)
        let finished = await waitUntil(timeout: .seconds(25)) {
            journal.records.contains { $0.retryOf == first && $0.state == .completed } && !coordinator.isOperationInProgress
        }
        XCTAssertTrue(finished, coordinator.queueMessage ?? "")
        let retry = try XCTUnwrap(journal.records.first { $0.retryOf == first })
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: retry, in: journal.records), .safeToErase)
    }

    func testMarkRunningFailureIsJournaledAsSkippableFailureBeforePause() async throws {
        struct InjectedStartError: LocalizedError {
            var errorDescription: String? { "Injected markRunning failure" }
        }
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL) { _ in throw InjectedStartError() }
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )

        coordinator.startQueue()
        let paused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == id }
        XCTAssertTrue(paused)
        let failed = try XCTUnwrap(journal.records.first(where: { $0.id == id }))
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNotNil(failed.endedAt)
        XCTAssertEqual(failed.summary, "Injected markRunning failure")
        XCTAssertTrue(coordinator.hasUnresolvedQueueRecords)
        coordinator.skipPausedCardAndContinue(id)
        XCTAssertTrue(coordinator.queueSessionEnded)
    }

    func testSkippingFinalPausedCardUsesNormalQueueEndTransition() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let first = f.root.appendingPathComponent("A001")
        let second = f.root.appendingPathComponent("A002")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let firstID = try journal.enqueue(
            sourceURL: first, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        let secondID = try journal.enqueue(
            sourceURL: second, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try FileManager.default.removeItem(at: first)
        try FileManager.default.removeItem(at: second)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )

        coordinator.startQueue()
        let firstPaused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == firstID }
        XCTAssertTrue(firstPaused)
        coordinator.skipPausedCardAndContinue(firstID)
        let secondPaused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == secondID }
        XCTAssertTrue(secondPaused)
        coordinator.skipPausedCardAndContinue(secondID)

        XCTAssertTrue(coordinator.queueSessionEnded)
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertEqual(coordinator.queuePresentation.summaryTitle, "2 didn't copy")
        XCTAssertTrue(coordinator.queuePresentation.showsQueueSummary)
        let persisted = try XCTUnwrap(journal.loadQueueSession())
        XCTAssertTrue(persisted.ended)
        XCTAssertEqual(persisted.skippedRecordIDs, [firstID, secondID])
    }

    func testEndedSessionKeepsFinishedRowsUntilTheyAreClearedOrANewTransferResetsThem() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let missing = f.root.appendingPathComponent("old-card")
        try FileManager.default.createDirectory(at: missing, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let oldID = try journal.enqueue(
            sourceURL: missing, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try FileManager.default.removeItem(at: missing)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.startQueue()
        let paused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == oldID }
        XCTAssertTrue(paused)
        coordinator.skipPausedCardAndContinue(oldID)
        XCTAssertTrue(coordinator.queueSessionEnded)

        let newID = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        XCTAssertEqual(coordinator.queueSessionRecordIDs, [oldID, newID])
        XCTAssertFalse(coordinator.queueSessionEnded)
        XCTAssertEqual(Set(try XCTUnwrap(journal.loadQueueSession()).recordIDs), [oldID, newID])

        // A card still waiting keeps the session: New Transfer must not
        // strand it without a Resume Queue action.
        coordinator.startNewTransfer()
        XCTAssertEqual(coordinator.queueSessionRecordIDs, [oldID, newID])
        XCTAssertTrue(coordinator.queueRunCommandEnabled)

        // Once nothing is waiting or unresolved, New Transfer starts fresh.
        try coordinator.removeQueuedTransfer(newID)
        coordinator.startNewTransfer()
        XCTAssertTrue(coordinator.queueSessionRecordIDs.isEmpty)
        XCTAssertNil(journal.loadQueueSession())
    }

    func testUnsafeOutputFailsBeforeReservationAndPausesTheQueue() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let nested = f.source.appendingPathComponent("nested-backup")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [nested], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: service), transferJournal: journal, defaults: f.defaults
        )
        coordinator.startQueue()
        let paused = await waitUntil { @MainActor in coordinator.queuePausedRecordID == id }
        XCTAssertTrue(paused)
        let refused = try XCTUnwrap(journal.records.first(where: { $0.id == id }))
        XCTAssertEqual(refused.state, .failed)
        XCTAssertNil(refused.startedAt)
        XCTAssertNil(refused.outputReservation)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: nested.path), [])
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertNotNil(coordinator.queueMessage)
        XCTAssertEqual(coordinator.queuePresentation.pausedCardID, id)
        let starts = await service.starts
        XCTAssertTrue(starts.isEmpty)
    }

    /// Models a relaunch. Quitting releases the history lock at once, but in
    /// one process a finishing drive job can hold the old journal a moment longer.
    private func reopenJournal(at url: URL) async -> LocalTransferJournal {
        let deadline = ContinuousClock.now + .seconds(10)
        while true {
            let journal = LocalTransferJournal(fileURL: url)
            if journal.persistenceError == nil || ContinuousClock.now > deadline { return journal }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    func testPreparedRecoveryAfterRelaunchRechecksTheIntactBackupAndWritesTheMissingOne() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let second = f.root.appendingPathComponent("Backup B")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: false)
        let destinations = [f.destination, second]
        let bytes = try Data(contentsOf: f.source.appendingPathComponent("clip.mov"))
        let clips = destinations.map {
            $0.appendingPathComponent(f.source.lastPathComponent).appendingPathComponent("clip.mov")
        }
        let original: UUID
        do {
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            original = try journal.enqueue(sourceURL: f.source, destinationURLs: destinations,
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false),
                generateASCMHL: false)
            _ = try await journal.reserveAndStart(id: original, independentDestinationCount: 1, source: f.source,
                destinations: destinations, sessionIDs: [], operationID: UUID(), projectRetryID: nil,
                using: DriveAccessWorker(), jobKey: "two-backup-relaunch")
            try bytes.write(to: clips[0], options: .withoutOverwriting)
            try journal.interrupt(id: original, summary: "Interrupted before the second copy")
        }
        let initial = try FileManager.default.attributesOfItem(atPath: clips[0].path)
        let journal = await reopenJournal(at: f.journalURL)
        XCTAssertNil(journal.persistenceError)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared
            )), transferJournal: journal, defaults: f.defaults)
        let stale = try await coordinator.reauthorizationStatusPrepared(id: original)
        let prior = try XCTUnwrap(journal.records.first { $0.id == original })
        XCTAssertEqual(TransferLibraryPresentation.reconnectAction(prior, stale: stale,
            checkedRevision: prior.revision ?? 0, history: journal.records), .retry)
        let retry = await coordinator.retryTransferPrepared(original)
        let id = try XCTUnwrap(retry)
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.isOperationInProgress && !coordinator.queueIsRunning &&
                journal.records.contains { $0.id == id && $0.state != .queued && $0.state != .running }
        }
        XCTAssertTrue(finished)
        let saved = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.first { $0.id == original }?.state, .interrupted)
        let record = try XCTUnwrap(saved.first { $0.id == id })
        XCTAssertEqual(record.retryOf, original)
        XCTAssertEqual(record.results.count, 2)
        XCTAssertTrue(record.results.allSatisfy(\.hasVerifiedCopyEvidence))
        XCTAssertEqual(TransferRecoverySummary.make(record).map(\.reused), [1, 0])
        XCTAssertEqual(TransferRecoverySummary.make(record).map(\.copied), [0, 1])
        let after = try FileManager.default.attributesOfItem(atPath: clips[0].path)
        XCTAssertEqual(try XCTUnwrap(initial[.systemFileNumber] as? NSNumber), after[.systemFileNumber] as? NSNumber)
        XCTAssertEqual(try XCTUnwrap(initial[.modificationDate] as? Date), after[.modificationDate] as? Date)
        for clip in clips { XCTAssertEqual(try Data(contentsOf: clip), bytes) }
    }

    func testPreparedRetryRechecksOriginalRevisionAndActiveAttempts() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(), generateASCMHL: false)
        try journal.fail(id: id, summary: "Backup disconnected")
        let revision = journal.records.first?.revision ?? 0
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared
            )),
            transferJournal: journal, defaults: f.defaults
        )
        let stale = await coordinator.retryTransferPrepared(id, reviewedRevision: revision &+ 1)
        XCTAssertNil(stale)
        XCTAssertTrue(coordinator.queueMessage?.contains("changed") == true)
        let retry = try journal.requeue(id: id)
        let duplicate = await coordinator.retryTransferPrepared(id, reviewedRevision: revision)
        XCTAssertNil(duplicate)
        XCTAssertTrue(coordinator.queueMessage?.contains("already") == true)
        XCTAssertEqual(journal.records.map(\.id), [retry, id])
        XCTAssertFalse(coordinator.queueIsRunning)
    }

    func testPreparedRetryOfMissingBackupReturnsNoAttemptAndKeepsTheError() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(), generateASCMHL: false)
        try journal.fail(id: id, summary: "Backup disconnected")
        try FileManager.default.removeItem(at: f.destination)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared
            )),
            transferJournal: journal, defaults: f.defaults
        )
        let attempt = await coordinator.retryTransferPrepared(id)
        XCTAssertNil(attempt)
        XCTAssertFalse(coordinator.queueMessage?.isEmpty ?? true)
        XCTAssertEqual(journal.records.map(\.id), [id])
        XCTAssertFalse(coordinator.queueIsRunning)
    }

    /// An unexplained first failure is unknown territory: the retry's own
    /// backup verifies, but nothing may call the card safe to erase.
    func testRetryAfterUnexplainedFailureNeverCallsTheCardSafe() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = false
        let originalID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false
        )
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared
            )),
            transferJournal: journal,
            defaults: f.defaults
        )
        try journal.fail(id: originalID, summary: "Try again")
        coordinator.retryTransfer(originalID)
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
                && journal.records.contains(where: { $0.id != originalID && $0.state == .completed })
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(coordinator.queuePresentation.tally.safeToErase, 0)
        XCTAssertEqual(coordinator.queuePresentation.tally.needsAttention, 1)
    }

    /// The queued card could not be enumerated at all. That is a source
    /// read failure the record keeps, so a later verified retry still warns.
    func testRetryAfterFailedSourceScanKeepsTheCardUnsafe() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = false
        let originalID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false
        )
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared
            )),
            transferJournal: journal,
            defaults: f.defaults
        )
        // The card itself is connected and opens, but a folder on it cannot
        // be read: enumeration fails after admission, which is a card read
        // failure, not "not connected".
        let locked = f.source.appendingPathComponent("LOCKED")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        coordinator.startQueue()
        let failed = await waitUntil(timeout: .seconds(15)) { @MainActor in
            journal.records.first(where: { $0.id == originalID })?.state == .failed
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path)
        try FileManager.default.removeItem(at: locked)
        XCTAssertTrue(failed)
        XCTAssertEqual(journal.records.first(where: { $0.id == originalID })?.failureReason,
                       ResultFailureReason.sourceReadFailed.rawValue)
        coordinator.retryTransfer(originalID)
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
                && journal.records.contains(where: { $0.id != originalID && $0.state == .completed })
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(coordinator.queuePresentation.tally.safeToErase, 0)
        XCTAssertEqual(coordinator.queuePresentation.tally.needsAttention, 1)
    }

    /// The automatic report is durable evidence written during the run.
    /// After a card fault, a verified retry's JSON must not say safe to erase.
    func testLiveReportWrittenDuringRetryCarriesTheLineageDowngrade() async throws {
        try await checkReportAfterAReadFault(retries: true)
    }

    /// Plant: in `executeOperation`, do not assess the lineage again with the
    /// run's results, or drop `priorSourceFault` when the report is settled.
    func testLiveReportAfterAddingAFaultedCardAgainIsNotSafe() async throws {
        try await checkReportAfterAReadFault(retries: false)
    }

    private func checkReportAfterAReadFault(retries: Bool) async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = true
        let originalID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false
        )
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared
            )),
            transferJournal: journal,
            defaults: f.defaults
        )
        try journal.fail(id: originalID, summary: "The card could not be read", reason: .sourceReadFailed)
        if retries {
            coordinator.retryTransfer(originalID)
        } else {
            // As the app adds it: the card joins the session, so the queue runs it.
            _ = try coordinator.enqueue(
                source: f.source, destinations: [f.destination], verificationMode: .standard,
                generateASCMHL: false, reportSettings: reports)
            coordinator.startQueue()
        }
        let finished = await waitUntil(timeout: .seconds(20)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
                && journal.records.contains(where: { $0.id != originalID && $0.state != .queued && $0.state != .running })
        }
        XCTAssertTrue(finished)
        let enumerator = FileManager.default.enumerator(at: f.destination, includingPropertiesForKeys: nil)
        var jsonReports: [URL] = []
        while let url = enumerator?.nextObject() as? URL {
            if url.pathExtension == "json" { jsonReports.append(url) }
        }
        XCTAssertFalse(jsonReports.isEmpty, "no JSON report was written under the destination")
        for url in jsonReports {
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
            XCTAssertNotEqual(payload["safeToErase"] as? Bool, true, "\(url.lastPathComponent) claims safe to erase")
        }
        XCTAssertEqual(coordinator.queuePresentation.tally.safeToErase, 0)
    }

    func testRetryReplacesVisibleCardAndSingleSuccessUsesNormalFinish() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        var reports = ReportPrefs()
        reports.makeReport = false
        let originalID = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: reports, generateASCMHL: false
        )
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared
            )),
            transferJournal: journal,
            defaults: f.defaults
        )
        // The first attempt never read the card: a classified, non-source
        // failure. The verified retry may then call the card safe.
        try journal.fail(id: originalID, summary: "Card not connected", reason: .sourceNotConnected)
        coordinator.retryTransfer(originalID)
        let finished = await waitUntil(timeout: .seconds(15)) { @MainActor in
            !coordinator.queueIsRunning && !coordinator.isOperationInProgress
                && journal.records.contains(where: { $0.id != originalID && $0.state == .completed })
        }
        XCTAssertTrue(finished)
        XCTAssertEqual(journal.records.count, 2, "History keeps both attempts")
        XCTAssertEqual(coordinator.queuePresentation.rows.count, 1, "The session keeps one logical card")
        XCTAssertEqual(coordinator.queuePresentation.tally.safeToErase, 1)
        XCTAssertNil(coordinator.queuePresentation.summaryTitle)
        XCTAssertFalse(coordinator.queuePresentation.showsQueueSummary)
        XCTAssertEqual(coordinator.queuePresentation.copySummary.split(separator: "\n").count, 2)
    }

    func testReplayRestoresVerificationAndMHLSettingsWithoutPersistingSnapshot() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        f.defaults.set(VerificationMode.quick.rawValue, forKey: "lastVerificationMode")
        f.defaults.set(true, forKey: "BitMatchGenerateASCMHL")
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        _ = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: false)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()), transferJournal: journal, defaults: f.defaults
        )
        XCTAssertEqual(coordinator.verificationMode, .quick)
        XCTAssertTrue(coordinator.generateASCMHL)
        coordinator.verificationMode = .quick
        coordinator.generateASCMHL = true
        coordinator.startQueue()
        let stopped = await waitUntil { @MainActor in !coordinator.queueIsRunning && !coordinator.isOperationInProgress }
        XCTAssertTrue(stopped)
        XCTAssertEqual(coordinator.verificationMode, .quick)
        XCTAssertTrue(coordinator.generateASCMHL)
        XCTAssertEqual(f.defaults.string(forKey: "lastVerificationMode"), VerificationMode.quick.rawValue)
        XCTAssertEqual(f.defaults.bool(forKey: "BitMatchGenerateASCMHL"), true)
    }

    /// Plant: delete the review snapshot/restore block in
    /// `reviewQueuedTransfer` and `startNewTransfer`; the reviewed Quick
    /// record becomes the user's next mode and backups.
    func testReviewRestoresUsersModeAndBackupsWithoutSavingRecordSnapshot() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let reviewBackup = f.root.appendingPathComponent("review-backup")
        let userBackup = f.root.appendingPathComponent("user-backup")
        try FileManager.default.createDirectory(at: reviewBackup, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: userBackup, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [reviewBackup], verificationMode: .quick,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: false
        )
        try journal.markRunning(id: id)
        try journal.finish(
            id: id,
            results: [ResultRow(path: "clip.mov", status: ResultOutcome.copiedUnverified.statusText,
                                size: 3, checksum: nil, destination: "review-backup")],
            summary: "Copied", hadIssues: false
        )
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )
        let model = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false)
        // The model owns the observers that persist setup changes throughout this test.
        defer { withExtendedLifetime(model) {} }
        coordinator.verificationMode = .paranoid
        coordinator.destinationURLs = [userBackup]
        XCTAssertEqual(f.defaults.stringArray(forKey: "lastUsedDestinations"), [userBackup.path])

        coordinator.reviewQueuedTransfer(id)
        XCTAssertEqual(f.defaults.stringArray(forKey: "lastUsedDestinations"), [userBackup.path])
        XCTAssertEqual(f.defaults.string(forKey: "lastVerificationMode"), VerificationMode.paranoid.rawValue)
        coordinator.startNewTransfer()

        XCTAssertEqual(coordinator.verificationMode, .paranoid)
        XCTAssertEqual(coordinator.destinationURLs, [userBackup])
        XCTAssertEqual(f.defaults.stringArray(forKey: "lastUsedDestinations"), [userBackup.path])
        XCTAssertEqual(f.defaults.string(forKey: "lastVerificationMode"), VerificationMode.paranoid.rawValue)
    }

    func testReadableReplacementAtSamePathIsNeitherCountedNorEjected() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()), transferJournal: journal, defaults: f.defaults
        )
        try journal.markRunning(id: id)
        try journal.finish(
            id: id,
            results: [ResultRow(path: "clip.mov", status: "✅ Verified", size: 4, checksum: "abc", destination: "backup")],
            summary: "Verified", hadIssues: false
        )
        try FileManager.default.removeItem(at: f.source)
        try FileManager.default.createDirectory(at: f.source, withIntermediateDirectories: true)
        XCTAssertTrue(FileManager.default.isReadableFile(atPath: f.source.path))
        XCTAssertTrue(coordinator.queuePresentation.ejectableCardIDs.isEmpty)
        let recorder = EjectRecorder()
        let error = await coordinator.ejectQueueSource(id) { url in await recorder.record(url) }
        XCTAssertNotNil(error)
        let callCount = await recorder.callCount
        XCTAssertEqual(callCount, 0)
    }

    func testMoveQueuedTransferReordersJournalAndSessionAndRejectsNonWaitingRows() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let second = f.root.appendingPathComponent("A002")
        let third = f.root.appendingPathComponent("A003")
        for source in [second, third] {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data(source.lastPathComponent.utf8).write(to: source.appendingPathComponent("clip.mov"))
        }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )
        let firstID = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        let secondID = try coordinator.enqueue(source: second, destinations: [f.destination])
        let thirdID = try coordinator.enqueue(source: third, destinations: [f.destination])

        try coordinator.moveQueuedTransfer(id: thirdID, to: 0)

        XCTAssertEqual(coordinator.queuePresentation.rows.map(\.id), [thirdID, firstID, secondID])
        XCTAssertEqual(try XCTUnwrap(journal.loadQueueSession()).recordIDs, [thirdID, firstID, secondID])
        XCTAssertEqual(
            journal.records.reversed().filter { $0.state == .queued }.map(\.id),
            [thirdID, firstID, secondID]
        )

        try journal.markRunning(id: firstID)
        XCTAssertThrowsError(try coordinator.moveQueuedTransfer(id: firstID, to: 0))
        try journal.finish(
            id: firstID,
            results: [ResultRow(
                path: "clip.mov", status: ResultOutcome.verified.statusText,
                size: 4, checksum: "abc", destination: "backup"
            )],
            summary: "Verified", hadIssues: false
        )
        XCTAssertThrowsError(try coordinator.moveQueuedTransfer(id: firstID, to: 0))
    }

    func testBatchReorderRejectsMissingCardsAndRestoresRunOrderWhenSessionWriteFails() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let app = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults
        )
        let ids = try ["A", "B", "C"].map { name in
            let source = f.root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: source.appendingPathComponent("clip.mov"))
            return try app.enqueue(source: source, destinations: [f.destination])
        }
        XCTAssertThrowsError(try app.reorderWaitingTransfers(Array(ids.dropLast())))
        XCTAssertThrowsError(try app.reorderWaitingTransfers([ids[1], ids[1], ids[0]]))
        XCTAssertEqual(app.queueSessionRecordOrder, ids)

        let wanted = [ids[2], ids[1], ids[0]]
        try app.reorderWaitingTransfers(wanted)
        XCTAssertEqual(app.queueSessionRecordOrder, wanted)
        XCTAssertEqual(journal.loadQueueSession()?.recordIDs, wanted)
        XCTAssertEqual(journal.records.reversed().map(\.id), wanted)

        // Only the disposable session path is unwritable. The journal can
        // still commit the requested reorder and must be rolled back.
        let manager = FileManager.default
        let session = journal.queueSessionFileURL
        let saved = f.root.appendingPathComponent("saved-session.json")
        try manager.moveItem(at: session, to: saved)
        try manager.createDirectory(at: session, withIntermediateDirectories: false)
        XCTAssertThrowsError(try app.reorderWaitingTransfers(ids)) {
            XCTAssertTrue($0.localizedDescription.contains("Could not save the new order"))
        }
        XCTAssertEqual(app.queueSessionRecordOrder, wanted)
        XCTAssertEqual(journal.records.reversed().map(\.id), wanted)
        XCTAssertNil(app.queueMessage, "A failed reorder is not why the queue stopped")
    }

    /// Plant: remove the ejectability guard from queuePresentation.
    func testInternalSourceDoesNotOfferOrAttemptBulkEjection() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal, defaults: f.defaults)
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        try journal.markRunning(id: id)
        try journal.finish(id: id, results: [ResultRow(
            path: "clip.mov", status: ResultOutcome.verified.statusText,
            size: 4, checksum: "abc", destination: "backup",
            destinationPath: f.destination.appendingPathComponent("clip.mov").path
        )], summary: "Verified", hadIssues: false)
        XCTAssertFalse(CardEjectService.isEjectable(f.source))
        XCTAssertTrue(coordinator.queuePresentation.ejectableCardIDs.isEmpty)
        XCTAssertNotEqual(coordinator.queuePresentation.rows.first?.action, .eject)
        let recorder = EjectRecorder()
        let error = await coordinator.ejectAllSafeQueueSources { await recorder.record($0) }
        XCTAssertNil(error)
        let attempted = await recorder.urls
        XCTAssertTrue(attempted.isEmpty)
    }

    func testEjectAllSafeCardsSkipsUnsafeRowsContinuesAndReportsFailures() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let second = f.root.appendingPathComponent("A002")
        let unsafe = f.root.appendingPathComponent("A003")
        for source in [second, unsafe] {
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try Data(source.lastPathComponent.utf8).write(to: source.appendingPathComponent("clip.mov"))
        }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults,
            // Simulate removable cards; the fixture folders themselves are internal.
            sourceEjectability: { _ in true }
        )
        let firstID = try coordinator.enqueue(source: f.source, destinations: [f.destination])
        let secondID = try coordinator.enqueue(source: second, destinations: [f.destination])
        let unsafeID = try coordinator.enqueue(source: unsafe, destinations: [f.destination])
        for id in [firstID, secondID, unsafeID] {
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1])
            let isSafe = id != unsafeID
            try journal.finish(
                id: id,
                results: [ResultRow(
                    path: "clip.mov",
                    status: isSafe ? ResultOutcome.verified.statusText : ResultOutcome.failed.statusText,
                    size: 4, checksum: isSafe ? "abc" : nil, destination: "backup",
                    destinationPath: f.destination.appendingPathComponent("clip.mov").path
                )],
                summary: isSafe ? "Verified" : "Mismatch", hadIssues: !isSafe, liveCheck: LiveCardCheck { _, _ in true }
            )
        }
        let availabilitySettled = await waitUntil {
            Set([firstID, secondID]).isSubset(of: Set(coordinator.queuePresentation.ejectableCardIDs))
        }
        XCTAssertTrue(availabilitySettled, "Only confirmed original sources offer Eject")
        let recorder = EjectRecorder()

        let error = await coordinator.ejectAllSafeQueueSources { url in
            _ = await recorder.record(url)
            return url.resolvingSymlinksInPath() == second.resolvingSymlinksInPath() ? "Drive is busy" : nil
        }

        let presentationSettled = await waitUntil {
            coordinator.queuePresentation.rows.first { $0.id == firstID }?.action == .ejected
                && coordinator.queuePresentation.rows.first { $0.id == secondID }?.action == .eject
        }
        XCTAssertTrue(presentationSettled)
        let recordedURLs = await recorder.urls
        let attempted = recordedURLs.map { $0.resolvingSymlinksInPath() }
        XCTAssertEqual(attempted, [f.source.resolvingSymlinksInPath(), second.resolvingSymlinksInPath()])
        XCTAssertFalse(attempted.contains(unsafe.resolvingSymlinksInPath()))
        XCTAssertTrue(error?.contains("A002: Drive is busy") == true)
        XCTAssertFalse(error?.contains("A003") == true)
        XCTAssertEqual(coordinator.queuePresentation.rows.first { $0.id == firstID }?.action, .ejected)
        XCTAssertEqual(coordinator.queuePresentation.rows.first { $0.id == secondID }?.action, .eject)
        XCTAssertEqual(coordinator.queuePresentation.rows.first { $0.id == unsafeID }?.action, .review)
    }

    func testQuitStopsOnlyTheReviewedBackupCheckAndWaitsForCleanup() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: LocalTransferJournal(fileURL: f.journalURL), defaults: f.defaults)
        XCTAssertTrue(coordinator.beginBackupInspection())
        let old = try XCTUnwrap(coordinator.activeCheckID)
        coordinator.endBackupInspection()
        XCTAssertTrue(coordinator.beginBackupInspection())
        let current = try XCTUnwrap(coordinator.activeCheckID)
        let check = Task { @MainActor in
            defer { coordinator.endBackupInspection() }
            do { try await Task.sleep(for: .seconds(10)) } catch {}
        }
        coordinator.trackBackupInspection(check)
        try await coordinator.stopCheckForQuit(old)
        XCTAssertFalse(check.isCancelled)
        XCTAssertTrue(coordinator.inspectingBackup)
        try await coordinator.stopCheckForQuit(current)
        XCTAssertTrue(check.isCancelled)
        XCTAssertNil(coordinator.activeCheckID)
        XCTAssertFalse(coordinator.inspectingBackup)
    }

    func testBusyWorkerBeforeQueueAdmissionLeavesTheCardQueuedAndRetriesOnceFree() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        let worker = DriveAccessWorker(maxConcurrent: 1, maxQueued: 0, useBlockingThreads: true)
        let gate = DriveWorkerGate()
        let blocker = Task { try await worker.perform(mountKey: "other", jobKey: "block") { gate.wait() } }
        defer { gate.release(); blocker.cancel() }
        let blocked = await waitUntil { gate.didEnter }
        XCTAssertTrue(blocked)
        let service = QueueRecordingOperations()
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: service),
            transferJournal: journal, defaults: f.defaults, driveAccessWorker: worker)
        coordinator.startQueue()
        let waiting = await waitUntil { @MainActor in coordinator.queueMessage == "Waiting for drive checks…" }
        XCTAssertTrue(waiting)
        XCTAssertEqual(journal.storedRecord(id: id)?.state, .queued)
        gate.release()
        let done = await waitUntil { @MainActor in !coordinator.queueIsRunning && !coordinator.isOperationInProgress }
        XCTAssertTrue(done)
        let starts = await service.starts
        XCTAssertEqual(starts.count, 1)
        XCTAssertEqual(journal.records.count, 1)
    }

    func testBusyWorkerCannotTurnVerificationIntoACardChange() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init(makeReport: false))
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        let check = LiveCardCheck { _, _ in true }
        let running = try XCTUnwrap(journal.storedRecord(id: id))
        let worker = DriveAccessWorker(maxConcurrent: 1, maxQueued: 0, useBlockingThreads: true)
        let gate = DriveWorkerGate()
        let blocker = Task { try await worker.perform(mountKey: "other", jobKey: "block") { gate.wait() } }
        defer { gate.release(); blocker.cancel() }
        let blocked = await waitUntil { gate.didEnter }
        XCTAssertTrue(blocked)
        let settlement = Task { try await check.validate(running, using: worker, jobKey: "settle") }
        let cancelled = Task { try await check.validate(running, using: worker, jobKey: "cancelled") }
        try journal.finish(id: id, results: [ResultRow(path: "clip.mov", status: ResultOutcome.verified.statusText,
            size: 4, checksum: "abc", destination: "backup", destinationPath: f.destination.appendingPathComponent("clip.mov").path)],
            summary: "Verified", hadIssues: false, liveCheck: check)
        journal.refreshLiveChecks(using: worker)
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertFalse(journal.hasLiveCheck(id))
        XCTAssertTrue(journal.canRecheck(id))
        cancelled.cancel()
        do { _ = try await cancelled.value; XCTFail("The cancelled check must not succeed") }
        catch is CancellationError {}
        gate.release()
        try await blocker.value
        let finding = try await settlement.value
        XCTAssertEqual(finding, .unchanged)
        let restored = await waitUntil { journal.hasLiveCheck(id) }
        XCTAssertTrue(restored)
        journal.liveChecks[id] = LiveCardCheck { _, _ in false }
        let changed = await journal.recheck(id, using: worker)
        XCTAssertFalse(changed)
        XCTAssertFalse(journal.canRecheck(id))
    }

    /// Plant: in `ejectOutcomeSource`, eject `sourceURL` directly instead of
    /// resolving the outcome record with `prepareSourceForEjection`; this
    /// records the newly selected folder instead of the finished card.
    func testOutcomeEjectUsesFinishedJournalSourceNotLiveSelection() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let other = f.root.appendingPathComponent("next-card")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs()
        )
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        try journal.finish(
            id: id,
            results: [ResultRow(path: "clip.mov", status: ResultOutcome.verified.statusText,
                                size: 4, checksum: "abc", destination: "backup",
                                destinationPath: f.destination.appendingPathComponent("clip.mov").path)],
            summary: "Verified", hadIssues: false, liveCheck: LiveCardCheck { _, _ in true }
        )
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )
        coordinator.reviewQueuedTransfer(id)
        coordinator.sourceURL = other
        let ready = await waitUntil { coordinator.hasLiveCardCheck(id) }
        XCTAssertTrue(ready)
        let recorder = EjectRecorder()

        let error = await coordinator.ejectOutcomeSource { url in await recorder.record(url) }
        XCTAssertNil(error)
        let ejected = await recorder.urls
        XCTAssertEqual(ejected.map { $0.resolvingSymlinksInPath() }, [f.source.resolvingSymlinksInPath()])
    }

    func testReviewQueuedTransferRejectsWaitingStateBeforeMutation() throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                                     cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs())
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()), transferJournal: journal, defaults: f.defaults
        )
        coordinator.reviewQueuedTransfer(id)
        XCTAssertTrue(coordinator.reviewedQueueAttentionIDs.isEmpty)
        XCTAssertNil(coordinator.reviewedQueueRecordID)
        XCTAssertNil(coordinator.sourceURL)
        XCTAssertEqual(coordinator.operationState, .notStarted)
    }

    /// Plant: delete `standaloneAttentionRecordIDsSinceLaunch.remove(id)`
    /// from `dismissAttention`; the Dock "!" survives dismissal.
    func testStandaloneAttentionAddsAndDismissesDockBadgeCount() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()), transferJournal: journal, defaults: f.defaults
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        await coordinator.startOperation()
        XCTAssertEqual(coordinator.standaloneAttentionRecordIDsSinceLaunch.count, 1)
        XCTAssertEqual(QueueDockBadgePolicy.totalUnresolvedCount(
            rows: coordinator.queuePresentation.rows,
            reviewedIDs: coordinator.reviewedQueueAttentionIDs,
            standaloneAttentionIDs: coordinator.standaloneAttentionRecordIDsSinceLaunch
        ), 1)
        let id = try XCTUnwrap(coordinator.standaloneAttentionRecordIDsSinceLaunch.first)
        coordinator.dismissAttention(for: id)
        XCTAssertTrue(coordinator.standaloneAttentionRecordIDsSinceLaunch.isEmpty)
        XCTAssertEqual(QueueDockBadgePolicy.totalUnresolvedCount(
            rows: coordinator.queuePresentation.rows,
            reviewedIDs: coordinator.reviewedQueueAttentionIDs,
            standaloneAttentionIDs: coordinator.standaloneAttentionRecordIDsSinceLaunch
        ), 0)
    }

    /// Plant: retain the old queue-only expected-exclusion bypass in
    /// `handleAttemptTerminal`; a standalone verified selection then emits
    /// attention and acquires a Dock badge despite its settled proof.
    func testStandaloneExpectedAppleDoubleDoesNotSignalAttentionOrSafe() async throws {
        try await runStandaloneExpectedExclusionSignalScenario(reportFails: false)
    }

    /// Plant: bypass attention for every excluded row, without requiring the
    /// durable handoff qualification; this real report failure becomes quiet.
    func testStandaloneExpectedAppleDoubleReportFailureStillSignalsAttention() async throws {
        try await runStandaloneExpectedExclusionSignalScenario(reportFails: true)
    }

    /// "Selected files verified" needs the same last look as "Safe to erase".
    /// Plant: in `startOperation`, run the last check for `info.success` only.
    func testBackupChangedBeforeTheEndIsNotSavedAsSelectedFilesVerified() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let settings = try seedQueueAppleDouble(f.source)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let output = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: f.destination, settings: settings)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults, beforeFinalReportSettlement: {
                try Data("changed on the backup".utf8).write(to: output.appendingPathComponent("clip.mov"))
            })
        let id = try coordinator.enqueue(source: f.source, destinations: [f.destination], verificationMode: .standard,
            cameraSettings: settings, generateASCMHL: false, reportSettings: ReportPrefs(makeReport: false))
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(25)) { @MainActor in
            !coordinator.isOperationInProgress
                && (coordinator.queueSessionEnded || coordinator.queuePausedRecordID == id)
        }
        XCTAssertTrue(ended)
        let record = try XCTUnwrap(journal.records.first { $0.id == id })
        XCTAssertEqual(record.state, .interrupted)
        XCTAssertTrue(record.summary.contains("changed after verification"))
        XCTAssertFalse(TransferOutcomePresentation.hasVerifiedSelectedFiles(record))
        XCTAssertEqual(coordinator.queuePausedRecordID, id)
    }

    private func runStandaloneExpectedExclusionSignalScenario(reportFails: Bool) async throws {
        let f = try QueueFixture()
        let startingFailures = testRun?.failureCount ?? 0
        defer {
            if (testRun?.failureCount ?? 0) == startingFailures { f.cleanup() }
            else { print("Retained standalone expected-exclusion fixture: \(f.root.path)") }
        }
        let settings = try seedQueueAppleDouble(f.source)
        let original = try Data(contentsOf: f.source.appendingPathComponent("clip.mov"))
        let metadata = try Data(contentsOf: f.source.appendingPathComponent("._clip.mov"))
        // Exercise the real terminal signal routing without posting OS notifications.
        f.defaults.set(false, forKey: GeneralSettings.notifyAttentionKey)
        f.defaults.set(false, forKey: GeneralSettings.notifyFinishKey)
        f.defaults.set(false, forKey: GeneralSettings.notifyEachQueuedCardKey)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: f.defaults
        )
        var signals: [TransferSignal] = []
        let subscription = coordinator.transferSignals.sink { signals.append($0) }
        defer { subscription.cancel() }
        let reports = f.destination.appendingPathComponent("Reports")
        if reportFails { try Data("preserved report conflict".utf8).write(to: reports) }
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        coordinator.verificationMode = .standard
        coordinator.cameraLabelSettings = settings
        coordinator.reportSettings = ReportPrefs(makeReport: reportFails)
        coordinator.generateASCMHL = false
        // Standalone settings use the live, asynchronous source review. The
        // setter enables the policy but deliberately cannot inject reviewed paths.
        let reviewed = await waitUntil(timeout: .seconds(5)) { @MainActor in
            !coordinator.appleDoubleSelection.isReviewing
                && coordinator.cameraLabelSettings.excludedAppleDoublePaths == settings.excludedAppleDoublePaths
        }
        guard reviewed else { XCTFail("Expected metadata review did not settle"); return }

        await coordinator.startOperation()

        let record = try XCTUnwrap(journal.records.first)
        XCTAssertEqual(record.state, .issues)
        XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent("clip.mov")), original)
        XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent("._clip.mov")), metadata)
        XCTAssertEqual(TransferLibraryPresentation.safetyState(for: record, in: [record]), .needsAttention)
        XCTAssertFalse(TransferLibraryPresentation.safetyState(for: record, in: [record]).canEject)
        XCTAssertFalse(signals.contains(.safeToErase))
        XCTAssertTrue(record.results.contains { ResultOutcome(statusText: $0.status) == .excludedAppleDouble })
        if reportFails {
            XCTAssertNil(record.expectedExclusionQueueQualification)
            XCTAssertFalse(TransferOutcomePresentation.hasVerifiedSelectedFiles(record))
            XCTAssertTrue(signals.contains(.attention))
            XCTAssertTrue(coordinator.standaloneAttentionRecordIDsSinceLaunch.contains(record.id))
            XCTAssertEqual(try String(contentsOf: reports, encoding: .utf8), "preserved report conflict")
        } else {
            XCTAssertEqual(record.expectedExclusionQueueQualification, .ordinaryTransfer)
            XCTAssertTrue(TransferOutcomePresentation.hasVerifiedSelectedFiles(record))
            XCTAssertTrue(signals.isEmpty)
            XCTAssertTrue(coordinator.standaloneAttentionRecordIDsSinceLaunch.isEmpty)
        }
    }

    private func seedQueueAppleDouble(_ source: URL) throws -> CameraLabelSettings {
        var bytes = [UInt8](repeating: 0, count: 42)
        func put(_ value: UInt32, _ offset: Int) {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        put(0x00051607, 0); put(0x00020000, 4); bytes[25] = 1
        put(2, 26); put(38, 30); put(4, 34)
        try Data(bytes).write(to: source.appendingPathComponent("._clip.mov"))
        var settings = CameraLabelSettings()
        settings.excludedAppleDoublePaths = try AppleDoubleSelection.review(source: source)
        XCTAssertEqual(settings.excludedAppleDoublePaths, ["._clip.mov"])
        return settings
    }

    func testExpectedAppleDoubleQueueContinuesToNextCardWithoutSafePromotion() async throws {
        try await runExpectedExclusionQueueScenario(failure: nil)
    }

    func testExpectedAppleDoubleQueueStillPausesForMHLFailure() async throws {
        try await runExpectedExclusionQueueScenario(failure: "mhl")
    }

    func testExpectedAppleDoubleQueueStillPausesForReportFailure() async throws {
        try await runExpectedExclusionQueueScenario(failure: "report")
    }

    func testExpectedAppleDoubleQueueStillPausesForSelectedConflict() async throws {
        try await runExpectedExclusionQueueScenario(failure: "selected")
    }

    func testExpectedAppleDoubleQueueStillPausesForJournalFailure() async throws {
        try await runExpectedExclusionQueueScenario(failure: "journal")
    }

    private func runExpectedExclusionQueueScenario(failure: String?) async throws {
        let f = try QueueFixture()
        let startingFailures = testRun?.failureCount ?? 0
        var settled = true
        defer {
            if settled && (testRun?.failureCount ?? 0) == startingFailures { f.cleanup() }
            else { print("Retained expected-exclusion queue fixture: \(f.root.path)") }
        }
        let settings = try seedQueueAppleDouble(f.source)
        let original = try Data(contentsOf: f.source.appendingPathComponent("clip.mov"))
        let metadata = try Data(contentsOf: f.source.appendingPathComponent("._clip.mov"))
        let second = f.root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("next card".utf8).write(to: second.appendingPathComponent("clip.mov"))
        var firstID: UUID?
        let journal = LocalTransferJournal(fileURL: f.journalURL, beforeFinish: { id in
            if failure == "journal" && id == firstID { throw NSError(domain: "ExpectedExclusionJournalFailure", code: 1) }
        })
        let output = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: f.destination, settings: settings)
        let reports = f.destination.appendingPathComponent("Reports")
        let operations = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared,
            destinationSetupHook: { _ in
                // Model a conflict inside the assigned folder after admission.
                if failure == "mhl" {
                    try FileManager.default.createDirectory(at: output.appendingPathComponent("ascmhl"), withIntermediateDirectories: false)
                    try Data("preserved history".utf8).write(to: output.appendingPathComponent("ascmhl/existing.txt"))
                } else if failure == "selected" {
                    try Data("preserved conflict".utf8).write(to: output.appendingPathComponent("clip.mov"))
                }
            })
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults)
        if failure == "report" { try Data("preserved conflict".utf8).write(to: reports) }
        firstID = try coordinator.enqueue(source: f.source, destinations: [f.destination], verificationMode: .standard,
            cameraSettings: settings, generateASCMHL: failure == nil || failure == "mhl", reportSettings: ReportPrefs(makeReport: failure == nil || failure == "report"))
        let nextID = try coordinator.enqueue(source: second, destinations: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), generateASCMHL: false, reportSettings: ReportPrefs(makeReport: false))
        settled = false
        coordinator.startQueue()
        let ended = await waitUntil(timeout: .seconds(25)) { @MainActor in
            !coordinator.isOperationInProgress
                && (failure == nil
                    ? coordinator.queueSessionEnded || coordinator.queuePausedRecordID == firstID
                    : coordinator.queuePausedRecordID == firstID)
        }
        if !ended {
            // This origin is a synthetic test cleanup only, never a field-user cancellation claim.
            try? await coordinator.cancelOperationAndWaitForSettlement(origin: .user)
            XCTFail("Expected queue scenario did not settle")
            return
        }
        settled = true
        let first = try XCTUnwrap(journal.records.first { $0.id == firstID })
        let next = try XCTUnwrap(journal.records.first { $0.id == nextID })
        XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent("clip.mov")), original)
        XCTAssertEqual(try Data(contentsOf: f.source.appendingPathComponent("._clip.mov")), metadata)
        XCTAssertNotEqual(TransferLibraryPresentation.safetyState(for: first, in: [first]), .safeToErase)
        XCTAssertFalse(coordinator.queuePresentation.ejectableCardIDs.contains(first.id))
        if failure == nil {
            XCTAssertEqual(first.state, .issues)
            XCTAssertEqual(first.expectedExclusionQueueQualification, .ordinaryTransfer)
            XCTAssertEqual(next.state, .completed)
            XCTAssertNil(coordinator.queuePausedRecordID)
            XCTAssertTrue(first.results.filter { ResultOutcome(statusText: $0.status) != .excludedAppleDouble }.allSatisfy(\.isVerifiedStatus))
            let exported = try TransferHistoryDocument(record: first, history: [first], asCSV: false)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: exported.data) as? [String: Any])
            XCTAssertEqual(object["savedSafeToErase"] as? Bool, false)
            XCTAssertTrue(first.results.contains { ResultOutcome(statusText: $0.status) == .excludedAppleDouble })
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.appendingPathComponent("ascmhl/ascmhl_chain.xml").path))
            let reportFiles = try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            for suffix in ["pdf", "json", "csv"] {
                let file = try XCTUnwrap(reportFiles.first { $0.pathExtension == suffix })
                XCTAssertFalse(try Data(contentsOf: file).isEmpty, "Requested \(suffix) report must be written")
            }
        } else {
            XCTAssertNil(first.expectedExclusionQueueQualification)
            XCTAssertEqual(coordinator.queuePausedRecordID, first.id)
            XCTAssertEqual(next.state, .queued)
            if failure == "mhl" { XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("ascmhl/existing.txt"), encoding: .utf8), "preserved history") }
            if failure == "report" { XCTAssertEqual(try String(contentsOf: reports, encoding: .utf8), "preserved conflict") }
            if failure == "selected" { XCTAssertEqual(try String(contentsOf: output.appendingPathComponent("clip.mov"), encoding: .utf8), "preserved conflict") }
        }
    }

    /// A legacy exclusion flag cannot release a saved pause if a copied
    /// file has no digest. Check both new admissions and older journals.
    func testExpectedExclusionRestoreWithMissingChecksumKeepsNextCardHeld() throws {
        try runExpectedExclusionMissingChecksumRestore(checksum: nil)
    }

    func testExpectedExclusionRestoreWithEmptyChecksumKeepsNextCardHeld() throws {
        try runExpectedExclusionMissingChecksumRestore(checksum: "")
    }

    private func runExpectedExclusionMissingChecksumRestore(checksum: String?) throws {
        let f = try QueueFixture()
        let startingFailures = testRun?.failureCount ?? 0
        defer {
            if (testRun?.failureCount ?? 0) == startingFailures { f.cleanup() }
            else { print("Retained missing-checksum restore fixture: \(f.root.path)") }
        }
        let settings = try seedQueueAppleDouble(f.source)
        let nextSource = f.root.appendingPathComponent("next-card")
        try FileManager.default.createDirectory(at: nextSource, withIntermediateDirectories: true)
        try Data("next".utf8).write(to: nextSource.appendingPathComponent("clip.mov"))
        let id: UUID
        let nextID: UUID
        // Release the first journal owner before reopening its exclusive store.
        do {
            let journal = LocalTransferJournal(fileURL: f.journalURL)
            XCTAssertNil(journal.persistenceError)
            id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
                cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
            try journal.markRunning(id: id)
            try journal.recordPlan(id: id, fileCounts: [1])
            let output = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: f.destination, settings: settings)
            try journal.finish(id: id, results: [
                ResultRow(path: f.source.appendingPathComponent("clip.mov").path, status: ResultOutcome.verified.statusText,
                    size: 4, checksum: checksum, destination: "backup", destinationPath: output.appendingPathComponent("clip.mov").path),
                ResultRow(path: f.source.appendingPathComponent("._clip.mov").path, status: ResultOutcome.excludedAppleDouble.statusText,
                    size: 42, checksum: nil, destination: "backup", destinationPath: output.appendingPathComponent("._clip.mov").path)
            ], summary: "Selected files verified", hadIssues: true,
                expectedExclusionQueueQualification: .ordinaryTransfer, sourceFingerprint: "fixture")
            nextID = try journal.enqueue(sourceURL: nextSource, destinationURLs: [f.destination], verificationMode: .standard,
                cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
            try journal.saveQueueSession(PersistedQueueSession(recordIDs: [id, nextID], skippedRecordIDs: [],
                pausedRecordID: id, ended: false, started: true))
        }

        // A new finish must not save a status-only qualification. Recreate
        // the legacy on-disk flag explicitly to exercise restore as well.
        var legacy = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        let index = try XCTUnwrap(legacy.firstIndex { $0.id == id })
        XCTAssertNil(legacy[index].expectedExclusionQueueQualification)
        legacy[index].expectedExclusionQueueQualification = .ordinaryTransfer
        try JSONEncoder().encode(legacy).write(to: f.journalURL, options: .atomic)

        let reloaded = LocalTransferJournal(fileURL: f.journalURL)
        XCTAssertNil(reloaded.persistenceError)
        let saved = try XCTUnwrap(reloaded.records.first { $0.id == id })
        XCTAssertEqual(saved.expectedExclusionQueueQualification, .ordinaryTransfer)
        XCTAssertFalse(TransferJournal.permitsExpectedExclusionQueueContinuation(saved))
        XCTAssertFalse(TransferOutcomePresentation.hasVerifiedSelectedFiles(saved))
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: reloaded, defaults: f.defaults)
        XCTAssertEqual(coordinator.queuePausedRecordID, id)
        XCTAssertTrue(coordinator.hasUnresolvedQueueRecords)
        XCTAssertFalse(coordinator.queueRunCommandEnabled)
        coordinator.startQueue()
        XCTAssertFalse(coordinator.queueIsRunning)
        XCTAssertEqual(coordinator.queuePausedRecordID, id)
        XCTAssertEqual(reloaded.records.first { $0.id == nextID }?.state, .queued)
        // A deliberately broken test plant must not leave its queued task running.
        if coordinator.queueIsRunning { coordinator.stopQueueAfterCurrentTransfer() }
    }

    func testLegacyExpectedExclusionRestoreStillRequiresReview() throws {
        let f = try QueueFixture(); defer { f.cleanup() }
        let settings = try seedQueueAppleDouble(f.source)
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false), generateASCMHL: false)
        try journal.markRunning(id: id)
        try journal.recordPlan(id: id, fileCounts: [1])
        let output = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: f.destination, settings: settings)
        try journal.finish(id: id, results: [
            ResultRow(path: f.source.appendingPathComponent("clip.mov").path, status: ResultOutcome.verified.statusText,
                size: 4, checksum: "fixture", destination: "backup", destinationPath: output.appendingPathComponent("clip.mov").path),
            ResultRow(path: f.source.appendingPathComponent("._clip.mov").path, status: ResultOutcome.excludedAppleDouble.statusText,
                size: 42, checksum: nil, destination: "backup", destinationPath: output.appendingPathComponent("._clip.mov").path)
        ], summary: "Selected files verified; expected metadata excluded", hadIssues: true, sourceFingerprint: "fixture")
        try journal.saveQueueSession(PersistedQueueSession(recordIDs: [id], skippedRecordIDs: [], pausedRecordID: id, ended: false, started: true))
        let coordinator = SharedAppCoordinator(platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()), transferJournal: journal, defaults: f.defaults)
        XCTAssertEqual(coordinator.queuePausedRecordID, id)
        XCTAssertTrue(coordinator.hasUnresolvedQueueRecords)
        XCTAssertNil(journal.records.first?.expectedExclusionQueueQualification)
    }

    /// Plant: include `.copiedNotVerified` in the pausing branch of
    /// `handleAttemptTerminal`; the first Quick card then stops this queue.
    func testQuickQueueContinuesAndDoesNotAddAttentionBadge() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let second = f.root.appendingPathComponent("second")
        try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
        try Data("two".utf8).write(to: second.appendingPathComponent("clip.mov"))
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QuickQueueRecordingOperations()),
            transferJournal: journal,
            defaults: f.defaults
        )
        var reports = ReportPrefs()
        reports.makeReport = false
        _ = try coordinator.enqueue(
            source: f.source, destinations: [f.destination], verificationMode: .quick,
            generateASCMHL: false, reportSettings: reports
        )
        _ = try coordinator.enqueue(
            source: second, destinations: [f.destination], verificationMode: .quick,
            generateASCMHL: false, reportSettings: reports
        )

        coordinator.startQueue()
        let ended = await waitUntil { @MainActor in coordinator.queueSessionEnded }
        XCTAssertTrue(ended)
        XCTAssertNil(coordinator.queuePausedRecordID)
        XCTAssertEqual(coordinator.queuePresentation.tally.copiedNotVerified, 2)
        XCTAssertTrue(journal.records.allSatisfy { $0.quickOnlyUnverified == true })
        XCTAssertTrue(coordinator.standaloneAttentionRecordIDsSinceLaunch.isEmpty)
    }

    /// Plant: delete `standaloneAttentionRecordIDsSinceLaunch.removeAll()`
    /// from `startNewTransfer`; the Dock badge remains into the next setup.
    func testNewTransferClearsStandaloneDockAttention() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: QueueRecordingOperations()),
            transferJournal: LocalTransferJournal(fileURL: f.journalURL)
        )
        coordinator.sourceURL = f.source
        coordinator.destinationURLs = [f.destination]
        coordinator.reportSettings.makeReport = false
        coordinator.generateASCMHL = false
        await coordinator.startOperation()
        XCTAssertFalse(coordinator.standaloneAttentionRecordIDsSinceLaunch.isEmpty)
        coordinator.startNewTransfer()
        XCTAssertTrue(coordinator.standaloneAttentionRecordIDsSinceLaunch.isEmpty)
    }
}

@MainActor
struct HiddenTransferMenuBarTests {
    @Test func hiddenWindowKeepsRealTransferRunningAndReopensItsResult() async throws {
        let f = try QueueFixture()
        defer { f.cleanup() }
        let journal = LocalTransferJournal(fileURL: f.journalURL)
        let id = try journal.enqueue(
            sourceURL: f.source, destinationURLs: [f.destination], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(makeReport: false),
            generateASCMHL: false
        )
        let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let operations = GatedRealQueueOperations(pipeline: pipeline)
        let coordinator = SharedAppCoordinator(
            platformManager: QueuePlatformManager(fileOperations: operations),
            transferJournal: journal, defaults: f.defaults
        )
        let delegate = AppDelegate()
        delegate.coordinator = coordinator
        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.delegate = delegate
        delegate.registerContentWindow(window)
        window.makeKeyAndOrderFront(nil)
        defer {
            window.delegate = nil
            window.close()
        }

        coordinator.startQueue()
        let started = await waitUntil(timeout: .seconds(15)) {
            await operations.starts.count == 1 && coordinator.isOperationInProgress
        }
        #expect(started)
        #expect(window.isVisible)
        window.performClose(nil)
        #expect(!window.isVisible)
        #expect(coordinator.queueIsRunning)
        #expect(coordinator.isOperationInProgress)

        await operations.release()
        let finished = await waitUntil(timeout: .seconds(15)) {
            journal.records.first(where: { $0.id == id })?.state == .completed
                && !coordinator.queueIsRunning && !coordinator.isOperationInProgress
        }
        #expect(finished)
        let record = try #require(journal.records.first(where: { $0.id == id }))
        #expect(record.state == .completed)
        #expect(record.results.count == 1)
        let row = try #require(record.results.first)
        #expect(row.isSuccessStatus)
        let destinationPath = try #require(row.destinationPath)
        let copied = try Data(contentsOf: URL(fileURLWithPath: destinationPath))
        let original = try Data(contentsOf: f.source.appendingPathComponent("clip.mov"))
        #expect(copied == original)
        let persisted = try JSONDecoder().decode([LocalTransferRecord].self, from: Data(contentsOf: f.journalURL))
        #expect(persisted.first?.state == .completed)

        #expect(delegate.focusExistingContentWindow())
        #expect(window.isVisible)
        #expect(delegate.coordinator === coordinator)
        #expect(journal.records.first(where: { $0.id == id })?.state == .completed)
    }
}

private final class QuickQueueRecordingOperations: FileOperationsService, @unchecked Sendable {
    func performFileOperation(
        sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode,
        settings: CameraLabelSettings, estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback, onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        let sourceFile = sourceURL.appendingPathComponent("clip.mov")
        progressCallback(testPlannedProgress(filesPerDestination: 1, destinationCount: destinationURLs.count))
        let sourceBytes = try Data(contentsOf: sourceFile)
        let rows = try destinationURLs.map { destination in
            let outputRoot = try SafetyValidator.resolvedDestinationRootChecked(
                source: sourceURL, destination: destination, settings: settings
            )
            try FileManager.default.createDirectory(at: outputRoot, withIntermediateDirectories: true)
            let outputFile = outputRoot.appendingPathComponent("clip.mov")
            try sourceBytes.write(to: outputFile)
            return FileOperationResult(
                sourceURL: sourceFile,
                destinationURL: outputFile,
                success: true, error: nil, fileSize: Int64(sourceBytes.count),
                verificationResult: nil, processingTime: 0
            )
        }
        return FileOperation(
            sourceURL: sourceURL, destinationURLs: destinationURLs,
            startTime: Date(), endTime: Date(), results: rows,
            sourceManifest: [sourceFile],
            verificationMode: verificationMode, settings: settings,
            estimatedTotalBytes: estimatedTotalBytes
        )
    }

    func cancelOperation() {}
    func pauseOperation() async {}
    func resumeOperation() async {}
}

private actor SnapshotIsolationGate {
    private(set) var starts: [QueueStartSnapshot] = []
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func recordAndWait(_ snapshot: QueueStartSnapshot) async {
        starts.append(snapshot)
        await withCheckedContinuation { waiters.append($0) }
    }

    func releaseNext() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }
}

private final class SnapshotIsolationOperations: FileOperationsService, @unchecked Sendable {
    private let gate = SnapshotIsolationGate()
    var starts: [QueueStartSnapshot] { get async { await gate.starts } }

    func releaseNext() async { await gate.releaseNext() }

    func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        await gate.recordAndWait(QueueStartSnapshot(
            source: sourceURL,
            destinations: destinationURLs,
            label: settings.label,
            mode: verificationMode
        ))
        progressCallback(testPlannedProgress(filesPerDestination: 1, destinationCount: destinationURLs.count))
        let sourceFile = sourceURL.appendingPathComponent("clip.mov")
        let results = destinationURLs.map { destination -> FileOperationResult in
            let verification = verificationMode == .quick ? nil : VerificationResult(
                sourceChecksum: "hash",
                destinationChecksum: "hash",
                matches: true,
                checksumType: .sha256,
                processingTime: 0,
                fileSize: 4
            )
            return FileOperationResult(
                sourceURL: sourceFile,
                // Where the real engine puts it: the card's folder under the
                // backup, which completion coverage checks exactly.
                destinationURL: SafetyValidator.resolvedDestinationRoot(
                    source: sourceURL, destination: destination, settings: settings
                ).appendingPathComponent("clip.mov"),
                success: true,
                error: nil,
                fileSize: 4,
                verificationResult: verification,
                processingTime: 0
            )
        }
        return FileOperation(
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            startTime: Date(),
            endTime: Date(),
            results: results,
            sourceManifest: [sourceFile],
            verificationMode: verificationMode,
            settings: settings,
            estimatedTotalBytes: estimatedTotalBytes
        )
    }

    func cancelOperation() {}
    func pauseOperation() async {}
    func resumeOperation() async {}
}

/// The production provider API is synchronous, but the coordinator invokes
/// it off the main actor. A condition gate controls that real await boundary.
private final class QueuePreparationIdentityGate: PhysicalDiskIdentityProviding, @unchecked Sendable {
    private let condition = NSCondition()
    private var entered = false
    private var released = false
    private var timedOut = false

    var didTimeOut: Bool {
        condition.lock()
        defer { condition.unlock() }
        return timedOut
    }

    var hasEntered: Bool {
        condition.lock()
        defer { condition.unlock() }
        return entered
    }

    func physicalDiskIdentity(for url: URL) -> String? {
        condition.lock()
        entered = true
        let deadline = Date(timeIntervalSinceNow: 15)
        while !released {
            guard condition.wait(until: deadline) else {
                timedOut = true
                break
            }
        }
        condition.unlock()
        return "fixture-disk:" + url.standardizedFileURL.path
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

private struct QueueFixture {
    let root: URL
    let source: URL
    let destination: URL
    let defaultsSuiteName: String
    let defaults: UserDefaults
    var journalURL: URL { root.appendingPathComponent("history.json") }
    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        source = root.appendingPathComponent("source")
        destination = root.appendingPathComponent("backup")
        defaultsSuiteName = "BitMatchTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuiteName))
        defaults.removePersistentDomain(forName: defaultsSuiteName)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("card".utf8).write(to: source.appendingPathComponent("clip.mov"))
    }
    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }
}

private struct QueueStartSnapshot: Sendable {
    let source: URL
    let destinations: [URL]
    let label: String
    let mode: VerificationMode
}

private actor QueueGate {
    var starts: [QueueStartSnapshot] = []
    var blocked: Bool
    var waiters: [CheckedContinuation<Void, Never>] = []
    init(blocked: Bool) { self.blocked = blocked }
    func record(_ snapshot: QueueStartSnapshot) async {
        starts.append(snapshot)
        if blocked { await withCheckedContinuation { waiters.append($0) } }
    }
    func release() {
        blocked = false
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume() }
    }
}

private actor RecoverySettlementGate {
    private(set) var entered = false
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false
    func wait() async {
        entered = true
        guard !released else { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func release() { released = true; waiter?.resume(); waiter = nil }
}

private final class JournalFlushGate: @unchecked Sendable {
    private let lock = NSLock()
    private var failure = false
    var shouldFail: Bool { lock.lock(); defer { lock.unlock() }; return failure }
    func setFailure(_ value: Bool) { lock.lock(); defer { lock.unlock() }; failure = value }
}

private actor EjectRecorder {
    private(set) var urls: [URL] = []
    var callCount: Int { urls.count }
    func record(_ url: URL) -> String? {
        urls.append(url)
        return nil
    }
}

private final class QueueRecordingOperations: FileOperationsService, @unchecked Sendable {
    private let gate: QueueGate
    init(blocked: Bool = false) { gate = QueueGate(blocked: blocked) }
    var starts: [QueueStartSnapshot] { get async { await gate.starts } }
    func release() async { await gate.release() }
    func performFileOperation(sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode,
                              settings: CameraLabelSettings, estimatedTotalBytes: Int64?,
                              progressCallback: @escaping ProgressCallback, onFileResult: FileResultCallback?) async throws -> FileOperation {
        await gate.record(QueueStartSnapshot(source: sourceURL, destinations: destinationURLs, label: settings.label, mode: verificationMode))
        progressCallback(testPlannedProgress(filesPerDestination: 0, destinationCount: destinationURLs.count))
        return FileOperation(sourceURL: sourceURL, destinationURLs: destinationURLs, startTime: Date(), endTime: Date(),
                             results: [], verificationMode: verificationMode, settings: settings, estimatedTotalBytes: estimatedTotalBytes)
    }
    func cancelOperation() {}
    func pauseOperation() async {}
    func resumeOperation() async {}
}

private final class GatedRealQueueOperations: FileOperationsService, @unchecked Sendable {
    private let gate = QueueGate(blocked: true)
    private let pipeline: TransferPipeline

    init(pipeline: TransferPipeline) { self.pipeline = pipeline }
    var starts: [QueueStartSnapshot] { get async { await gate.starts } }
    func release() async { await gate.release() }

    func performFileOperation(sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode,
                              settings: CameraLabelSettings, estimatedTotalBytes: Int64?,
                              progressCallback: @escaping ProgressCallback, onFileResult: FileResultCallback?) async throws -> FileOperation {
        await gate.record(QueueStartSnapshot(source: sourceURL, destinations: destinationURLs,
                                             label: settings.label, mode: verificationMode))
        return try await pipeline.performFileOperation(
            sourceURL: sourceURL, destinationURLs: destinationURLs, verificationMode: verificationMode,
            settings: settings, estimatedTotalBytes: estimatedTotalBytes,
            progressCallback: progressCallback, onFileResult: onFileResult
        )
    }

    func cancelOperation() { pipeline.cancelOperation() }
    func pauseOperation() async { await pipeline.pauseOperation() }
    func resumeOperation() async { await pipeline.resumeOperation() }
}

private final class QueuePlatformManager: PlatformManager {
    nonisolated let fileSystem: FileSystemService = FakeFileSystemService()
    nonisolated let checksum: ChecksumService = QueueChecksumService()
    nonisolated let fileOperations: FileOperationsService
    nonisolated let cameraDetection: CameraDetectionService = QueueCameraDetectionService()
    nonisolated let supportsDragAndDrop = false

    init(fileOperations: FileOperationsService) {
        self.fileOperations = fileOperations
    }

    func presentAlert(title: String, message: String) async {}
    func presentError(_ error: Error) async {}
    func openURL(_ url: URL) async -> Bool { false }
}

private final class QueueChecksumService: ChecksumService {
    func generateChecksum(
        for fileURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> String { "hash" }

    func verifyFileIntegrity(
        sourceURL: URL,
        destinationURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> VerificationResult {
        VerificationResult(
            sourceChecksum: "hash",
            destinationChecksum: "hash",
            matches: true,
            checksumType: type,
            processingTime: 0,
            fileSize: 0
        )
    }

    func performByteComparison(
        sourceURL: URL,
        destinationURL: URL,
        progressCallback: ProgressCallback?
    ) async throws -> Bool { true }
}

private final class QueueCameraDetectionService: CameraDetectionService {
    func detectCamera(from folderURL: URL) async -> CameraDetectionResult {
        CameraDetectionResult(
            cameraCard: nil,
            confidence: 0,
            metadata: [:],
            detectionMethod: "test",
            processingTime: 0
        )
    }

    func analyzeFolderStructure(at url: URL) async throws -> [String: Any] { [:] }
    func extractVideoMetadata(from fileURL: URL) async throws -> [String: Any] { [:] }
    func parseXMLMetadata(from fileURL: URL) async throws -> [String: Any] { [:] }
}

private final class UnexpectedCancellationOperations: FileOperationsService, @unchecked Sendable {
    private let error: Error
    init(error: Error = CancellationError()) { self.error = error }
    func performFileOperation(sourceURL: URL, destinationURLs: [URL], verificationMode: VerificationMode,
                              settings: CameraLabelSettings, estimatedTotalBytes: Int64?,
                              progressCallback: @escaping ProgressCallback, onFileResult: FileResultCallback?) async throws -> FileOperation {
        throw error // Deliberately NOT Task.cancel(): error type alone is not user intent.
    }
    func cancelOperation() {}
    func pauseOperation() async {}
    func resumeOperation() async {}
}
