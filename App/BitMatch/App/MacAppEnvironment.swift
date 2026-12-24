// MacAppEnvironment.swift - builds the Mac app's state once
//
// SharedAppCoordinator is the only state owner, as on iPad and iPhone. The
// Mac adds three small companions that read from and write to it and keep no
// copy of its state: SFTP off-site backups (the thesis's named Mac
// exception), volume access and backup-drive discovery, and choosing a
// detected camera card as the source.
import Foundation
import SwiftUI

#if DEBUG
/// App-hosted unit tests launch BitMatch.app before their own fixtures exist.
/// Keep that host away from the user's drives and saved transfer state. This
/// predicate is compiled out of Release builds.
enum MacUnitTestHost {
    static func isRunning(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
    }

    // Parallel XCTest app hosts have different process IDs. Reuse these
    // locations within one host and clear them at launch and normal exit.
    static var defaultsSuiteName: String {
        "BitMatch.UnitTestHost.\(ProcessInfo.processInfo.processIdentifier)"
    }

    private static var scratchDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("BitMatchUnitTestHost-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    }

    static var journalURL: URL {
        scratchDirectory.appendingPathComponent("history.json")
    }

    static func clearState() {
        UserDefaults(suiteName: defaultsSuiteName)?.removePersistentDomain(forName: defaultsSuiteName)
        try? FileManager.default.removeItem(at: scratchDirectory)
    }
}
#endif

@MainActor
final class MacAppEnvironment: ObservableObject {
    let coordinator: SharedAppCoordinator
    let remoteBackups: MacRemoteBackupController
    let remoteStation: MacRemoteStation
    let volumeAccess: MacVolumeAccessModel
    let cameraAutoSource: MacCameraAutoSourceController
    /// Progress and the verdict on the Dock icon; the real app only.
    private(set) var dockTile: DockTileController?
    private(set) var transferSignals: MacTransferSignalController?

    init(
        coordinator: SharedAppCoordinator,
        remoteBackups: MacRemoteBackupController,
        monitorsVolumes: Bool = true
    ) {
        self.coordinator = coordinator
        self.remoteBackups = remoteBackups
        let volumeAccess = MacVolumeAccessModel(shared: coordinator, enableVolumeMonitoring: monitorsVolumes)
        self.volumeAccess = volumeAccess
        self.remoteStation = MacRemoteStation(coordinator: coordinator, volumes: volumeAccess)
        self.cameraAutoSource = MacCameraAutoSourceController(
            shared: coordinator,
            volumeAccess: volumeAccess,
            startMonitoring: monitorsVolumes
        )
    }

    /// The app: the Core Data project store and its job view model, and the
    /// coordinator on the real macOS services.
    static func make(platformManager: PlatformManager = MacOSPlatformManager.shared) -> MacAppEnvironment {
        let environment = assemble(
            store: CoreDataPhotographerJobStore(persistence: BitMatchPersistenceController.shared),
            journal: LocalTransferJournal(),
            platformManager: platformManager
        )
        let coordinator = environment.coordinator
        if coordinator.defaults.bool(forKey: "BitMatchRemoteEnabled") {
            environment.remoteStation.enable(alias: coordinator.defaults.string(forKey: "BitMatchStationAlias") ?? "DIT cart")
        }
        coordinator.paraShoot = .live(volumes: environment.volumeAccess, worker: coordinator.selectionWorker)
        environment.dockTile = DockTileController(coordinator: coordinator)
        environment.transferSignals = MacTransferSignalController(coordinator: coordinator)
        return environment
    }

    /// The app's state without its Dock icon, signals and remote station, so
    /// that a test can launch it on a throwaway store.
    static func assemble(store: CoreDataPhotographerJobStore, journal: LocalTransferJournal,
                         platformManager: PlatformManager, defaults: UserDefaults = .standard,
                         monitorsVolumes: Bool = true) -> MacAppEnvironment {
        let remoteBackupCoordinator = RemoteBackupCoordinator(store: store)
        let jobs = makeProjectViewModel(store: store, remoteBackupCoordinator: remoteBackupCoordinator,
                                        journal: journal, workflowDefaults: defaults)
        let coordinator = SharedAppCoordinator(platformManager: platformManager, transferJournal: journal,
                                               photographerJobViewModel: jobs, defaults: defaults)
        // No queue: saved server uploads stay as they are.
        let remoteBackups = MacRemoteBackupController(
            photographerJobViewModel: jobs,
            results: { [weak coordinator] in coordinator?.results ?? [] }
        )
        return MacAppEnvironment(coordinator: coordinator, remoteBackups: remoteBackups, monitorsVolumes: monitorsVolumes)
    }

    static func makeProjectViewModel(store: any PhotographerJobStore,
                                     remoteBackupCoordinator: any ProjectRemoteCoordinator,
                                     journal: LocalTransferJournal,
                                     workflowDefaults: UserDefaults = .standard) -> PhotographerJobViewModel {
        PhotographerJobViewModel(store: store, remoteBackupCoordinator: remoteBackupCoordinator,
                                 workflowDefaults: workflowDefaults,
                                 recoveryRecords: journal.records, historyAvailable: journal.historyAvailable)
    }

    /// Tests and previews: the given coordinator, no volume or camera
    /// monitoring, and no SFTP queue or scheduler.
    static func makeForTesting(coordinator: SharedAppCoordinator) -> MacAppEnvironment {
        MacAppEnvironment(
            coordinator: coordinator,
            remoteBackups: MacRemoteBackupController(
                photographerJobViewModel: coordinator.photographerJobViewModel,
                results: { [weak coordinator] in coordinator?.results ?? [] }
            ),
            monitorsVolumes: false
        )
    }

    #if DEBUG
    /// The XCTest app host needs a window, but no live drive discovery,
    /// persisted projects, transfer history or remote queue scheduler.
    static func makeForUnitTestHost() -> MacAppEnvironment {
        let persistence = BitMatchPersistenceController(inMemory: true)
        let store = CoreDataPhotographerJobStore(persistence: persistence)
        let defaults = UserDefaults(suiteName: MacUnitTestHost.defaultsSuiteName)!
        let coordinator = SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            transferJournal: LocalTransferJournal(fileURL: MacUnitTestHost.journalURL),
            photographerJobViewModel: PhotographerJobViewModel(store: store),
            defaults: defaults
        )
        return makeForTesting(coordinator: coordinator)
    }
    #endif
}

extension View {
    /// The Mac companions views further down read as environment objects.
    /// Apply at every hosting root (the main window).
    func macCompanions(_ environment: MacAppEnvironment) -> some View {
        self
            .environmentObject(environment.remoteBackups)
            .environmentObject(environment.volumeAccess)
    }
}
