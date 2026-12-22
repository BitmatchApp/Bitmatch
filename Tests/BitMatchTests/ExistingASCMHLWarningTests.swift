import BitMatchEngine
import Foundation
import Testing
@testable import BitMatch

@MainActor
struct ExistingASCMHLWarningTests {
    // Plant: match the folder name only at the top of the card, or by exact case.
    @Test(arguments: [
        ("ascmhl/0001_A001.mhl", true), ("CLIPS/A001/ASCMHL/chain.xml", true), ("ascmhl", true),
        ("CLIPS/A001C001.mxf", false), ("ascmhl_notes/readme.txt", false), ("A001.mhl", false),
        // Finder's own files are not a record.
        ("ascmhl/.DS_Store", false), ("ascmhl/._0001_A001.mhl", false),
    ])
    func setupFindsAnExistingRecord(path: String, expected: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ascmhl-warning-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for name in [path, "CLIPS/A001C002.mxf"] {
            let file = root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("clip".utf8).write(to: file)
        }
        let service = FolderInfoService()
        await service.updateSource(root)
        await waitUntil(timeout: .seconds(10)) { service.folderInfoLoadingState[root] == false }
        let info = try #require(service.sourceFolderInfo)
        #expect(info.hasASCMHLHistory == expected)
    }

    // Plant: warn when no record will be written.
    @Test func theWarningAppearsOnlyWhenARecordWillBeWritten() {
        func warning(_ history: Bool, _ generate: Bool, _ mode: VerificationMode) -> String? {
            TransferOptionsPresentation.existingASCMHLWarning(cardHasHistory: history, generateASCMHL: generate, mode: mode)
        }
        #expect(warning(true, true, .standard)?.contains("turn off ASC MHL handoff record under Advanced") == true)
        #expect(warning(false, true, .standard) == nil)
        #expect(warning(true, false, .standard) == nil)
        #expect(warning(true, true, .quick) == nil)
    }
}
