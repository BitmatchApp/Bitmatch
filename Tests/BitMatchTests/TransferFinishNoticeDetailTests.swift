import Foundation
import Testing
@testable import BitMatch
import BitMatchEngine

/// What a finish notification says beyond its title: how many real backups
/// there are, and what went wrong.
struct TransferFinishNoticeDetailTests {
    private func body(
        _ state: OperationState, folders: Int = 1, independent: Int? = nil, priorFault: Bool = false
    ) -> String? {
        TransferFinishNotice.make(
            state: state, sourceName: "A001",
            destinations: (0..<folders).map { URL(fileURLWithPath: "/Volumes/Backup/\($0)") },
            issueCount: 0, kind: .standaloneFinish, priorSourceFault: priorFault,
            independentDestinationCount: independent
        )?.body
    }

    private let success = OperationState.completed(.init(success: true, message: ""))

    @Test func foldersOnOneDriveAreNotCountedAsSeparateBackups() {
        #expect(body(success, folders: 3, independent: 2)
            == "A001 is safe to erase. 3 folders verified. They count as 2 backups.")
        #expect(body(success, folders: 2, independent: 1)
            == "A001 is safe to erase. 2 folders verified. They count as 1 backup.")
    }

    @Test func separateOrUnrecordedBackupsKeepTheShortCount() {
        #expect(body(success, folders: 2, independent: 2) == "A001 is safe to erase. 2 backups verified.")
        #expect(body(success, folders: 2) == "A001 is safe to erase. 2 backups verified.")
    }

    @Test func drivesThatCannotBeToldApartAreOnlyCountedAsFolders() {
        #expect(body(success, folders: 2, independent: 0) == "A001 is safe to erase. 2 folders verified.")
    }

    /// Each unsafe ending says what happened, and always to keep the card.
    @Test func unsafeEndingsSayWhatHappened() throws {
        let attention = try #require(body(.completed(.init(success: false, message: ""))))
        let failed = try #require(body(.failed))
        let stopped = try #require(body(.cancelled))
        let earlierFault = try #require(body(success, priorFault: true))
        #expect(Set([attention, failed, stopped]).count == 3)
        #expect(failed.hasPrefix("The transfer failed."))
        #expect(stopped.hasPrefix("The transfer stopped before it finished."))
        #expect(earlierFault == attention)
        for text in [attention, failed, stopped, earlierFault] {
            #expect(text.hasSuffix("Do not erase the card."))
            #expect(text.contains("Open BitMatch"))
            #expect(!text.contains("safe to erase"))
        }
    }
}
