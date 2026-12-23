import BitMatchEngine
import CryptoKit
import Foundation
import Testing
@testable import BitMatch

@MainActor
struct ExistingASCMHLWarningTests {
    // Plant: stay quiet about a record that cannot be continued.
    @Test(arguments: [
        ("ascmhl/0001_A001.mhl", "damaged"), ("CLIPS/A001/ASCMHL/chain.xml", "inside a folder"),
        ("CLIPS/A001C001.mxf", nil), ("ascmhl_notes/readme.txt", nil), ("A001.mhl", nil), ("ascmhl", nil),
        // Finder's own files are not a record.
        ("ascmhl/.DS_Store", nil), ("ascmhl/._0001_A001.mhl", nil),
    ] as [(String, String?)])
    func setupExplainsARecordItCannotAddTo(path: String, expected: String?) async throws {
        try await scan([path, "CLIPS/A001C002.mxf"]) { info, _ in
            if let expected { #expect(info.ascMHLProblem?.text.contains(expected) == true) }
            else { #expect(info.ascMHLProblem == nil) }
        }
    }

    // Plant: warn about every card that has a record.
    @Test func aGoodRecordNeedsNoWarningUntilAFileItListsIsGone() async throws {
        try await scan(["CLIPS/A001C001.mxf", "CLIPS/A001C002.mxf"], record: true) { info, _ in
            #expect(info.ascMHLProblem == nil)
        }
        try await scan(["CLIPS/A001C001.mxf", "CLIPS/A001C002.mxf"], record: true, removing: "CLIPS/A001C001.mxf") { info, _ in
            #expect(info.ascMHLProblem?.text.contains("CLIPS/A001C001.mxf") == true)
        }
    }

    /// A lost clip is about the card, not about the new record. The note stays
    /// whatever is chosen, and never offers a way to make it go away.
    // Plant: treat a lost clip like any other record BitMatch cannot add to.
    @Test(arguments: [true, false], [VerificationMode.standard, .quick])
    func aLostClipMeansKeepTheCardWhateverIsChosen(generate: Bool, mode: VerificationMode) async throws {
        try await scan(["CLIPS/A001C001.mxf", "CLIPS/A001C002.mxf"], record: true, removing: "CLIPS/A001C001.mxf") { info, _ in
            let warning = try #require(TransferOptionsPresentation.existingASCMHLWarning(
                problem: info.ascMHLProblem, generateASCMHL: generate, mode: mode))
            #expect(warning.contains("CLIPS/A001C001.mxf"))
            #expect(warning.contains("Keep the card."))
            #expect(!warning.localizedCaseInsensitiveContains("turn off"))
        }
    }

    /// BitMatch leaves "._" files out by default, and then cannot add to a
    /// record that lists one. With that setting off it can.
    // Plant: ignore what the settings leave out.
    @Test func aRecordOfFilesTheSettingsLeaveOutGetsItsOwnWarning() async throws {
        let companion = "CLIPS/._A001C001.mxf"
        try await scan(["CLIPS/A001C001.mxf", companion], record: true) { info, _ in
            func warning(leftOut: [String], generate: Bool = true) -> String? {
                TransferOptionsPresentation.existingASCMHLWarning(
                    problem: info.ascMHLProblem, generateASCMHL: generate, mode: .standard, leftOut: leftOut)
            }
            let text = try #require(warning(leftOut: [companion]))
            #expect(text.contains("._ files"))
            #expect(text.contains("ASC MHL error"))
            // Leaving files out already keeps the card from being called safe.
            #expect(!text.contains("safe to erase"))
            #expect(warning(leftOut: []) == nil)
            #expect(warning(leftOut: [companion], generate: false) == nil)
        }
    }

    /// An entry that says a file failed its check reads as a feature BitMatch
    /// does not support. The card is not compared with such a record, so Setup
    /// sends the person to it, and not to a setting that ends in "Safe to erase".
    // Plant: offer that setting here too, as for other records.
    @Test func aRecordWithAFailedFileIsNotWavedThrough() async throws {
        try await scan(["CLIPS/A001C001.mxf", "CLIPS/A001C002.mxf"], record: true, action: "failed") { info, _ in
            let warning = try #require(TransferOptionsPresentation.existingASCMHLWarning(
                problem: info.ascMHLProblem, generateASCMHL: true, mode: .standard))
            #expect(warning.contains("before you erase the card"), "\(warning)")
            #expect(!warning.localizedCaseInsensitiveContains("turn off"), "\(warning)")
        }
    }

    private func scan(_ names: [String], record: Bool = false, action: String = "original", removing: String? = nil,
                      _ body: (EnhancedFolderInfo, URL) throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ascmhl-warning-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = Data("clip".utf8)
        for name in names {
            let file = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try clip.write(to: file)
        }
        if record {
            let digest = SHA256.hash(data: clip).map { String(format: "%02x", $0) }.joined()
            let manifest = try ASCMHLGenerator.generateInitialHistory(destinationURL: root, files: names.map {
                .init(relativePath: $0, size: Int64(clip.count), expectedSHA256: digest)
            }, startTime: Date(), toolVersion: "test")
            if action != "original" {
                // BitMatch writes no such entry itself. The chain has to match it.
                let chain = manifest.deletingLastPathComponent().appendingPathComponent("ascmhl_chain.xml")
                let before = try Data(contentsOf: manifest)
                let after = Data(String(decoding: before, as: UTF8.self)
                    .replacingOccurrences(of: "action=\"original\"", with: "action=\"\(action)\"").utf8)
                try after.write(to: manifest)
                try String(contentsOf: chain, encoding: .utf8)
                    .replacingOccurrences(of: ASCMHLGenerator.c4(before), with: ASCMHLGenerator.c4(after))
                    .write(to: chain, atomically: false, encoding: .utf8)
            }
        }
        if let removing { try FileManager.default.removeItem(at: root.appendingPathComponent(removing)) }
        let service = FolderInfoService()
        await service.updateSource(root)
        await waitUntil(timeout: .seconds(10)) { service.folderInfoLoadingState[root] == false }
        try body(try #require(service.sourceFolderInfo), root)
    }

    // Plant: warn when no record will be written.
    @Test func theWarningAppearsOnlyWhenARecordWillBeWritten() {
        func warning(_ history: Bool, _ generate: Bool, _ mode: VerificationMode) -> String? {
            TransferOptionsPresentation.existingASCMHLWarning(problem: history ? .init(text: "It is damaged.") : nil, generateASCMHL: generate, mode: mode)
        }
        #expect(warning(true, true, .standard)?.contains("turn off ASC MHL handoff record under Advanced") == true)
        #expect(warning(false, true, .standard) == nil)
        #expect(warning(true, false, .standard) == nil)
        #expect(warning(true, true, .quick) == nil)
    }
}
