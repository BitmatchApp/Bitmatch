import Foundation

/// The pages of Settings.
enum SettingsPane: String, CaseIterable, Identifiable, Sendable {
    case general = "General", transfers = "Transfers", cards = "Cards", reports = "Reports", connections = "Connections"

    static let savedNameKey = "BitMatchSelectedSettingsPane"
    var id: Self { self }
    var title: String { rawValue }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .transfers: "arrow.left.arrow.right"
        case .cards: "sdcard"
        case .reports: "doc.text"
        case .connections: "network"
        }
    }

    /// The page that now holds what the saved page held, also for the names
    /// older versions saved. It only translates and never saves.
    init(savedName: String?) {
        switch savedName {
        case "Transfers", "Verification", "ParaShoot": self = .transfers
        case "Cards", "Cameras": self = .cards
        case "Reports": self = .reports
        case "Connections", "Backups", "Remote": self = .connections
        default: self = .general
        }
    }

    /// iPhone and iPad have nothing to connect.
    static var shown: [Self] {
        #if os(macOS)
        allCases
        #else
        allCases.filter { $0 != .connections }
        #endif
    }
}
