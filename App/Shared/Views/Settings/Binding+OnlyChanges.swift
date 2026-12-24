import SwiftUI

extension Binding where Value: Equatable {
    /// Writes only a different value. Some controls write the value they show
    /// when they appear or lose focus, and looking at Settings must save
    /// nothing.
    @MainActor var onlyChanges: Binding {
        Binding(get: { wrappedValue }, set: { if $0 != wrappedValue { wrappedValue = $0 } })
    }
}
