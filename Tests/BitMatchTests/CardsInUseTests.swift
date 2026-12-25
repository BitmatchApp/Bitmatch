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

    /// Card to SSD, then another folder on that SSD to a RAID.
    /// Plants: in `conflicts`, return true for every removable drive, or drop
    /// `isCard`; in `areSeparateFolders`, drop one `isWithin`, `lowercased()`
    /// or `isCameraFolder`.
    @Test func separateFoldersOnAnSSDStayAllowedButNotOnACard() {
        let ssd = facts("/Volumes/SSD", "SSD")
        func url(_ path: String) -> URL { URL(fileURLWithPath: path, isDirectory: true) }
        /// As a backup while `other` waits, and as a card while `other` is a backup.
        func allowed(_ path: String, _ other: String, card: Bool = false) -> [Bool] {
            [CardsInUse(sources: [place(other, "SSD")]).backupRefusal(url(path), facts: ssd, isCard: { _, _ in card }) == nil,
             CardsInUse(backups: [place(other, "SSD")]).sourceRefusal(url(path), facts: ssd, isCard: { _, _ in card }) == nil]
        }
        #expect(allowed("/Volumes/SSD/Day 2", "/Volumes/SSD/Day 1") == [true, true])
        #expect(allowed("/Volumes/SSD/Day 10", "/Volumes/SSD/Day 1") == [true, true])
        #expect(allowed("/Volumes/SSD/Day 2", "/Volumes/SSD/Day 1", card: true) == [false, false])
        // One inside the other, or the same folder.
        #expect(allowed("/Volumes/SSD/Day 1/A001", "/Volumes/SSD/Day 1") == [false, false])
        #expect(allowed("/Volumes/SSD/Day 1", "/Volumes/SSD/Day 1/A001") == [false, false])
        #expect(allowed("/Volumes/SSD/day 1", "/Volumes/SSD/Day 1") == [false, false])
        // The whole drive.
        #expect(allowed("/Volumes/SSD/Day 1", "/Volumes/SSD") == [false, false])
        #expect(allowed("/Volumes/SSD", "/Volumes/SSD/Day 1") == [false, false])
        // A camera's own folder, and a folder that is not found on the drive.
        #expect(allowed("/Volumes/SSD/Backup", "/Volumes/SSD/DCIM") == [false, false])
        #expect(allowed("/Volumes/SSD/Day 2", "/Volumes/OLD NAME/Day 1") == [false, false])
    }

    /// Plants: in `mayBeCard`, return false; drop the `isSmall` lines; or use
    /// the whole listing for every drive.
    @Test func aCardIsRecognizedAlsoWithABackupFolderOnIt() throws {
        let small: Int64 = 128 << 30, large: Int64 = 2 << 40
        func mayBeCard(_ root: URL, _ capacity: Int64, removable: Bool = false) -> Bool {
            let drive = BackupTargetPolicy.VolumeFacts(
                volumeRootPath: root.path, volumeID: "X", volumeName: nil, isRootFileSystem: false,
                isInternal: false, isRemovable: removable, isEjectable: true, isLocal: true)
            return CardsInUse.mayBeCard(root, drive, capacity: capacity)
        }
        let card = try CameraCardLayouts.goPro.build()
        defer { try? FileManager.default.removeItem(at: card) }
        _ = try folder("Backup", in: card)
        #expect(mayBeCard(card, small))
        #expect(mayBeCard(card, large))

        let drive = FileManager.default.temporaryDirectory.appendingPathComponent("cards-in-use-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: drive) }
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        // Nothing to go by, as on an iPad that may only open one folder.
        #expect(mayBeCard(drive, small))
        #expect(!mayBeCard(drive, large))
        #expect(mayBeCard(drive, large, removable: true))
        _ = try folder("Day 1", in: drive)
        #expect(!mayBeCard(drive, small))
        #expect(mayBeCard(drive, small, removable: true))
        #expect(!mayBeCard(drive, large, removable: true))
        // A copied clip, one folder down.
        try Data().write(to: drive.appendingPathComponent("Day 1/A001_C001.R3D"))
        #expect(!mayBeCard(drive, large))
        #expect(mayBeCard(drive, small))
    }

    /// BitMatch's own copies must not stop a later card in the same queue.
    /// Plants: in `mayBeCard`, drop `leavingOut` or the `genericMedia` line;
    /// in `leavingOut`, drop the `isCameraFolder` filter; in `init(records:)`,
    /// add to `copies` only for cards in the queue.
    @Test func copiesOnASmallSSDDoNotMakeItACard() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let ssd = folders.root.appendingPathComponent("ssd", isDirectory: true)
        func add(_ path: String) throws {
            let file = ssd.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        func mayBeCard(_ copies: [URL], removable: Bool = false) -> Bool {
            let drive = BackupTargetPolicy.VolumeFacts(
                volumeRootPath: BackupTargetPolicy.canonicalPath(ssd), volumeID: "SSD", volumeName: nil, isRootFileSystem: false,
                isInternal: false, isRemovable: removable, isEjectable: true, isLocal: true)
            return CardsInUse.mayBeCard(ssd, drive, copies: copies, capacity: 500_000_000_000)
        }
        try add("Video/A001/clip.mov")
        #expect(!mayBeCard([]))
        #expect(mayBeCard([], removable: true))

        try add("Day 1/A001/A001_C001.R3D")
        let day1 = ssd.appendingPathComponent("Day 1", isDirectory: true)
        #expect(mayBeCard([]))
        #expect(!mayBeCard([day1]))
        // The whole drive as an earlier backup says nothing about its folders.
        #expect(mayBeCard([ssd]))

        // The journal still knows the folder when its card is finished.
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let id = try journal.enqueue(sourceURL: folders.source, destinationURLs: [day1], verificationMode: .standard,
                                     cameraSettings: .init(), reportSettings: .init())
        try journal.fail(id: id, summary: "Done")
        let inUse = CardsInUse(records: journal.records, except: nil)
        #expect(inUse.backups.isEmpty)
        #expect(!mayBeCard(inUse.copies.flatMap(\.urls)))

        // Clips that BitMatch did not put there still count.
        try add("A002/A002_C001.R3D")
        #expect(mayBeCard([day1]))
        try FileManager.default.removeItem(at: ssd.appendingPathComponent("A002"))
        try add("DCIM/100GOPRO/GX010001.MP4")
        #expect(mayBeCard([day1, ssd.appendingPathComponent("DCIM", isDirectory: true)]))
    }

    /// The last check before each copy of a queue that 0.3.3 saved.
    /// Plant: in `conflicts`, return true for every removable drive.
    @Test func aSavedChainThroughAnSSDPassesTheLastCheck() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let ssd = try folder("ssd", in: folders.root)
        let today = try folder("today", in: ssd), yesterday = try folder("yesterday", in: ssd)
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        for (source, backup) in [(folders.source, today), (yesterday, folders.primary)] {
            _ = try journal.enqueue(sourceURL: source, destinationURLs: [backup], verificationMode: .standard,
                                    cameraSettings: .init(), reportSettings: .init())
        }
        let records = journal.records
        try #require(records.count == 2)
        for record in records {
            let inUse = CardsInUse(records: records, except: record.id)
            let drive = facts(BackupTargetPolicy.canonicalPath(ssd), record.source.volumeID)
            for backup in record.destinations where backup.url.path.contains("/ssd/") {
                #expect(inUse.backupRefusal(backup.url, facts: drive, isCard: { _, _ in false }) == nil)
                #expect(inUse.backupRefusal(backup.url, facts: drive, isCard: { _, _ in true }) != nil)
            }
            if record.source.url.path.contains("/ssd/") {
                #expect(inUse.sourceRefusal(record.source.url, facts: drive, isCard: { _, _ in false }) == nil)
            }
        }
    }

    /// Plant: in `conflicts`, treat a fixed disk like a removable drive.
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

    /// The drive was moved ahead of a card that is still to be copied onto it.
    /// Plant: in `processNextQueuedTransfer`, ignore `sourceWaits`.
    @Test func aDriveWaitsForTheCardsStillToBeCopiedOntoIt() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let drive = try folder("drive", in: folders.root)
        let backup = try folder("backup", in: drive)
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        for (source, destination) in [(drive, folders.primary), (folders.source, backup)] {
            _ = try journal.enqueue(sourceURL: source, destinationURLs: [destination], verificationMode: .standard,
                                    cameraSettings: .init(), reportSettings: .init())
        }
        let operations = RecordingFileOperations()
        let app = SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations: operations),
            transferJournal: journal, projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks())
        app.startQueue()
        #expect(await waitUntil(timeout: .seconds(20)) { app.queueMessage?.contains("Move those cards up") == true })
        #expect(!app.queueIsRunning)
        #expect(journal.records.allSatisfy { $0.state == .queued })
        #expect(await operations.starts.isEmpty)
    }
}
