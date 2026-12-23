import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// Cameras give every card the same volume name, so the second card of the
/// day mounts where the first one was.
struct ReusedCardNameQueueTests {
    private typealias Presentation = ConnectedDrivesPresentation

    private func candidates(cardID: String?, finishedID: String?) -> [String] {
        let card = Presentation.Volume(
            name: "NO NAME", url: URL(fileURLWithPath: "/Volumes/NO NAME"),
            totalBytes: 128_000_000_000, freeBytes: 0, isRemovable: true, isInternal: false,
            volumeID: cardID, cameraName: "Sony"
        )
        return Presentation.queueCandidates(
            volumes: [card], sourceURL: nil,
            destinationURLs: [URL(fileURLWithPath: "/Volumes/Backup")], queuedSourceURLs: [],
            finishedSources: [(url: URL(fileURLWithPath: "/Volumes/NO NAME"), volumeID: finishedID)]
        ).map(\.displayName)
    }

    @Test func aDifferentCardAtAFinishedCardsPathIsOffered() {
        #expect(candidates(cardID: "second", finishedID: "first") == ["NO NAME"])
    }

    @Test func theFinishedCardItselfIsNotOfferedAgain() {
        #expect(candidates(cardID: "first", finishedID: "first").isEmpty)
    }

    @Test func anUnknownIdentityIsTreatedAsTheSameCard() {
        #expect(candidates(cardID: nil, finishedID: "first").isEmpty)
        #expect(candidates(cardID: "second", finishedID: nil).isEmpty)
    }

    /// A card still waiting or copying keeps its path whatever is mounted there.
    @Test func aWaitingCardsPathStaysTaken() {
        let card = Presentation.Volume(
            name: "NO NAME", url: URL(fileURLWithPath: "/Volumes/NO NAME"),
            totalBytes: nil, freeBytes: nil, isRemovable: true, isInternal: false,
            volumeID: "second", cameraName: "Sony"
        )
        #expect(Presentation.queueCandidates(
            volumes: [card], sourceURL: nil, destinationURLs: [],
            queuedSourceURLs: [URL(fileURLWithPath: "/Volumes/NO NAME")]
        ).isEmpty)
    }

    /// The same rule through a real queue: the coordinator decides which saved
    /// cards are finished. The newest card is the queue's template, so both
    /// orders matter. There is no `await` after `startQueue()`, so no copy
    /// begins and the state cannot change while it is read.
    @MainActor
    @Test(arguments: [true, false])
    func aRunningQueueOffersOnlyADifferentCardAtAFinishedPath(finishedCardIsNewest: Bool) throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let coordinator = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
            projectStore: InMemoryPhotographerJobStore(),
            defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks()
        )
        let journal = coordinator.transferJournal
        let waitingCard = folders.root.appendingPathComponent("waiting-card", isDirectory: true)
        try FileManager.default.createDirectory(at: waitingCard, withIntermediateDirectories: true)
        try Data("waiting".utf8).write(to: waitingCard.appendingPathComponent("B.ARW"))

        if finishedCardIsNewest {
            try coordinator.enqueue(source: waitingCard, destinations: [folders.primary])
        }
        let finishedID = try coordinator.enqueue(source: folders.source, destinations: [folders.primary])
        try journal.markRunning(id: finishedID)
        try journal.finish(id: finishedID, results: [], summary: "Interrupted", hadIssues: true)
        if !finishedCardIsNewest {
            try coordinator.enqueue(source: waitingCard, destinations: [folders.primary])
        }
        let finished = try #require(journal.records.first { $0.id == finishedID })
        try #require(!finished.state.showsInQueue)
        try #require((journal.records.first?.id == finishedID) == finishedCardIsNewest)
        let finishedVolumeID = try #require(finished.source.volumeID)

        coordinator.startQueue()
        defer { coordinator.stopQueueAfterCurrentTransfer() }
        try #require(coordinator.queueIsRunning)

        func offered(at url: URL, volumeID: String?) -> [URL] {
            coordinator.queueCandidates(volumes: [Presentation.Volume(
                name: "NO NAME", url: url, totalBytes: nil, freeBytes: nil,
                isRemovable: true, isInternal: false, volumeID: volumeID, cameraName: "Sony"
            )]).map(\.url)
        }
        #expect(offered(at: folders.source, volumeID: "another-card") == [folders.source])
        #expect(offered(at: folders.source, volumeID: finishedVolumeID).isEmpty)
        #expect(offered(at: folders.source, volumeID: nil).isEmpty)
        #expect(offered(at: waitingCard, volumeID: "another-card").isEmpty)
    }
}
