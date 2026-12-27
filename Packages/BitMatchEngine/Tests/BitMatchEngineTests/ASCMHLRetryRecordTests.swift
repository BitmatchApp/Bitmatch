import CryptoKit
import Foundation
import Testing
@testable import BitMatchEngine

/// One backup finished and got its ASC MHL record, the other dropped out. The
/// retry checks every file on both, and meets its own earlier record on the
/// first. When that record says exactly what the retry found, it stands.
@Suite(.serialized) struct ASCMHLRetryRecordTests {
    private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func file(_ path: String, in root: URL) throws -> ASCMHLGenerator.VerifiedFile {
        let data = try Data(contentsOf: root.appendingPathComponent(path))
        return .init(relativePath: path, size: Int64(data.count), expectedSHA256: sha(data))
    }

    /// A finished backup of two clips with BitMatch's own record.
    private func backup(fileSystem: String? = nil, _ body: (URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("mhl-retry-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Clips"), withIntermediateDirectories: true)
        try Data("first clip".utf8).write(to: root.appendingPathComponent("Clips/A001.mov"))
        try Data("second clip".utf8).write(to: root.appendingPathComponent("A002.mov"))
        _ = try record(root, fileSystem: fileSystem)
        try body(root)
    }

    private func record(_ root: URL, _ paths: [String] = ["Clips/A001.mov", "A002.mov"], fileSystem: String? = nil) throws -> URL {
        try ASCMHLGenerator.generateInitialHistory(
            destinationURL: root, files: try paths.map { try file($0, in: root) }, startTime: Date(), toolVersion: "test",
            readHooks: fileSystem.map { name in .init(fileSystemType: { name }) })
    }

    private func history(_ root: URL) throws -> [String: Data] {
        let folder = root.appendingPathComponent("ascmhl")
        return Dictionary(uniqueKeysWithValues: try FileManager.default.contentsOfDirectory(atPath: folder.path)
            .map { ($0, try Data(contentsOf: folder.appendingPathComponent($0))) })
    }

    // Plant: refuse every record the card did not bring.
    @Test(arguments: ["apfs", "exfat", "smbfs"])
    func aRetryKeepsItsOwnMatchingRecord(fileSystem: String) throws {
        try backup(fileSystem: fileSystem) { root in
            let before = try history(root)
            let job = TransferCompletion.ASCMHLJob(root: root, files: [try file("Clips/A001.mov", in: root), try file("A002.mov", in: root)])
            let source = root.deletingLastPathComponent().appendingPathComponent("mhl-card-\(UUID())")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: source) }
            let issues = try TransferCompletion.writeASCMHL(
                [job], planIssues: [], startTime: Date(), source: source, toolVersion: "test")
            #expect(issues.isEmpty, "\(issues)")
            #expect(try history(root) == before, "nothing is written or replaced")
        }
    }

    /// Plant: compare names only.
    @Test func aRecordOfOtherContentsDoesNotStand() throws {
        try backup { root in
            let before = try history(root)
            try Data("FIRST clip".utf8).write(to: root.appendingPathComponent("Clips/A001.mov"))
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try record(root) }
            #expect(try history(root) == before)
        }
    }

    /// Plant: accept a record that lists more, or fewer, files.
    @Test(arguments: [["A002.mov"], ["Clips/A001.mov", "A002.mov", "A003.mov"]])
    func aRecordOfOtherFilesDoesNotStand(paths: [String]) throws {
        try backup { root in
            let before = try history(root)
            try Data("third clip".utf8).write(to: root.appendingPathComponent("A003.mov"))
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try record(root, paths) }
            #expect(error?.localizedDescription.contains("Retry without ASC MHL") == true)
            #expect(try history(root) == before)
        }
    }

    /// Plant: accept any intact chain.
    @Test func aRecordBitMatchDidNotWriteDoesNotStand() throws {
        try backup { root in
            let folder = root.appendingPathComponent("ascmhl")
            let name = try #require(try history(root).keys.first { $0.hasSuffix(".mhl") })
            let manifest = try Data(contentsOf: folder.appendingPathComponent(name))
            let other = "0001_other_tool.mhl"
            try FileManager.default.moveItem(at: folder.appendingPathComponent(name), to: folder.appendingPathComponent(other))
            try Data(ASCMHLGenerator.initialChain(name: other, manifest: manifest).utf8)
                .write(to: folder.appendingPathComponent("ascmhl_chain.xml"))
            let before = try history(root)
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try record(root) }
            #expect(try history(root) == before)
        }
    }

    /// Plant: go by the file's name.
    @Test(arguments: ["", "<!-- <tool version=\"1\">BitMatch</tool>\n -->"])
    func aRecordAnotherToolWroteUnderBitMatchsNameDoesNotStand(comment: String) throws {
        try backup { root in
            let folder = root.appendingPathComponent("ascmhl")
            let name = try #require(try history(root).keys.first { $0.hasSuffix(".mhl") })
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
                .replacingOccurrences(of: ">BitMatch</tool>", with: ">Other</tool>" + comment)
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
            try Data(ASCMHLGenerator.initialChain(name: name, manifest: Data(text.utf8)).utf8)
                .write(to: folder.appendingPathComponent("ascmhl_chain.xml"))
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try record(root) }
        }
    }

    /// The finished backup relies on that record, so BitMatch looks at it once
    /// more before it calls the card safe.
    /// Plant: watch only records that the card brought.
    @Test(arguments: [nil, "ascmhl_chain.xml", ".mhl", "STATUS.txt"] as [String?])
    func aRecordThatIsLostBeforeTheEndIsNoticed(lost: String?) async throws {
        try await FileOperationsTestLock.shared.run {
            let root = try FinderMetadataFixtures.makeTree()
            defer { try? FileManager.default.removeItem(at: root) }
            let card = root.appendingPathComponent("card"), drive = root.appendingPathComponent("drive")
            for folder in [card, drive] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
            try Data("first clip".utf8).write(to: card.appendingPathComponent("A001.mov"))
            func run(first: Bool) async throws -> FileOperation {
                var operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .performFileOperation(sourceURL: card, destinationURLs: [drive], verificationMode: .standard, settings: CameraLabelSettings(),
                                          estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
                let plan = TransferCompletion.ascmhlPlan(results: operation.results, sourceFiles: operation.sourceManifest,
                                                         destinations: [drive], source: card, settings: operation.settings)
                if first {
                    // A drive like exFAT gets a completion record too.
                    let job = try #require(plan.jobs.first)
                    _ = try ASCMHLGenerator.generateInitialHistory(
                        destinationURL: job.root, files: job.files, startTime: Date(), sourceURL: card, toolVersion: "test",
                        readHooks: .init(fileSystemType: { "exfat" }))
                    return operation
                }
                var kept: [ASCMHLChainExtension] = []
                let issues = try TransferCompletion.writeASCMHL(plan.jobs, planIssues: plan.issues, startTime: Date(), source: card,
                                                                toolVersion: "test", chainExtended: { kept.append($0) })
                #expect(issues.isEmpty, "\(issues)")
                operation.accept(kept)
                return operation
            }
            _ = try await run(first: true)
            let retry = try await run(first: false)
            let folder = drive.appendingPathComponent("card/ascmhl")
            if let lost {
                let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasSuffix(lost) })
                try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            }
            let same = try? retry.liveEvidence?.unchanged(source: LocalTransferResource(url: card),
                                                          destinations: [LocalTransferResource(url: drive)], checkCancellation: {})
            #expect((same == true) == (lost == nil))
        }
    }

    /// Plant: skip the completion record, or the chain's own check.
    @Test(arguments: ["unfinished", "damaged manifest", "second record inside"])
    func aRecordThatIsNotWholeDoesNotStand(kind: String) throws {
        try backup(fileSystem: "exfat") { root in
            let folder = root.appendingPathComponent("ascmhl")
            switch kind {
            case "unfinished":
                try ASCMHLGenerator.publicationOpening.write(to: folder.appendingPathComponent(ASCMHLGenerator.publicationStatusName))
            case "damaged manifest":
                let name = try #require(try history(root).keys.first { $0.hasSuffix(".mhl") })
                try (Data(contentsOf: folder.appendingPathComponent(name)) + Data("\n".utf8)).write(to: folder.appendingPathComponent(name))
            default:
                try FileManager.default.copyItem(at: folder, to: root.appendingPathComponent("Clips/ascmhl"))
            }
            let before = try history(root)
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try record(root, fileSystem: "exfat") }
            #expect(try history(root) == before)
        }
    }
}
