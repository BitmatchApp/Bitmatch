import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
@Suite struct RemoteSnapshotBuilderTests {
    private let session = SessionID()
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let cardURL = URL(fileURLWithPath: "/Volumes/A001", isDirectory: true)
    private let raidURL = URL(fileURLWithPath: "/Volumes/RAID/Shoot", isDirectory: true)
    private let shuttleURL = URL(fileURLWithPath: "/Volumes/Shuttle/Shoot", isDirectory: true)
    private let media = MediaIncarnation(volumeIdentity: "vol-a001", mountGeneration: 1)
    /// When the card's current mount was registered, before any test record.
    private var mountedAt: Date { now.addingTimeInterval(-3600) }

    private func card(media: MediaIncarnation) -> RemoteCardSummary {
        RemoteCardSummary(id: "card-1", name: "A001", capacityBytes: 64_000, detectedCamera: nil,
                          hasAccess: true, media: media)
    }

    private func arranged(journal: LocalTransferJournal? = nil, cardURL: URL? = nil)
        -> (FakeRemoteSurface, RemoteHostState, RemoteSnapshotBuilder) {
        let surface = FakeRemoteSurface(journal: journal)
        let host = RemoteHostState(revisions: ResourceRevisions(selection: 3, queue: 2, operation: 1, settings: 4, state: 9))
        let cardURL = cardURL ?? self.cardURL
        host.registerCard(card(media: media), url: cardURL, registeredAt: mountedAt)
        host.registerBackup(RemoteBackupSummary(id: "backup-1", name: "RAID", freeBytes: nil, policyVerdict: "ok"), url: raidURL)
        host.registerBackup(RemoteBackupSummary(id: "backup-2", name: "Shuttle", freeBytes: nil, policyVerdict: "ok"), url: shuttleURL)
        surface.sourceURL = cardURL
        surface.destinationURLs = [raidURL]
        let builder = RemoteSnapshotBuilder(surface: surface, host: host, hostName: "Studio Mac", session: session)
        return (surface, host, builder)
    }

    /// A finished record whose source is `folder` but whose recorded volume
    /// identity is `volumeID`, as if a different card had been mounted there.
    private func savedRecord(from folder: URL, volumeID: String, endedAt: Date) throws -> LocalTransferRecord {
        let real = try LocalTransferResource(url: folder)
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(real)) as? [String: Any])
        object["volumeID"] = volumeID
        let source = try JSONDecoder().decode(LocalTransferResource.self,
                                              from: JSONSerialization.data(withJSONObject: object))
        var record = LocalTransferRecord(id: UUID(), createdAt: endedAt, source: source, destinations: [real],
                                         verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                                         reportSettings: ReportPrefs())
        record.state = .completed
        record.endedAt = endedAt
        record.summary = "Done"
        return record
    }

    /// A temporary card folder and a journal holding `records(folder)`.
    private func journal(_ records: (URL) throws -> [LocalTransferRecord]) throws -> (URL, LocalTransferJournal) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteSnapshotBuilderTests-\(UUID().uuidString)", isDirectory: true)
        let folder = directory.appendingPathComponent("A001", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("history.json")
        try JSONEncoder().encode(try records(folder)).write(to: file)
        return (directory, LocalTransferJournal(fileURL: file))
    }

    @Test func offloadingOnlyASubfolderCannotClaimTheWholeCard() throws {
        let (directory, journal) = try journal { card in
            let clips = card.appendingPathComponent("Clips", isDirectory: true)
            try FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
            return [try savedRecord(from: clips, volumeID: media.volumeIdentity, endedAt: now)]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let (surface, _, builder) = arranged(journal: journal, cardURL: directory.appendingPathComponent("A001"))
        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))
        #expect(builder.snapshot(now: now).safetyClaim == nil)
    }

    // Plant: describe two selected folders as two backups before
    // BitMatch knows whether they share a drive.
    @Test func waitingCardsCountBackupFoldersWithoutClaimingSeparateCopies() throws {
        let (directory, journal) = try journal { source in
            var record = try savedRecord(from: source, volumeID: media.volumeIdentity, endedAt: now)
            record.state = .queued
            record.endedAt = nil
            let other = source.deletingLastPathComponent().appendingPathComponent("second", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            record.destinations.append(try LocalTransferResource(url: other))
            return [record]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let record = try #require(journal.records.first)
        #expect(record.destinations.count == 2)
        let row = RemoteSnapshotBuilder.row(record, history: [record], changed: false)
        #expect(row.stateLabel.contains("2 backup folders"))
        #expect(!row.stateLabel.contains("2 backups"))
    }

    @Test func aSnapshotCarriesTheSkipFinderViewFilesSetting() throws {
        let (surface, _, builder) = arranged()
        #expect(builder.snapshot(now: now).settings.skipFinderViewFiles == true)
        surface.generalSettings.skipFinderViewFiles = false
        let snapshot = builder.snapshot(now: now)
        #expect(snapshot.settings.skipFinderViewFiles == false)
        // Optional on the wire: a host that predates the setting sends none.
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(snapshot.settings)) as? [String: Any])
        object.removeValue(forKey: "skipFinderViewFiles")
        let older = try JSONDecoder().decode(RemoteSettings.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(older.skipFinderViewFiles == nil)
        let patch = try JSONDecoder().decode(RemoteSettingsPatch.self, from: Data("{}".utf8))
        #expect(patch.skipFinderViewFiles == nil)
    }

    @Test func aSnapshotCarriesTheSurfaceSelectionAsOpaqueIDs() throws {
        let (_, host, builder) = arranged()

        let snapshot = builder.snapshot(now: now)

        #expect(snapshot.host == host.id)
        #expect(snapshot.session == session)
        #expect(snapshot.hostName == "Studio Mac")
        #expect(snapshot.revisions == host.revisions)
        #expect(snapshot.cards.map(\.id) == ["card-1"])
        #expect(snapshot.backups.map(\.id) == ["backup-1", "backup-2"])
        #expect(snapshot.selectedCardID == "card-1")
        #expect(snapshot.selectedBackupIDs == ["backup-1"])
        #expect(snapshot.unmanagedDestinationCount == 0)
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!json.contains("Volumes"))
    }

    @Test func aBackupWithNoIDIsCountedButNotNamed() throws {
        let (surface, _, builder) = arranged()
        surface.destinationURLs = [raidURL, URL(fileURLWithPath: "/Volumes/Unregistered/Shoot", isDirectory: true)]

        let snapshot = builder.snapshot(now: now)

        #expect(snapshot.selectedBackupIDs == ["backup-1"])
        #expect(snapshot.unmanagedDestinationCount == 1)
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!json.contains("Unregistered"))
    }

    @Test func aSourceFolderOnTheCardSelectsTheCard() {
        let (surface, _, builder) = arranged()
        surface.sourceURL = cardURL.appendingPathComponent("DCIM", isDirectory: true)

        #expect(builder.snapshot(now: now).selectedCardID == "card-1")
    }

    // Plant: use a source's last path component alone for the selected
    // folder. A001/A001 then looks like a whole-card choice on the controller.
    @Test func aSameNamedSubfolderIsDistinguishedFromTheCardRoot() throws {
        let (surface, _, builder) = arranged()
        let root = builder.snapshot(now: now)
        #expect(root.controls?.selectedSourceName == "A001")
        surface.sourceURL = cardURL.appendingPathComponent("A001", isDirectory: true)
        let folder = builder.snapshot(now: now)
        #expect(folder.selectedCardID == "card-1")
        #expect(folder.controls?.selectedSourceName == "A001 (folder only)")
        let update = try #require(builder.patch(from: root, now: now))
        #expect(update.snapshotPatch.revisions.selection == root.revisions.selection + 1)
    }

    // Plant: present both selected folders by their leaf name alone.
    @Test func duplicateFolderNamesShowTheVolumeWithoutThePrivatePath() throws {
        let (surface, host, builder) = arranged()
        let urls = [raidURL, shuttleURL].map {
            $0.deletingLastPathComponent().appendingPathComponent("PrivateClient/Shoot", isDirectory: true)
        }
        for (index, url) in urls.enumerated() {
            let backup = RemoteBackupSummary(id: "backup-\(index + 1)", name: "Shoot", freeBytes: nil, policyVerdict: "ok")
            host.registerBackup(backup, url: url)
        }
        surface.destinationURLs = urls.reversed()
        let snapshot = builder.snapshot(now: now)
        #expect(snapshot.backups.map(\.name) == ["Shoot · RAID", "Shoot · Shuttle"])
        #expect(snapshot.selectedBackupIDs == ["backup-2", "backup-1"])
        #expect(host.backups.values.allSatisfy { $0.name == "Shoot" })
        let json = String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self)
        #expect(!json.contains("PrivateClient"))
        #expect(!json.contains("Volumes"))
        #expect(builder.patch(from: snapshot, now: now) == nil)
    }

    @Test func duplicateLocalFoldersUseMacBackupOrderWithoutDirectoryNames() throws {
        let (surface, host, builder) = arranged()
        let urls = ["LeftPrivate", "RightPrivate"].map {
            URL(fileURLWithPath: "/Users/Example/\($0)/Shoot", isDirectory: true)
        }
        for (index, url) in urls.enumerated() {
            let backup = RemoteBackupSummary(id: "backup-\(index + 1)", name: "Shoot", freeBytes: 10, policyVerdict: "ok")
            host.registerBackup(backup, url: url)
        }
        surface.destinationURLs = urls.reversed()
        let snapshot = builder.snapshot(now: now)
        #expect(snapshot.backups.map(\.name) == ["Shoot · Backup 2", "Shoot · Backup 1"])
        #expect(snapshot.backups.allSatisfy { $0.freeBytes == 10 && $0.policyVerdict == "ok" })
        #expect(!String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("Private"))
    }

    @Test func changingTheVerifiedCardActionRefreshesBothStartsAndSettings() throws {
        let (surface, _, builder) = arranged()
        let first = builder.snapshot(now: now)
        surface.generalSettings.autoEjectWhenSafe.toggle()
        let patch = try #require(builder.patch(from: first, now: now)).snapshotPatch
        #expect(patch.settings?.autoEjectWhenSafe == surface.generalSettings.autoEjectWhenSafe)
        #expect(patch.revisions == ResourceRevisions(selection: 4, queue: 3, operation: 1, settings: 5, state: 10))
        #expect(patch.queue == nil)
        #expect(patch.selectedCardID == .unchanged)
    }

    @Test func anUnchangedSurfaceProducesNoPatch() {
        let (_, host, builder) = arranged()
        let first = builder.snapshot(now: now)

        let patch = builder.patch(from: first, now: now.addingTimeInterval(5))

        #expect(patch == nil)
        #expect(host.revisions == first.revisions)
    }

    @Test func aNewCardPreferenceOnlyBumpsSettingsAndStateRevisions() throws {
        let (surface, host, builder) = arranged()
        let first = builder.snapshot(now: now)
        surface.generalSettings.queueNewCardsAutomatically.toggle()

        let update = try #require(builder.patch(from: first, now: now.addingTimeInterval(5)))

        let expected = ResourceRevisions(selection: 3, queue: 2, operation: 1, settings: 5, state: 10)
        #expect(update.baseRevision == 9)
        #expect(update.newRevision == 10)
        #expect(update.snapshotPatch.revisions == expected)
        #expect(host.revisions == expected)
        #expect(update.snapshotPatch.settings?.queueNewCardsAutomatically == surface.generalSettings.queueNewCardsAutomatically)
        #expect(update.snapshotPatch.cards == nil)
        #expect(update.snapshotPatch.selectedBackupIDs == nil)
        #expect(update.snapshotPatch.queue == nil)
        #expect(update.snapshotPatch.selectedCardID == .unchanged)
        #expect(update.snapshotPatch.operationID == .unchanged)
    }

    @Test func anOperationChangeBumpsTheOperationRevisionNotTheQueue() throws {
        let (surface, _, builder) = arranged()
        let first = builder.snapshot(now: now)
        let target = UUID()
        surface.cancellationTargetID = target

        let update = try #require(builder.patch(from: first, now: now.addingTimeInterval(5)))

        #expect(update.snapshotPatch.revisions == ResourceRevisions(selection: 3, queue: 2, operation: 2, settings: 4, state: 10))
        #expect(update.snapshotPatch.cancellationTargetID == .set(target))
    }

    @Test func finishingSourcePreparationBumpsTheSelectionRevision() throws {
        let (surface, host, builder) = arranged()
        surface.transferReadiness = TransferReadiness(status: .analysing, blockers: [], warnings: [])
        let first = builder.snapshot(now: now)
        surface.transferReadiness = TransferReadiness(status: .ready, blockers: [], warnings: [])

        let update = try #require(builder.patch(from: first, now: now.addingTimeInterval(5)))

        #expect(update.snapshotPatch.revisions.selection == 4)
        #expect(update.snapshotPatch.revisions.settings == 4)
        #expect(update.snapshotPatch.readinessStatus != nil)
        #expect(host.revisions.selection == 4)
    }

    @Test func aRecordFromADifferentCardAtTheSamePathProducesNoClaim() throws {
        var older: LocalTransferRecord?
        let (directory, journal) = try journal { folder in
            let first = try savedRecord(from: folder, volumeID: media.volumeIdentity, endedAt: now)
            let replacement = try savedRecord(from: folder, volumeID: "vol-other-card",
                                              endedAt: now.addingTimeInterval(60))
            older = first
            return [replacement, first]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("A001", isDirectory: true)
        let (surface, host, builder) = arranged(journal: journal, cardURL: folder)
        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))

        // The newer record at this path belongs to another card; only the
        // record with this card's identity may speak for it.
        let claim = try #require(builder.snapshot(now: now).safetyClaim)
        #expect(claim.recordID == older?.id)
        #expect(claim.media == media)
        #expect(!claim.isSafeToErase) // No saved per-file evidence.

        host.registerCard(card(media: MediaIncarnation(volumeIdentity: "vol-third-card", mountGeneration: 1)),
                          url: folder, registeredAt: mountedAt)
        #expect(builder.snapshot(now: now).safetyClaim == nil)
    }

    /// Plant: send the first registered card's claim instead of the one that ended last.
    @Test func withNoSourceChosenTheCardThatFinishedLastSpeaksAndAnyChoiceSilencesIt() throws {
        let (directory, journal) = try journal { folder in
            let other = folder.deletingLastPathComponent().appendingPathComponent("B002", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            return [try savedRecord(from: folder, volumeID: media.volumeIdentity, endedAt: now),
                    try savedRecord(from: other, volumeID: "vol-b002", endedAt: now.addingTimeInterval(60))]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("A001", isDirectory: true)
        let otherFolder = directory.appendingPathComponent("B002", isDirectory: true)
        let (surface, host, builder) = arranged(journal: journal, cardURL: folder)
        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))
        let second = MediaIncarnation(volumeIdentity: "vol-b002", mountGeneration: 2)
        host.registerCard(RemoteCardSummary(id: "card-2", name: "B002", capacityBytes: nil, detectedCamera: nil,
                                            hasAccess: true, media: second), url: otherFolder, registeredAt: mountedAt)
        #expect(builder.snapshot(now: now).safetyClaim?.media == media)

        surface.sourceURL = nil
        let idle = builder.snapshot(now: now)
        #expect(idle.selectedCardID == nil)
        #expect(idle.safetyClaim?.media == second)

        // A folder on no card, or inside this one, is a different choice.
        for chosen in [directory.appendingPathComponent("Elsewhere"), otherFolder.appendingPathComponent("DCIM")] {
            surface.sourceURL = chosen
            #expect(builder.snapshot(now: now).safetyClaim == nil)
        }
        surface.sourceURL = nil

        // Taken out: the other finished card is next. Put back: no claim.
        host.removeCard(id: "card-2")
        #expect(builder.snapshot(now: now).safetyClaim?.media == media)
        host.registerCard(card(media: MediaIncarnation(volumeIdentity: media.volumeIdentity, mountGeneration: 3)),
                          url: folder, registeredAt: now.addingTimeInterval(600))
        #expect(builder.snapshot(now: now).safetyClaim == nil)
    }

    /// Plant: bump the selection revision, or the registration generation, for a changed folder list.
    @Test func aChangedFolderListReachesTheDeviceWithoutMakingATapStale() throws {
        let (surface, host, _) = arranged()
        let builder = RemoteSnapshotBuilder(surface: surface, host: host, hostName: "Studio Mac", session: session,
                                            canBrowseFolders: true)
        let first = builder.snapshot(now: now)
        #expect(first.controls?.folderListRevision == 0)
        let registrations = host.registrationGeneration
        host.folderListChanged()
        let update = try #require(builder.patch(from: first, now: now))
        #expect(update.snapshotPatch.controls?.folderListRevision == 1)
        #expect(update.snapshotPatch.revisions.selection == first.revisions.selection)
        #expect(update.snapshotPatch.revisions.queue == first.revisions.queue)
        #expect(host.registrationGeneration == registrations)
    }

    @Test func aBackupFolderIsNamedWithItsDriveButADriveIsNot() {
        let (surface, host, builder) = arranged()
        for (id, name, path) in [("1", "Backups", "/Volumes/SHUTTLE/Private/Backups"), ("2", "SHUTTLE", "/Volumes/SHUTTLE"),
                                 ("3", "Movies", "/Users/Example/Movies"), ("4", "Untitled", "/Volumes/Untitled"),
                                 ("5", "Untitled", "/Volumes/Untitled 1"), ("6", "SHUTTLE", "/Volumes/SHUTTLE/SHUTTLE"),
                                 ("7", "SHUTTLE", "/Users/Example/SHUTTLE")] {
            host.registerBackup(RemoteBackupSummary(id: "backup-" + id, name: name, freeBytes: nil, policyVerdict: "ok"),
                                url: URL(fileURLWithPath: path, isDirectory: true))
        }
        surface.destinationURLs = [URL(fileURLWithPath: "/Users/Example/SHUTTLE", isDirectory: true)]
        let names = Dictionary(uniqueKeysWithValues: builder.snapshot(now: now).backups.map { ($0.id, $0.name) })
        #expect(names == ["backup-1": "Backups · SHUTTLE", "backup-2": "SHUTTLE", "backup-3": "Movies",
                          "backup-4": "Untitled · Untitled", "backup-5": "Untitled · Untitled 1", "backup-6": "SHUTTLE · SHUTTLE",
                          "backup-7": "SHUTTLE · Backup 1"])
    }

    @Test func aRecordFromBeforeTheCurrentMountProducesNoClaim() throws {
        let (directory, journal) = try journal { folder in
            [try savedRecord(from: folder, volumeID: media.volumeIdentity, endedAt: now)]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("A001", isDirectory: true)
        let (surface, host, builder) = arranged(journal: journal, cardURL: folder)
        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))
        #expect(builder.snapshot(now: now).safetyClaim != nil)

        // Registering the same mount again keeps its registration time.
        host.registerCard(card(media: media), url: folder, registeredAt: now.addingTimeInterval(600))
        #expect(builder.snapshot(now: now).safetyClaim != nil)

        // Ejected and re-inserted, perhaps after more shooting: the volume
        // identity is the same, but yesterday's record says nothing about it.
        let remounted = MediaIncarnation(volumeIdentity: media.volumeIdentity, mountGeneration: 2)
        host.registerCard(card(media: remounted), url: folder, registeredAt: now.addingTimeInterval(600))

        #expect(builder.snapshot(now: now).safetyClaim == nil)
    }

    @Test func aRunningNewerAttemptSuppressesTheOlderClaim() throws {
        // The card's identity is the test folder's real one, so the journal
        // can run a new attempt from it.
        var volumeID: String?
        let (directory, journal) = try journal { folder in
            volumeID = try LocalTransferResource(url: folder).volumeID
            return [try savedRecord(from: folder, volumeID: try #require(volumeID), endedAt: now)]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("A001", isDirectory: true)
        let backup = directory.appendingPathComponent("Backup", isDirectory: true)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
        let (surface, host, builder) = arranged(journal: journal, cardURL: folder)
        host.registerCard(card(media: MediaIncarnation(volumeIdentity: try #require(volumeID), mountGeneration: 1)),
                          url: folder, registeredAt: mountedAt)
        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))
        #expect(builder.snapshot(now: now).safetyClaim != nil)

        // The card is queued again (more was shot onto it), then runs.
        let newer = try journal.enqueue(sourceURL: folder, destinationURLs: [backup], verificationMode: .standard,
                                        cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(),
                                        generateASCMHL: false)
        surface.queueSessionRecordIDs.insert(newer)
        #expect(builder.snapshot(now: now).safetyClaim == nil)
        try journal.markRunning(id: newer)

        #expect(journal.records.first { $0.id == newer }?.state == .running)
        #expect(builder.snapshot(now: now).safetyClaim == nil)
    }

    @Test func usingTheCardAsABackupOutsideTheSessionWithdrawsTheLiveClaim() throws {
        let (directory, journal) = try journal { folder in
            var verified = try savedRecord(from: folder, volumeID: media.volumeIdentity, endedAt: now)
            verified.plannedFileCounts = [1]
            verified.results = [ResultRow(path: "clip.mov", status: ResultOutcome.verified.statusText, size: 4,
                checksum: "abc", destination: folder.lastPathComponent,
                destinationPath: folder.appendingPathComponent("clip.mov").path)]
            return [verified]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("A001", isDirectory: true)
        let (surface, _, builder) = arranged(journal: journal, cardURL: folder)
        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))
        let original = builder.snapshot(now: now)
        try #require(original.safetyClaim?.isSafeToErase == true)
        let claim = try #require(original.safetyClaim)
        surface.withheldChecks.insert(claim.recordID)
        let withheld = try #require(builder.snapshot(now: now).safetyClaim)
        #expect(withheld.recordID == claim.recordID)
        #expect(!withheld.isSafeToErase)
        #expect(withheld.wording.contains("Keep the card"))
        surface.withheldChecks.remove(claim.recordID)
        #expect(builder.snapshot(now: now).safetyClaim == claim)
        let other = directory.appendingPathComponent("Other", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        // A different path on a different recorded volume must leave the
        // current card alone, even if the other job is pending.
        let separate = directory.appendingPathComponent("Other backup", isDirectory: true)
        try FileManager.default.createDirectory(at: separate, withIntermediateDirectories: true)
        let independent = try journal.enqueue(sourceURL: other, destinationURLs: [separate],
            verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        #expect(builder.snapshot(now: now).safetyClaim == original.safetyClaim)
        try journal.removeQueued(id: independent)
        let job = try journal.enqueue(sourceURL: other, destinationURLs: [folder], verificationMode: .standard,
                                      cameraSettings: .init(), reportSettings: .init())
        #expect(builder.snapshot(now: now).safetyClaim == nil)
        #expect(builder.patch(from: original, now: now)?.snapshotPatch.safetyClaim == .set(nil))
        try journal.removeQueued(id: job)
        #expect(builder.snapshot(now: now).safetyClaim?.recordID == original.safetyClaim?.recordID)
    }

    @Test(arguments: ["A001", "A001-02", "A001 1"])
    func queuedBackupUsesAnExactMountComponentWhenIDsDiffer(_ name: String) throws {
        // Model saved URLs only. No probe of any connected volume.
        let (directory, journal) = try journal { folder in
            var completed = try savedRecord(from: folder, volumeID: media.volumeIdentity, endedAt: now)
            completed.runSourceURL = cardURL
            let other = folder.deletingLastPathComponent().appendingPathComponent("Other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            var waiting = try savedRecord(from: other, volumeID: "other-volume", endedAt: now)
            waiting.state = .queued
            waiting.endedAt = nil
            var backup = try #require(JSONSerialization.jsonObject(
                with: JSONEncoder().encode(waiting.destinations[0])) as? [String: Any])
            backup["url"] = URL(fileURLWithPath: "/Volumes/\(name)/Copies", isDirectory: true).absoluteString
            backup["volumeID"] = nil
            waiting.destinations = [try JSONDecoder().decode(LocalTransferResource.self,
                from: JSONSerialization.data(withJSONObject: backup))]
            return [waiting, completed]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let verified = try #require(journal.records.first { $0.state == .completed })
        #expect(journal.busySourceIDs.contains(verified.id) == (name == "A001"))
    }

    @Test func newestFinishedProjectCanSupersedeQueueHistoryWithoutJoiningTheQueue() throws {
        let folder = FileManager.default.temporaryDirectory
        let queue = try savedRecord(from: folder, volumeID: "Q", endedAt: now.addingTimeInterval(-60))
        let project = try savedRecord(from: folder, volumeID: "P", endedAt: now)
        let unrelated = try savedRecord(from: folder, volumeID: "U", endedAt: now.addingTimeInterval(60))
        let records = [queue, unrelated, project]
        #expect(RemoteSnapshotBuilder.lastFinished(in: records, session: [queue.id], stationRecordID: project.id)?.id == project.id)
        #expect(RemoteSnapshotBuilder.lastFinished(in: records, session: [queue.id], stationRecordID: nil)?.id == queue.id)
        #expect(RemoteSnapshotBuilder.lastFinished(in: records, session: [unrelated.id], stationRecordID: project.id)?.id == unrelated.id)
    }

    @Test func aClaimRequiresAQueueSessionRecord() throws {
        let (directory, journal) = try journal { folder in
            [try savedRecord(from: folder, volumeID: media.volumeIdentity, endedAt: now)]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let (surface, _, builder) = arranged(journal: journal, cardURL: directory.appendingPathComponent("A001", isDirectory: true))

        // In History only: the Mac shows it as a past result, not as this card's verdict.
        #expect(builder.snapshot(now: now).safetyClaim == nil)

        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))
        #expect(builder.snapshot(now: now).safetyClaim != nil)
    }

    @Test func queueRowsFollowTheMacsRunOrderAndAReorderBumpsTheQueue() throws {
        var ids: [UUID] = []
        let (directory, journal) = try journal { folder in
            let records = try (0..<3).map { _ in try savedRecord(from: folder, volumeID: "v", endedAt: now) }
            ids = records.map(\.id)
            return records
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let (surface, _, builder) = arranged(journal: journal)
        surface.queueSessionRecordIDs = Set(ids)
        // The third record is in the session but not in the run order.
        surface.queueSessionRecordOrder = [ids[1], ids[0]]
        let first = builder.snapshot(now: now)
        #expect(first.queue.map(\.recordID) == [ids[1], ids[0], ids[2]])

        surface.queueSessionRecordOrder = [ids[0], ids[1]]
        let update = try #require(builder.patch(from: first, now: now.addingTimeInterval(5)))

        #expect(update.snapshotPatch.queue?.map(\.recordID) == [ids[0], ids[1], ids[2]])
        #expect(update.snapshotPatch.revisions.queue == first.revisions.queue + 1)
    }

    @Test func aClaimThatDisappearsIsClearedInThePatch() throws {
        let (directory, journal) = try journal { folder in
            [try savedRecord(from: folder, volumeID: media.volumeIdentity, endedAt: now)]
        }
        defer { try? FileManager.default.removeItem(at: directory) }
        let (surface, _, builder) = arranged(journal: journal, cardURL: directory.appendingPathComponent("A001", isDirectory: true))
        surface.queueSessionRecordIDs = Set(journal.records.map(\.id))
        let first = builder.snapshot(now: now)
        #expect(first.safetyClaim != nil)
        // A finished copy clears the source, which leaves the claim alone.
        surface.sourceURL = nil
        #expect(builder.snapshot(now: now).safetyClaim?.recordID == first.safetyClaim?.recordID)
        surface.sourceURL = raidURL

        let update = try #require(builder.patch(from: first, now: now.addingTimeInterval(5)))

        #expect(update.snapshotPatch.safetyClaim == .set(nil))
        #expect(update.snapshotPatch.selectedCardID == .set(nil))
    }
}
