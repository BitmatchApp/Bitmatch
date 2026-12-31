import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
struct MacRemoteFoldersTests {
    private final class CountingPreventer: TransferSleepPreventing {
        var held = 0
        func beginActivity(reason: String) -> NSObjectProtocol? { held += 1; return NSObject() }
        func endActivity(_ activity: NSObjectProtocol) { held -= 1 }
    }

    private func withFolder(_ body: @MainActor (URL, UserDefaults) async throws -> Void) async throws {
        let suite = "MacRemoteFoldersTests-\(UUID().uuidString)"
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("Inside"), withIntermediateDirectories: true)
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: url)
        }
        try await body(url, defaults)
    }

    @Test func aSharedFolderSurvivesRelaunchAndIsKeptOnce() async throws {
        try await withFolder { url, defaults in
            let folders = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            #expect(await folders.add(url) == nil)
            #expect(await folders.add(url) == nil)
            #expect(folders.folders.count == 1)
            let relaunched = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            await relaunched.load()
            #expect(relaunched.folders.map(\.url?.path) == [url.path])
            #expect(relaunched.folders.map(\.id) == folders.folders.map(\.id))
            relaunched.remove(id: relaunched.folders[0].id)
            let empty = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            await empty.load()
            #expect(empty.folders.isEmpty)
        }
    }

    @Test func theStartupDiskAndAllDrivesAreRefused() async throws {
        try await withFolder { _, defaults in
            let folders = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            for path in ["/", "/Volumes"] {
                #expect(await folders.add(URL(fileURLWithPath: path, isDirectory: true)) == SettingsText.sharedFolderIsDisk)
            }
            #expect(folders.folders.isEmpty)
        }
    }

    /// An absent drive must not lose the choice.
    @Test func aFolderThatIsGoneStaysListedAsUnavailable() async throws {
        try await withFolder { url, defaults in
            let inside = url.appendingPathComponent("Inside", isDirectory: true)
            #expect(await MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker()).add(inside) == nil)
            try FileManager.default.removeItem(at: inside)
            let relaunched = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            await relaunched.load()
            #expect(relaunched.folders.map(\.isAvailable) == [false])
            #expect(MacRemoteStation.roots(drives: [], shared: relaunched.folders).isEmpty)
        }
    }

    /// Plant: save only the folders opened so far.
    @Test func removingOneWhileTheyOpenKeepsTheOthers() async throws {
        try await withFolder { url, defaults in
            let first = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            #expect(await first.add(url) == nil)
            #expect(await first.add(url.appendingPathComponent("Inside", isDirectory: true)) == nil)
            let relaunched = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            let loading = Task { await relaunched.load() }
            while relaunched.folders.isEmpty { await Task.yield() }
            relaunched.remove(id: first.folders[0].id)
            await loading.value
            #expect(relaunched.folders.map(\.id) == [first.folders[1].id])
            let again = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            await again.load()
            #expect(again.folders.map(\.name) == ["Inside"])
        }
    }

    /// Plant: skip folders that are already open when loading again.
    @Test func anOpenFolderIsUnavailableOnceItsDriveIsGone() async throws {
        try await withFolder { url, defaults in
            let inside = url.appendingPathComponent("Inside", isDirectory: true)
            let folders = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            #expect(await folders.add(url) == nil)
            #expect(await folders.add(inside) == nil)
            try FileManager.default.removeItem(at: inside)
            await folders.load()
            #expect(folders.folders.map(\.isAvailable) == [true, false])
        }
    }

    /// Plant: only mark it unavailable, and open it on the load after.
    @Test func aRenamedFolderIsFollowed() async throws {
        try await withFolder { url, defaults in
            let inside = url.appendingPathComponent("Inside", isDirectory: true)
            let folders = MacRemoteFolders(defaults: defaults, worker: DriveAccessWorker())
            #expect(await folders.add(inside) == nil)
            let renamed = url.appendingPathComponent("Renamed", isDirectory: true)
            try FileManager.default.moveItem(at: inside, to: renamed)
            await folders.load()
            #expect(folders.folders.map(\.url?.path) == [renamed.path])
        }
    }

    /// Plant: keep an unselected backup when its folder is no longer shared.
    @Test func aBackupLeavesTheListWithItsSharedFolder() async throws {
        let fixture = try CoordinatorFolders()
        defer { fixture.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: fixture.journalURL), defaults: fixture.defaults)
        let station = MacRemoteStation(coordinator: coordinator,
            volumes: MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false),
            loadPairs: { [] }, savePairs: { _ in }, sleepPreventer: CountingPreventer())
        station.enable(alias: "Cart")
        defer { station.disable() }
        #expect(await station.sharedFolders.add(fixture.primary) == nil)
        let root = try #require(station.sharedFolders.folders.first?.url)
        let chosen = root.appendingPathComponent("Backups", isDirectory: true)
        try FileManager.default.createDirectory(at: chosen, withIntermediateDirectories: true)
        coordinator.destinationURLs = [chosen]
        coordinator.destinationURLs = []
        #expect(station.state.backups.values.map(\.name) == ["Backups"])
        coordinator.destinationURLs = [chosen]
        station.sharedFolders.remove(id: station.sharedFolders.folders[0].id)
        // A chosen one stays until it is deselected.
        #expect(station.state.backups.values.map(\.name) == ["Backups"])
        coordinator.destinationURLs = []
        #expect(station.state.backups.isEmpty)
    }

    /// Plant: use the mounted name only for the drives whose name repeats.
    @Test func aCardNamedLikeAnothersMountStaysDistinct() {
        let drives = [("Untitled", "Untitled"), ("Untitled", "Untitled 1"), ("Untitled 1", "Untitled 2")].map {
            ConnectedDrivesPresentation.Volume(name: $0.0, url: URL(fileURLWithPath: "/Volumes/\($0.1)"), totalBytes: nil,
                                               freeBytes: nil, isRemovable: true, isInternal: false)
        }
        #expect(Set(MacRemoteStation.roots(drives: drives, shared: []).map(\.name)).count == 3)
    }

    /// Plant: wait for `worker.perform` without the timer.
    @Test func aFolderThatDoesNotAnswerDoesNotHoldUpAnother() async throws {
        try await withFolder { url, defaults in
            let worker = DriveAccessWorker(useBlockingThreads: true)
            let folders = MacRemoteFolders(defaults: defaults, worker: worker, patience: .milliseconds(100))
            #expect(await folders.add(url) == nil)
            // The first folder's slot is held, as by a server that is gone.
            let release = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
            let key = "remote-shared.\(folders.folders[0].id)"
            let held = Task { try? await worker.perform(mountKey: key, jobKey: "test.held") { entered.signal(); release.wait() } }
            await withCheckedContinuation { reply in DispatchQueue.global().async { entered.wait(); reply.resume() } }
            #expect(await folders.add(url.appendingPathComponent("Inside", isDirectory: true)) == nil)
            #expect(folders.folders.map(\.isAvailable) == [true, true])
            release.signal()
            _ = await held.value
        }
    }

    @Test func rootsWithTheSameNameCanBeToldApart() {
        let drives = ["Untitled", "Untitled 1"].map {
            ConnectedDrivesPresentation.Volume(name: "Untitled", url: URL(fileURLWithPath: "/Volumes/\($0)"), totalBytes: nil,
                                               freeBytes: nil, isRemovable: true, isInternal: false)
        }
        let shared = ["/Work/Harbor/Footage", "/Work/Pier/Footage", "/Old/Pier/Footage", "/Work/Audio"].map {
            MacRemoteFolders.Shared(id: UUID(), name: ($0 as NSString).lastPathComponent, url: URL(fileURLWithPath: $0))
        }
        #expect(MacRemoteStation.roots(drives: drives, shared: shared).map(\.name) == [
            "Untitled", "Untitled 1", "Footage (in Harbor)", "Footage (in Work › Pier)", "Footage (in Old › Pier)", "Audio"])
    }

    @Test func connectedDrivesAndSharedFoldersBecomeRoots() {
        let drives = ["Shuttle", "A001"].map {
            ConnectedDrivesPresentation.Volume(name: $0, url: URL(fileURLWithPath: "/Volumes/\($0)"), totalBytes: 10, freeBytes: 4,
                                               isRemovable: true, isInternal: false, volumeID: $0, cameraName: $0 == "A001" ? "Sony" : nil)
        }
        let shared = MacRemoteFolders.Shared(id: UUID(), name: "Movies", url: URL(fileURLWithPath: "/Users/x/Movies"))
        let roots = MacRemoteStation.roots(drives: drives, shared: [shared])
        #expect(roots.map(\.name) == ["A001", "Shuttle", "Movies"])
        #expect(roots.map(\.kind) == [.drive, .drive, .shared])
        #expect(roots.map(\.isCard) == [true, false, false])
    }

    @Test func theStationSharesFoldersAndHoldsTheMacAwakeOnlyWhenAsked() async throws {
        let fixture = try CoordinatorFolders()
        defer { fixture.cleanup() }
        let coordinator = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations:
            TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)),
            transferJournal: LocalTransferJournal(fileURL: fixture.journalURL), defaults: fixture.defaults)
        let sleep = CountingPreventer()
        let station = MacRemoteStation(coordinator: coordinator,
            volumes: MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: false),
            loadPairs: { [] }, savePairs: { _ in }, sleepPreventer: sleep)
        station.enable(alias: "Cart")
        #expect(sleep.held == 0)
        station.keepsAwake = true
        #expect(sleep.held == 1)
        station.disable()
        #expect(sleep.held == 0)
        station.enable(alias: "Cart")
        #expect(sleep.held == 1)

        let listed = station.state.folderListRevision
        #expect(await station.sharedFolders.add(fixture.primary) == nil)
        #expect(station.state.folderListRevision == listed + 1)
        let session = SessionID()
        let page = try await station.browser.page(folderID: nil, cursor: nil, session: session)
        let id = try #require(page.entries.first { $0.kind == .shared }?.id)
        _ = try await station.browser.page(folderID: id, cursor: nil, session: session)
        #expect(try await station.browser.resolve(id, session: session).path == fixture.primary.resolvingSymlinksInPath().path)
        station.sharedFolders.remove(id: station.sharedFolders.folders[0].id)
        await #expect(throws: RemoteFolderBrowser.Refusal.self) { try await station.browser.resolve(id, session: session) }
        station.disable()
        #expect(sleep.held == 0)
    }
}
