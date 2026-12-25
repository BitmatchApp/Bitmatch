import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// A card in the queue must not hold another card's backup. It could be erased
/// with it. Drives are made-up facts here, folders are temporary.
@MainActor
@Suite(.serialized)
struct CardsInUseTests {
    private func facts(_ root: String, _ id: String?, removable: Bool = true) -> CardsInUse.Facts {
        { _ in
            BackupTargetPolicy.VolumeFacts(
                volumeRootPath: root, volumeID: id, volumeName: nil, isRootFileSystem: false,
                isInternal: !removable, isRemovable: removable, isEjectable: removable, isLocal: true)
        }
    }

    private func place(_ path: String, _ id: String?) -> CardsInUse.Place {
        .init(urls: [URL(fileURLWithPath: path, isDirectory: true)], volumeID: id)
    }

    /// Plant: in `sharesVolume`, compare only the paths.
    @Test func onlyTheSameCardOrDriveIsRefused() {
        let inUse = CardsInUse(sources: [place("/Volumes/A001/DCIM", "CARD")],
                               backups: [place("/Volumes/SHUTTLE/Day 1", "SSD")])
        let onCard = URL(fileURLWithPath: "/Volumes/A001/Backup", isDirectory: true)
        #expect(inUse.backupRefusal(onCard, facts: facts("/Volumes/A001", "CARD")) != nil)
        // The card is gone, and another drive has its name.
        #expect(inUse.backupRefusal(onCard, facts: facts("/Volumes/A001", "OTHER")) == nil)
        // Same card, now under another name.
        let renamed = URL(fileURLWithPath: "/Volumes/A001 1", isDirectory: true)
        #expect(inUse.backupRefusal(renamed, facts: facts("/Volumes/A001 1", "CARD")) != nil)
        // No ID, or nothing readable: the path decides.
        #expect(inUse.backupRefusal(onCard, facts: facts("/Volumes/A001", nil)) != nil)
        #expect(inUse.backupRefusal(onCard, facts: { _ in nil }) != nil)

        let shuttle = URL(fileURLWithPath: "/Volumes/SHUTTLE", isDirectory: true)
        #expect(inUse.sourceRefusal(shuttle, facts: facts("/Volumes/SHUTTLE", "SSD")) != nil)
        // Several cards share one backup drive.
        #expect(inUse.backupRefusal(shuttle, facts: facts("/Volumes/SHUTTLE", "SSD")) == nil)
        #expect(inUse.sourceRefusal(onCard, facts: facts("/Volumes/A001", "CARD")) == nil)
    }

    /// Plant: in `isRemovable`, always return true.
    @Test func separateFoldersOnAFixedDiskStayAllowed() {
        let disk = facts("/", "MAC", removable: false)
        let inUse = CardsInUse(sources: [place("/Users/me/Card", "MAC")], backups: [place("/Users/me/Backup", "MAC")])
        #expect(inUse.backupRefusal(URL(fileURLWithPath: "/Users/me/Other"), facts: disk) == nil)
        #expect(inUse.sourceRefusal(URL(fileURLWithPath: "/Users/me/Other"), facts: disk) == nil)
        #expect(inUse.backupRefusal(URL(fileURLWithPath: "/Users/me/Card/Backup"), facts: disk) != nil)
        #expect(inUse.sourceRefusal(URL(fileURLWithPath: "/Users/me"), facts: disk) != nil)
    }

    private func folder(_ name: String, in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(name.utf8).write(to: url.appendingPathComponent("\(name).mov"))
        return url
    }

    private func app(_ folders: CoordinatorFolders, _ journal: LocalTransferJournal) -> SharedAppCoordinator {
        SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks())
    }

    /// Plant: in `addBackupsPrepared` or `chooseSourcePrepared`, drop `inUse`.
    @Test func setupRefusesACardInTheQueueAsABackupAndTheReverse() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let onCard = try folder("on-card", in: folders.source)
        let holdsBackup = try folder("drive", in: folders.root)
        let backup = try folder("backup", in: holdsBackup)
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let waiting = try journal.enqueue(
            sourceURL: folders.source, destinationURLs: [backup], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        let app = app(folders, journal)

        #expect(try await app.addBackupsPrepared([onCard], worker: app.selectionWorker, jobKey: "test.backup").count == 1)
        #expect(app.destinationURLs.isEmpty)
        #expect(try await app.chooseSourcePrepared(holdsBackup, worker: app.selectionWorker, jobKey: "test.source").count == 1)
        #expect(app.sourceURL == nil)

        try app.removeQueuedTransfer(waiting)
        #expect(try await app.addBackupsPrepared([onCard], worker: app.selectionWorker, jobKey: "test.backup").isEmpty)
        #expect(app.destinationURLs == [onCard])
    }

    /// A failed card is not in the queue, so it can be chosen as a backup.
    /// Plant: in `retryTransferPrepared`, ignore the refusal.
    @Test func aFailedCardThatHoldsABackupNowCannotBeRetriedYet() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let failedCard = try folder("failed-card", in: folders.root)
        let onCard = try folder("on-card", in: failedCard)
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let failed = try journal.enqueue(
            sourceURL: failedCard, destinationURLs: [folders.primary], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        try journal.fail(id: failed, summary: "Card failed")
        let waiting = try journal.enqueue(
            sourceURL: folders.source, destinationURLs: [onCard], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        let app = app(folders, journal)

        #expect(await app.retryTransferPrepared(failed) == nil)
        #expect(app.takeRetryRefusal()?.contains("backup drive that the queue is using") == true)
        #expect(Set(journal.records.map(\.id)) == [failed, waiting])
        #expect(!app.queueIsRunning)
    }

    /// The other card can join the queue after the backup was chosen.
    /// Plant: in `processNextQueuedTransfer`, drop `inUse`.
    @Test func aCopyOntoAWaitingCardDoesNotStart() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let waitingCard = try folder("waiting-card", in: folders.root)
        let onCard = try folder("on-card", in: waitingCard)
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let first = try journal.enqueue(
            sourceURL: folders.source, destinationURLs: [onCard], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        let second = try journal.enqueue(
            sourceURL: waitingCard, destinationURLs: [folders.primary], verificationMode: .standard,
            cameraSettings: .init(), reportSettings: .init())
        let operations = RecordingFileOperations()
        let app = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks())
        app.startQueue()
        #expect(await waitUntil(timeout: .seconds(20)) { app.queuePausedRecordID == first })
        #expect(journal.records.first { $0.id == first }?.state == .failed)
        #expect(journal.records.first { $0.id == second }?.state == .queued)
        #expect(await operations.starts.isEmpty)
    }
}
