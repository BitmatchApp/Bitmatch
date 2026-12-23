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
        // A file event can start a check, and then the notice waits for it.
        if notifyFinish || eachCard { await waitUntil(timeout: .seconds(20)) { !notices.isEmpty } }
        try await Task.sleep(for: .milliseconds(300))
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
        let heard = HeardAnnouncements(coordinator)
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
        try await heard.settle()
        #expect(heard.signals == [.attention])
        #expect(heard.notices.count == 1)
        #expect(!heard.notices.contains { $0.title.contains("safe to erase") })
    }

    /// How the run of one card starts. "Notify for each card in a queue" is on
    /// only for the last.
    enum Start: CaseIterable, Sendable { case direct, queued, queuedWithEachCard }

    private func app(_ folders: CoordinatorFolders) -> SharedAppCoordinator {
        SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks()
        )
    }

    /// Returns when the run, or its queue of one card, has ended.
    private func runOneCard(_ coordinator: SharedAppCoordinator, _ folders: CoordinatorFolders, _ start: Start) async throws {
        coordinator.generalSettings.notifyForEachCardInQueue = start == .queuedWithEachCard
        coordinator.destinationURLs = [folders.primary]
        coordinator.verificationMode = .standard
        coordinator.generateASCMHL = false
        coordinator.reportSettings.makeReport = false
        coordinator.sourceURL = try folders.physicalCardRoot()
        try #require(await waitUntil(timeout: .seconds(25)) {
            coordinator.transferReadiness.isReady && !coordinator.isAnalysingSource
        })
        if start == .direct {
            await coordinator.startOperation()
        } else {
            _ = try await coordinator.startSetupTransfersPrepared()
            try #require(await waitUntil(timeout: .seconds(30)) {
                coordinator.queueSessionEnded && !coordinator.isOperationInProgress
            })
        }
        try #require(coordinator.transferJournal.records.map(\.state) == [.completed])
    }

    /// A file event or a new mount starts a check, and the row stops saying
    /// "Safe to erase" until it ends. The notice and the sound wait for the
    /// same answer.
    /// Plant: in `isChecking`, always return false.
    @Test(arguments: Start.allCases, [true, false])
    func aCheckStillRunningDecidesTheNoticeAndTheSound(start: Start, unchanged: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        let journal = coordinator.transferJournal
        let heard = HeardAnnouncements(coordinator)
        // The check starts as the verdict is saved. The test answers it later.
        let answered = Locked(false)
        defer { answered.set(true) }
        var started = false
        let event = journal.$records.sink { records in
            guard !started, let id = records.first(where: { $0.state == .completed })?.id else { return }
            started = true
            journal.liveChecks[id] = LiveCardCheck { _, _ in
                for _ in 0..<2_000 where !answered.value { usleep(10_000) }
                return unchanged
            }
            journal.refreshLiveChecks(using: coordinator.selectionWorker)
        }
        defer { event.cancel() }

        try await runOneCard(coordinator, folders, start)
        let id = try #require(journal.records.first?.id)
        try #require(journal.pendingChecks[id] != nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(heard.notices.isEmpty)
        #expect(heard.signals.isEmpty)

        answered.set(true)
        try await heard.settle()
        let signal: TransferSignal = unchanged ? .safeToErase : .attention
        let ending = unchanged ? " is safe to erase" : ": keep the card"
        #expect(heard.signals == [signal])
        #expect(heard.notices.count == 1)
        #expect(heard.notices.first?.title.hasSuffix(ending) == true)
    }
}
