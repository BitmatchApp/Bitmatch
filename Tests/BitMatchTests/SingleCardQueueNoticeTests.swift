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
        var ids: [UUID] = []
        coordinator.transferNotifier.interceptNotice = { notices.append($0) }
        for index in 0..<cards {
            let card = folders.root.appendingPathComponent("queued-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            try Data("clip \(index)".utf8).write(to: card.appendingPathComponent("C\(index).MP4"))
            ids.append(try coordinator.enqueue(source: card, destinations: [folders.primary],
                                               verificationMode: .standard, generateASCMHL: false))
        }
        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(30)) {
            coordinator.queueSessionEnded && !coordinator.isOperationInProgress
        })
        #expect(coordinator.transferJournal.records.filter { $0.state == .completed }.count == cards)
        // A file event can start a check, and then the notice waits for it.
        if notifyFinish || eachCard { await waitUntil(timeout: .seconds(20)) { !notices.isEmpty } }
        try await Task.sleep(for: .milliseconds(300))
        // Every card, or a change to one of them could not take it back.
        for notice in notices {
            #expect(notice.cards == ids)
            #expect(notice.saysSafeToErase == notice.title.contains("safe to erase"))
        }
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

    /// Plant: in `finishQueueSessionIfNeeded`, leave out `cards`.
    @Test func aLongerQueueKeepsItsOneSummary() async throws {
        #expect(try await run(cards: 2).map(\.kind) == [.queueFinished])
    }

    /// Plant: in `TransferNotificationDecision.kind`, return nil for a queued
    /// Quick card.
    @Test(arguments: [true, false])
    func eachQuickCardInAQueueIsAnnouncedWhenAskedFor(eachCard: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        coordinator.generalSettings.notifyForEachCardInQueue = eachCard
        coordinator.reportSettings.makeReport = false
        let heard = HeardAnnouncements(coordinator)
        let root = URL(fileURLWithPath: try folders.physicalDirectory(folders.root), isDirectory: true)
        for name in ["first", "last"] {
            let card = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: card.appendingPathComponent("A.MP4"))
            try coordinator.enqueue(source: card, destinations: [folders.primary],
                                    verificationMode: .quick, generateASCMHL: false)
        }
        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(30)) {
            heard.notices.contains { $0.kind == .queueFinished }
        })
        let cards = heard.notices.filter { $0.kind != .queueFinished }
        let expected: [String] = eachCard
            ? ["first was copied without checksum verification", "last was copied without checksum verification"] : []
        #expect(cards.map(\.title) == expected)
        #expect(cards.allSatisfy { $0.body == "Do not erase the card." && !$0.saysSafeToErase })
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

    /// Something else takes the place of the card's new folder on the backup
    /// just before the copy starts. The queue pauses, and that card is what
    /// "A card or the queue needs attention" is about.
    /// Plant: in `executeOperation`, only call `pauseQueueAttempt` when the
    /// backup folder check refuses a queued card.
    @Test func aQueuedCardRefusedByTheBackupFolderCheckIsAnnounced() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        coordinator.reportSettings.makeReport = false
        let heard = HeardAnnouncements(coordinator)
        var replaced = false
        let event = coordinator.transferJournal.$records.sink { records in
            guard !replaced, let record = records.first(where: { $0.state == .running }) else { return }
            replaced = true
            let folder = SafetyValidator.resolvedDestinationRoot(
                source: record.source.url, destination: folders.primary, settings: record.runCameraSettings)
            try? FileManager.default.removeItem(at: folder)
            try? Data("not a folder".utf8).write(to: folder)
        }
        defer { event.cancel() }
        let id = try coordinator.enqueue(source: try folders.physicalCardRoot(), destinations: [folders.primary],
                                         verificationMode: .standard, generateASCMHL: false)

        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(30)) {
            coordinator.queuePausedRecordID == id && !coordinator.isOperationInProgress
        })
        try #require(replaced)
        try #require(coordinator.transferJournal.records.map(\.state) == [.interrupted])
        try #require(coordinator.queueMessage?.contains("already exists and is not a folder") == true)
        try await heard.settle()
        heard.expectOne(safe: false)
        #expect(heard.notices.first?.kind == .attention)
        #expect(!coordinator.queueIsRunning)
    }

    private func app(_ folders: CoordinatorFolders) -> SharedAppCoordinator {
        SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: TransferPipeline(
                fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(),
            sourceEjectability: { _ in true }
        )
    }

    /// The card is used again. Its old notice goes as the new copy starts, so
    /// it is gone even if that copy fails.
    /// Plant: in `executeOperation`, drop `withdrawSafeNotices`.
    @Test func anOldSafeNoticeGoesWhenTheCardIsCopiedAgain() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        var notices: [TransferFinishNotice] = []
        coordinator.transferNotifier.interceptNotice = { notices.append($0) }
        var withdrawn: [Set<UUID>] = []
        coordinator.transferNotifier.interceptWithdrawal = { withdrawn.append($0) }
        try await folders.runCard(in: coordinator, .direct)
        let first = try #require(coordinator.transferJournal.records.first?.id)
        #expect(await waitUntil(timeout: .seconds(20)) { notices.first?.saysSafeToErase == true })
        #expect(withdrawn.isEmpty)

        // Another card leaves it alone.
        let other = folders.root.appendingPathComponent("other-card", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: other.appendingPathComponent("C.ARW"))
        for (card, expected) in [(other, []), (try folders.physicalCardRoot(), [[first]])] as [(URL, [Set<UUID>])] {
            try coordinator.enqueue(source: card, destinations: [folders.secondary],
                                    verificationMode: .standard, generateASCMHL: false)
            coordinator.startQueue()
            try #require(await waitUntil(timeout: .seconds(30)) {
                coordinator.queueSessionEnded && !coordinator.isOperationInProgress
            })
            #expect(withdrawn == expected)
        }
    }

    /// Plant: in `persistChangedCards`, drop `withdrawSafeNotices`.
    @Test func aSafeNoticeGoesWhenABackupIsFoundDamaged() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        coordinator.transferNotifier.interceptNotice = { _ in }
        var withdrawn = Set<UUID>()
        coordinator.transferNotifier.interceptWithdrawal = { withdrawn.formUnion($0) }
        try await folders.runCard(in: coordinator, .direct)
        let id = try #require(coordinator.transferJournal.records.first?.id)
        #expect(withdrawn.isEmpty)
        await coordinator.transferJournal.noteFailedBackupCheck(id, backup: 0, error: BackupRecoveryError.changed("A.ARW"))
        #expect(withdrawn == [id])
    }

    /// Plant: in `withdrawWithoutAnswer`, drop `onChangedCard`, or in
    /// `persistChangedCards`, look only at `changedIDs`.
    @Test func aSafeNoticeGoesWhenALaterCheckHasNoAnswer() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        let journal = coordinator.transferJournal
        coordinator.transferNotifier.interceptNotice = { _ in }
        var withdrawn = Set<UUID>()
        coordinator.transferNotifier.interceptWithdrawal = { withdrawn.formUnion($0) }
        try await folders.runCard(in: coordinator, .direct)
        let id = try #require(journal.records.first?.id)
        try #require(await waitUntil(timeout: .seconds(20)) { journal.hasLiveCheck(id) })
        #expect(withdrawn.isEmpty)
        journal.liveChecks[id] = LiveCardCheck { _, _ in throw CancellationError() }
        journal.refreshLiveChecks(using: coordinator.selectionWorker)
        #expect(await waitUntil(timeout: .seconds(20)) { withdrawn == [id] })
        #expect(!journal.changedIDs.contains(id))
        #expect(journal.claimWasWithdrawn(id))
    }

    /// How a check of a card ends. Without an answer the row asks to keep the
    /// card, as it does after a change.
    enum CheckEnd: CaseIterable, Sendable { case unchanged, changed, noAnswer }

    /// A file event or a new mount starts a check, and the row stops saying
    /// "Safe to erase" until it ends. The notice and the sound wait for the
    /// same answer.
    /// Plant: in `isChecking`, always return false, or in `claimWasWithdrawn`,
    /// look only at `changedIDs`.
    @Test(arguments: CoordinatorFolders.Start.allCases, CheckEnd.allCases)
    func aCheckStillRunningDecidesTheNoticeAndTheSound(start: CoordinatorFolders.Start, end: CheckEnd) async throws {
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
                if end == .noAnswer { throw CancellationError() }
                return end == .unchanged
            }
            journal.refreshLiveChecks(using: coordinator.selectionWorker)
        }
        defer { event.cancel() }

        try await folders.runCard(in: coordinator, start)
        let id = try #require(journal.records.first?.id)
        try #require(journal.pendingChecks[id] != nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(heard.notices.isEmpty)
        #expect(heard.signals.isEmpty)

        answered.set(true)
        try await heard.settle()
        heard.expectOne(safe: end == .unchanged)
    }

    /// Finish notices are off, but a card that needs attention still gets one.
    /// Plant: in `notifyIfTransferEnded`, return when no kind was chosen.
    @Test(arguments: [CoordinatorFolders.Start.direct, .queued])
    func aChangedCardIsAnnouncedWithFinishNoticesOff(start: CoordinatorFolders.Start) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        let journal = coordinator.transferJournal
        coordinator.generalSettings.notifyWhenTransferOrQueueFinishes = false
        coordinator.generalSettings.notifyWhenCardNeedsAttention = true
        let heard = HeardAnnouncements(coordinator)
        let change = journal.$records.sink { records in
            for record in records where record.state == .completed { journal.changedIDs.insert(record.id) }
        }
        defer { change.cancel() }

        try await folders.runCard(in: coordinator, start)
        try await heard.settle()
        heard.expectOne(safe: false)
    }

    /// Automatic eject checks the card and its backups once more. Nothing is
    /// announced before that check has an answer.
    /// Plant: in `isChecking`, drop `ejectCheckIDs`.
    @Test(arguments: CoordinatorFolders.Start.allCases, [true, false])
    func automaticEjectChecksACardBeforeItIsAnnounced(start: CoordinatorFolders.Start, unchanged: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        let heard = HeardAnnouncements(coordinator)
        let clip = try folders.physicalCardRoot().appendingPathComponent("B.ARW")
        coordinator.autoEjector = { _ in nil }
        coordinator.autoEjectWhenSafe = true
        // The camera saves another clip as the verdict is saved.
        let event = coordinator.transferJournal.$records.sink { records in
            guard !unchanged, records.contains(where: { $0.state == .completed }) else { return }
            try? Data("new".utf8).write(to: clip)
        }
        defer { event.cancel() }

        try await folders.runCard(in: coordinator, start)
        try await heard.settle()
        heard.expectOne(safe: unchanged)
        #expect(await waitUntil { coordinator.ejectedQueueSourceIDs.isEmpty == !unchanged })
    }

    enum Leaving: CaseIterable, Sendable { case clearedRows, newTransfer, newQueue }

    /// Without its row a card is no longer checked, so "safe to erase" could
    /// never be taken back. A warning stays: starting the next queue does not
    /// answer it.
    /// Plant: in `removeQueueSessionRows` (cleared rows) or
    /// `clearQueueSessionState` (the others), don't withdraw the notices;
    /// in `withdrawSafeNotices`, take warnings too.
    @Test(arguments: Leaving.allCases, [true, false])
    func onlyASafeNoticeGoesWithTheRowOfItsCard(leaving: Leaving, safe: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        coordinator.generalSettings.notifyWhenTransferOrQueueFinishes = true
        coordinator.generalSettings.notifyWhenCardNeedsAttention = true
        let center = ListedNotices()
        coordinator.transferNotifier.center = center
        coordinator.transferNotifier.appIsInFront = { false }
        // What a check records when it finds a change.
        let journal = coordinator.transferJournal
        let change = journal.$records.sink { records in
            guard !safe else { return }
            for record in records where record.state == .completed { journal.changedIDs.insert(record.id) }
        }
        defer { change.cancel() }

        try await folders.runCard(in: coordinator, .queued)
        let id = try #require(coordinator.transferJournal.records.first?.id)
        try #require(await waitUntil(timeout: .seconds(20)) {
            center.names == [TransferFinishNotice.name(card: id)]
        })
        try #require(center.titles.first?.hasSuffix(safe ? " is safe to erase" : ": keep the card") == true)
        switch leaving {
        case .clearedRows: coordinator.clearFinishedQueueRows()
        case .newTransfer: coordinator.startNewTransfer()
        case .newQueue: coordinator.startQueue()
        }
        #expect(coordinator.queueSessionRecordIDs.isEmpty)
        // Whatever was asked for has been done after this.
        await coordinator.transferNotifier.withdrawSafeNotices(for: []).value
        #expect(center.names.isEmpty == safe)
    }

    /// The last card of a longer queue can still be in the check before its
    /// automatic eject when the queue ends.
    /// Plant: in `endQueueSession`, do not wait for `ejectCheckIDs`.
    @Test func theQueueSummaryWaitsForTheCheckBeforeAutomaticEject() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        let heard = HeardAnnouncements(coordinator)
        coordinator.autoEjector = { _ in nil }
        coordinator.autoEjectWhenSafe = true
        coordinator.reportSettings.makeReport = false
        let root = URL(fileURLWithPath: try folders.physicalDirectory(folders.root), isDirectory: true)
        for name in ["first", "last"] {
            let card = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            try Data(name.utf8).write(to: card.appendingPathComponent("A.MP4"))
            try coordinator.enqueue(source: card, destinations: [folders.primary],
                                    verificationMode: .standard, generateASCMHL: false)
        }
        let event = coordinator.transferJournal.$records.sink { records in
            guard records.contains(where: { $0.state == .completed && $0.title == "last" }) else { return }
            try? Data("new".utf8).write(to: root.appendingPathComponent("last/B.MP4"))
        }
        defer { event.cancel() }

        coordinator.startQueue()
        try #require(await waitUntil(timeout: .seconds(30)) {
            heard.notices.contains { $0.kind == .queueFinished }
        })
        try await heard.settle()
        // The changed card also has its own notice.
        #expect(heard.notices.filter { $0.kind == .attention }.count == 1)
        let summaries = heard.notices.filter { $0.kind == .queueFinished }
        #expect(summaries.count == 1)
        #expect(summaries.first?.title.contains("1 to review") == true)
    }

    /// The card is still waiting after such a failure, so the same record
    /// runs again. The last notice must not go on asking to keep a safe card.
    /// Plant: in `processNextQueuedTransfer`, keep the ID in `noticedRecordIDs`.
    @Test func aCardThatRunsAgainAfterAnUnsavedResultIsAnnouncedAgain() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = app(folders)
        coordinator.generalSettings.notifyWhenTransferOrQueueFinishes = true
        let heard = HeardAnnouncements(coordinator)
        let id = try coordinator.enqueue(source: folders.source, destinations: [folders.primary],
                                         verificationMode: .standard, generateASCMHL: false)
        let title = try #require(coordinator.transferJournal.records.first).title

        // An empty card fails before it is copied, and a folder in the place
        // of the History file keeps that from being saved.
        let clip = folders.source.appendingPathComponent("A.ARW")
        try FileManager.default.removeItem(at: clip)
        let held = folders.root.appendingPathComponent("held-history.json")
        try FileManager.default.moveItem(at: folders.journalURL, to: held)
        try FileManager.default.createDirectory(at: folders.journalURL, withIntermediateDirectories: false)
        for attempt in 1...2 {
            coordinator.startQueue()
            try #require(await waitUntil(timeout: .seconds(20)) {
                heard.notices.count == attempt && !coordinator.queueIsRunning
            })
            #expect(heard.notices.last == .resultNotSaved(id: id, card: title))
            #expect(coordinator.transferJournal.records.first?.state == .queued)
        }

        try FileManager.default.removeItem(at: folders.journalURL)
        try FileManager.default.moveItem(at: held, to: folders.journalURL)
        try Data("card".utf8).write(to: clip)
        coordinator.startQueue()
        #expect(await waitUntil(timeout: .seconds(30)) { heard.notices.count == 3 })
        #expect(coordinator.transferJournal.records.first { $0.id == id }?.state == .completed)
        #expect(heard.notices.last?.kind == .standaloneFinish)
    }
}
