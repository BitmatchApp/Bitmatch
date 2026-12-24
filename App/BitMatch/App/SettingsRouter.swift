import Foundation

/// Lets a menu command open Settings at a certain place.
@MainActor
final class SettingsRouter: ObservableObject {
    enum Request: Equatable { case pane(SettingsPane), paraShootSetup }
    @Published var request: Request?
}
