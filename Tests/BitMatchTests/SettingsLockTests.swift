import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

@MainActor
@Suite(.serialized)
struct SettingsLockTests {
    /// All 256 combinations against the conditions that stood in the views.
    /// Plant: drop `|| state.queuedCardIsRunning` from `.hiddenFiles`.
    @Test func everyControlIsOffExactlyWhenItWas() {
        for bits in 0..<256 {
            func on(_ bit: Int) -> Bool { bits & (1 << bit) != 0 }
            let state = SettingsLockState(copyIsRunning: on(0), queuedCardIsRunning: on(1), queueIsRunning: on(2),
                                          isPreparing: on(3), isEditingQueuedCard: on(4), canMoveSettings: on(5),
                                          moreCardsWait: on(6), isQuick: on(7))
            func isOff(_ control: SettingsControl) -> Bool { SettingsLock.reason(for: control, state) != nil }
            #expect(isOff(.hiddenFiles) == (on(0) || on(1) || on(4)))
            #expect(isOff(.afterSafe) == (on(0) || on(2) || on(3)))
            for control in [SettingsControl.folderName, .clearJobDetails, .pluggedInCard] {
                #expect(isOff(control) == on(4))
            }
            #expect(isOff(.clipPictures) == (on(4) || on(7)))
            #expect(isOff(.moveSettings) == !on(5))
        }
    }

    /// Plant: ask about the edit first in `.hiddenFiles`, or drop
    /// `&& state.moreCardsWait`.
    @Test func theReasonIsTheOneThatEndsFirst() {
        let copying = "Available when the current copy or check finishes."
        #expect(SettingsLock.reason(for: .hiddenFiles, .init(copyIsRunning: true, isEditingQueuedCard: true)) == copying)
        #expect(SettingsLock.reason(for: .afterSafe, .init(copyIsRunning: true, queueIsRunning: true)) == copying)
        for control in [SettingsControl.hiddenFiles, .afterSafe] {
            #expect(SettingsLock.reason(for: control, .init(copyIsRunning: true, queueIsRunning: true, moreCardsWait: true))
                == "Available when the queue finishes.")
        }
        #expect(SettingsLock.reason(for: .clearJobDetails, .init(isEditingQueuedCard: true))
            == "Finish editing the queued card to clear these.")
    }

    /// Quick checks no clip, so there is never a picture. The choice stays.
    /// Plant: leave `isQuick` out of `settingsLockState`.
    @Test func quickLocksClipPicturesAndKeepsTheChoice() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        coordinator.reportSettings.includeThumbnails = true
        #expect(coordinator.settingsLock(.clipPictures) == nil)
        coordinator.verificationMode = .quick
        #expect(coordinator.settingsLock(.clipPictures) == "Quick doesn’t check clips, so there are no pictures.")
        #expect(coordinator.reportSettings.includeThumbnails)
        coordinator.verificationMode = .standard
        #expect(coordinator.settingsLock(.clipPictures) == nil)
        await fixture.cleanup()
    }

    /// An idle app locks nothing, and a running copy is seen.
    /// Plant: in `settingsLockState`, leave out `copyIsRunning`.
    @Test func theCoordinatorFillsInTheState() async throws {
        let fixture = try await SharedProjectFixture.make(blocked: true, prepareCard: false)
        let coordinator = fixture.coordinator
        #expect(coordinator.settingsLockState == SettingsLockState())
        _ = try await coordinator.enqueueSelectionPrepared()
        _ = try await coordinator.startSetupTransfersPrepared()
        #expect(await waitUntil(timeout: .seconds(10)) { await fixture.operations.starts.count == 1 })
        #expect(coordinator.settingsLockState.copyIsRunning)
        #expect(!coordinator.settingsLockState.moreCardsWait)
        for control in [SettingsControl.hiddenFiles, .afterSafe] {
            #expect(coordinator.settingsLock(control) == "Available when the current copy or check finishes.")
        }
        #expect(coordinator.settingsLock(.moveSettings) != nil)
        coordinator.cancelOperation()
        await fixture.cleanup()
    }
}
