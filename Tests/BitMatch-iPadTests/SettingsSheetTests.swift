import SwiftUI
import Testing
import UIKit
import BitMatchEngine
@testable import BitMatch_iPad

@MainActor
@Suite(.serialized)
struct SettingsSheetTests {
    /// Plant: return `allCases` in `SettingsPane.shown` on every platform.
    @Test func thereIsNothingToConnectHere() {
        #expect(SettingsPane.shown == [.general, .transfers, .cards, .reports])
    }

    /// Plant: let `.transfers` never warn.
    @Test func theListSaysTheModeAndWarnsOnlyForQuick() {
        for mode in VerificationMode.allCases {
            let row = SettingsRowSummary.make(.transfers, mode: mode, makesReports: true)
            #expect(row.value == mode.rawValue)
            #expect(row.warns == (mode == .quick))
        }
        #expect(SettingsRowSummary.make(.transfers, mode: .quick, makesReports: true).spoken
            == "Transfers, Quick. Never marks a card safe to erase.")
        #expect(SettingsRowSummary.make(.reports, mode: .quick, makesReports: false).value == "Off")
        #expect(SettingsRowSummary.make(.general, mode: .quick, makesReports: true).value == nil)
    }

    /// Plant: show the Mac's sentence here too.
    @Test func hereSpeedNamesTheHardDrive() {
        #expect(SettingsText.speedHelp
            == "BitMatch can’t tell a hard drive from an SSD here. If a backup is a hard drive, choose Custom and set the numbers to 1. Changes apply to the next copy.")
        #expect(SettingsText.filesChecked == "Files checked at once")
    }

    /// Here the switch also covers a paused queue and low background time.
    /// Plant: show the Mac's name here too.
    @Test func hereTheAttentionNoticeNamesTheQueue() {
        #expect(SettingsText.notifyAttention == "A card or the queue needs attention")
        #expect(SettingsText.spokenNotify(SettingsText.notifyAttention)
            == "Notify me when a card or the queue needs attention")
    }

    /// Projects run on the Mac.
    /// Plant: show the Mac's sentence here too.
    @Test func hereFolderNamesDoNotMentionProjects() {
        #expect(SettingsText.folderNameHelp
            == "A-Cam is the camera label you give a card. A001 is the card’s name. If the folder already exists, BitMatch adds a number.")
    }

    /// Looking at Settings saves nothing.
    /// Plant: `.onAppear { generalSettings.notifyForEachCardInQueue = true }`
    /// on one page. It also proves that the page appears here.
    @Test(arguments: [[], [SettingsPane.general], [.transfers], [.cards], [.reports]] as [[SettingsPane]])
    func openingAPageSavesNothing(path: [SettingsPane]) async throws {
        let suite = "BitMatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        defaults.set(3, forKey: GeneralSettings.copyWorkersKey)
        defaults.set(VerificationMode.paranoid.rawValue, forKey: "lastVerificationMode")
        let naming = CameraLabelSettings(position: .suffix, separator: .dot, groupByCamera: true)
        defaults.set(try JSONEncoder().encode(naming), forKey: CameraLabelModel.settingsKey)
        let app = SharedAppCoordinator(
            platformManager: IOSPlatformManager.shared,
            transferJournal: LocalTransferJournal(fileURL: root.appendingPathComponent("history.json")),
            projectStore: UserDefaultsPhotographerJobStore(defaults: defaults), defaults: defaults)
        try await Task.sleep(for: .milliseconds(100))
        #expect(app.cameraLabelSettings.groupByCamera && app.generalSettings.copyWorkers == 3)
        let screenKeys = ["PreventAutoLockDuringTransfer", "DimScreenWhileAwake"]
        func saved() -> NSDictionary { (defaults.persistentDomain(forName: suite) ?? [:]) as NSDictionary }
        func screen() -> [String] { screenKeys.map { String(describing: UserDefaults.standard.object(forKey: $0)) } }
        let before = saved(), screenBefore = screen()

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: SettingsSheetView(coordinator: app, path: path))
        window.isHidden = false
        try await Task.sleep(for: .milliseconds(400))
        window.isHidden = true
        #expect(saved() == before)
        #expect(screen() == screenBefore)
    }
}
