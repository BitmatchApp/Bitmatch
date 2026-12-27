import Foundation
import Testing
import BitMatchEngine
@testable import BitMatch

/// Settings tells people which choices keep a card from being called safe to
/// erase. These ask the engine whether each line is true.
struct SettingsConsequenceTests {
    private let card = URL(fileURLWithPath: "/source")
    private let drive = URL(fileURLWithPath: "/backups/SSD 1")

    private func row(_ name: String, _ outcome: ResultOutcome = .verified) -> ResultRow {
        ResultRow(path: card.appendingPathComponent(name).path, status: outcome.statusText, size: 1,
                  checksum: outcome == .verified ? "x" : nil, destination: drive.lastPathComponent,
                  destinationPath: drive.appendingPathComponent("source/\(name)").path)
    }

    private func isSafe(_ rows: [ResultRow], mode: VerificationMode = .standard,
                        handoff: [String] = [], report: String? = nil, provenFinderFiles: [String]? = nil) -> Bool {
        TransferCompletion.verdict(
            rows: rows, sourceFiles: rows.map { URL(fileURLWithPath: $0.path) }, destinations: [drive],
            source: card, settings: CameraLabelSettings(), mode: mode, generateASCMHL: false,
            handoffIssues: handoff, reportIssue: report, project: .init(didPersist: true, locallySafe: nil),
            skippedFinderMetadataPaths: provenFinderFiles
        ).success
    }

    /// Plant: give the second row `.verified`. (Three separate rules in the
    /// verdict hold this, so no single change there breaks it.)
    @Test func aCardWithLeftOutCompanionFilesIsNeverSafe() {
        #expect(isSafe([row("A.MXF")]))
        #expect(!isSafe([row("A.MXF"), row("._A.MXF", .excludedAppleDouble)]))
        #expect(SettingsText.companionFilesOn
            == "Cards with these files won’t be called safe to erase. To get such a card called safe, turn this off and use APFS or Mac OS Extended backups.")
    }

    /// The way out: copied like any other file, they cost the card nothing.
    /// Where a backup refuses one, the card is not safe.
    /// Plant: give the last row `.verified`.
    @Test func aCardWhoseCompanionFilesWereCopiedCanBeSafe() {
        #expect(isSafe([row("A.MXF"), row("._A.MXF")]))
        #expect(!isSafe([row("A.MXF"), row("._A.MXF", .failed)]))
        #expect(SettingsText.companionFilesOff
            == "APFS and Mac OS Extended backups can hold these files. On exFAT and FAT they usually fail, and the card won’t be called safe to erase.")
    }

    /// Plant: in `TransferCompletion.verdict`, count a proven Finder view file
    /// as an issue.
    @Test func aCardWithLeftOutFinderViewFilesCanBeSafe() {
        let rows = [row("A.MXF"), row(".DS_Store", .skippedFinderMetadata)]
        #expect(isSafe(rows, provenFinderFiles: [".DS_Store"]))
        #expect(!isSafe([row("A.MXF"), row(".DS_Store", .failed)]))
        #expect(SettingsText.finderFilesHelp
            == "Only .DS_Store files that hold window layout, with the “._” file macOS keeps beside them. A card can still be safe to erase.")
        #expect(SettingsText.finderFilesOff
            == "If Finder changes one on a backup during the copy, the card won’t be called safe to erase.")
    }

    /// Plant: in `TransferCompletion.verdict`, drop `&& reportIssue == nil`.
    @Test func quickAFailedReportAndAFailedHandoffRecordWithholdIt() {
        #expect(!isSafe([row("A.MXF")], mode: .quick))
        #expect(!isSafe([row("A.MXF")], report: "disk full"))
        #expect(!isSafe([row("A.MXF")], handoff: ["ASC MHL"]))
    }

    /// People can turn VoiceOver hints off, so the consequence is in the label.
    /// Plant: in `SettingsToggle.spoken`, leave out `consequence`.
    @Test func aSwitchSaysItsConsequence() {
        #expect(SettingsToggle.spoken(title: "Leave out", helper: "Only some.", consequence: "Never safe.")
            == "Leave out. Only some. Never safe.")
        #expect(SettingsToggle.spoken(title: "Leave out", helper: nil, consequence: nil) == "Leave out.")
    }
}
