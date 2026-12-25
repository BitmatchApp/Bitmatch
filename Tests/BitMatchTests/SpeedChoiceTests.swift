import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// Automatic or Custom follows from the three saved values.
@MainActor
struct SpeedChoiceTests {
    private func withDefaults(_ body: (UserDefaults, String) throws -> Void) throws {
        let suite = "BitMatchTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try body(defaults, suite)
    }

    /// Plant: forget `verifyWhileCopying` in `usesCustomSpeed`.
    @Test func anyOfTheThreeValuesMakesItCustom() throws {
        try withDefaults { defaults, _ in
            #expect(!GeneralSettings(defaults: defaults).usesCustomSpeed)
        }
        let changes: [(GeneralSettings) -> Void] = [
            { $0.copyWorkers = 4 }, { $0.verifyWorkers = 1 }, { $0.verifyWhileCopying = false }
        ]
        for change in changes {
            try withDefaults { defaults, _ in
                let settings = GeneralSettings(defaults: defaults)
                change(settings)
                #expect(settings.usesCustomSpeed)
                #expect(GeneralSettings(defaults: defaults).usesCustomSpeed)
            }
        }
        // A number typed by hand, which the menu keeps.
        try withDefaults { defaults, _ in
            defaults.set(3, forKey: GeneralSettings.copyWorkersKey)
            let settings = GeneralSettings(defaults: defaults)
            #expect(settings.usesCustomSpeed)
            #expect(settings.copyWorkerChoices.contains(3))
        }
    }

    /// Plant: ignore the mode, or ignore `checksWhileCopying`.
    @Test func onlyChoicesThatDoSomethingShow() {
        for mode in VerificationMode.allCases {
            #expect(SpeedChoice.showsCheckWhileCopying(mode) == (mode != .quick))
            #expect(SpeedChoice.showsFilesChecked(mode, checksWhileCopying: true) == (mode != .quick))
            #expect(!SpeedChoice.showsFilesChecked(mode, checksWhileCopying: false))
        }
    }

    /// Plant: take the first mode.
    @Test func quickCountsOnlyWhenEveryCardIsQuick() {
        #expect(SpeedChoice.mode(for: [.quick, .quick]) == .quick)
        #expect(SpeedChoice.mode(for: [.quick, .thorough]) == .thorough)
        #expect(SpeedChoice.mode(for: [.standard, .quick]) == .standard)
    }

    /// Plant: leave `verifyWorkers` out of `useAutomaticSpeed`.
    @Test func automaticIsWhatANewMacHas() throws {
        try withDefaults { defaults, suite in
            let settings = GeneralSettings(defaults: defaults)
            settings.useAutomaticSpeed()
            #expect(defaults.persistentDomain(forName: suite)?.isEmpty != false)

            settings.copyWorkers = 8
            settings.verifyWorkers = 1
            settings.verifyWhileCopying = false
            #expect(GeneralSettings.transferConcurrency(defaults: defaults) != .automatic)
            settings.useAutomaticSpeed()
            #expect(!settings.usesCustomSpeed)
            #expect(GeneralSettings.transferConcurrency(defaults: defaults) == .automatic)
        }
    }
}
