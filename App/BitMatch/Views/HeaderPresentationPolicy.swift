import CoreGraphics

enum HeaderPresentationPolicy {
    static let modePickerWidth: CGFloat = 390

    /// The window title names the selected tab, or "History" while History is shown.
    static func windowTitle(mode: AppMode, showingHistory: Bool) -> String {
        showingHistory ? "History" : mode.rawValue
    }

    /// The File menu and its notification handler must agree with the
    /// visible Start button. History never owns a startable setup.
    static func canStartFromMenu(mode: AppMode, showingHistory: Bool, editingText: Bool, enabled: Bool) -> Bool {
        enabled && !showingHistory && !editingText && mode != .masterReport
    }

    /// The tab strip stays visible in History; picking a tab leaves History.
    static func modeSelectionClosesHistory(showingHistory: Bool) -> Bool {
        showingHistory
    }
}
