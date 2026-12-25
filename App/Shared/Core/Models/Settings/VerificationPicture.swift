import BitMatchEngine

/// What a verification mode reads, in a few words under a card and a drive.
/// The engine's `readPassCountsMatchEachVerificationMode` counts the same
/// reads. Change both together.
struct VerificationPicture: Equatable, Sendable {
    let card: String
    let backup: String
    let caption: String
    /// Below the menu. Nil when the caption says it already.
    let line: String?
    let isWarning: Bool

    var spoken: String { "Card: \(card). Backups: \(backup). \(caption)" }

    /// The menu as VoiceOver reads it.
    static func spokenChoice(_ mode: VerificationMode) -> String {
        spokenChoice(mode, line: make(for: mode).line)
    }

    /// Quick says what it can't do because it is Quick, never because a line
    /// is missing.
    static func spokenChoice(_ mode: VerificationMode, line: String?) -> String {
        let quick = mode == .quick ? "Checks file sizes only. Never marks a card safe to erase." : nil
        return ["\(mode.rawValue).", quick, line].compactMap { $0 }.joined(separator: " ")
    }

    static func make(for mode: VerificationMode) -> Self {
        let matches = "When every backup matches, the card can be called safe to erase."
        return switch mode {
        case .quick:
            .init(card: "Read once, to copy", backup: "Only sizes are checked",
                  caption: "Quick never calls a card safe to erase.", line: nil, isWarning: true)
        case .standard:
            .init(card: "Read once, plus spot checks", backup: "Read back in full", caption: matches,
                  line: "Right for most people.", isWarning: false)
        case .thorough:
            .init(card: "Read twice", backup: "Read back in full", caption: matches,
                  line: "Also reads the card a second time. Takes longer.", isWarning: false)
        case .paranoid:
            .init(card: "Read again for each backup", backup: "Every byte compared", caption: matches,
                  line: "Reads the card again for each backup and compares every byte. Takes the longest.", isWarning: false)
        }
    }
}
