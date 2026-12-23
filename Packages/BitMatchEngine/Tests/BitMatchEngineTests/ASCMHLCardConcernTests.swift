import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

/// A card that no longer agrees with its own ASC MHL record. The error alone
/// is not enough: only `cardConcern` follows the card through later retries.
@Suite(.serialized) struct ASCMHLCardConcernTests {
    private func files(in root: URL) throws -> [ASCMHLGenerator.VerifiedFile] {
        try CardSource.enumerateTree(base: root)
            .filter { !$0.url.hasDirectoryPath && !$0.url.lastPathComponent.hasPrefix("._") }
            .map { entry -> ASCMHLGenerator.VerifiedFile in
                let data = try Data(contentsOf: entry.url)
                return ASCMHLGenerator.VerifiedFile(relativePath: entry.relativePath, size: Int64(data.count),
                             expectedSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
            }
    }

    /// Records three clips, changes the folder, then records it again.
    private func concern(after change: (URL) throws -> Void) throws -> String? {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mhl-concern-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["A001.mov", "A002.mov", "A003.mov"] {
            try Data("clip \(name)".utf8).write(to: root.appendingPathComponent(name))
        }
        _ = try ASCMHLGenerator.generateInitialHistory(
            destinationURL: root, files: try files(in: root), startTime: Date(), toolVersion: "first")
        try change(root)
        let error = #expect(throws: ASCMHLGenerator.GenerationError.self) {
            _ = try ASCMHLGenerator.generateInitialHistory(
                destinationURL: root, files: try files(in: root), startTime: Date(), toolVersion: "second")
        }
        return error?.cardConcern
    }

    @Test func aFileTheCardLostIsAConcernAboutTheCard() throws {
        let lostOne = try concern { root in try FileManager.default.removeItem(at: root.appendingPathComponent("A002.mov")) }
        let one = try #require(lostOne)
        #expect(one.contains("A002.mov"))
        #expect(one.contains("Keep the card."))
        let lostTwo = try concern { root in
            try FileManager.default.removeItem(at: root.appendingPathComponent("A002.mov"))
            try FileManager.default.removeItem(at: root.appendingPathComponent("A003.mov"))
        }
        let two = try #require(lostTwo)
        #expect(two.contains("2 files") && two.contains("A002.mov"))
    }

    @Test func aFileThatChangedIsAConcernAboutTheCard() throws {
        let changed = try concern { root in try Data("CLIP A002.mov".utf8).write(to: root.appendingPathComponent("A002.mov")) }
        let text = try #require(changed)
        #expect(text.contains("A002.mov"))
        #expect(text.contains("Keep the card."))
    }

    /// This step can be the only one that compares the card with its record,
    /// so what it already found has to outlast a stop or another file's error.
    /// Plant: report a difference only once every file was compared.
    @Test(arguments: ["stopped", "another file failed", "finished"])
    func aDifferenceIsReportedHoweverTheStepEnds(ending: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("mhl-ending-\(UUID())")
            let card = root.appendingPathComponent("card"), copy = root.appendingPathComponent("copy")
            for folder in [card, copy] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            defer { try? FileManager.default.removeItem(at: root) }
            for name in ["A001.mov", "A002.mov", "A003.mov"] {
                try Data("clip \(name)".utf8).write(to: copy.appendingPathComponent(name))
            }
            _ = try ASCMHLGenerator.generateInitialHistory(
                destinationURL: copy, files: try files(in: copy), startTime: Date(), toolVersion: "first")
            try Data("CLIP A001.mov".utf8).write(to: copy.appendingPathComponent("A001.mov"))
            var copied = try files(in: copy)
            if ending == "another file failed" {
                let second = try #require(copied.firstIndex { $0.relativePath == "A002.mov" })
                copied[second] = .init(relativePath: "A002.mov", size: copied[second].size,
                                       expectedSHA256: String(repeating: "0", count: 64))
            }
            let job = TransferCompletion.ASCMHLJob(root: copy, files: copied)
            let concerns = Mutex<[String]>([])
            let step = Task {
                try TransferCompletion.writeASCMHL(
                    [job], planIssues: [], startTime: Date(), source: card, toolVersion: "second",
                    progress: { update in
                        if ending == "stopped", update.filesProcessed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                    },
                    cardConcern: { text in concerns.withLock { $0.append(text) } })
            }
            let result = await step.result
            if ending == "stopped" {
                #expect(throws: CancellationError.self) { _ = try result.get() }
            } else {
                #expect(try result.get().count == 1)
            }
            let found = concerns.withLock { $0 }
            #expect(found.count == 1)
            #expect(found.first?.contains("A001.mov") == true)
            #expect(found.first?.contains("Keep the card.") == true)
        }
    }
}
