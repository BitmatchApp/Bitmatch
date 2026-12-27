import Foundation
import PDFKit
import Testing
import BitMatchEngine
@testable import BitMatch

/// Unplugging a verified card, or reopening the app, is not a problem with the
/// card. Changed files are. Neither may ever read as safe to erase.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(3)))
struct VerifiedAtTransferTests {
    private struct Run {
        let folders: CoordinatorFolders
        let card: URL
        let journal: LocalTransferJournal
        let app: SharedAppCoordinator
        let id: UUID
    }

    private func app(_ folders: CoordinatorFolders, _ journal: LocalTransferJournal) -> SharedAppCoordinator {
        SharedAppCoordinator(
            platformManager: RecordingPlatformManager(fileOperations:
                TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: journal, defaults: folders.defaults,
            physicalDiskIdentityProvider: SharedProjectFixture.DistinctFixtureDisks(),
            sourceEjectability: { _ in true })
    }

    private func verifiedRun() async throws -> Run {
        let folders = try CoordinatorFolders()
        let journal = LocalTransferJournal(fileURL: folders.journalURL)
        let app = app(folders, journal)
        let card = try folders.physicalCardRoot()
        app.destinationURLs = [folders.primary]
        app.verificationMode = .standard
        app.generateASCMHL = false
        app.reportSettings.makeReport = false
        app.sourceURL = card
        try #require(await waitUntil(timeout: .seconds(25)) { app.transferReadiness.isReady && !app.isAnalysingSource })
        await app.startOperation()
        let record = try #require(journal.records.first)
        try #require(record.state == .completed)
        try #require(await waitUntil(timeout: .seconds(10)) { app.hasLiveCardCheck(record.id) })
        return Run(folders: folders, card: card, journal: journal, app: app, id: record.id)
    }

    private func row(_ app: SharedAppCoordinator, _ id: UUID) throws -> QueueSessionRow {
        try #require(app.queuePresentation.rows.first { $0.id == id })
    }

    @Test func anUnmountedCardTurnsGray() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        #expect(try row(run.app, run.id).safetyState == .safeToErase)
        let volume = try #require(run.journal.records.first?.source.volumeID)
        run.app.markQueueSourceRemoved(volumeID: volume)
        #expect(try row(run.app, run.id).liveHold == .notConnected)
        #expect(try row(run.app, run.id).safetyState != .safeToErase)
        #expect(!run.app.hasLiveCardCheck(run.id))
        #expect(await run.app.recheckCard(run.id) == false)
        #expect(try row(run.app, run.id).action != .eject)
        #expect(run.app.queuePresentation.ejectableCardIDs.isEmpty)
    }

    /// Notification Center may not go on saying "safe to erase" about a card
    /// that changed. Unplugging it takes nothing back.
    /// Plant: don't call `onChangedCard` in `markChanged`.
    @Test(arguments: [true, false])
    func theNoticeGoesWhenTheClaimEnds(changes: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let center = ListedNotices()
        let notifier = run.app.transferNotifier
        notifier.center = center
        notifier.appIsInFront = { false }
        let record = try #require(run.journal.records.first)
        notifier.post(try #require(TransferFinishNotice.make(record: record, kind: .standaloneFinish)))
        #expect(await waitUntil(timeout: .seconds(10)) { center.names == [TransferFinishNotice.name(card: run.id)] })

        if changes {
            try Data("new".utf8).write(to: run.card.appendingPathComponent("B.ARW"))
            #expect(await waitUntil(timeout: .seconds(15)) {
                _ = await run.app.recheckCard(run.id)
                return run.journal.liveChecks[run.id] == nil
            })
            #expect(await waitUntil(timeout: .seconds(10)) { center.names.isEmpty })
        } else {
            run.app.markQueueSourceRemoved(volumeID: try #require(record.source.volumeID))
            #expect(!run.app.hasLiveCardCheck(run.id))
            try await Task.sleep(for: .milliseconds(200))
            #expect(center.names == [TransferFinishNotice.name(card: run.id)])
        }
    }

    /// Reading the card again, or another card with its name, is no warning.
    /// Writing onto it is, and that survives a relaunch.
    /// Plant: in `retireChecksUsed`, drop the `isSameVolume` branch.
    @Test(arguments: [false, true])
    func onlyWritingOntoTheCardBringsTheWarningBack(writes: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let other = run.folders.root.appendingPathComponent("other-card")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data("other".utf8).write(to: other.appendingPathComponent("C.ARW"))
        let job = try run.journal.enqueue(
            sourceURL: writes ? other : run.card, destinationURLs: [writes ? run.card : run.folders.secondary],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        try run.journal.markRunning(id: job)
        #expect(try row(run.app, run.id).liveHold == (writes ? nil : .notConnected))
        #expect(run.journal.changedIDs.contains(run.id) == writes)
        #expect(try row(run.app, run.id).safetyState != .safeToErase)
        #expect(!run.app.queuePresentation.ejectableCardIDs.contains(run.id))
    }

    @Test(arguments: [true, false])
    func aCheckThatCannotReadTheCardAsksWhetherItWasUnplugged(unplugged: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        run.journal.isUnmounted = { _, _ in unplugged }
        try FileManager.default.moveItem(at: run.card, to: run.folders.root.appendingPathComponent("away"))
        #expect(await waitUntil(timeout: .seconds(15)) {
            _ = await run.app.recheckCard(run.id)
            return run.journal.liveChecks[run.id] == nil
        })
        #expect(try row(run.app, run.id).liveHold == (unplugged ? .notConnected : nil))
        #expect(try row(run.app, run.id).statusTint == (unplugged ? .gray : .amber))
        #expect(try row(run.app, run.id).safetyState != .safeToErase)
    }

    /// A backup went offline, and the card has a new clip. Clips that are only
    /// gone from a safe card are no reason for a warning.
    /// Plant: in `recheck`, drop `sawChangedCard`, or answer it for any error.
    @Test(arguments: [true, false])
    func anOfflineBackupDoesNotHideAChangedCard(newClip: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        // Only the check below may see what happens here.
        run.journal.stopWatchingFiles(run.id)
        run.journal.isUnmounted = { _, _ in true }
        if newClip {
            try Data("new".utf8).write(to: run.card.appendingPathComponent("B.ARW"))
        } else {
            try FileManager.default.removeItem(at: run.card.appendingPathComponent("A.ARW"))
        }
        try FileManager.default.removeItem(at: run.folders.primary)
        #expect(await run.journal.recheck(run.id, using: run.app.selectionWorker) == false)
        #expect(run.journal.changedIDs.contains(run.id) == newClip)
        #expect(run.journal.notConnectedIDs.contains(run.id) != newClip)
        #expect(try row(run.app, run.id).liveHold == (newClip ? nil : .notConnected))
    }

    @Test(arguments: [false, true])
    func reopeningTheAppIsQuietUnlessTheCardHadChanged(changed: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        if changed {
            // Even with the card reported gone, a seen change stays a change.
            run.journal.isUnmounted = { _, _ in true }
            try Data("new".utf8).write(to: run.card.appendingPathComponent("B.ARW"))
            #expect(await waitUntil(timeout: .seconds(15)) {
                _ = await run.app.recheckCard(run.id)
                return run.journal.liveChecks[run.id] == nil
            })
            #expect(try row(run.app, run.id).statusTint == .amber)
            let volume = try #require(run.journal.records.first?.source.volumeID)
            run.app.markQueueSourceRemoved(volumeID: volume)
            #expect(try row(run.app, run.id).statusTint == .amber)
        }
        // The live journal keeps its lock, so reopen from a copy.
        let folder = run.folders.root.appendingPathComponent("reopened", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let saved = folder.appendingPathComponent(run.folders.journalURL.lastPathComponent)
        try FileManager.default.copyItem(at: run.folders.journalURL, to: saved)
        let session = run.journal.queueSessionFileURL
        try FileManager.default.copyItem(at: session, to: folder.appendingPathComponent(session.lastPathComponent))
        let reopened = app(run.folders, LocalTransferJournal(fileURL: saved))
        let restored = try row(reopened, run.id)
        #expect(restored.liveHold == (changed ? nil : .notConnected))
        #expect(restored.statusTint == (changed ? .amber : .gray))
        #expect(restored.safetyState != .safeToErase)
        #expect(!reopened.hasLiveCardCheck(run.id))
    }

    /// "Clear finished" removes the row and the file of the queue. The card is
    /// still a changed one, so a PDF made after a restart must still say it.
    /// Plant: at launch, read the changed cards only from the saved queue.
    @Test func aChangedCardIsRememberedAfterItsRowWasCleared() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        try Data("new".utf8).write(to: run.card.appendingPathComponent("B.ARW"))
        #expect(await waitUntil(timeout: .seconds(15)) {
            _ = await run.app.recheckCard(run.id)
            return run.journal.liveChecks[run.id] == nil
        })
        try #require(run.journal.changedIDs.contains(run.id))
        run.app.clearFinishedQueueRows()
        #expect(run.app.queueSessionRecordIDs.isEmpty)
        #expect(run.journal.loadQueueSession() == nil)

        // The live journal keeps its lock, so reopen from a copy.
        let folder = run.folders.root.appendingPathComponent("reopened", isDirectory: true)
        let saved = try FileManager.default.contentsOfDirectory(at: run.folders.root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for file in saved {
            try FileManager.default.copyItem(at: file, to: folder.appendingPathComponent(file.lastPathComponent))
        }
        let journal = LocalTransferJournal(
            fileURL: folder.appendingPathComponent(run.folders.journalURL.lastPathComponent))
        let reopened = app(run.folders, journal)
        #expect(reopened.queuePresentation.rows.isEmpty)
        #expect(journal.records.contains { $0.id == run.id })
        #expect(journal.changedIDs.contains(run.id))
        let record = try #require(journal.records.first { $0.id == run.id })
        let csv = String(decoding: try journal.historyDocument(for: record, asCSV: true).data, as: UTF8.self)
        #expect(csv.contains("\"savedVerdict\",\"Keep the card\""))
        #expect(csv.contains("\"savedSafeToErase\",\"false\""))
    }

    enum BackupCheckEnd: CaseIterable, Sendable { case changedClip, missingClip, unreadableClip, touchedClip, changedMetadata, driveLeft }

    /// "Check a backup" in History. Its row was cleared, so no live check of
    /// the card can notice the damage first.
    /// Plant: in `noteFailedBackupCheck`, return at once, or return in `default`.
    @Test(arguments: BackupCheckEnd.allCases)
    func aFailedBackupCheckIsRemembered(end: BackupCheckEnd) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        run.app.clearFinishedQueueRows()
        run.app.sourceURL = nil
        run.app.sourceURL = run.card
        try #require(await waitUntil(timeout: .seconds(15)) { run.app.alreadyBackedUpLine != nil })
        let record = try #require(run.journal.records.first { $0.id == run.id })
        let plan = try BackupRecoveryPlan(record: record, index: 0)
        let clip = URL(fileURLWithPath: try #require(record.results.first?.destinationPath))
        switch end {
        case .missingClip: try FileManager.default.removeItem(at: clip)
        case .unreadableClip: try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: clip.path)
        case .changedClip, .touchedClip, .changedMetadata, .driveLeft: try Data("diff".utf8).write(to: clip)
        }
        var failure: (any Error)?
        do { try plan.check() } catch { failure = error }
        // A touch cannot be timed here. The engine's own tests cover it.
        if end == .touchedClip { failure = BackupRecoveryError.touched("A.ARW") }
        // Finder rewrites this file next to a clip that somebody tags.
        if end == .changedMetadata { failure = BackupRecoveryError.changed("DCIM/._A.ARW") }
        let found = try #require(failure)
        if end == .driveLeft { try FileManager.default.removeItem(at: run.folders.primary) }

        await run.journal.noteFailedBackupCheck(run.id, backup: 0, error: found)

        let kept = ![.driveLeft, .touchedClip, .changedMetadata].contains(end)
        #expect(run.journal.changedIDs.contains(run.id) == kept)
        #expect(run.journal.loadChangedCards().contains(run.id) == (kept && end != .unreadableClip))
        #expect(run.journal.laterCheckFailed(run.id) == kept)
        #expect((run.app.alreadyBackedUpLine?.hasPrefix("Backed up before") != true) == kept)
        let csv = String(decoding: try run.journal.historyDocument(for: record, asCSV: true).data, as: UTF8.self)
        #expect(csv.contains("\"savedSafeToErase\",\"false\"") == kept)
    }

    /// Finder's own files are small. A recording can have such a name too.
    /// Plant: in `noteFailedBackupCheck`, go by the name alone.
    @Test(arguments: [Int64(4_096), 900_000])
    func aDamagedRecordingNamedLikeAFinderFileIsRemembered(size: Int64) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let index = try #require(run.journal.records.firstIndex { $0.id == run.id })
        var record = run.journal.records[index]
        record.results.append(ResultRow(path: run.card.appendingPathComponent("._interview.wav").path,
            status: ResultOutcome.verified.statusText, size: size, checksum: nil, destination: nil))
        #expect(LocalTransferJournal.isFinderMetadata("._interview.wav", in: record) == (size < 65_536))
        #expect(!LocalTransferJournal.isFinderMetadata("A.ARW", in: record))
        // Finder's view files can be large, and nobody records one.
        record.results.append(ResultRow(path: run.card.appendingPathComponent(".DS_Store").path,
            status: ResultOutcome.verified.statusText, size: size, checksum: nil, destination: nil))
        #expect(LocalTransferJournal.isFinderMetadata(".DS_Store", in: record))
    }

    /// Why a verified card stops being safe to erase.
    enum Cause: CaseIterable, Sendable {
        case newClip, reusedCard, changedBackup, missingBackupClip
        case touchedBackup, deletedClip, unreadableCard, transferOntoTheCard

        /// Later reports keep saying it only after a check saw a difference.
        /// Deleting the clips of a safe card is what it is safe for.
        var isKept: Bool {
            switch self {
            case .newClip, .reusedCard, .changedBackup, .missingBackupClip: true
            case .touchedBackup, .deletedClip, .unreadableCard, .transferOntoTheCard: false
            }
        }
    }

    /// The row asks to keep the card in every case. The mark that stays after
    /// the row is cleared needs a real difference.
    /// Plant: in `saveChangedCards`, save `changedIDs`.
    @Test(arguments: Cause.allCases)
    func onlyARealChangeIsRememberedForGood(cause: Cause) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let clip = run.card.appendingPathComponent("A.ARW")
        let newClip = run.card.appendingPathComponent("B.ARW")
        let backup = URL(fileURLWithPath: try #require(run.journal.records.first?.results.first?.destinationPath))
        run.journal.isUnmounted = { _, _ in false }
        switch cause {
        case .newClip:
            try Data("new".utf8).write(to: newClip)
        case .reusedCard:
            // The new one first, so that no check sees only the deletion.
            try Data("new".utf8).write(to: newClip)
            try FileManager.default.removeItem(at: clip)
        case .changedBackup:
            try Data("diff".utf8).write(to: backup)
        case .touchedBackup:
            // Like a tag set in Finder.
            try #require(setxattr(backup.path, "com.bitmatch.test", "1", 1, 0, 0) == 0)
        case .missingBackupClip:
            try FileManager.default.removeItem(at: backup)
        case .deletedClip:
            try FileManager.default.removeItem(at: clip)
        case .unreadableCard:
            try FileManager.default.moveItem(at: run.card, to: run.folders.root.appendingPathComponent("away"))
        case .transferOntoTheCard:
            let other = run.folders.root.appendingPathComponent("other-card")
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            try Data("other".utf8).write(to: other.appendingPathComponent("C.ARW"))
            let job = try run.journal.enqueue(
                sourceURL: other, destinationURLs: [run.card],
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
            try run.journal.markRunning(id: job)
        }
        #expect(await waitUntil(timeout: .seconds(15)) {
            _ = await run.app.recheckCard(run.id)
            return run.journal.liveChecks[run.id] == nil
        })
        #expect(try row(run.app, run.id).safetyState != .safeToErase)
        #expect(run.journal.changedIDs.contains(run.id))
        #expect(run.journal.loadChangedCards().contains(run.id) == cause.isKept)
    }

    /// The verdict is being saved: the last check has ended.
    /// Plant: in `startOperation`, drop the call of `watchFiles`.
    @Test func aChangeWhileTheVerdictIsSavedIsNoticed() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let newClip = try folders.physicalCardRoot().appendingPathComponent("B.ARW")
        let journal = LocalTransferJournal(fileURL: folders.journalURL, beforeFinish: { _ in
            try Data("new".utf8).write(to: newClip)
            // Long enough that watching from here on would miss it.
            Thread.sleep(forTimeInterval: 1.5)
        })
        let app = app(folders, journal)
        try await folders.runCard(in: app, .direct)
        let id = try #require(journal.records.first?.id)
        #expect(await waitUntil(timeout: .seconds(15)) { journal.changedIDs.contains(id) })
        #expect(try row(app, id).safetyState != .safeToErase)
    }

    /// The last check is still running and has passed the file already.
    /// Plant: in `watchFiles`, do not remember an early event.
    @Test func aChangeDuringTheLastCheckIsNoticed() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let record = try #require(run.journal.records.first)
        let removed = run.journal.liveChecks.removeValue(forKey: run.id)
        let check = try #require(removed)
        run.journal.stopWatchingFiles(run.id)
        run.journal.watchFiles(of: record, using: run.app.selectionWorker)
        try Data("new".utf8).write(to: run.card.appendingPathComponent("B.ARW"))
        try await Task.sleep(for: .milliseconds(1_500))
        run.journal.liveChecks[run.id] = check
        run.journal.observeVerifiedFiles(run.id, using: run.app.selectionWorker)
        #expect(await waitUntil(timeout: .seconds(15)) { run.journal.changedIDs.contains(run.id) })
    }

    @MainActor private final class Looks { var count = 0 }

    /// Another computer can change a file on a share, and this Mac gets no
    /// file event for it.
    /// Plant: in `LiveCardObservation.init`, drop the `isOnShare` block.
    @Test(arguments: [true, false])
    func onlyABackupOnAShareIsLookedAtNowAndThen(onShare: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let record = try #require(run.journal.records.first)
        let looks = Looks()
        let observation = LiveCardObservation(
            record: record, sharePause: .milliseconds(20),
            isOnShare: { onShare && $0.path.contains(run.folders.primary.lastPathComponent) }
        ) { event in if !event { looks.count += 1 } }
        if onShare {
            #expect(await waitUntil(timeout: .seconds(10)) { looks.count >= 2 })
        } else {
            try await Task.sleep(for: .milliseconds(300))
            observation.appBecameActive(after: .zero)
            #expect(looks.count == 0)
        }
        withExtendedLifetime(observation) {}
    }

    /// Plant: in `lookAgain`, look every time.
    @Test func openingBitMatchLooksAtAShareAgainButNotEveryTime() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let record = try #require(run.journal.records.first)
        let looks = Looks()
        let observation = LiveCardObservation(record: record, isOnShare: { _ in true }) { event in
            if !event { looks.count += 1 }
        }
        observation.appBecameActive()
        #expect(looks.count == 0)
        observation.appBecameActive(after: .zero)
        #expect(looks.count == 1)
    }

    /// Without file events, the card and the local backups are looked at as
    /// often as in a run without a share.
    /// Plant: in `LiveCardObservation.init`, keep the timer of the share.
    @Test func aRunWithAShareIsLookedAtOftenWhenThereAreNoFileEvents() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let record = try #require(run.journal.records.first)
        let looks = Looks()
        let observation = LiveCardObservation(
            record: record, isOnShare: { _ in true }, usesEvents: false, eventlessPause: .milliseconds(20)
        ) { event in if !event { looks.count += 1 } }
        #expect(await waitUntil(timeout: .seconds(10)) { looks.count >= 2 })
        withExtendedLifetime(observation) {}
    }

    enum ShareOutage: CaseIterable, Sendable { case short, serverGone, staysUnreadable }

    /// A share often fails for a moment after the Mac wakes. The row may not
    /// say "Safe to erase" meanwhile, and gets it back only after a good check.
    /// Plant: in `recheck`, do not call `checkAgain`; for `serverGone`, ignore
    /// `isShareGone`.
    @Test(arguments: ShareOutage.allCases)
    func aShortOutageOfAShareIsNotAChange(outage: ShareOutage) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let id = run.id
        let record = try #require(run.journal.records.first)
        run.journal.isUnmounted = { _, _ in false }
        run.journal.isShareGone = { _ in outage == .serverGone }
        run.journal.sharePauses = [.milliseconds(200), .milliseconds(200)]
        // Nothing else asks for a check during this test.
        run.journal.observations[id] = LiveCardObservation(record: record, isOnShare: { _ in true }) { _ in }
        let reads = Locked(0)
        run.journal.liveChecks[id] = LiveCardCheck { _, _ in
            let read = reads.value + 1
            reads.set(read)
            if outage != .short || read < 3 { throw POSIXError(.ETIMEDOUT) }
            return true
        }
        #expect(await run.journal.recheck(id, using: run.app.selectionWorker, background: true) == false)
        #expect(run.journal.canRecheck(id))
        #expect(!run.journal.hasLiveCheck(id))
        #expect(try row(run.app, id).safetyState != .safeToErase)
        #expect(await waitUntil(timeout: .seconds(20)) { run.journal.pendingChecks[id] == nil })
        #expect(reads.value == 3)
        #expect(run.journal.hasLiveCheck(id) == (outage == .short))
        #expect(run.journal.changedIDs.contains(id) == (outage == .staysUnreadable))
        #expect(run.journal.notConnectedIDs.contains(id) == (outage == .serverGone))
        #expect((try row(run.app, id).safetyState == .safeToErase) == (outage == .short))
    }

    /// Plant: in `shareMount`, take the first mount that matches.
    @Test func theMountTableTellsAShareFromADrive() {
        let mounts = ["/": true, "/Volumes/NAS": false, "/Volumes/NAS 2": true, "/Volumes/NAS/disk": true]
        func share(_ path: String) -> Bool {
            VolumePresence.isOnShare(URL(fileURLWithPath: path), mounts: mounts)
        }
        #expect(share("/Volumes/NAS"))
        #expect(share("/Volumes/NAS/Day 1/A001"))
        #expect(!share("/Volumes/NAS 2/Day 1"))
        #expect(!share("/Volumes/NAS/disk/A001"))
        #expect(!share("/Users/someone/card"))
        #expect(!VolumePresence.isOnShare(FileManager.default.temporaryDirectory))
        // No share is mounted there any more.
        #expect(VolumePresence.isShareGone([FileManager.default.temporaryDirectory]))
        // A lost server is not a changed file, but a deleted folder is.
        #expect(VolumePresence.isConnectionLoss(ENOTCONN))
        #expect(!VolumePresence.isConnectionLoss(ENOENT))
        #expect(!VolumePresence.isConnectionLoss(EACCES))
    }

    @Test func onlyAMissingMountCountsAsUnplugged() {
        let mounts: Set<String> = ["/", "/Volumes/Shuttle"]
        func gone(_ path: String) -> Bool {
            VolumePresence.isUnmounted(URL(fileURLWithPath: path), mountPoints: mounts)
        }
        #expect(gone("/Volumes/A001"))
        #expect(gone("/Volumes/A001/DCIM"))
        #expect(!gone("/Volumes/Shuttle/deleted-backup"))
        #expect(!gone("/Users/someone/card"))
        // The startup volume is always in the real table.
        #expect(!VolumePresence.isUnmounted(FileManager.default.temporaryDirectory))
    }

    @Test func aRefusedRetryDoesNotStayAsTheReasonTheQueueStopped() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        #expect(await run.app.retryTransferPrepared(UUID()) == nil)
        #expect(run.app.takeRetryRefusal() == "This transfer changed. Check the folders again.")
        #expect(run.app.queueMessage == nil)
        #expect(run.app.takeRetryRefusal() == nil)

        // A real reason the queue stopped survives a refused retry.
        #expect(run.app.beginBackupInspection())
        run.app.startQueue()
        let reason = run.app.queueMessage
        try #require(reason != nil)
        #expect(await run.app.retryTransferPrepared(UUID()) == nil)
        #expect(run.app.takeRetryRefusal() != nil)
        #expect(run.app.queueMessage == reason)
        run.app.endBackupInspection()
        #expect(run.app.queueMessage == nil)
    }

    /// The same saved record, exported later, never repeats "Safe to erase".
    @Test(arguments: [false, true])
    func aPDFMadeLaterNeverSaysSafeToErase(changed: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let record = try #require(run.journal.records.first)
        let data = try await ReportExporter.historyPDF(
            record: record, history: [record], includeThumbnails: false, cardChanged: changed)
        let text = try #require(PDFDocument(data: data)?.string)
        #expect(!text.contains("Safe to erase"))
        #expect(text.contains("Verified at transfer") == !changed)
        #expect(text.contains("NOT SAFE TO ERASE") == changed)
        // A drive that stopped answering is held the same way on the Mac, so
        // the PDF may not claim a change. Compared without its line breaks.
        #expect(text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .contains("changed or could not be read after this transfer") == changed)
    }

    /// What a paired device has to hear about. An erased card is only in
    /// `changedIDs`, and is no reason for a warning.
    enum LaterCheck: CaseIterable, Sendable {
        case erasedCard, changedCard, unreadableBackup

        @MainActor func happen(to id: UUID, in journal: LocalTransferJournal) async {
            switch self {
            case .erasedCard: journal.changedIDs = [id]
            case .changedCard:
                journal.changedIDs = [id]
                journal.changedForGoodIDs = [id]
            case .unreadableBackup:
                await journal.noteFailedBackupCheck(id, backup: 0, error: POSIXError(.EIO))
            }
        }
    }

    /// The row on this Mac already says to keep a card that changed. A report
    /// sent to a paired device must say it too, in every format.
    /// Plant: in `RemoteCommandExecutor.export`, leave `cardChanged` out, or
    /// read `changedIDs` or `changedForGoodIDs` there.
    @Test(arguments: LaterCheck.allCases)
    func aReportSentToAPairedDeviceSaysWhenTheCardChanged(check: LaterCheck) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        await check.happen(to: run.id, in: run.journal)
        let changed = check != .erasedCard
        let verdict = changed ? "Keep the card" : "Safe to erase"
        let safe = changed ? "false" : "true"
        let executor = RemoteCommandExecutor(
            surface: run.app, host: RemoteHostState(),
            admission: try RemoteAdmissionStore(fileURL: run.folders.root.appendingPathComponent("admissions.json")),
            safeToErase: { _, _ in false })
        func report(_ format: String) async throws -> Data {
            let outcome = await executor.execute(RemoteCommand(
                client: ClientID(), request: RequestID(), session: SessionID(),
                body: .requestExport(recordID: run.id, format: format)))
            guard case .done(let result) = outcome, let data = result.payload else {
                throw CocoaError(.fileReadUnknown)
            }
            return data
        }

        let pdf = try await report("pdf")
        let text = try #require(PDFDocument(data: pdf)?.string)
        #expect(text.contains("NOT SAFE TO ERASE") == changed)
        #expect(text.contains("Verified at transfer") == !changed)

        let csv = String(decoding: try await report("csv"), as: UTF8.self)
        #expect(csv.contains("Safe to erase") == !changed)
        #expect(csv.contains("\"savedVerdict\",\"\(verdict)\""))
        #expect(csv.contains("\"savedSafeToErase\",\"\(safe)\""))
        let firstRow = try #require(csv.components(separatedBy: "\n").dropFirst().first)
        #expect(firstRow.hasSuffix("\"\(verdict)\",\"\(safe)\""))

        let json = try await report("json")
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(object["savedSafeToErase"] as? Bool == !changed)
        #expect(object["savedVerdict"] as? String == verdict)
        // Says why, but only when there is something to say.
        #expect((object["verdictNote"] != nil) == changed)
        #expect(csv.contains("\"verdictNote\"") == changed)
    }

    /// "Mac transfer history" on a paired iPhone or iPad.
    /// Plant: in `RemoteCommandExecutor.history`, pass `changed: false`, or
    /// read `changedIDs` or `changedForGoodIDs` there.
    @Test(arguments: LaterCheck.allCases)
    func thePairedHistoryListKnowsAChangedCard(check: LaterCheck) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        await check.happen(to: run.id, in: run.journal)
        let changed = check != .erasedCard
        let executor = RemoteCommandExecutor(
            surface: run.app, host: RemoteHostState(),
            admission: try RemoteAdmissionStore(fileURL: run.folders.root.appendingPathComponent("admissions.json")),
            safeToErase: { _, _ in false })
        let outcome = await executor.execute(RemoteCommand(
            client: ClientID(), request: RequestID(), session: SessionID(), body: .pageHistory(cursor: nil)))
        guard case .done(let result) = outcome, let data = result.payload else {
            Issue.record("No history: \(outcome)")
            return
        }
        let rows = try JSONDecoder().decode([RemoteQueueRow].self, from: data)
        let row = try #require(rows.first { $0.recordID == run.id })
        #expect(row.stateLabel == (changed ? "Keep the card" : "Verified at transfer"))
    }

    /// The queue and History get their reports from the journal, which knows
    /// the changed cards. The screens pass nothing on that they could forget.
    /// Plant: in `historyDocument` or `historyPDF` of `LocalTransferJournal`,
    /// leave `cardChanged` out.
    @Test(arguments: [false, true])
    func aReportFromTheQueueOrHistorySaysWhenTheCardChanged(changed: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        if changed { run.journal.changedIDs = [run.id] }
        let record = try #require(run.journal.records.first)
        let verdict = changed ? "Keep the card" : "Safe to erase"

        let csv = String(decoding: try run.journal.historyDocument(for: record, asCSV: true).data, as: UTF8.self)
        #expect(csv.contains("\"savedVerdict\",\"\(verdict)\""))
        #expect(csv.contains("\"savedSafeToErase\",\"\(!changed)\""))

        let json = try run.journal.historyDocument(for: record, asCSV: false).data
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(object["savedVerdict"] as? String == verdict)
        #expect(object["savedSafeToErase"] as? Bool == !changed)

        let pdf = try await run.journal.historyPDF(for: record, includeThumbnails: false)
        let text = try #require(PDFDocument(data: pdf)?.string)
        #expect(text.contains("NOT SAFE TO ERASE") == changed)
    }

    /// Plant: in `QueueResultAnnouncements`, require `liveHold == nil` again.
    @Test func voiceOverHearsThatASafeCardWasUnplugged() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let safe = run.app.queuePresentation.rows
        var announcements = QueueResultAnnouncements()
        let verifying = safe.map { QueueRowTransitionState($0) }
        _ = announcements.update(previous: [], current: safe)
        let volume = try #require(run.journal.records.first?.source.volumeID)
        run.app.markQueueSourceRemoved(volumeID: volume)
        let gray = run.app.queuePresentation.rows
        #expect(announcements.update(previous: verifying, current: gray).finishedText?.contains("Verified at transfer") == true)
        let again = gray.map { QueueRowTransitionState($0) }
        #expect(announcements.update(previous: again, current: gray).finishedText == nil)
        // Restored after a relaunch: nobody was told it was safe.
        var fresh = QueueResultAnnouncements()
        #expect(fresh.update(previous: [], current: gray).finishedText == nil)
    }

    /// The drive disappears before the eject returns. That is a normal eject:
    /// the row keeps saying so and VoiceOver says nothing. Only a failed
    /// eject leaves a result to speak.
    /// Plant: in `QueueResultAnnouncements`, speak rows that are ejecting.
    @Test(arguments: [false, true])
    func voiceOverIsQuietDuringAnEjectUnlessItFails(fails: Bool) async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let app = run.app
        let failure: String? = fails ? "The card is in use." : nil
        let volume = try #require(run.journal.records.first?.source.volumeID)
        let safe = app.queuePresentation.rows
        var announcements = QueueResultAnnouncements()
        _ = announcements.update(previous: [], current: safe)
        let unmounted = Locked<[QueueSessionRow]>([])

        let error = await app.ejectQueueSource(run.id) { _ in
            await MainActor.run {
                app.markQueueSourceRemoved(volumeID: volume)
                unmounted.set(app.queuePresentation.rows)
            }
            return failure
        }

        #expect(error == failure)
        let during = unmounted.value
        let ejecting = try #require(during.first { $0.id == run.id })
        #expect(ejecting.action == .ejecting)
        #expect(ejecting.safetyState != .safeToErase)
        let quiet = announcements.update(previous: safe.map { QueueRowTransitionState($0) }, current: during)
        #expect(quiet.finishedText == nil)

        let after = app.queuePresentation.rows
        let old = during.map { QueueRowTransitionState($0) }
        // The Mac list only hears about changes this value can see.
        #expect(old != after.map { QueueRowTransitionState($0) })
        let ended = announcements.update(previous: old, current: after)
        #expect((ended.finishedText?.contains("Verified at transfer") == true) == fails)
    }

    /// History, its details and the iPad's Recent transfers.
    /// Plant: in `rowPresentation` or `historyMessage`, ignore `cardChanged`.
    @Test func historyTakesBackVerifiedForAChangedCard() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let record = try #require(run.journal.records.first)
        let before = TransferLibraryPresentation.rowPresentation(for: record, in: [record]).stateLabel
        #expect(before.historyTitle == "Verified at transfer")
        let after = TransferLibraryPresentation.rowPresentation(for: record, in: [record], cardChanged: true).stateLabel
        #expect(after.historyTitle == "Keep the card")
        #expect(after.historyAccessibilityLabel == "Keep the card")
        #expect(after.tint == .amber)
        let message = TransferLibraryPresentation.historyMessage(
            for: record, in: [record], safety: .needsAttention, cardChanged: true)
        #expect(message == ReportSummary.LaterCopy.changedGuidance)
    }

    @Test func aPairedDeviceIsToldAboutAChangedCard() async throws {
        let run = try await verifiedRun()
        defer { run.folders.cleanup() }
        let record = try #require(run.journal.records.first)
        #expect(RemoteSnapshotBuilder.row(record, history: [record], changed: false).stateLabel == "Verified at transfer")
        let changed = RemoteSnapshotBuilder.row(record, history: [record], changed: true)
        #expect(changed.stateLabel == "Keep the card")
        #expect(changed.summary == "Keep the card. Verify again before erasing.")
    }
}
