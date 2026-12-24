import Testing
@testable import BitMatch

struct SettingsPaneTests {
    /// Every page name a version could have saved opens the page that holds
    /// those settings now.
    /// Plant: let "ParaShoot" open General.
    @Test(arguments: [
        (nil, .general), ("", .general), ("Nonsense", .general), ("General", .general), ("Experiments", .general),
        ("Transfers", .transfers), ("Verification", .transfers), ("ParaShoot", .transfers),
        ("Cards", .cards), ("Cameras", .cards), ("Reports", .reports),
        ("Connections", .connections), ("Remote", .connections), ("Backups", .connections)
    ] as [(String?, SettingsPane)])
    func aSavedPageNameOpensItsSettings(name: String?, pane: SettingsPane) {
        #expect(SettingsPane(savedName: name) == pane)
    }

    /// Plant: change a raw value.
    @Test func everyPageFindsItselfAgain() {
        for pane in SettingsPane.allCases { #expect(SettingsPane(savedName: pane.rawValue) == pane) }
        #expect(SettingsPane.shown.map(\.title) == ["General", "Transfers", "Cards", "Reports", "Connections"])
    }
}
