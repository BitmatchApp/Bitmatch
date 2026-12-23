import Foundation
import Testing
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
}
