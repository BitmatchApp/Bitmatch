import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// A card BitMatch could not queue by itself must not be left out silently.
@MainActor
struct AutoQueueFailureTests {
    private struct Refused: LocalizedError {
        var errorDescription: String? { "The card is empty." }
    }

    private final class Attempts { var count = 0 }

    private func makeModel(_ folders: CoordinatorFolders) -> (MacVolumeAccessModel, SharedAppCoordinator) {
        let shared = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults
        )
        return (MacVolumeAccessModel(shared: shared, enableVolumeMonitoring: false), shared)
    }

    /// Plant: in `queueDetectedCard`, only log the error, or drop the
    /// `announcedAutoQueueFailures` check.
    @Test func aCardThatCannotBeQueuedIsShownAndAnnouncedOnce() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let heard = HeardAnnouncements(shared)

        for _ in 0..<2 {
            let queued = await model.queueDetectedCard(
                named: "A002", volumeID: "card-2", isCurrent: { true }, enqueue: { throw Refused() }
            )
            #expect(!queued)
        }

        #expect(model.shownAutoQueueFailure?.message == "A002 was not added to the queue. The card is empty.")
        #expect(heard.notices == [.cardNotQueued("A002")])
        #expect(heard.notices.first?.kind == .attention)
        #expect(heard.signals == [.attention])

        // Unplugging the card ends the message.
        model.handleConnectedVolumesUpdate([])
        #expect(model.shownAutoQueueFailure == nil)
        await model.waitForConnectedVolumesReconciliation()
    }

    /// The last card ends and its eject changes the list of drives, so no
    /// later pass tries this card.
    /// Plant: in `queueDetectedCard`, remove `|| isLeftOutForGood(...)`.
    @Test(arguments: [true, false])
    func aCardLeftOutWhenTheLastTransferEndsIsAnnounced(busy: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let heard = HeardAnnouncements(shared)
        shared.generalSettings.queueNewCardsAutomatically = true
        model.handleConnectedVolumesUpdate([ConnectedDrivesPresentation.Volume(
            name: "A002", url: folders.source, totalBytes: 64, freeBytes: 32,
            isRemovable: true, isInternal: false, volumeID: "card-2"
        )])
        await model.waitForConnectedVolumesReconciliation()

        let queued = await model.queueDetectedCard(named: "A002", volumeID: "card-2", isCurrent: { false }) {
            if busy { throw DriveAccessWorker.WorkerError.busy }
            throw Refused()
        }

        #expect(!queued)
        #expect(model.shownAutoQueueFailure?.cardName == "A002")
        #expect(heard.notices == [.cardNotQueued("A002")])
    }

    /// Plant: in `isLeftOutForGood`, always return true.
    @Test func aCardUnpluggedDuringTheAttemptIsNotAnnounced() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let heard = HeardAnnouncements(shared)
        shared.generalSettings.queueNewCardsAutomatically = true

        let queued = await model.queueDetectedCard(
            named: "A002", volumeID: "card-2", isCurrent: { false }, enqueue: { throw Refused() }
        )

        #expect(!queued)
        #expect(model.shownAutoQueueFailure == nil)
        #expect(heard.notices.isEmpty)
    }

    /// Plant: remove the `WorkerError.busy` check in `queueDetectedCard`.
    @Test func busyDriveChecksAreTriedAgainWithoutANotice() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let heard = HeardAnnouncements(shared)
        let attempts = Attempts()

        let queued = await model.queueDetectedCard(named: "A002", volumeID: "card-2", isCurrent: { true }) {
            attempts.count += 1
            if attempts.count < 3 { throw DriveAccessWorker.WorkerError.busy }
        }

        #expect(queued)
        #expect(attempts.count == 3)
        #expect(model.shownAutoQueueFailure == nil)
        #expect(heard.notices.isEmpty)
        #expect(heard.signals.isEmpty)
    }

    /// Plant: remove either `wasAdded` check in `queueDetectedCard`. Without
    /// the first the card is tried again, without the second it is announced.
    @Test(arguments: [true, false])
    func aCardAddedByHandDuringTheAttemptIsLeftAlone(busy: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let heard = HeardAnnouncements(shared)
        let attempts = Attempts()
        let volumeID = try #require(
            try folders.source.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        )

        let queued = await model.queueDetectedCard(named: "card", volumeID: volumeID, isCurrent: { true }) {
            attempts.count += 1
            if attempts.count == 1 {
                _ = try shared.enqueue(source: folders.source, destinations: [folders.primary])
                if busy { throw DriveAccessWorker.WorkerError.busy }
                throw Refused()
            }
        }

        #expect(!queued)
        #expect(attempts.count == 1)
        #expect(model.shownAutoQueueFailure == nil)
        #expect(heard.notices.isEmpty)
        #expect(heard.signals.isEmpty)
    }

    /// While the person's own **Add card** still reads the card, the automatic
    /// one is refused, and no transfer exists yet.
    /// Plant: in `queueDetectedCard`, remove the `CardAlreadyInQueue` catch.
    @Test func aCardThePersonIsAddingIsNotAnnounced() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let heard = HeardAnnouncements(shared)
        let card = try LocalTransferResource(url: folders.source)

        let queued = await model.queueDetectedCard(named: "A002", volumeID: "card-2", isCurrent: { true }) {
            try TransferSelectionPreparation.refuseWaitingCard(card, waiting: [], adding: [card.url])
        }

        #expect(!queued)
        #expect(model.shownAutoQueueFailure == nil)
        #expect(heard.notices.isEmpty)
        #expect(heard.signals.isEmpty)
    }

    /// Plant: keep only the newest failure, or clear them all on dismiss.
    @Test func everyCardLeftOutIsShownInTurn() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let heard = HeardAnnouncements(shared)

        for (name, volumeID) in [("A002", "card-2"), ("A003", "card-3")] {
            _ = await model.queueDetectedCard(
                named: name, volumeID: volumeID, isCurrent: { true }, enqueue: { throw Refused() }
            )
        }

        #expect(heard.notices == [.cardNotQueued("A002"), .cardNotQueued("A003")])
        #expect(model.shownAutoQueueFailure?.cardName == "A002")
        model.dismissAutoQueueFailure()
        #expect(model.shownAutoQueueFailure?.cardName == "A003")
        model.dismissAutoQueueFailure()
        #expect(model.shownAutoQueueFailure == nil)
    }

    /// Plant: return `autoQueueFailures.first` from `shownAutoQueueFailure`.
    @Test func addingTheCardByHandEndsTheMessage() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let (model, shared) = makeModel(folders)
        let volumeID = try #require(
            try folders.source.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
        )
        _ = await model.queueDetectedCard(
            named: "card", volumeID: volumeID, isCurrent: { true }, enqueue: { throw Refused() }
        )
        #expect(model.shownAutoQueueFailure != nil)

        _ = try shared.enqueue(source: folders.source, destinations: [folders.primary])
        #expect(model.shownAutoQueueFailure == nil)
    }
}
