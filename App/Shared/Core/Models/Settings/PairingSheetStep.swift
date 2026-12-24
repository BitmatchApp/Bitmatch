/// What the sheet for a new device shows.
enum PairingSheetStep: Equatable, Sendable {
    case code(String), asking(String), ended

    /// Somebody who asks comes before the code. Without either it is over:
    /// two minutes, too many tries, or the device went away.
    static func make(code: String?, requestedName: String?) -> Self {
        if let requestedName { return .asking(requestedName) }
        return code.map(Self.code) ?? .ended
    }
}
