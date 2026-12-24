import Foundation
import BitMatchEngine

/// What the Advanced options section says, on every platform.
///
/// Verification mode, ASC MHL and reports are opt-in power features (THESIS
/// promise 4), so they live under one collapsed "Advanced" disclosure. The
/// disclosure label stays plain unless something is set away from its default,
/// and then it names only that setting. The one-line summary above Advanced
/// keeps saying whether the copy is verified (promise 2); this does not repeat it.
struct TransferOptionsPresentation: Equatable, Sendable {
    /// The default the note compares against. It mirrors
    /// `SharedAppCoordinator.verificationMode`'s initial value; it does not set it.
    /// ASC MHL and reports default to on (the `BitMatchGenerateASCMHL` fallback
    /// and `ReportPrefs.makeReport`), so only "off" is worth a note.
    static let defaultVerificationMode: VerificationMode = .standard

    /// Trailing text on the Advanced label. Empty when every option is at its default.
    let advancedNote: String
    let verificationDetail: String
    let ascMHLEnabled: Bool
    let ascMHLFootnote: String
    let reportToggleTitle: String

    /// Pass `nil` for an option the screen does not show (Compare shows only
    /// the verification mode).
    static func make(
        verificationMode: VerificationMode,
        generateASCMHL: Bool?,
        makeReport: Bool?,
        cameraLabel: String?,
        hasJobDetails: Bool = false,
        includesVerificationNote: Bool = true,
        isCompare: Bool = false,
        writesPDF: Bool = TransferOptionsPresentation.platformWritesPDF
    ) -> TransferOptionsPresentation {
        var notes: [String] = []
        if includesVerificationNote && verificationMode != defaultVerificationMode {
            notes.append("\(verificationMode.rawValue) mode")
        }
        if generateASCMHL == false, ascMHLEnabled(for: verificationMode) {
            notes.append("ASC MHL off")
        }
        if makeReport == false {
            notes.append("Reports off")
        }
        // Details stay for the next card, so an old client's name could go out
        // by accident.
        if hasJobDetails {
            notes.append("Job details added")
        }
        if let label = cameraLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            notes.append("Label: \(label)")
        }

        let enabled = ascMHLEnabled(for: verificationMode)
        return TransferOptionsPresentation(
            advancedNote: notes.joined(separator: " · "),
            verificationDetail: isCompare
                ? CompareCheckPlan.make(for: verificationMode).summary
                : verificationMode.description,
            ascMHLEnabled: enabled,
            ascMHLFootnote: ascMHLFootnote(for: verificationMode),
            reportToggleTitle: reportToggleTitle(writesPDF: writesPDF)
        )
    }

    /// ASC MHL records checksums, and Quick mode computes none.
    static func ascMHLEnabled(for mode: VerificationMode) -> Bool {
        mode != .quick
    }

    static func ascMHLFootnote(for mode: VerificationMode) -> String {
        ascMHLEnabled(for: mode)
            ? SettingsText.ascMHLHelp
            : SettingsText.ascMHLInQuick
    }

    /// BitMatch adds to the card's own record. When it cannot, the copy still
    /// verifies but the transfer ends unfinished. Say so beforehand. When the
    /// record shows a lost or changed file, every run keeps the card, so no
    /// setting is offered as a way around it. Nor is one when the record may
    /// say that a file failed. `leftOut` is what the settings leave out of
    /// this copy.
    static func existingASCMHLWarning(problem: ASCMHLGenerator.RecordProblem?, generateASCMHL: Bool,
                                      mode: VerificationMode, leftOut: [String] = []) -> String? {
        guard let problem else { return nil }
        guard problem.cardConcern == nil else {
            return "\(problem.text) Keep the card. Your files will still be copied, but BitMatch won’t show this card as safe to erase."
        }
        guard generateASCMHL, ascMHLEnabled(for: mode) else { return nil }
        if let files = problem.onlyIfLeftOut, files.isDisjoint(with: leftOut) { return nil }
        // A copy that leaves files out never shows the card as safe to erase,
        // so turning ASC MHL off only avoids the error.
        let verdict = problem.onlyIfLeftOut == nil ? " and won’t show the card as safe to erase" : ""
        let advice = problem.isUnsupported
            ? "BitMatch can’t compare the card with that record. Look at the record before you erase the card."
            : "To avoid this, turn off ASC MHL handoff record under Advanced. The card’s own record is copied either way."
        return "\(problem.text) Your files will still be copied and checked, but the transfer will end with an ASC MHL error\(verdict). \(advice)"
    }

    // MARK: - Report formats

    /// Every platform renders the PDF report through `ReportPDFRenderer`, plus
    /// the CSV and JSON (THESIS decision, 2026-09-25: "iPad and iPhone get a
    /// PDF report too").
    static var platformWritesPDF: Bool { true }

    /// The formats a report run writes, named the same way in Setup, iOS
    /// Settings and Mac Preferences.
    static func reportFormatsDescription(writesPDF: Bool = TransferOptionsPresentation.platformWritesPDF) -> String {
        writesPDF ? "PDF, CSV and JSON" : "CSV and JSON"
    }

    static func reportToggleTitle(writesPDF: Bool = TransferOptionsPresentation.platformWritesPDF) -> String {
        "Create \(reportFormatsDescription(writesPDF: writesPDF)) reports"
    }
}
