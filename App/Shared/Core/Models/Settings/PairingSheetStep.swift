/// What the sheet for a new device shows.
enum PairingSheetStep: Equatable, Sendable {
    /// `problem` is what is wrong with the network, so a dead code has a reason.
    case code(String, problem: String? = nil), asking(String), ended

    /// Somebody who asks comes before the code. Without either it is over:
    /// two minutes, too many tries, or the device went away.
    static func make(code: String?, requestedName: String?, networkMessage: String?) -> Self {
        if let requestedName { return .asking(requestedName) }
        guard let code else { return .ended }
        return .code(code, problem: networkMessage)
    }
}
