/// What the sheet for a new device shows.
enum PairingSheetStep: Equatable, Sendable {
    /// `problem` is what keeps devices from using this code.
    case code(String, problem: String? = nil), asking(String), ended

    /// VoiceOver reads it when it appears, because it comes after the sheet.
    var problem: String? {
        if case .code(_, let problem) = self { problem } else { nil }
    }

    /// Somebody who asks comes before the code. Without either it is over:
    /// two minutes, too many tries, or the device went away.
    static func make(code: String?, requestedName: String?, problem: String?) -> Self {
        if let requestedName { return .asking(requestedName) }
        guard let code else { return .ended }
        return .code(code, problem: problem)
    }
}
