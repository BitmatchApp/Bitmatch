import Combine
import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// Real copies in temporary folders. No notification is sent: the notifier's
/// intercept receives each notice instead.
@MainActor
@Suite(.serialized)
struct SingleCardQueueNoticeTests {
    private func run(cards: Int, notifyFinish: Bool = true, eachCard: Bool = false) async throws -> [TransferFinishNotice] {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks()
        )
        coordinator.generalSettings.notifyWhenTransferOrQueueFinishes = notifyFinish
        coordinator.generalSettings.notifyForEachCardInQueue = eachCard
        var notices: [TransferFinishNotice] = []
        coordinator.transferNotifier.interceptNotice = { notices.append($0) }
        for index in 0..<cards {
            let card = folders.root.appendingPathComponent("queued-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            try Data("clip \(index)".utf8).write(to: card.appendingPathComponent("C\(index).MP4"))
            try coordinator.enqueue(source: card, destinations: [folders.primary],
                                    verificationMode: .standard, generateASCMHL: false)
        }
        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(30)) {
            coordinator.queueSessionEnded && !coordinator.isOperationInProgress
        })
        #expect(coordinator.transferJournal.records.filter { $0.state == .completed }.count == cards)
        return notices
    }

    @Test func aQueueOfOneCardStillSaysItFinished() async throws {
        let notices = try await run(cards: 1)
        #expect(notices.map(\.kind) == [.standaloneFinish])
        #expect(notices.first?.title.contains("queued-0") == true)
    }

    @Test func theFinishChoiceStillAppliesToAQueueOfOne() async throws {
        #expect(try await run(cards: 1, notifyFinish: false).isEmpty)
    }

    @Test func oneCardIsNeverAnnouncedTwice() async throws {
        #expect(try await run(cards: 1, eachCard: true).map(\.kind) == [.queuedCardSuccess])
    }

    @Test func aLongerQueueKeepsItsOneSummary() async throws {
        #expect(try await run(cards: 2).map(\.kind) == [.queueFinished])
    }

    /// Receipts are written after the verdict is saved. A change found in
    /// that time must reach the sound and the notice.
    /// Plant: in `handleAttemptTerminal`, always send `.safeToErase`.
    @Test func aCardThatChangedAsItsRunEndedGetsNoSafeSound() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal,
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks()
        )
        coordinator.generalSettings.notifyWhenTransferOrQueueFinishes = true
        var notices: [TransferFinishNotice] = []
        coordinator.transferNotifier.interceptNotice = { notices.append($0) }
        var signals: [TransferSignal] = []
        let heard = coordinator.transferSignals.sink { signals.append($0) }
        defer { heard.cancel() }
        // What a check records when it finds a change, at the moment the
        // verdict is saved.
        let change = journal.$records.sink { records in
            for record in records where record.state == .completed { journal.changedIDs.insert(record.id) }
        }
        defer { change.cancel() }
        coordinator.destinationURLs = [folders.primary]
        coordinator.verificationMode = .standard
        coordinator.generateASCMHL = false
        coordinator.sourceURL = try folders.physicalCardRoot()
        try #require(await waitUntil(timeout: .seconds(25)) {
            coordinator.transferReadiness.isReady && !coordinator.isAnalysingSource
        })
        await coordinator.startOperation()
        #expect(journal.records.map(\.state) == [.completed])
        #expect(signals == [.attention])
        #expect(notices.count == 1)
        #expect(!notices.contains { $0.title.contains("safe to erase") })
    }
}
