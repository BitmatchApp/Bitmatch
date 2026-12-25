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

    /// Plant: remove the `WorkerError.busy` catch in `queueDetectedCard`.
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

    /// Plant: return `autoQueueFailure` directly from `shownAutoQueueFailure`.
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
