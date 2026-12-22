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
            if let expected { #expect(info.ascMHLProblem?.contains(expected) == true) }
            else { #expect(info.ascMHLProblem == nil) }
        }
    }

    // Plant: warn about every card that has a record.
    @Test func aGoodRecordNeedsNoWarningUntilAFileItListsIsGone() async throws {
        try await scan(["CLIPS/A001C001.mxf", "CLIPS/A001C002.mxf"], record: true) { info, _ in
            #expect(info.ascMHLProblem == nil)
        }
        try await scan(["CLIPS/A001C001.mxf", "CLIPS/A001C002.mxf"], record: true, removing: "CLIPS/A001C001.mxf") { info, _ in
            #expect(info.ascMHLProblem?.contains("CLIPS/A001C001.mxf") == true)
        }
    }

    private func scan(_ names: [String], record: Bool = false, removing: String? = nil,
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
            _ = try ASCMHLGenerator.generateInitialHistory(destinationURL: root, files: names.map {
                .init(relativePath: $0, size: Int64(clip.count), expectedSHA256: digest)
            }, startTime: Date(), toolVersion: "test")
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
            TransferOptionsPresentation.existingASCMHLWarning(problem: history ? "It is damaged." : nil, generateASCMHL: generate, mode: mode)
        }
        #expect(warning(true, true, .standard)?.contains("turn off ASC MHL handoff record under Advanced") == true)
        #expect(warning(false, true, .standard) == nil)
        #expect(warning(true, false, .standard) == nil)
        #expect(warning(true, true, .quick) == nil)
    }
}
