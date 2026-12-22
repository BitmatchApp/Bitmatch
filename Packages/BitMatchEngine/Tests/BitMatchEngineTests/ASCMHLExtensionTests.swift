import CryptoKit
import Foundation
import Testing
@testable import BitMatchEngine

/// A card that already carries an ASC MHL history: BitMatch copies it, then
/// adds its own generation to the copy on each backup. The card's record must
/// stay recoverable byte for byte, or later checks would call it changed.
@Suite(.serialized) struct ASCMHLExtensionTests {
    private static let cli = ProcessInfo.processInfo.environment["BITMATCH_ASCMHL_REFERENCE_CLI"]
    private static let chain = "ascmhl/ascmhl_chain.xml"

    private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func file(_ path: String, in root: URL) throws -> ASCMHLGenerator.VerifiedFile {
        let data = try Data(contentsOf: root.appendingPathComponent(path))
        return .init(relativePath: path, size: Int64(data.count), expectedSHA256: sha(data))
    }

    private func everyFile(in root: URL) throws -> [ASCMHLGenerator.VerifiedFile] {
        try CardSource.enumerateTree(base: root)
            .filter { !$0.url.hasDirectoryPath }.map { try file($0.relativePath, in: root) }
    }

    /// A folder with two clips and a one-generation history.
    private func card(_ body: (URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mhl-extend-\(UUID())")
        let card = root.appendingPathComponent("card")
        try FileManager.default.createDirectory(at: card.appendingPathComponent("Clips"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("first clip".utf8).write(to: card.appendingPathComponent("Clips/A001.mov"))
        try Data("second clip".utf8).write(to: card.appendingPathComponent("A002 é & b.mov"))
        _ = try ASCMHLGenerator.generateInitialHistory(
            destinationURL: card, files: try everyFile(in: card), startTime: Date(), toolVersion: "first")
        try await body(card)
    }

    private func extend(_ root: URL, _ files: [ASCMHLGenerator.VerifiedFile]? = nil,
                        hooks: ASCMHLGenerator.ReadHooks? = nil) throws -> URL {
        try ASCMHLGenerator.generateInitialHistory(
            destinationURL: root, files: try files ?? everyFile(in: root), startTime: Date(),
            toolVersion: "second", readHooks: hooks)
    }

    private func manifests(_ root: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("ascmhl").path)
            .filter { !$0.hasPrefix("._") && $0 != ".DS_Store" }.sorted()
    }

    @Test func addsAGenerationAndKeepsTheCardsRecordRecoverable() async throws {
        try await card { root in
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            let first = try #require(try manifests(root).first)
            let firstBytes = try Data(contentsOf: root.appendingPathComponent("ascmhl/\(first)"))

            let added = try extend(root)

            #expect(added.lastPathComponent.hasPrefix("0002_BitMatch_"))
            #expect(try manifests(root) == [first, added.lastPathComponent, "ascmhl_chain.xml"])
            #expect(try Data(contentsOf: root.appendingPathComponent("ascmhl/\(first)")) == firstBytes)
            let xml = try String(contentsOf: added, encoding: .utf8)
            #expect(xml.components(separatedBy: #"<md5 action="verified""#).count == 3)
            #expect(!xml.contains("original\""))
            #expect(!xml.contains("ascmhl"), "a history never lists itself")
            let after = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            #expect(ASCMHLExtension.original(in: after, size: Int64(before.count), sha256: sha(before)) == before)

            let checker = SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
            #expect(try await checker.check(try await checker.discover(under: root)) { _ in }.isIntact)
        }
    }

    @Test func aFileThatNoLongerMatchesTheCardsRecordAddsNothing() async throws {
        try await card { root in
            try Data("FIRST clip".utf8).write(to: root.appendingPathComponent("Clips/A001.mov"))
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            #expect(error?.localizedDescription.contains("Clips/A001.mov") == true)
            #expect(try Data(contentsOf: root.appendingPathComponent(Self.chain)) == before)
            #expect(try manifests(root).count == 2)
        }
    }

    @Test func aFileTheCardsRecordListsButTheCardLacksAddsNothing() async throws {
        try await card { root in
            try FileManager.default.removeItem(at: root.appendingPathComponent("Clips/A001.mov"))
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            #expect(error?.localizedDescription.contains("Clips/A001.mov") == true)
            #expect(try manifests(root).count == 2)
        }
    }

    @Test func aFileNewSinceTheRecordIsAddedAsOriginal() async throws {
        try await card { root in
            try Data("third".utf8).write(to: root.appendingPathComponent("A003.mov"))
            let xml = try String(contentsOf: try extend(root), encoding: .utf8)
            #expect(xml.components(separatedBy: #"action="original""#).count == 2)
            #expect(xml.components(separatedBy: #"action="verified""#).count == 3)
        }
    }

    /// Other tools record other checksums. Compare with the one they used, so
    /// a card that was already damaged is caught.
    @Test(arguments: ["xxh64", "xxh128", "sha1", "c4"])
    func comparesWithTheChecksumTheRecordUsed(format: String) async throws {
        let fixtures = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/EvidenceCompatibility/reference/\(format)")
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("mhl-extend-\(UUID())")
        try FileManager.default.copyItem(at: fixtures, to: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let xml = try String(contentsOf: try extend(root), encoding: .utf8)
        #expect(xml.contains("<\(format) action=\"verified\""))
        #expect(!xml.contains("<md5"))

        let media = try #require(try everyFile(in: root).first { !$0.relativePath.hasPrefix("ascmhl/") && $0.size > 0 })
        var bytes = try Data(contentsOf: root.appendingPathComponent(media.relativePath))
        bytes[0] ^= 1
        try bytes.write(to: root.appendingPathComponent(media.relativePath))
        #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
    }

    @Test func aHistoryThisRunDidNotCopyIsLeftAlone() async throws {
        try await card { root in
            let media = try everyFile(in: root).filter { !$0.relativePath.hasPrefix("ascmhl/") }
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root, media) }
            #expect(try manifests(root).count == 2)
        }
    }

    @Test func aNestedHistoryIsStillRefused() async throws {
        try await card { root in
            try FileManager.default.copyItem(at: root.appendingPathComponent("ascmhl"), to: root.appendingPathComponent("Clips/ascmhl"))
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            #expect(try manifests(root).count == 2)
        }
    }

    @Test func aFailureBeforeTheChainIsReplacedLeavesTheRecordAsItWas() async throws {
        struct Stop: Error {}
        try await card { root in
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            #expect(throws: Stop.self) { _ = try extend(root, hooks: .init(beforeReplacingChain: { throw Stop() })) }
            #expect(try Data(contentsOf: root.appendingPathComponent(Self.chain)) == before)
            #expect(try manifests(root).count == 2, "no unlisted record or temporary file is left")
            _ = try extend(root)
        }
    }

    /// Only entries added after the card's own are ever set aside.
    @Test func aChangedCardRecordIsNeverTakenForAnExtendedOne() async throws {
        try await card { root in
            let url = root.appendingPathComponent(Self.chain)
            let before = try Data(contentsOf: url)
            _ = try extend(root)
            let text = try String(contentsOf: url, encoding: .utf8)
            func original(_ text: String) -> Data? {
                ASCMHLExtension.original(in: Data(text.utf8), size: Int64(before.count), sha256: sha(before))
            }
            #expect(original(text) == before)
            #expect(original(text.replacingOccurrences(of: "sequencenr=\"1\"", with: "sequencenr=\"9\"")) == nil)
            #expect(original(text.replacingOccurrences(of: "sequencenr=\"2\"", with: "sequencenr=\"7\"")) == nil)
            #expect(original(text + " ") == nil)
            #expect(original(String(decoding: before, as: UTF8.self)
                .replacingOccurrences(of: "</ascmhldirectory>", with: "junk</ascmhldirectory>")) == nil)
        }
    }

    private func run(_ card: URL, to backups: [URL], mode: VerificationMode) async throws -> (FileOperation, [String]) {
        let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: card, destinationURLs: backups, verificationMode: mode,
                                  settings: CameraLabelSettings(), estimatedTotalBytes: nil,
                                  progressCallback: { _ in }, onFileResult: nil)
        let plan = TransferCompletion.ascmhlPlan(results: operation.results, sourceFiles: operation.sourceManifest,
                                                 destinations: backups, source: card, settings: operation.settings)
        var finished = operation
        var extended: [ASCMHLChainExtension] = []
        let issues = try TransferCompletion.writeASCMHL(plan.jobs, planIssues: plan.issues, startTime: operation.startTime,
                                                        source: card, toolVersion: "run", chainExtended: { extended.append($0) })
        let resources = (try LocalTransferResource(url: card), try backups.map { try LocalTransferResource(url: $0) })
        func live() throws -> Bool? {
            try finished.liveEvidence?.unchanged(source: resources.0, destinations: resources.1, checkCancellation: {})
        }
        if finished.liveEvidence != nil {
            #expect(try live() == false, "a changed chain is noticed until BitMatch says the change was its own")
            finished.accept(extended)
            #expect(try live() == true)
        }
        return (finished, issues)
    }

    /// The retry case: one backup is finished and extended, the other is new.
    @Test(arguments: [VerificationMode.standard, .paranoid])
    func copyingTheCardAgainAcceptsTheExtendedRecord(mode: VerificationMode) async throws {
        try await FileOperationsTestLock.shared.run {
            try await card { card in
                let backups = try ["one", "two"].map { name -> URL in
                    let url = card.deletingLastPathComponent().appendingPathComponent(name)
                    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                    return url
                }
                let (first, firstIssues) = try await run(card, to: [backups[0]], mode: mode)
                #expect(first.results.allSatisfy { $0.success })
                #expect(firstIssues.isEmpty, "\(firstIssues)")

                let (second, issues) = try await run(card, to: backups, mode: mode)
                #expect(second.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true },
                        "\(second.results.compactMap { $0.error?.localizedDescription })")
                #expect(issues.isEmpty, "\(issues)")

                let copy = backups[0].appendingPathComponent("card")
                #expect(try manifests(copy).count == 4)
                #expect(try manifests(card).count == 2, "the card itself is never written")

                let compared = try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .compare(left: card, right: copy, verificationMode: mode) { _ in }
                #expect(compared.mismatchedPaths.isEmpty)

                let bytes = try Data(contentsOf: card.appendingPathComponent(Self.chain))
                let recorded = try JSONDecoder().decode(RecordedBackupFile.self, from: Data("""
                    {"path": "\(Self.chain)", "backupPath": "card/\(Self.chain)", "size": \(bytes.count), "sha256": "\(sha(bytes))"}
                    """.utf8))
                let pinned = try PinnedDestinationDirectory.open(destination: backups[0], rootComponents: [], createMissing: false)
                var recovered = Data()
                _ = try recorded.read(from: pinned, at: recorded.backupPath, consume: { recovered.append($0) })
                #expect(recovered == bytes, "recovery gives back the card's own record")

                var damaged = try String(contentsOf: copy.appendingPathComponent(Self.chain), encoding: .utf8)
                damaged = damaged.replacingOccurrences(of: "sequencenr=\"1\"", with: "sequencenr=\"01\"")
                try damaged.write(to: copy.appendingPathComponent(Self.chain), atomically: false, encoding: .utf8)
                #expect(throws: (any Error).self) { _ = try recorded.read(from: pinned, at: recorded.backupPath) }
                let (third, _) = try await run(card, to: [backups[0]], mode: mode)
                #expect(third.results.filter { !$0.success }.map(\.sourceURL.lastPathComponent) == ["ascmhl_chain.xml"])
            }
        }
    }

    @Test(.enabled(if: cli != nil)) func theReferenceVerifierAcceptsTheExtendedHistory() async throws {
        let cli = try #require(Self.cli)
        func tool(_ name: String, _ arguments: [String]) throws -> Int32 {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cli + "/" + name)
            process.arguments = arguments
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }
        for format in ["md5", "xxh64", "xxh128", "xxh3", "c4", "sha1"] {
            try await card { root in
                try FileManager.default.removeItem(at: root.appendingPathComponent("ascmhl"))
                #expect(try tool("ascmhl", ["create", "-h", format, root.path]) == 0)
                _ = try extend(root)
                _ = try extend(root)
                #expect(try tool("ascmhl-debug", ["verify", "-v", root.path]) == 0, "\(format)")
                #expect(try tool("ascmhl", ["diff", root.path]) == 0, "\(format)")
                #expect(try tool("ascmhl", ["create", "-h", format, root.path]) == 0, "\(format): another tool can continue it")
                try Data("changed".utf8).write(to: root.appendingPathComponent("Clips/A001.mov"))
                #expect(try tool("ascmhl-debug", ["verify", root.path]) != 0, "\(format): negative control")
            }
        }
    }
}
