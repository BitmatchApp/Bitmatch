import Foundation

enum SettingsWindowSize {
    static let width: CGFloat = 640
    /// The tab strip sits outside the measured page.
    static let tabStrip: CGFloat = 58

    static func height(content: CGFloat?, visibleHeight: CGFloat?) -> CGFloat {
        let limit = min(720, max(260, (visibleHeight ?? 800) - 80))
        return min(max((content ?? 360) + tabStrip, 260), limit)
    }
}
