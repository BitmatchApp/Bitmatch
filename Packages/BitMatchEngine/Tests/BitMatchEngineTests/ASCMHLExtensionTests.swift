import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

/// A card that already carries an ASC MHL history: BitMatch copies it, then
/// adds its own generation to the copy on each backup. The card's record must
/// stay recoverable byte for byte, or later checks would call it changed.
@Suite(.serialized) struct ASCMHLExtensionTests {
    private static let cli = ProcessInfo.processInfo.environment["BITMATCH_ASCMHL_REFERENCE_CLI"]
    private static let chain = "ascmhl/ascmhl_chain.xml"
    /// Set to a mounted exFAT or FAT32 image to run these tests there.
    private static let base = ProcessInfo.processInfo.environment["BITMATCH_ASCMHL_EXTEND_BASE"].map { URL(fileURLWithPath: $0) }
        ?? temporary
    private static let temporary = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()

    private func sha(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }

    private func file(_ path: String, in root: URL) throws -> ASCMHLGenerator.VerifiedFile {
        let data = try Data(contentsOf: root.appendingPathComponent(path))
        return .init(relativePath: path, size: Int64(data.count), expectedSHA256: sha(data))
    }

    private func everyFile(in root: URL) throws -> [ASCMHLGenerator.VerifiedFile] {
        try CardSource.enumerateTree(base: root)
            // On exFAT and FAT, macOS keeps extended attributes in "._" files.
            .filter { !$0.url.hasDirectoryPath && !$0.url.lastPathComponent.hasPrefix("._") }.map { try file($0.relativePath, in: root) }
    }

    /// A folder with two clips and a one-generation history.
    private func card(_ body: (URL) async throws -> Void) async throws {
        let root = Self.temporary.appendingPathComponent("mhl-extend-\(UUID())")
        let card = root.appendingPathComponent("card")
        try FileManager.default.createDirectory(at: card.appendingPathComponent("Clips"), withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: drive(for: card))
        }
        try FileManager.default.createDirectory(at: drive(for: card), withIntermediateDirectories: true)
        try Data("first clip".utf8).write(to: card.appendingPathComponent("Clips/A001.mov"))
        try Data("second clip".utf8).write(to: card.appendingPathComponent("A002 é & b.mov"))
        _ = try ASCMHLGenerator.generateInitialHistory(
            destinationURL: card, files: try everyFile(in: card), startTime: Date(), toolVersion: "first")
        try await body(card)
    }

    /// Where a card's backups go: beside it, or on the drive under test.
    private func drive(for card: URL) -> URL {
        Self.base.appendingPathComponent(card.deletingLastPathComponent().lastPathComponent)
    }

    private func copiedCard(_ body: (URL) async throws -> Void) async throws {
        try await card { card in
            let copy = drive(for: card).appendingPathComponent("copy")
            try FileManager.default.copyItem(at: card, to: copy)
            try await body(copy)
        }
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
        try await copiedCard { root in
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
        try await copiedCard { root in
            try Data("FIRST clip".utf8).write(to: root.appendingPathComponent("Clips/A001.mov"))
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            #expect(error?.localizedDescription.contains("Clips/A001.mov") == true)
            #expect(try Data(contentsOf: root.appendingPathComponent(Self.chain)) == before)
            #expect(try manifests(root).count == 2)
        }
    }

    @Test func aFileTheCardsRecordListsButTheCardLacksAddsNothing() async throws {
        try await copiedCard { root in
            try FileManager.default.removeItem(at: root.appendingPathComponent("Clips/A001.mov"))
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            #expect(error?.localizedDescription.contains("Clips/A001.mov") == true)
            #expect(try manifests(root).count == 2)
        }
    }

    @Test func aFileNewSinceTheRecordIsAddedAsOriginal() async throws {
        try await copiedCard { root in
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
        let root = Self.base.appendingPathComponent("mhl-extend-\(UUID())")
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

    /// A retry meets this when its first attempt wrote a record of other files
    /// on one backup. Every file verifies, so the person needs to know what to press.
    /// Plant: say only that the record was kept.
    @Test func aHistoryThisRunDidNotCopyIsLeftAlone() async throws {
        try await copiedCard { root in
            let media = try everyFile(in: root).filter { !$0.relativePath.hasPrefix("ascmhl/") }.dropLast()
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root, Array(media)) }
            let text = try #require(error?.localizedDescription)
            #expect(text.contains("choose Retry without ASC MHL in History"), "\(text)")
            // History has no such button for a project card.
            #expect(text.contains("For a project card, turn off ASC MHL handoff record under Advanced"), "\(text)")
            #expect(try manifests(root).count == 2)
        }
    }

    /// A record the card brought is another matter. The card was not compared
    /// with it, and it may say that a file failed. So the person is sent to
    /// the record, and not to a retry that ends in "Safe to erase".
    /// Plant: say the same about every record that is in the way.
    @Test(arguments: ["failed file", "damaged", "inside a folder"])
    func aCardsRecordThatCannotBeUsedIsNotWavedThrough(kind: String) async throws {
        try await copiedCard { root in
            switch kind {
            case "failed file":
                try write([[("Clips/A001.mov", "md5", String(repeating: "0", count: 32), nil)]], to: root, action: "failed")
            case "damaged":
                let name = try #require(try manifests(root).first)
                let manifest = root.appendingPathComponent("ascmhl/\(name)")
                try (Data(contentsOf: manifest) + Data("\n".utf8)).write(to: manifest)
            default:
                try FileManager.default.moveItem(at: root.appendingPathComponent("ascmhl"), to: root.appendingPathComponent("Clips/ascmhl"))
            }
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            let text = try #require(error?.localizedDescription)
            #expect(text.contains("before you erase the card"), "\(text)")
            #expect(!text.contains("Retry without ASC MHL"), "\(text)")
            #expect(!text.contains("earlier attempt"), "\(text)")
            #expect(error?.cardConcern == nil, "a record that was not read proves nothing")
        }
    }

    /// A record can write folders with a backslash. Its files are on the card
    /// and in the copy under their usual paths, so nothing may say otherwise.
    /// Plant: treat such a path like any other that is not found.
    @Test func aRecordThatWritesFoldersWithABackslashIsCalledThat() async throws {
        try await copiedCard { root in
            try write([[("Clips\\A001.mov", "md5", String(repeating: "0", count: 32), nil)]], to: root)
            let error = #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            let problem = try ASCMHLGenerator.problemContinuingRecord(
                on: root, paths: CardSource.enumerateSource(base: root).files.map(\.relativePath))
            #expect(error?.cardConcern == nil && problem?.cardConcern == nil)
            let texts = [try #require(error?.localizedDescription), try #require(problem?.text)]
            for text in texts {
                #expect(text.contains("can’t match: Clips\\A001.mov"), "\(text)")
                #expect(!text.contains("in this copy") && !text.contains("in the copy"), "\(text)")
            }
        }
    }

    @Test func aNestedHistoryIsStillRefused() async throws {
        try await copiedCard { root in
            try FileManager.default.copyItem(at: root.appendingPathComponent("ascmhl"), to: root.appendingPathComponent("Clips/ascmhl"))
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            #expect(try manifests(root).count == 2)
        }
    }

    @Test func aFailureBeforeTheChainIsReplacedLeavesTheRecordAsItWas() async throws {
        struct Stop: Error {}
        try await copiedCard { root in
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            #expect(throws: Stop.self) { _ = try extend(root, hooks: .init(beforeReplacingChain: { throw Stop() })) }
            #expect(try Data(contentsOf: root.appendingPathComponent(Self.chain)) == before)
            #expect(try manifests(root).count == 2, "no unlisted record or temporary file is left")
            _ = try extend(root)
        }
    }

    /// Only entries added after the card's own are ever set aside.
    @Test func aChangedCardRecordIsNeverTakenForAnExtendedOne() async throws {
        try await copiedCard { root in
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

    /// Writes a history by hand, one generation per element.
    func write(_ generations: [[(path: String, element: String, value: String, size: Int?)]], to root: URL,
               action: String = "original") throws {
        let folder = root.appendingPathComponent("ascmhl")
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var entries = ""
        for (index, files) in generations.enumerated() {
            let hashes = files.map { file in
                let size = file.size.map { " size=\"\($0)\"" } ?? ""
                return "<hash><path\(size)>\(file.path)</path><\(file.element) action=\"\(action)\">\(file.value)</\(file.element)></hash>"
            }.joined()
            let xml = Data("""
                <?xml version="1.0" encoding="UTF-8"?>
                <hashlist version="2.0" xmlns="urn:ASC:MHL:v2.0"><creatorinfo><creationdate>2026-01-01T00:00:00Z</creationdate><hostname>h</hostname><tool version="1">t</tool></creatorinfo><processinfo><process>in-place</process></processinfo><hashes>\(hashes)</hashes></hashlist>
                """.utf8)
            let name = "000\(index + 1)_test.mhl"
            try xml.write(to: folder.appendingPathComponent(name))
            entries += "  <hashlist sequencenr=\"\(index + 1)\"><path>\(name)</path><c4>\(ASCMHLGenerator.c4(xml))</c4></hashlist>\n"
        }
        try Data("<ascmhldirectory xmlns=\"urn:ASC:MHL:DIRECTORY:v2.0\">\n\(entries)</ascmhldirectory>\n".utf8)
            .write(to: folder.appendingPathComponent("ascmhl_chain.xml"))
    }

    private func hex<D: Sequence>(_ digest: D) -> String where D.Element == UInt8 { digest.map { String(format: "%02x", $0) }.joined() }

    /// Any checksum the record holds can show that a file changed, not only
    /// the cheapest one to compare.
    @Test func everyChecksumAndSizeInTheRecordHasToAgree() async throws {
        try await copiedCard { root in
            let now = Data("first clip".utf8), before = Data("FIRST clip".utf8)
            let path = "Clips/A001.mov"
            let md5 = hex(Insecure.MD5.hash(data: now)), sha1 = hex(Insecure.SHA1.hash(data: before))
            for generations in [
                [[(path, "sha1", sha1, nil)], [(path, "md5", md5, nil)]],
                [[(path, "md5", md5, nil)], [(path, "md5", hex(Insecure.MD5.hash(data: before)), nil)]],
                [[(path, "md5", md5, 11)]],
            ] as [[[(path: String, element: String, value: String, size: Int?)]]] {
                try write(generations, to: root)
                #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
                #expect(try manifests(root).count == generations.count + 1)
            }
            try write([[(path, "sha1", hex(Insecure.SHA1.hash(data: now)), 10)], [(path, "md5", md5, 10)]], to: root)
            let xml = try String(contentsOf: try extend(root), encoding: .utf8)
            #expect(xml.contains("<md5 action=\"verified\"") && xml.contains("<sha1 action=\"verified\""))
        }
    }

    /// SHA-256 is not part of the standard, so the MD5 written is a new one.
    @Test func aNewKindOfChecksumIsNotCalledVerified() async throws {
        try await copiedCard { root in
            try write([[("Clips/A001.mov", "sha256", sha(Data("first clip".utf8)), nil)]], to: root)
            let xml = try String(contentsOf: try extend(root), encoding: .utf8)
            #expect(!xml.contains("action=\"verified\""))
        }
    }

    @Test func aMissingFileIsNotExcusedByItsName() async throws {
        try await copiedCard { root in
            try write([[("Clips/production.DS_Store", "md5", String(repeating: "0", count: 32), nil)]], to: root)
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
        }
    }

    /// Stopped dead at each step. The folder is copied at that moment, which is
    /// what a killed app leaves behind, and the card is then recorded again.
    @Test(arguments: ["staged", "named", "exchanged"])
    func anEntryCutOffHalfwayIsSettledNextTime(step: String) async throws {
        try await copiedCard { root in
            let fm = FileManager.default
            let copied = try everyFile(in: root)
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            let left = root.deletingLastPathComponent().appendingPathComponent("left")
            let stop: @Sendable () throws -> Void = { try FileManager.default.copyItem(at: root, to: left) }
            var hooks = ASCMHLGenerator.ReadHooks()
            if step == "staged" { hooks.didStageEntry = stop } else { hooks.beforeReplacingChain = stop }
            let name = try extend(root, hooks: hooks).lastPathComponent
            let folder = left.appendingPathComponent("ascmhl")
            if step == "exchanged" {
                let staged = try #require(try manifests(left).first { $0.hasPrefix(".bitmatch-chain-") })
                let longer = try Data(contentsOf: folder.appendingPathComponent(staged))
                try longer.write(to: folder.appendingPathComponent("ascmhl_chain.xml"))
                try before.write(to: folder.appendingPathComponent(staged))
            }
            #expect(try manifests(left).contains(name) == (step != "staged"))

            let again = try extend(left, copied)
            #expect(try ASCMHLChainValidator.validate(directory: folder).names.count == 2)
            let names = try manifests(left)
            #expect(names.count == 3, "\(names)")
            #expect(try manifests(left).contains(again.lastPathComponent))
        }
    }

    /// The same, for a backup that already had an earlier entry: copying the
    /// card again has to get as far as recording it.
    @Test func aLaterEntryCutOffHalfwayDoesNotBlockCopyingAgain() async throws {
        try await FileOperationsTestLock.shared.run {
            try await card { card in
                let backup = drive(for: card).appendingPathComponent("one")
                try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                _ = try await run(card, to: [backup], mode: .standard)
                try Data("third".utf8).write(to: card.appendingPathComponent("A003.mov"))
                let copy = backup.appendingPathComponent("card"), kept = backup.appendingPathComponent("kept")
                try FileManager.default.copyItem(at: card.appendingPathComponent("A003.mov"), to: copy.appendingPathComponent("A003.mov"))
                var files = try everyFile(in: card)
                files = files.filter { $0.relativePath != "ascmhl/ascmhl_chain.xml" }
                    + (try everyFile(in: card)).filter { $0.relativePath == "ascmhl/ascmhl_chain.xml" }
                _ = try extend(copy, files, hooks: .init(beforeReplacingChain: { try FileManager.default.copyItem(at: copy, to: kept) }))
                try FileManager.default.removeItem(at: copy)
                try FileManager.default.moveItem(at: kept, to: copy)
                #expect(try manifests(copy).count == 5)

                let (again, issues) = try await run(card, to: [backup], mode: .standard)
                #expect(again.results.allSatisfy { $0.success }, "\(again.results.compactMap { $0.error?.localizedDescription })")
                #expect(issues.isEmpty, "\(issues)")
                #expect(try manifests(copy).count == 4)
            }
        }
    }

    /// Leftovers are only ever removed, never put in place: a stale or odd one
    /// cannot replace a record that is intact.
    @Test func aStagedChainThatNamesAnEntryTwiceChangesNothing() async throws {
        try await copiedCard { root in
            let copied = try everyFile(in: root)
            let name = try extend(root).lastPathComponent
            let url = root.appendingPathComponent(Self.chain)
            let before = try Data(contentsOf: url)
            let manifest = try Data(contentsOf: root.appendingPathComponent("ascmhl/\(name)"))
            let odd = try #require(ASCMHLExtension.adding(name, c4: ASCMHLGenerator.c4(manifest), to: before))
            try odd.write(to: root.appendingPathComponent("ascmhl/.bitmatch-chain-\(UUID().uuidString)"))
            _ = try extend(root, copied)
            #expect(try Data(contentsOf: url) == before)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("ascmhl/\(name)").path))
            #expect(try ASCMHLChainValidator.validate(directory: root.appendingPathComponent("ascmhl")).names.count == 2)
        }
    }

    /// A name that looks like a leftover proves nothing. Only a file whose
    /// contents show it was BitMatch's is removed.
    @Test(arguments: ["archive", UUID().uuidString], [false, true])
    func somethingElseUnderALeftoversNameIsKept(id: String, unfinished: Bool) async throws {
        try await copiedCard { root in
            let folder = root.appendingPathComponent("ascmhl")
            let copied = try everyFile(in: root)
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            _ = try extend(root)
            let now = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            let staged = unfinished
                ? try #require(ASCMHLExtension.adding("0003_BitMatch_2026-01-01_000000Z.mhl", c4: ASCMHLGenerator.c4(Data("x".utf8)), to: now))
                : before
            let chain = folder.appendingPathComponent(".bitmatch-chain-\(id)"), other = folder.appendingPathComponent(".bitmatch-mhl-\(id)")
            try staged.write(to: chain)
            try Data("someone's notes".utf8).write(to: other)
            _ = try extend(root, copied)
            #expect(try Data(contentsOf: other) == Data("someone's notes".utf8))
            #expect(FileManager.default.fileExists(atPath: chain.path) == (id == "archive"))
            #expect(try Data(contentsOf: root.appendingPathComponent(Self.chain)) == now)
        }
    }

    /// A card can itself be a backup BitMatch was stopped in. Its leftovers
    /// were copied and verified like everything else, so they stay.
    @Test func leftoversThatCameFromTheCardAreKept() async throws {
        try await copiedCard { root in
            let left = root.deletingLastPathComponent().appendingPathComponent("left")
            _ = try extend(root, hooks: .init(didStageEntry: { try FileManager.default.copyItem(at: root, to: left) }))
            let before = try manifests(left)
            #expect(before.count == 4)
            _ = try extend(left)
            #expect(Set(before).isSubset(of: try manifests(left)))
            #expect(try ASCMHLChainValidator.validate(directory: left.appendingPathComponent("ascmhl")).names.count == 2)
        }
    }

    @Test func aManifestRemovedBeforeTheLastStepLeavesTheRecordAsItWas() async throws {
        try await copiedCard { root in
            let folder = root.appendingPathComponent("ascmhl")
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            #expect(throws: (any Error).self) {
                _ = try extend(root, hooks: .init(beforeReplacingChain: {
                    let name = try #require(try FileManager.default.contentsOfDirectory(atPath: folder.path).first { $0.hasPrefix("0002_BitMatch") })
                    try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                }))
            }
            #expect(try Data(contentsOf: root.appendingPathComponent(Self.chain)) == before)
            _ = try ASCMHLChainValidator.validate(directory: folder)
        }
    }

    /// The chain is in place, then the drive fails and cannot even be read. The
    /// manifest that the chain lists must stay.
    /// Plant: take an unreadable chain for one that was never replaced.
    @Test func aDriveFailureAfterTheLastStepNeverDeletesTheListedManifest() async throws {
        struct Stop: Error {}
        try await copiedCard { root in
            let folder = root.appendingPathComponent("ascmhl"), chain = root.appendingPathComponent(Self.chain)
            #expect(throws: Stop.self) {
                _ = try extend(root, hooks: .init(didReplaceChain: {
                    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: chain.path)
                    throw Stop()
                }))
            }
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: chain.path)
            #expect(try ASCMHLChainValidator.validate(directory: folder).names.count == 2)
        }
        // Another program has already added to the new chain.
        try await copiedCard { root in
            let chain = root.appendingPathComponent(Self.chain)
            #expect(throws: Stop.self) {
                _ = try extend(root, hooks: .init(didReplaceChain: {
                    try (Data(contentsOf: chain) + Data("<!-- more -->\n".utf8)).write(to: chain)
                    throw Stop()
                }))
            }
            let left = try manifests(root).filter { $0.hasPrefix("0002_BitMatch") }
            #expect(left.count == 1)
        }
    }

    @Test func anUnlistedRecordSomeoneElseLeftIsNeverTouched() async throws {
        try await copiedCard { root in
            let other = root.appendingPathComponent("ascmhl/0002_BitMatch_2026.mhl")
            try Data("someone else's".utf8).write(to: other)
            #expect(throws: ASCMHLGenerator.GenerationError.self) { _ = try extend(root) }
            #expect(try Data(contentsOf: other) == Data("someone else's".utf8))
        }
    }

    @Test func aFileSwappedInDuringTheLastStepNeverReplacesTheRecord() async throws {
        try await copiedCard { root in
            let folder = root.appendingPathComponent("ascmhl")
            let before = try Data(contentsOf: root.appendingPathComponent(Self.chain))
            #expect(throws: (any Error).self) {
                _ = try extend(root, hooks: .init(beforeReplacingChain: {
                    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
                    let staged = folder.appendingPathComponent(try #require(names.first { $0.hasPrefix(".bitmatch-chain-") }))
                    try FileManager.default.removeItem(at: staged)
                    try Data("someone else's".utf8).write(to: staged)
                }))
            }
            #expect(try Data(contentsOf: root.appendingPathComponent(Self.chain)) == before)
            let left = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasPrefix(".bitmatch-chain-") }
            #expect(left.count == 1, "a file BitMatch did not write is not deleted")
        }
    }

    /// BitMatch's own entry has to be intact too, or the backup did change.
    @Test func aDamagedAddedEntryIsADifferenceEverywhere() async throws {
        try await FileOperationsTestLock.shared.run {
            for damage in ["c4", "manifest"] {
                try await card { card in
                    let backup = drive(for: card).appendingPathComponent("one")
                    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                    let (first, _) = try await run(card, to: [backup], mode: .standard)
                    let report = try await savedReport(first, backup: backup, card: card)
                    let copy = backup.appendingPathComponent("card")
                    let added = copy.appendingPathComponent("ascmhl/\(try #require(try manifests(copy).first { $0.hasPrefix("0002") }))")
                    if damage == "manifest" { try FileManager.default.removeItem(at: added) } else {
                        let url = copy.appendingPathComponent(Self.chain)
                        let c4 = ASCMHLGenerator.c4(try Data(contentsOf: added))
                        let text = try String(contentsOf: url, encoding: .utf8).replacingOccurrences(of: c4, with: "c4" + String(repeating: "1", count: 88))
                        try Data(text.utf8).write(to: url)
                    }
                    let compared = try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                        .compare(left: card, right: copy, verificationMode: .standard) { _ in }
                    #expect(compared.mismatchedPaths == [Self.chain], "\(damage)")
                    let live = try first.liveEvidence?.unchanged(source: LocalTransferResource(url: card),
                                                                 destinations: [LocalTransferResource(url: backup)], checkCancellation: {})
                    #expect(live == false, "\(damage)")
                    // Check from the saved report, which knows the longer chain.
                    if let report {
                        try FileManager.default.createDirectory(at: backup.appendingPathComponent("Reports"), withIntermediateDirectories: true)
                        try report.write(to: backup.appendingPathComponent("Reports/BitMatch_Report_test.json"))
                        let checker = SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                        let checked = try await checker.check(try await checker.discover(under: backup)) { _ in }
                        #expect(checked.changedPaths == ["card/" + Self.chain], "\(damage)")
                    }
                    try? FileManager.default.removeItem(at: backup.appendingPathComponent("Reports"))
                    let (again, _) = try await run(card, to: [backup], mode: .standard)
                    #expect(again.results.filter { !$0.success }.map(\.sourceURL.lastPathComponent) == ["ascmhl_chain.xml"], "\(damage)")
                }
            }
        }
    }

    /// The report a run saves, checked once while the backup is intact.
    private func savedReport(_ operation: FileOperation, backup: URL, card: URL) async throws -> Data? {
        struct Report: Encodable {
            let timestamp = "2026-12-22T20:00:00Z", mode = "copy-and-verify"
            let verification = ["algorithm": "SHA-256"]
            let destinations: [[String: String]]
            let results: [JSONReportItem]
        }
        let data = try JSONEncoder().encode(Report(destinations: [["path": backup.path]],
                                                   results: TransferCompletion.rows(from: operation).map(JSONReportItem.init)))
        let folder = backup.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try data.write(to: folder.appendingPathComponent("BitMatch_Report_test.json"))
        let checker = SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
        let checked = try await checker.check(try await checker.discover(under: backup)) { _ in }
        #expect(checked.isIntact, "\(checked.changedPaths) \(checked.missingPaths)")
        try FileManager.default.removeItem(at: folder)
        return data
    }

    /// Someone can check the exported list with any other checksum tool.
    @Test func theExportedChecksumListDescribesTheFilesOnTheBackup() async throws {
        try await FileOperationsTestLock.shared.run {
            try await card { card in
                let backup = drive(for: card).appendingPathComponent("one")
                try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                for again in [false, true] {
                let (operation, _) = try await run(card, to: [backup], mode: .standard)
                #expect(operation.results.allSatisfy { $0.success && $0.wasReused == again })
                let list = backup.appendingPathComponent("list.txt")
                try EvidenceWriter.writeRecordedChecksumManifest(results: TransferCompletion.rows(from: operation), algorithm: .sha256, to: list)
                let lines = try String(contentsOf: list, encoding: .utf8).split(separator: "\n").filter { !$0.hasPrefix("#") }
                #expect(lines.count == 4)
                for line in lines {
                    let path = String(line.dropFirst(66))
                    #expect(String(line.prefix(64)) == sha(try Data(contentsOf: URL(fileURLWithPath: path))), "\(path)")
                }
                // The CSV names the same files, so it must describe them too.
                let rows = TransferCompletion.rows(from: operation)
                let csv = try EvidenceWriter.makeEnhancedCSV(
                    results: rows, started: Date(), duration: 1, filesPerSecond: 1, project: nil).components(separatedBy: "\n")
                for row in rows {
                    let path = try #require(row.destinationPath)
                    let data = try Data(contentsOf: URL(fileURLWithPath: path))
                    let line = try #require(csv.first { $0.contains(path) })
                    #expect(line.hasSuffix(",\(data.count),\(sha(data))"), "\(path)")
                }
                }
            }
        }
    }

    /// The new manifest is part of what makes the backup safe to rely on.
    @Test(arguments: [false, true])
    func deletingTheNewEntryIsNoticedStraightAway(again: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            try await card { card in
                let backup = drive(for: card).appendingPathComponent("one")
                try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                var (operation, _) = try await run(card, to: [backup], mode: .standard)
                if again { (operation, _) = try await run(card, to: [backup], mode: .standard) }
                let copy = backup.appendingPathComponent("card")
                try FileManager.default.removeItem(at: copy.appendingPathComponent("ascmhl/\(try #require(try manifests(copy).first { $0.hasPrefix("0002") }))"))
                let evidence = try #require(operation.liveEvidence)
                let live = try? evidence.unchanged(source: LocalTransferResource(url: card),
                                                   destinations: [LocalTransferResource(url: backup)], checkCancellation: {})
                #expect(live != true)
            }
        }
    }

    @Test func progressReachesTheEnd() async throws {
        try await FileOperationsTestLock.shared.run {
            try await card { card in
                let backup = drive(for: card).appendingPathComponent("one")
                try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
                var updates: [ASCMHLGenerator.Progress] = []
                _ = try await run(card, to: [backup], mode: .standard, progress: { updates.append($0) })
                #expect(updates.last?.published == true)
                #expect(updates.last?.bytesProcessed == updates.last?.totalBytes)
            }
        }
    }

    private func run(_ card: URL, to backups: [URL], mode: VerificationMode,
                     progress: ((ASCMHLGenerator.Progress) -> Void)? = nil) async throws -> (FileOperation, [String]) {
        let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: card, destinationURLs: backups, verificationMode: mode,
                                  settings: CameraLabelSettings(), estimatedTotalBytes: nil,
                                  progressCallback: { _ in }, onFileResult: nil)
        let plan = TransferCompletion.ascmhlPlan(results: operation.results, sourceFiles: operation.sourceManifest,
                                                 destinations: backups, source: card, settings: operation.settings)
        var finished = operation
        var extended: [ASCMHLChainExtension] = []
        let seen = Mutex<[ASCMHLGenerator.Progress]>([])
        let issues = try TransferCompletion.writeASCMHL(plan.jobs, planIssues: plan.issues, startTime: operation.startTime,
                                                        source: card, toolVersion: "run", progress: { update in seen.withLock { $0.append(update) } }, chainExtended: { extended.append($0) })
        if let progress { seen.withLock { $0 }.forEach(progress) }
        let resources = (try LocalTransferResource(url: card), try backups.map { try LocalTransferResource(url: $0) })
        func live() throws -> Bool? {
            try finished.liveEvidence?.unchanged(source: resources.0, destinations: resources.1, checkCancellation: {})
        }
        if finished.liveEvidence != nil {
            if operation.results.contains(where: { !$0.wasReused }) {
                #expect(try live() == false, "a changed chain is noticed until BitMatch says the change was its own")
            }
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
                    let url = drive(for: card).appendingPathComponent(name)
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
                #expect(try manifests(copy).count == 3, "a finished backup gets no second entry")
                #expect(try manifests(backups[1].appendingPathComponent("card")).count == 3)
                #expect(try manifests(card).count == 2, "the card itself is never written")

                let compared = try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .compare(left: card, right: copy, verificationMode: mode) { _ in }
                #expect(compared.mismatchedPaths.isEmpty)
                let reversed = try await FolderComparer(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .compare(left: copy, right: card, verificationMode: mode) { _ in }
                #expect(reversed.mismatchedPaths.isEmpty)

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
            try await copiedCard { root in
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
