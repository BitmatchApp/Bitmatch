import Foundation
import os
import Testing
import BitMatchEngine
@testable import BitMatch

private let turningTheHandoffRecordOff: RemoteSettingsPatch = {
    var patch = RemoteSettingsPatch(generateASCMHL: false)
    patch.settingsRevision = 1
    return patch
}()

@MainActor
struct RemoteCommandExecutorTests {
    private struct Harness {
        let directory: URL
        let surface: FakeRemoteSurface
        let host: RemoteHostState
        let admission: RemoteAdmissionStore
        let executor: RemoteCommandExecutor
    }

    private func makeHarness(
        revisions: ResourceRevisions = ResourceRevisions(selection: 3, queue: 2, operation: 1, settings: 1, state: 7),
        folders: RemoteFolderBrowser? = nil,
        safeToErase: @escaping @MainActor (UUID, MediaIncarnation) -> Bool = { _, _ in true }
    ) throws -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteCommandExecutorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let surface = FakeRemoteSurface(journal: LocalTransferJournal(fileURL: directory.appendingPathComponent("history.json")))
        let host = RemoteHostState(revisions: revisions)
        let admission = try RemoteAdmissionStore(fileURL: directory.appendingPathComponent("admissions.json"))
        let executor = RemoteCommandExecutor(surface: surface, host: host, admission: admission, folders: folders, safeToErase: safeToErase)
        return Harness(directory: directory, surface: surface, host: host, admission: admission, executor: executor)
    }

    private func command(_ body: RemoteCommandBody, client: ClientID = ClientID()) -> RemoteCommand {
        RemoteCommand(client: client, request: RequestID(), session: SessionID(), body: body)
    }

    private func done(_ command: RemoteCommand, _ host: RemoteHostState) -> RemoteCommandOutcome {
        .done(RemoteCommandResult(request: command.request, revisions: host.revisions, payload: nil))
    }

    private let media = MediaIncarnation(volumeIdentity: "VOL-A", mountGeneration: 1)

    /// A folder standing in for a mounted card, offered to remote clients as "card-1".
    private func registerCard(_ h: Harness, named name: String = "A001") throws -> URL {
        let url = try makeFolder(name, in: h)
        h.host.registerCard(
            RemoteCardSummary(id: "card-1", name: name, capacityBytes: 64_000_000_000,
                              detectedCamera: nil, hasAccess: true, media: media),
            url: url, registeredAt: Date()
        )
        return url
    }

    // MARK: Folder browsing

    /// Opens a temporary "drive" holding `Shoot` in the session of `browse`.
    private func openFolder(_ h: Harness, _ folders: RemoteFolderBrowser, session: SessionID) async throws -> (id: String, url: URL) {
        let drive = try makeFolder("Drive", in: h).resolvingSymlinksInPath()
        let shoot = drive.appendingPathComponent("Shoot", isDirectory: true)
        try FileManager.default.createDirectory(at: shoot, withIntermediateDirectories: true)
        folders.setRoots([RemoteFolderRoot(kind: .drive, name: "Drive", url: drive)], needsDriveAccess: false)
        let root = try await folders.page(folderID: nil, cursor: nil, session: session).entries[0].id
        return (try await folders.page(folderID: root, cursor: nil, session: session).entries[0].id, shoot)
    }

    private func command(_ body: RemoteCommandBody, session: SessionID) -> RemoteCommand {
        RemoteCommand(client: ClientID(), request: RequestID(), session: session, body: body)
    }

    @Test func browsingIsNotWrittenToTheCommandJournal() async throws {
        let folders = RemoteFolderBrowser(identity: { _ in "VOL" })
        let h = try makeHarness(folders: folders)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.surface.currentMode = .compareFolders // browsing needs no mode
        folders.setRoots([RemoteFolderRoot(kind: .shared, name: "Movies", url: h.directory)], needsDriveAccess: false)
        let browse = command(.browseFolders(folderID: nil, cursor: nil))
        guard case .done(let result) = await h.executor.execute(browse) else { Issue.record("not listed"); return }
        let page = try JSONDecoder().decode(RemoteFolderPage.self, from: try #require(result.payload))
        #expect(page.entries.map(\.name) == ["Movies"])
        #expect(!String(decoding: try #require(result.payload), as: UTF8.self).contains(h.directory.lastPathComponent))
        #expect(h.admission.existing(client: browse.client, request: browse.request, contentHash: browse.contentHash) == nil)
    }

    @Test func choosingASourceFolderUsesTheMacsChecks() async throws {
        let folders = RemoteFolderBrowser(identity: { _ in "VOL" })
        let h = try makeHarness(folders: folders)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let session = SessionID()
        let folder = try await openFolder(h, folders, session: session)
        let old = await h.executor.execute(command(.chooseFolder(folderID: folder.id, use: .source, selectionRevision: 2), session: session))
        #expect(old == .rejected(.staleRevision(current: h.host.revisions)))
        let other = await h.executor.execute(command(.chooseFolder(folderID: folder.id, use: .source, selectionRevision: 3), session: SessionID()))
        #expect(other == .rejected(.hostRefused(wording: RemoteFolderBrowser.goneWording)))
        #expect(h.surface.calls.isEmpty)
        let choose = command(.chooseFolder(folderID: folder.id, use: .source, selectionRevision: 3), session: session)
        #expect(await h.executor.execute(choose) == done(choose, h.host))
        #expect(h.surface.sourceURL?.path == folder.url.path)
        h.surface.selectionRefusals = ["This card is already in the queue."]
        let refused = await h.executor.execute(command(.chooseFolder(folderID: folder.id, use: .source, selectionRevision: 3), session: session))
        #expect(refused == .rejected(.hostRefused(wording: "This card is already in the queue.")))
    }

    /// Plant: drop the second revision check in `.chooseFolder`.
    @Test func aSelectionChangedWhileTheFolderWasCheckedIsStale() async throws {
        let gate = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        let armed = OSAllocatedUnfairLock(initialState: false)
        let folders = RemoteFolderBrowser(identity: { _ in
            if armed.withLock({ let was = $0; $0 = false; return was }) { entered.signal(); gate.wait() }
            return "VOL"
        })
        let h = try makeHarness(folders: folders)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let session = SessionID()
        let folder = try await openFolder(h, folders, session: session)
        armed.withLock { $0 = true }
        let choose = command(.chooseFolder(folderID: folder.id, use: .source, selectionRevision: 3), session: session)
        let running = Task { await h.executor.execute(choose) }
        await withCheckedContinuation { reply in
            DispatchQueue.global().async { entered.wait(); reply.resume() }
        }
        h.host.revisions.selection = 4
        gate.signal()
        #expect(await running.value == .rejected(.staleRevision(current: h.host.revisions)))
        #expect(h.surface.calls.isEmpty)
    }

    /// The Mac's own checks take time too. Anything that ends the choice in
    /// that time leaves the selection alone.
    /// Plant: drop `onDisk`, or any guard in `beforeApplying`.
    @Test func aChangeJustBeforeTheChoiceIsAppliedLeavesTheSelectionAlone() async throws {
        let mounted = OSAllocatedUnfairLock(initialState: "VOL-A")
        let folders = RemoteFolderBrowser(identity: { _ in mounted.withLock { $0 } })
        let h = try makeHarness(folders: folders)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let session = SessionID()
        let folder = try await openFolder(h, folders, session: session)
        let changes: [(@MainActor () -> Void, String)] = [
            ({ h.host.revisions.selection = 4 }, RemoteCommandExecutor.selectionChangedWording),
            ({ h.surface.currentMode = .compareFolders }, RemoteCommandExecutor.selectionChangedWording),
            ({ h.surface.editingSetupTransferID = UUID() }, RemoteCommandExecutor.selectionChangedWording),
            ({ mounted.withLock { $0 = "VOL-B" } }, RemoteFolderBrowser.replacedWording),
            ({ folders.forget(session: session) }, RemoteFolderBrowser.goneWording)
        ]
        for (change, wording) in changes {
            for use in [RemoteFolderUse.source, .backup] {
                h.host.revisions.selection = 3
                h.surface.currentMode = .copyAndVerify
                h.surface.editingSetupTransferID = nil
                mounted.withLock { $0 = "VOL-A" }
                h.surface.beforeChoiceIsApplied = change
                let choose = command(.chooseFolder(folderID: folder.id, use: use, selectionRevision: 3), session: session)
                #expect(await h.executor.execute(choose) == .rejected(.hostRefused(wording: wording)))
            }
        }
        #expect(h.surface.sourceURL == nil)
        #expect(h.surface.destinationURLs.isEmpty)
    }

    @Test func addingABackupFolderKeepsTheOthersAndASecondTapAddsNothing() async throws {
        let folders = RemoteFolderBrowser(identity: { _ in "VOL" })
        let h = try makeHarness(folders: folders)
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let session = SessionID()
        let folder = try await openFolder(h, folders, session: session)
        // Neither has an ID the device knows.
        let others = ["/Volumes/RAID", "/Volumes/Shuttle"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        h.surface.destinationURLs = others
        for _ in 0..<2 {
            let add = command(.chooseFolder(folderID: folder.id, use: .backup, selectionRevision: 3), session: session)
            #expect(await h.executor.execute(add) == done(add, h.host))
        }
        #expect(h.surface.destinationURLs.map(\.path) == others.map(\.path) + [folder.url.path])
        #expect(h.surface.calls.count == 1)
    }

    @Test func onlyTheSwitchCommandChangesTheModeAndNotWhileBusy() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.surface.currentMode = .compareFolders
        _ = await h.executor.execute(command(.enqueue(selectionRevision: 3)))
        #expect(h.surface.currentMode == .compareFolders)
        h.surface.isModeSwitchLocked = true
        #expect(await h.executor.execute(command(.switchToCopyAndVerify)) == .rejected(.hostRefused(wording: RemoteCommandExecutor.modeLockedWording)))
        h.surface.isModeSwitchLocked = false
        let change = command(.switchToCopyAndVerify)
        #expect(await h.executor.execute(change) == done(change, h.host))
        #expect(h.surface.currentMode == .copyAndVerify)
    }

    /// Plant: drop `folders?.forget` from `detach`.
    @Test func theMacAdvertisesBrowsingAndEndsIDsWithTheConnection() async throws {
        let folders = RemoteFolderBrowser(identity: { _ in "VOL" })
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        func advertised(_ browser: Bool) -> Bool? {
            RemoteSnapshotBuilder(surface: h.surface, host: h.host, hostName: "Mac", session: SessionID(), canBrowseFolders: browser)
                .snapshot(now: Date()).controls?.canBrowseFolders
        }
        #expect(advertised(true) == true)
        #expect(advertised(false) == nil)
        let core = RemoteHostCore(surface: h.surface, host: h.host, admission: h.admission, hostName: "Mac",
                                  folders: folders, safeToErase: { _, _ in true })
        let session = SessionID(), link = QuietLink()
        core.attach(link, session: session, authenticatedClient: ClientID())
        let folder = try await openFolder(h, folders, session: session)
        core.detach(session: session)
        await #expect(throws: RemoteFolderBrowser.Refusal.self) { try await folders.resolve(folder.id, session: session) }
    }

    private final class QuietLink: RemoteLink {
        let incoming: AsyncStream<RemoteEnvelope>
        private let end: AsyncStream<RemoteEnvelope>.Continuation
        init() { (incoming, end) = AsyncStream.makeStream() }
        func send(_ envelope: RemoteEnvelope) async throws {}
        func close() { end.finish() }
    }

    @Test func selectSourceGoesThroughThePreparedIntent() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let card = try registerCard(h)
        let select = command(.selectSource(cardID: "card-1", selectionRevision: 3))

        let outcome = await h.executor.execute(select)

        #expect(outcome == done(select, h.host))
        #expect(h.surface.calls == [.chooseSourcePrepared(card)])
        #expect(h.surface.sourceURL == card)

        // A refusal from the Mac's own selection rules is the outcome.
        h.surface.sourceURL = nil
        h.surface.selectionRefusals = ["This card is already staged."]
        let refused = await h.executor.execute(command(.selectSource(cardID: "card-1", selectionRevision: 3)))
        #expect(refused == .rejected(.hostRefused(wording: "This card is already staged.")))
        #expect(h.surface.sourceURL == nil)

        // A lock the intent skips silently is refused, not reported done.
        h.surface.selectionRefusals = []
        h.surface.selectionLocked = true
        let locked = await h.executor.execute(command(.selectSource(cardID: "card-1", selectionRevision: 3)))
        #expect(locked == .rejected(.hostRefused(wording: RemoteCommandExecutor.selectionLockedWording)))
    }

    /// Plant: in `run`, drop the guard on `editingSetupTransferID`.
    @Test func anUnfinishedEditOnTheMacIsNotChanged() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let card = try registerCard(h)
        h.surface.editingSetupTransferID = UUID()
        h.surface.destinationURLs = [card]
        var settings = RemoteSettingsPatch(generateASCMHL: true)
        settings.settingsRevision = 1
        let bodies: [RemoteCommandBody] = [
            .project(.enable(true), selectionRevision: 3),
            .selectSource(cardID: "card-1", selectionRevision: 3),
            .setDestinations(backupIDs: [], selectionRevision: 3),
            .setVerificationMode(.quick, settingsRevision: 1),
            .setSettings(settings), .start(selectionRevision: 3), .enqueue(selectionRevision: 3),
        ]
        for body in bodies {
            let outcome = await h.executor.execute(command(body))
            #expect(outcome == .rejected(.hostRefused(wording: RemoteCommandExecutor.editingWording)))
        }
        #expect(h.surface.calls.isEmpty)
        #expect(h.surface.destinationURLs == [card])
        #expect(!h.surface.generateASCMHL)

        // A setting that belongs to no card can still change.
        var workers = RemoteSettingsPatch(copyWorkers: 2)
        workers.settingsRevision = 1
        let change = command(.setSettings(workers))
        #expect(await h.executor.execute(change) == done(change, h.host))
    }

    @Test func setDestinationsGoesThroughThePreparedIntent() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let raid = URL(fileURLWithPath: "/Volumes/RAID/Shoot", isDirectory: true)
        let shuttle = URL(fileURLWithPath: "/Volumes/Shuttle/Shoot", isDirectory: true)
        h.host.registerBackup(RemoteBackupSummary(id: "backup-1", name: "RAID", freeBytes: nil, policyVerdict: "ok"), url: raid)
        h.host.registerBackup(RemoteBackupSummary(id: "backup-2", name: "Shuttle", freeBytes: nil, policyVerdict: "ok"), url: shuttle)
        h.surface.destinationURLs = [raid]
        let set = command(.setDestinations(backupIDs: ["backup-2"], selectionRevision: 3))

        let outcome = await h.executor.execute(set)

        #expect(outcome == done(set, h.host))
        #expect(h.surface.calls == [.removeDestination(raid), .addBackupsPrepared([shuttle])])
        #expect(h.surface.destinationURLs == [shuttle])

        h.surface.selectionRefusals = ["Choose a backup that is not on the card."]
        let refused = await h.executor.execute(command(.setDestinations(backupIDs: ["backup-1", "backup-2"],
                                                                        selectionRevision: 3)))
        #expect(refused == .rejected(.hostRefused(wording: "Choose a backup that is not on the card.")))
        #expect(h.surface.destinationURLs == [shuttle])
    }

    /// Setup shows a waiting card's values while it is edited on the Mac. A
    /// paired iPad must neither save nor end the unfinished edit, nor change its
    /// values.
    /// Plant: in `RemoteCommandExecutor.run`, drop the `usesSetupValues` check,
    /// or in `usesSetupValues`, drop `.selectSource`.
    @Test(arguments: [
        RemoteCommandBody.start(selectionRevision: 3), .enqueue(selectionRevision: 3),
        .setVerificationMode(.quick, settingsRevision: 1),
        .setSettings(turningTheHandoffRecordOff),
        .selectSource(cardID: "card-1", selectionRevision: 3),
        .setDestinations(backupIDs: ["backup-1"], selectionRevision: 3),
        .project(.enable(true), selectionRevision: 3)
    ])
    func anEditOnTheMacIsNotTouched(body: RemoteCommandBody) async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let fixture = try await SharedProjectFixture.make(prepareCard: false)
        defer { fixture.folders.cleanup() }
        let coordinator = fixture.coordinator
        coordinator.verificationMode = .standard
        coordinator.generateASCMHL = true
        let id = try await coordinator.enqueueSelectionPrepared()
        try await coordinator.editSetupTransferPrepared(id: id)
        coordinator.verificationMode = .paranoid
        try #require(await waitUntil(timeout: .seconds(10)) { coordinator.transferReadiness.isReady })
        let card = try registerCard(h)
        try Data("clip".utf8).write(to: card.appendingPathComponent("A.MP4"))
        h.host.registerBackup(RemoteBackupSummary(id: "backup-1", name: "Other", freeBytes: nil, policyVerdict: "ok"),
                              url: try makeFolder("Other", in: h))
        let (source, backups) = (coordinator.sourceURL, coordinator.destinationURLs)
        let waiting = coordinator.stagedSetupTransfers.map(\.revision)
        let executor = RemoteCommandExecutor(surface: coordinator, host: h.host, admission: h.admission, safeToErase: { _, _ in true })

        let outcome = await executor.execute(command(body))

        #expect(outcome == .rejected(.hostRefused(wording: RemoteCommandExecutor.editingWording)))
        #expect(coordinator.editingSetupTransferID == id)
        #expect(coordinator.stagedSetupTransfers.map(\.id) == [id])
        #expect(coordinator.stagedSetupTransfers.map(\.revision) == waiting)
        #expect(coordinator.verificationMode == .paranoid)
        #expect(fixture.folders.defaults.string(forKey: "lastVerificationMode") != VerificationMode.paranoid.rawValue)
        #expect(coordinator.generateASCMHL)
        #expect(coordinator.sourceURL == source)
        #expect(coordinator.destinationURLs == backups)
        #expect(!coordinator.usesProjectWorkflow)
        #expect(!coordinator.queueIsRunning)
    }

    private func makeFolder(_ name: String, in h: Harness) throws -> URL {
        let url = h.directory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A journal record whose source is `source`.
    private func record(from source: URL, in h: Harness) throws -> UUID {
        try h.surface.transferJournal.enqueue(
            sourceURL: source, destinationURLs: [try makeFolder("Backup-\(UUID().uuidString)", in: h)],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), generateASCMHL: false
        )
    }

    @Test func aReorderCountsPositionsAmongWaitingCardsOnly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RemoteReorder-\(UUID().uuidString)", isDirectory: true)
        let folder = directory.appendingPathComponent("A001", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let resource = try LocalTransferResource(url: folder)
        let records: [LocalTransferRecord] = [LocalTransferState.completed, .running, .queued, .queued].map { state in
            var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: resource, destinations: [resource],
                                             verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                                             reportSettings: ReportPrefs())
            record.state = state
            return record
        }
        let file = directory.appendingPathComponent("history.json")
        try JSONEncoder().encode(records).write(to: file)
        let surface = FakeRemoteSurface(journal: LocalTransferJournal(fileURL: file))
        let host = RemoteHostState(revisions: ResourceRevisions(selection: 3, queue: 2, operation: 1, settings: 1, state: 7))
        let admission = try RemoteAdmissionStore(fileURL: directory.appendingPathComponent("admissions.json"))
        let executor = RemoteCommandExecutor(surface: surface, host: host, admission: admission, safeToErase: { _, _ in true })
        // The journal reopens a running record as interrupted; either way it is not waiting.
        let (finished, wasRunning, firstWaiting, secondWaiting) = (records[0].id, records[1].id, records[2].id, records[3].id)

        surface.queueSessionRecordIDs = Set(records.map(\.id))
        surface.queueSessionRecordOrder = records.map(\.id)
        for invalid in [[secondWaiting], [secondWaiting, secondWaiting], [secondWaiting, firstWaiting, UUID()]] {
            let request = command(.reorderQueue(recordIDs: invalid, queueRevision: 2))
            #expect(await executor.execute(request) == .rejected(.staleRevision(current: host.revisions)))
        }
        #expect(surface.calls.isEmpty)
        let reorder = command(.reorderQueue(recordIDs: [finished, wasRunning, secondWaiting, firstWaiting], queueRevision: 2))
        let outcome = await executor.execute(reorder)

        #expect(outcome == done(reorder, host))
        #expect(surface.calls == [.reorder([secondWaiting, firstWaiting])])

        let compact = command(.reorderQueue(recordIDs: [firstWaiting, secondWaiting], queueRevision: 2))
        #expect(await executor.execute(compact) == done(compact, host))
        #expect(surface.calls == [.reorder([secondWaiting, firstWaiting]), .reorder([firstWaiting, secondWaiting])])

        surface.queueSessionRecordIDs.remove(firstWaiting)
        let foreign = command(.removeQueued(recordID: firstWaiting, queueRevision: 2))
        #expect(await executor.execute(foreign) == .rejected(.staleRevision(current: host.revisions)))
        let terminal = command(.removeQueued(recordID: finished, queueRevision: 2))
        #expect(await executor.execute(terminal) == .rejected(.staleRevision(current: host.revisions)))
        #expect(surface.calls.count == 2)
        let remove = command(.removeQueued(recordID: secondWaiting, queueRevision: 2))
        #expect(await executor.execute(remove) == done(remove, host))
        #expect(surface.calls.last == .removeQueued(secondWaiting))
    }

    @Test func setDestinationsKeepsABackupWithNoRegisteredID() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let unmanaged = URL(fileURLWithPath: "/Volumes/Unregistered/Shoot", isDirectory: true)
        let raid = URL(fileURLWithPath: "/Volumes/RAID/Shoot", isDirectory: true)
        h.host.registerBackup(RemoteBackupSummary(id: "backup-1", name: "RAID", freeBytes: nil, policyVerdict: "ok"), url: raid)
        h.surface.destinationURLs = [unmanaged]
        let set = command(.setDestinations(backupIDs: ["backup-1"], selectionRevision: 3))

        let outcome = await h.executor.execute(set)

        #expect(outcome == done(set, h.host))
        #expect(h.surface.calls == [.addBackupsPrepared([raid])])
        #expect(h.surface.destinationURLs == [unmanaged, raid])
    }

    @Test func startAtTheCurrentSelectionRevisionCallsTheSurfaceOnce() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let start = command(.start(selectionRevision: 3))

        let first = await h.executor.execute(start)
        let retry = await h.executor.execute(start)

        #expect(first == done(start, h.host))
        #expect(retry == first)
        #expect(h.surface.calls == [.start])
    }

    @Test func startAtAStaleRevisionIsRejectedWithTheCurrentRevisions() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let start = command(.start(selectionRevision: 2))

        let outcome = await h.executor.execute(start)

        #expect(outcome == .rejected(.staleRevision(current: h.host.revisions)))
        #expect(h.surface.calls.isEmpty)
        #expect(await h.executor.execute(start) == outcome)
    }

    @Test func anotherControllerCannotStartTheSameSelectionWhileTheFirstIsPreparing() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let start = command(.start(selectionRevision: 3))
        let competing = command(.start(selectionRevision: 3))
        var gate: CheckedContinuation<Void, Never>?
        h.surface.startHook = {
            if gate == nil { await withCheckedContinuation { gate = $0 } }
        }
        let first = Task { await h.executor.execute(start) }
        try #require(await waitUntil { gate != nil })
        let outcome = await h.executor.execute(competing)
        gate?.resume()
        #expect(await first.value == done(start, h.host))
        guard case .rejected = outcome else { Issue.record("A second controller started the same selection"); return }
        #expect(await h.executor.execute(competing) == outcome)
        #expect(h.surface.calls == [.start])
    }

    @Test func anAlreadyRunningQueueCannotConfirmANewStart() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.surface.queueIsRunning = true
        let result = await h.executor.execute(command(.startQueue(queueRevision: 2)))
        guard case .rejected = result else { Issue.record("Already running was reported as a new start"); return }
        #expect(h.surface.calls.isEmpty)
    }

    @Test func aDuplicateInFlightStartReportsPendingAndRunsOnce() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        var gate: CheckedContinuation<Void, Never>?
        h.surface.startHook = { await withCheckedContinuation { gate = $0 } }
        let start = command(.start(selectionRevision: 3))

        let first = Task { await h.executor.execute(start) }
        var yields = 0
        while gate == nil && yields < 1000 {
            await Task.yield()
            yields += 1
        }
        #expect(gate != nil, "the start intent never suspended")
        let duplicate = await h.executor.execute(start)
        gate?.resume()
        let firstOutcome = await first.value

        #expect(duplicate == .pending)
        #expect(firstOutcome == done(start, h.host))
        #expect(await h.executor.execute(start) == firstOutcome)
        #expect(h.surface.calls == [.start])
    }

    @Test func ejectWithAChangedMediaIncarnationIsRefusedEvenWhenSafe() async throws {
        var asked = false
        let h = try makeHarness(safeToErase: { _, _ in asked = true; return true })
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let recordID = try record(from: try registerCard(h), in: h)
        let remounted = MediaIncarnation(volumeIdentity: "VOL-A", mountGeneration: 2)

        let outcome = await h.executor.execute(command(.eject(cardID: "card-1", media: remounted, recordID: recordID)))

        #expect(outcome == .rejected(.mediaChanged))
        #expect(!asked)
        #expect(h.surface.calls.isEmpty)
    }

    @Test func ejectWhenNotSafeIsRefusedWithTheWording() async throws {
        var asked: (UUID, MediaIncarnation)?
        let h = try makeHarness(safeToErase: { asked = ($0, $1); return false })
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let recordID = try record(from: try registerCard(h), in: h)

        let outcome = await h.executor.execute(command(.eject(cardID: "card-1", media: media, recordID: recordID)))

        #expect(outcome == .rejected(.notSafeToErase(wording: RemoteCommandExecutor.notSafeToEraseWording)))
        #expect(asked?.0 == recordID)
        #expect(asked?.1 == media)
        #expect(h.surface.calls.isEmpty)
    }

    @Test func ejectRefusesARecordThatDoesNotBelongToTheCard() async throws {
        var asked = false
        let h = try makeHarness(safeToErase: { _, _ in asked = true; return true })
        defer { try? FileManager.default.removeItem(at: h.directory) }
        _ = try registerCard(h)
        let otherCardRecord = try record(from: try makeFolder("B001", in: h), in: h)

        let outcome = await h.executor.execute(command(.eject(cardID: "card-1", media: media, recordID: otherCardRecord)))
        let missing = await h.executor.execute(command(.eject(cardID: "card-1", media: media, recordID: UUID())))

        #expect(outcome == .rejected(.hostRefused(wording: "record does not belong to that card")))
        #expect(missing == outcome)
        #expect(!asked)
        #expect(h.surface.calls.isEmpty)
    }

    @Test func ejectOfASafeCardEjectsItsRecord() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let recordID = try record(from: try registerCard(h), in: h)
        let eject = command(.eject(cardID: "card-1", media: media, recordID: recordID))

        let outcome = await h.executor.execute(eject)

        #expect(outcome == done(eject, h.host))
        #expect(h.surface.calls == [.eject(recordID)])
    }

    @Test func aSecondEjectWhileTheCardIsUnmountingIsRefused() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let recordID = try record(from: try registerCard(h), in: h)
        h.surface.ejectingQueueSourceIDs = [recordID]

        let outcome = await h.executor.execute(command(.eject(cardID: "card-1", media: media, recordID: recordID)))

        #expect(outcome == .rejected(.hostRefused(wording: "eject already in progress")))
        #expect(h.surface.calls.isEmpty)
    }

    @Test func aStartWhoseOwnEffectBumpsTheSelectionRevisionStillEndsDone() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.surface.startHook = { h.host.revisions.selection += 1 }
        let start = command(.start(selectionRevision: 3))

        let outcome = await h.executor.execute(start)

        #expect(h.host.revisions.selection == 4)
        #expect(outcome == done(start, h.host))
        #expect(await h.executor.execute(start) == outcome)
        #expect(h.surface.calls == [.start])
    }

    @Test func aPauseThatTheCoordinatorRefusesIsReportedAsRefused() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let operationID = UUID()
        h.surface.stateService.startOperation(id: operationID, sourceURL: h.directory, destinationURLs: [],
                                              totalFiles: 1, totalBytes: 1)

        let outcome = await h.executor.execute(command(.pause(operationID: operationID)))

        #expect(outcome == .rejected(.hostRefused(wording: "the operation did not pause")))
        #expect(h.surface.calls == [.pause])
    }

    @Test func queuedTransferCannotExportFinishedEvidence() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let id = try h.surface.transferJournal.enqueue(
            sourceURL: try makeFolder("Card", in: h), destinationURLs: [try makeFolder("Backup", in: h)],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), generateASCMHL: false)
        let result = await h.executor.execute(command(.requestExport(recordID: id, format: "json")))
        #expect(result == .rejected(.hostRefused(wording: "The transfer is still in progress.")))
    }

    @Test func retryOnlyAcknowledgesTheAttemptAdmittedForThisRequest() async throws {
        for admitted in [false, true] {
            let h = try makeHarness()
            defer { try? FileManager.default.removeItem(at: h.directory) }
            let journal = h.surface.transferJournal
            let original = try journal.enqueue(
                sourceURL: try makeFolder("A001", in: h), destinationURLs: [try makeFolder("Backup", in: h)],
                verificationMode: .standard, cameraSettings: CameraLabelSettings(),
                reportSettings: ReportPrefs(), generateASCMHL: false)
            try journal.fail(id: original, summary: "Backup disconnected")
            h.surface.onRetry = { id in
                // Another operator can retry this same record while the host waits.
                let attempt = try? journal.requeue(id: id)
                return admitted ? attempt : nil
            }
            let request = command(.retry(recordID: original, queueRevision: 2))
            let result = await h.executor.execute(request)
            #expect(journal.records.filter { $0.retryOf == original }.count == 1)
            if admitted {
                #expect(result == done(request, h.host))
            } else {
                #expect(result == .rejected(.hostRefused(wording: "This request did not queue a retry. Check History on the Mac.")))
            }
            let replay = await h.executor.execute(request)
            #expect(replay == result)
            #expect(h.surface.calls == [.retry(original)])
        }
    }

    @Test func staleRetryCannotBypassCollisionReviewOrDuplicateAnotherOperatorsAttempt() async throws {
        for collision in [false, true] {
            let h = try makeHarness()
            defer { try? FileManager.default.removeItem(at: h.directory) }
            let journal = h.surface.transferJournal
            let original = try record(from: makeFolder("A001", in: h), in: h)
            if collision {
                try journal.markRunning(id: original)
                let row = ResultRow(path: "DCIM/clip.mov", status: ResultOutcome.failed.statusText,
                                    size: 10, checksum: nil, destination: "Backup",
                                    failureReason: ResultFailureReason.existingDestinationContentDiffers.rawValue)
                try journal.finish(id: original, results: [row], summary: "Conflict", hadIssues: true)
            } else {
                try journal.fail(id: original, summary: "Disconnected")
                _ = try journal.requeue(id: original)
            }
            let attempt = try #require(journal.records.first { $0.id == original })
            let snapshot = RemoteSnapshotBuilder.row(attempt, history: journal.records, changed: false)
            #expect(snapshot.canRetry == false)
            let outcome = await h.executor.execute(command(.retry(recordID: original, queueRevision: 2)))
            guard case .rejected(.hostRefused(let reason)) = outcome else {
                Issue.record("A stale Retry must be refused")
                continue
            }
            if collision { #expect(reason.contains("empty folder")) }
            #expect(h.surface.calls.isEmpty)
            #expect(journal.records.count == (collision ? 1 : 2))
        }
    }

    @Test func aProjectRetryUsesTheSameReviewPolicyAsTheMac() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let recordID = try h.surface.transferJournal.enqueue(
            sourceURL: try makeFolder("A001", in: h), destinationURLs: [try makeFolder("Backup", in: h)],
            verificationMode: .standard, cameraSettings: CameraLabelSettings(),
            reportSettings: ReportPrefs(), generateASCMHL: false, projectID: UUID()
        )

        let outcome = await h.executor.execute(command(.retry(recordID: recordID, queueRevision: 2)))

        #expect(outcome == .rejected(.hostRefused(wording: "Review this card in its project on the Mac.")))
        #expect(h.surface.calls.isEmpty)
    }

    /// Plant: remove the `hasUnresolvedQueueRecords` guard from `.start`.
    @Test func startIsRefusedBeforeAddingTheCardWhileTheQueueIsPausedOnAProblem() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.surface.hasUnresolvedQueueRecords = true
        h.surface.startRunsQueue = false

        let refused = await h.executor.execute(command(.start(selectionRevision: 3)))

        #expect(refused == .rejected(.hostRefused(wording: "Review, skip, or remove the paused card first.")))
        #expect(h.surface.calls.isEmpty)

        // Reviewing the card lets the next Start through.
        h.surface.hasUnresolvedQueueRecords = false
        h.surface.startRunsQueue = true
        let start = command(.start(selectionRevision: 3))
        #expect(await h.executor.execute(start) == done(start, h.host))
        #expect(h.surface.calls == [.start])
    }

    @Test func aStartWhoseQueueDidNotRunIsReportedAsPartial() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        h.surface.startRunsQueue = false
        h.surface.queueMessage = "Resolve the paused card first."

        let outcome = await h.executor.execute(command(.start(selectionRevision: 3)))

        #expect(outcome == .unknown(reason: "enqueued; the queue did not start: Resolve the paused card first."))
        #expect(h.surface.calls == [.start])
    }

    @Test func aResumeOfAnUnpausedOperationIsRefused() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let operationID = UUID()
        h.surface.stateService.startOperation(id: operationID, sourceURL: h.directory, destinationURLs: [],
                                              totalFiles: 1, totalBytes: 1)

        let outcome = await h.executor.execute(command(.resume(operationID: operationID)))

        #expect(outcome == .rejected(.hostRefused(wording: "operation is not paused")))
        #expect(h.surface.calls.isEmpty)
    }

    @Test func ejectAcceptsARecordSourcedFromASubfolderOfTheCard() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let card = try registerCard(h)
        let dcim = card.appendingPathComponent("DCIM", isDirectory: true)
        try FileManager.default.createDirectory(at: dcim, withIntermediateDirectories: true)
        let recordID = try record(from: dcim, in: h)
        _ = try makeFolder("A0010", in: h)
        let lookalikeID = try record(from: h.directory.appendingPathComponent("A0010", isDirectory: true), in: h)
        let eject = command(.eject(cardID: "card-1", media: media, recordID: recordID))

        let outcome = await h.executor.execute(eject)
        let lookalike = await h.executor.execute(command(.eject(cardID: "card-1", media: media, recordID: lookalikeID)))

        #expect(outcome == done(eject, h.host))
        #expect(lookalike == .rejected(.hostRefused(wording: "record does not belong to that card")))
        #expect(h.surface.calls == [.eject(recordID)])
    }

    @Test func cancelGoesThroughTheTargetCheckedIntent() async throws {
        let h = try makeHarness()
        defer { try? FileManager.default.removeItem(at: h.directory) }
        let operationID = UUID()
        h.surface.cancellationTargetID = operationID
        let cancel = command(.cancel(operationID: operationID))
        let cancelOther = command(.cancel(operationID: UUID()))

        let outcome = await h.executor.execute(cancel)
        let otherOutcome = await h.executor.execute(cancelOther)

        #expect(outcome == done(cancel, h.host))
        #expect(otherOutcome == .rejected(.hostRefused(wording: "no such operation")))
        #expect(h.surface.calls == [.cancel(operationID, .remote)])
    }
}
