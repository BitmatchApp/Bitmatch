import Testing
@testable import BitMatch

struct HeaderPresentationPolicyTests {
    @Test func theWindowCanGrowIntoAnExpandedWorkbench() {
        #expect(WindowPresentationPolicy.maximumWidth >= 1200)
        #expect(WindowPresentationPolicy.initialWidth == 900)
    }

    @Test func minimumWindowAlwaysKeepsThePrincipalModePickerVisible() {
        #expect(HeaderPresentationPolicy.modePickerWidth == 390)
        #expect(WindowPresentationPolicy.minimumWidth >= 760)
        #expect(WindowPresentationPolicy.minimumWidth >= HeaderPresentationPolicy.modePickerWidth)
        #expect(WindowPresentationPolicy.initialWidth >= WindowPresentationPolicy.minimumWidth)
    }

    @Test func startShortcutRequiresAVisibleReadyButtonOutsideTextEditing() {
        for mode in AppMode.allCases {
            #expect(!HeaderPresentationPolicy.canStartFromMenu(
                mode: mode, showingHistory: true, editingText: false, enabled: true))
            #expect(!HeaderPresentationPolicy.canStartFromMenu(
                mode: mode, showingHistory: false, editingText: true, enabled: true))
            #expect(!HeaderPresentationPolicy.canStartFromMenu(
                mode: mode, showingHistory: false, editingText: false, enabled: false))
            #expect(HeaderPresentationPolicy.canStartFromMenu(
                mode: mode, showingHistory: false, editingText: false, enabled: true) == (mode != .masterReport))
        }
    }

    @Test func returningUsersKeepTheirWindowPlacement() {
        #expect(!WindowPresentationPolicy.shouldCenterWindow(hasSavedPlacement: true, isInterfaceLab: false))
        #expect(WindowPresentationPolicy.shouldCenterWindow(hasSavedPlacement: false, isInterfaceLab: false))
        #expect(WindowPresentationPolicy.shouldCenterWindow(hasSavedPlacement: true, isInterfaceLab: true))
    }

    @Test func windowTitleNamesTheTabOrHistory() {
        #expect(HeaderPresentationPolicy.windowTitle(mode: .copyAndVerify, showingHistory: false) == "Copy & Verify")
        #expect(HeaderPresentationPolicy.windowTitle(mode: .compareFolders, showingHistory: false) == "Check")
        #expect(HeaderPresentationPolicy.windowTitle(mode: .masterReport, showingHistory: true) == "History")
    }

    @Test func pickingATabWhileInHistoryLeavesHistory() {
        #expect(HeaderPresentationPolicy.modeSelectionClosesHistory(showingHistory: true))
        #expect(!HeaderPresentationPolicy.modeSelectionClosesHistory(showingHistory: false))
    }
}
