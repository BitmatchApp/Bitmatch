import AppKit
import Foundation
import SwiftUI
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
@Suite(.serialized)
struct SettingsWindowTests {
    /// Plant: let `.paraShootSetup` lead to General.
    @Test func aRequestLeadsToItsPageAndSheet() {
        #expect(PreferencesWindow.target(for: .paraShootSetup).pane == .transfers)
        #expect(PreferencesWindow.target(for: .paraShootSetup).sheet == .paraShoot)
        #expect(PreferencesWindow.target(for: .pane(.connections)).pane == .connections)
        #expect(PreferencesWindow.target(for: .pane(.connections)).sheet == nil)
    }

    /// Plant: drop `min(…, limit)`.
    @Test func theWindowFitsItsPageAndTheScreen() {
        #expect(SettingsWindowSize.height(content: 100, visibleHeight: 1_000) == 260)
        #expect(SettingsWindowSize.height(content: 400, visibleHeight: 1_000) == 458)
        #expect(SettingsWindowSize.height(content: 2_000, visibleHeight: 1_000) == 720)
        #expect(SettingsWindowSize.height(content: 2_000, visibleHeight: 600) == 520)
        #expect(SettingsWindowSize.height(content: nil, visibleHeight: nil) == 418)
    }

    /// Plant: leave `transferIsRunning = isRunning` out of
    /// `transferStateDidChange`.
    @Test func checkNowKnowsWhenBitMatchItselfIsBusy() throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let app = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
                                       transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
                                       projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        let updater = UpdaterController(coordinator: app)
        #expect(!updater.transferIsRunning)
        app.isOperationInProgress = true
        #expect(updater.transferIsRunning)
        #expect(!updater.canCheckForUpdates)
        app.isOperationInProgress = false
        #expect(!updater.transferIsRunning)
    }

    /// Plant: leave `wasAsked` out of the guard in
    /// `ParaShootStatusAnnouncement.text`.
    @Test func paraShootIsAnnouncedOnlyAfterCheckAgain() {
        var announcement = ParaShootStatusAnnouncement()
        let byItself = announcement.text(for: .stopped)
        announcement.ask()
        let asked = announcement.text(for: .stopped)
        let later = announcement.text(for: .channel)
        #expect(byItself == nil)
        #expect(asked == "ParaShoot isn’t running. Open it before you copy.")
        #expect(later == nil)
    }

    /// Plant: set `wasAsked = false` for every status in
    /// `ParaShootStatusAnnouncement.text`.
    @Test func paraShootStillOpeningIsNotTheLastWord() {
        var announcement = ParaShootStatusAnnouncement()
        announcement.ask()
        let opening = announcement.text(for: .starting)
        let result = announcement.text(for: .channel)
        let later = announcement.text(for: .stopped)
        #expect(opening == "Waiting for ParaShoot to finish opening")
        #expect(result == "ParaShoot is running and its request channel is present")
        #expect(later == nil)
    }

    private func show<V: View>(_ view: V, height: CGFloat = 720) async throws -> NSWindow {
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: SettingsWindowSize.width, height: height),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.preventsApplicationTerminationWhenModal = true
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        for _ in 0..<10 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
        return window
    }

    /// Plant: take `SheetAllowsLogOut` off one sheet.
    @Test func anOpenSheetLetsTheMacLogOut() async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let app = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
                                       transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
                                       projectStore: InMemoryPhotographerJobStore(), defaults: folders.defaults)
        let companions = MacAppEnvironment.makeForTesting(coordinator: app)
        let sheets: [AnyView] = [AnyView(ParaShootSetupSheet()), AnyView(ExperimentsSettingsSheet()),
                                 AnyView(PairDeviceSheet().environmentObject(companions.remoteStation))]
        for sheet in sheets {
            let window = try await show(sheet)
            #expect(!window.preventsApplicationTerminationWhenModal)
            window.close()
        }
    }

    /// Reading the experiments answers the invitation. Having them one level
    /// down must not.
    /// Plant: leave `markSeen()` out of `ExperimentsSettingsSheet`.
    @Test func openingTheExperimentsCountsAsSeen() async throws {
        let suite = "BitMatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = ExperimentPreferences(defaults: defaults)
        let window = try await show(ExperimentsSettingsSheet(preferences: preferences))
        window.close()
        #expect(defaults.bool(forKey: ExperimentPreferences.invitationKey))
        #expect([0, 1, 2].map(SettingsText.experiments) == ["Off", "1 on", "2 on"])
    }

    /// Looking at Settings saves nothing: every page name a version could have
    /// saved, with nothing else saved and with odd values.
    /// Plant: `.onAppear { generalSettings.playSounds = false }` on one page.
    /// It also proves that the page appears here.
    @Test(arguments: [nil, "General", "Verification", "Backups", "Reports", "Remote", "ParaShoot", "Cameras", "Experiments",
                      "Transfers", "Cards", "Connections"] as [String?], [false, true])
    func openingAPageSavesNothing(savedName: String?, oddValues: Bool) async throws {
        let folders = try CoordinatorFolders()
        defer { folders.cleanup() }
        let defaults = folders.defaults
        defaults.set(savedName, forKey: SettingsPane.savedNameKey)
        if oddValues {
            defaults.set(true, forKey: "BitMatchParaShootWhenSafe")
            defaults.set(true, forKey: "BitMatchAutoEjectWhenSafe")
            defaults.set(3, forKey: GeneralSettings.copyWorkersKey)
            defaults.set(VerificationMode.paranoid.rawValue, forKey: "lastVerificationMode")
            defaults.set(false, forKey: "BitMatchGenerateASCMHL")
            ReportPrefsStore(defaults: defaults).save(ReportPrefs(clientName: "Northlight Films", autoPopulateSource: false))
            let naming = CameraLabelSettings(position: .suffix, separator: .dot, groupByCamera: true)
            defaults.set(try JSONEncoder().encode(naming), forKey: "destLabelSettings")
        }
        let app = SharedAppCoordinator(platformManager: RecordingPlatformManager(fileOperations: RecordingFileOperations()),
                                       transferJournal: LocalTransferJournal(fileURL: folders.journalURL),
                                       projectStore: InMemoryPhotographerJobStore(), defaults: defaults)
        #expect(app.cameraLabelSettings.groupByCamera == oddValues && (app.generalSettings.copyWorkers == 3) == oddValues)
        let companions = MacAppEnvironment.makeForTesting(coordinator: app)
        // The start itself may save. Look only after it has settled.
        try await Task.sleep(for: .milliseconds(100))
        let keys = [SettingsPane.savedNameKey, ExperimentPreferences.invitationKey, ExperimentPreferences.choicesKey,
                    GeneralSettings.playSoundsKey, "BitMatchStationAlias"]
        func saved() -> NSDictionary {
            (defaults.persistentDomain(forName: folders.defaultsSuiteName) ?? [:]) as NSDictionary
        }
        func standard() -> [String] { keys.map { String(describing: UserDefaults.standard.object(forKey: $0)) } }
        let before = saved(), standardBefore = standard()

        let window = try await show(PreferencesWindow(
            coordinator: app, cameraAutoSource: companions.cameraAutoSource, volumeAccess: companions.volumeAccess,
            updater: UpdaterController(coordinator: app), router: SettingsRouter())
            .environmentObject(companions.remoteStation)
            .defaultAppStorage(defaults))
        window.close()
        #expect(saved() == before)
        #expect(standard() == standardBefore)
    }
}
