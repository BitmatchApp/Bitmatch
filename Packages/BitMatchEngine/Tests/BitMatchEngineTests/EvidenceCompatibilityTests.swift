import CryptoKit
import Foundation
import Testing
@testable import BitMatchEngine

/// Permanent external-tool fixtures plus adversarial variants. No camera footage.
struct EvidenceCompatibilityTests {
    private var checker: SavedChecksumCheck {
        SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
    }
    private func temporaryRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bitmatch-evidence-corpus-\(UUID())")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    private func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.resourceURL).appendingPathComponent("Fixtures/EvidenceCompatibility/\(name)")
    }
    private func copyReference(_ algorithm: String) throws -> URL {
        let root = try temporaryRoot()
        try FileManager.default.copyItem(at: fixture("reference/\(algorithm)"), to: root.appendingPathComponent("media"))
        return root
    }
    private func contents(_ root: URL) throws -> [String: Data] {
        let files = try CardSource.enumerateRegularFiles(base: root)
        return try Dictionary(uniqueKeysWithValues: files.map { ($0.url.path, try Data(contentsOf: $0.url)) })
    }
    private func run(_ root: URL) async throws -> SavedChecksumCheck.Result {
        try await checker.check(try await checker.discover(under: root)) { _ in }
    }
    private func md5(_ value: String) -> String {
        Insecure.MD5.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private func xml(_ second: String = "") -> String {
        """
        <hashlist xmlns="urn:ASC:MHL:v2.0" version="2.0">
        <creatorinfo><creationdate>2026-10-01T00:00:00Z</creationdate></creatorinfo>
        <hashes><hash><path>a.txt</path><md5>\(md5("A"))</md5></hash>\(second)</hashes></hashlist>
        """
    }
    private func write(_ text: String, path: String, root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    @Test(arguments: ["valid", "bad-md5", "bad-xxh64", "bad-sha256", "unsupported", "bad-size", "duplicate"])
    func ascRequiresEverySuppliedDigestAndValidSize(kind: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data().write(to: root.appendingPathComponent("empty.bin"))
        let sha = kind == "bad-sha256" ? String(repeating: "0", count: 64)
            : "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        let md5 = kind == "bad-md5" ? String(repeating: "0", count: 32) : "d41d8cd98f00b204e9800998ecf8427e"
        let xxh = kind == "bad-xxh64" ? String(repeating: "0", count: 16) : "ef46db3751d8e999"
        let extra = kind == "unsupported" ? "<unknown>unsupported</unknown>"
            : (kind == "duplicate" ? "<sha-256>\(sha)</sha-256>" : "")
        let size = kind == "bad-size" ? "1" : "0"
        let manifest = """
        <hashlist xmlns="urn:ASC:MHL:v2.0" version="2.0"><hashes><hash>
        <path size="\(size)">empty.bin</path><sha256>\(sha)</sha256><md5>\(md5)</md5><xxh64>\(xxh)</xxh64>\(extra)
        </hash></hashes></hashlist>
        """
        try write(manifest, path: "ascmhl/0001_test.mhl", root: root)
        let before = try contents(root)
        if kind == "unsupported" || kind == "duplicate" {
            await #expect(throws: (any Error).self) { _ = try await checker.discover(under: root) }
        } else {
            let result = try await run(root)
            #expect(result.isIntact == (kind == "valid"))
        }
        #expect(try contents(root) == before)
    }

    @Test(arguments: [false, true])
    func ascHistoryRejectsConflictingGenerations(conflicting: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        let first = xml()
        let second = conflicting ? first.replacingOccurrences(of: md5("A"), with: md5("B")) : first
        try write(first, path: "ascmhl/0001_first.mhl", root: root)
        try write(second, path: "ascmhl/0002_second.mhl", root: root)
        let before = try contents(root)
        if conflicting {
            await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
                _ = try await checker.discover(under: root)
            }
        } else {
            #expect(try await run(root).isIntact)
        }
        #expect(try contents(root) == before)
    }

    @Test func ascHistoryRejectsConflictingRecordedSizes() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        let first = xml().replacingOccurrences(of: "<path>a.txt</path>", with: "<path size=\"1\">a.txt</path>")
        let second = first.replacingOccurrences(of: "size=\"1\"", with: "size=\"2\"")
        try write(first, path: "ascmhl/0001_first.mhl", root: root)
        try write(second, path: "ascmhl/0002_second.mhl", root: root)
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await checker.discover(under: root)
        }
    }

    @Test(arguments: [false, true])
    func laterASCRecordCannotDropEarlierDigest(earlierIsWrong: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        let earlier = earlierIsWrong ? xml().replacingOccurrences(of: md5("A"), with: md5("B")) : xml()
        let sha = SHA256.hash(data: Data("A".utf8)).map { String(format: "%02x", $0) }.joined()
        let later = xml().replacingOccurrences(of: "<md5>\(md5("A"))</md5>", with: "<sha256>\(sha)</sha256>")
        try write(earlier, path: "ascmhl/0001_first.mhl", root: root)
        try write(later, path: "ascmhl/0002_second.mhl", root: root)
        let result = try await run(root)
        #expect(result.isIntact == !earlierIsWrong)
        if earlierIsWrong { #expect(result.changedPaths == ["a.txt"]) }
    }

    @Test func laterASCRecordCannotDropEarlierSize() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        let earlier = xml().replacingOccurrences(of: "<path>a.txt</path>", with: "<path size=\"2\">a.txt</path>")
        try write(earlier, path: "ascmhl/0001_first.mhl", root: root)
        try write(xml(), path: "ascmhl/0002_second.mhl", root: root)
        let result = try await run(root)
        #expect(!result.isIntact)
        #expect(result.changedPaths == ["a.txt"])
    }

    @Test(arguments: ["changed", "replaced", "added"])
    func unchainedASCInventoryCannotChangeAfterDiscovery(kind: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        try write(xml(), path: "ascmhl/0001_first.mhl", root: root)
        let manifest = root.appendingPathComponent("ascmhl/0001_first.mhl")
        let discovery = try await checker.discover(under: root)
        if kind == "changed" {
            try Data((xml() + "<!-- changed -->").utf8).write(to: manifest)
        } else if kind == "replaced" {
            let bytes = try Data(contentsOf: manifest)
            try FileManager.default.removeItem(at: manifest)
            try bytes.write(to: manifest)
        } else {
            try write(xml(), path: "ascmhl/0002_extra.mhl", root: root)
        }
        let before = try contents(root)
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await checker.check(discovery) { _ in }
        }
        #expect(try contents(root) == before)
    }

    @Test func unchainedASCInventoryCannotChangeDuringMediaRead() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        try write(xml(), path: "ascmhl/0001_first.mhl", root: root)
        let manifest = root.appendingPathComponent("ascmhl/0001_first.mhl")
        let checking = SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared,
            inventoryChunkRead: { _, _ in
                let handle = try FileHandle(forWritingTo: manifest)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data("<!-- changed -->".utf8))
            })
        let discovery = try await checking.discover(under: root)
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await checking.check(discovery) { _ in }
        }
    }

    /// Independent python-xxhash 3.6.0 answers over a full buffer and tail.
    @Test func streamingXXH3AcrossReadBoundary() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        var payload = Data()
        for _ in 0..<4097 { payload.append(contentsOf: UInt8.min...UInt8.max) }
        payload.append(contentsOf: "end".utf8)
        try payload.write(to: root.appendingPathComponent("a.txt"))
        let tags = "<xxh3>9f1392807e36af69</xxh3><xxh128>ab7bf759d5ec35799f1392807e36af69</xxh128>"
        let manifest = xml().replacingOccurrences(of: "<md5>" + md5("A") + "</md5>", with: tags)
        try write(manifest, path: "ascmhl/input.mhl", root: root)
        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.recordedAlgorithms == [.xxh128, .xxh3])
        payload[payload.count - 1] ^= 1
        try payload.write(to: root.appendingPathComponent("a.txt"))
        #expect(try await !run(root).isIntact)
    }

    /// Plant: accept the first digest and ignore a disagreeing XXH3-128.
    @Test(arguments: ["valid", "wrong64", "wrong128", "short", "duplicate"])
    func ascXXH3MixedDigests(_ variant: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("media-hash-list", path: "a.txt", root: root)
        let small = variant == "wrong64" ? "584b2ea1974f2b7c" : "6d4cbd75905c81aa"
        let big = variant == "short" ? small : variant == "wrong128"
            ? String(repeating: "0", count: 32) : "61A67C014F703A456EE7A776FD8C06BD"
        var tags = "<xxh64>584b2ea1974f2b7c</xxh64><xxh3>" + small + "</xxh3><xxh128>" + big + "</xxh128>"
        if variant == "duplicate" { tags += "<xxh3>" + small + "</xxh3>" }
        let manifest = xml().replacingOccurrences(of: "<md5>" + md5("A") + "</md5>", with: tags)
        try write(manifest, path: "ascmhl/input.mhl", root: root)
        if variant == "short" || variant == "duplicate" {
            await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) { _ = try await run(root) }
        } else {
            let result = try await run(root)
            #expect(result.isIntact == (variant == "valid"))
        }
    }

    /// Plant: trim <path> text, or resolve nested manifests relative to the selected root.
    @Test(arguments: ["md5", "xxh64", "xxh128", "c4", "sha1"])
    func officialReferenceFilesIncludingWhitespaceAndNestedRoots(algorithm: String) async throws {
        let container = try copyReference(algorithm)
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("media")
        let before = try contents(container)
        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.recordedFileCount == (algorithm == "md5" ? 4 : 3))
        #expect(result.matchingPaths.contains("Camera A/ padded name.txt "))
        #expect(result.matchingPaths.contains("empty.bin"))
        #expect(result.newPaths.isEmpty)
        let parent = try await run(container)
        #expect(parent.isIntact)
        #expect(parent.matchingPaths == result.matchingPaths.map { "media/" + $0 }.sorted())
        #expect(try contents(container) == before) // Checks never rewrite media or histories.
    }

    /// Plant: key nested inventories by their bare recorded path instead of their card-relative path.
    @Test func twoCardsWithTheSameClipNamesKeepSeparateEvidence() async throws {
        let root = try copyReference("md5")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.copyItem(at: fixture("reference/xxh64"), to: root.appendingPathComponent("Other card"))
        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.recordedFileCount == 7)
        #expect(result.matchingPaths.contains("media/Camera A/clip & café.txt"))
        #expect(result.matchingPaths.contains("Other card/Camera A/clip & café.txt"))
        #expect(result.newPaths.isEmpty)
    }

    /// Plant: stop collecting hashes after the first generation.
    @Test func secondGenerationMissingChangedAndNewFiles() async throws {
        let container = try copyReference("md5")
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("media")
        try FileManager.default.removeItem(at: root.appendingPathComponent("added.txt"))
        try write("modified", path: "Camera A/clip & café.txt", root: root)
        try write("new", path: "unrecorded.txt", root: root)
        let result = try await run(root)
        #expect(!result.isIntact)
        #expect(result.missingPaths == ["added.txt"])
        #expect(result.changedPaths == ["Camera A/clip & café.txt"])
        #expect(result.newPaths == ["unrecorded.txt"])
    }

    /// The reference tool records both a file rename and a directory move in
    /// generation two. Check must not ignore previousPath and imply it has
    /// interpreted that history when it only knows how to check file bytes.
    @Test func referenceRenameHistoryRequiresStructuralReader() async throws {
        let container = try copyReference("md5-renames")
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("media")
        let before = try contents(container)
        await #expect(throws: SavedChecksumCheck.CheckError.unsupportedEvidence) {
            _ = try await checker.discover(under: root)
        }
        #expect(try contents(container) == before)
    }

    /// Derived disposable variant: remove only the two file lineage markers
    /// from the reference record. The remaining directory marker alone must
    /// still keep Check from treating this as ordinary file-only evidence.
    @Test func directoryRenameMarkerAloneIsUnsupported() async throws {
        let container = try copyReference("md5-renames")
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("media")
        let history = root.appendingPathComponent("ascmhl")
        let manifest = try #require(FileManager.default.contentsOfDirectory(at: history, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("0002_") && $0.pathExtension == "mhl" })
        let original = try String(contentsOf: manifest, encoding: .utf8)
        let modified = original
            .replacingOccurrences(of: "<previousPath>Reel A/clip one.mov</previousPath>", with: "")
            .replacingOccurrences(of: "<previousPath>Reel B/clip two.mov</previousPath>", with: "")
        #expect(modified != original)
        #expect(modified.contains("<previousPath>Reel B</previousPath>"))
        try modified.write(to: manifest, atomically: true, encoding: .utf8)
        // Keep the derived chain self-consistent: this targets unsupported
        // directory lineage, rather than the now-checked inventory C4.
        let chain = history.appendingPathComponent("ascmhl_chain.xml")
        let chainXML = try String(contentsOf: chain, encoding: .utf8)
            .replacingOccurrences(of: ASCMHLGenerator.c4(Data(original.utf8)), with: ASCMHLGenerator.c4(Data(modified.utf8)))
        try chainXML.write(to: chain, atomically: true, encoding: .utf8)
        await #expect(throws: SavedChecksumCheck.CheckError.unsupportedEvidence) {
            _ = try await checker.discover(under: root)
        }
    }

    /// Plant: silently compactMap an unsupported/invalid entry or swallow a bad record.
    @Test(arguments: ["unsupported", "invalid-digest", "duplicate", "traversal", "failed-action", "namespace", "version", "truncated"])
    func incompleteRecordsCannotBecomeAPartialGreen(kind: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        try write("B", path: "b.txt", root: root)
        let second: String
        switch kind {
        case "unsupported": second = "<hash><path>b.txt</path><unknown>unsupported</unknown></hash>"
        case "invalid-digest": second = "<hash><path>b.txt</path><md5>not-a-digest</md5></hash>"
        case "duplicate": second = "<hash><path>a.txt</path><md5>\(md5("B"))</md5></hash>"
        case "traversal": second = "<hash><path>../outside.txt</path><md5>\(md5("B"))</md5></hash>"
        case "failed-action": second = "<hash><path>b.txt</path><md5 action=\"failed\">\(md5("B"))</md5></hash>"
        default: second = ""
        }
        var record = xml(second)
        if kind == "namespace" { record = record.replacingOccurrences(of: "urn:ASC:MHL:v2.0", with: "urn:unknown") }
        if kind == "version" { record = record.replacingOccurrences(of: "version=\"2.0\"", with: "version=\"9.0\"") }
        if kind == "truncated" { record = String(record.dropLast(12)) }
        try write(record, path: "ascmhl/0002_bad.mhl", root: root)
        // A valid neighbour must not hide a damaged/unsupported record.
        try write(xml(), path: "ascmhl/0001_valid.mhl", root: root)
        await #expect(throws: (any Error).self) { _ = try await checker.discover(under: root) }
    }

    /// Plant: leave XMLParser.shouldProcessNamespaces false.
    @Test func namespacePrefixIsNotPartOfTheElementName() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        var record = xml().replacingOccurrences(of: "xmlns=", with: "xmlns:m=")
        for name in ["hashlist", "creatorinfo", "creationdate", "hashes", "hash", "path", "md5"] {
            record = record.replacingOccurrences(of: "<\(name)>", with: "<m:\(name)>")
                .replacingOccurrences(of: "<\(name) ", with: "<m:\(name) ")
                .replacingOccurrences(of: "</\(name)>", with: "</m:\(name)>")
        }
        try write(record, path: "ascmhl/prefixed.mhl", root: root)
        #expect(try await run(root).isIntact)
    }

    @Test(arguments: ["c4", "sha1", "xxh128"])
    func externalInventoryBesideMD5CannotHideCorruption(algorithm: String) async throws {
        let root = try copyReference("md5")
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent("Other")
        try FileManager.default.copyItem(at: fixture("reference/\(algorithm)"), to: other)
        let intact = try await run(root)
        #expect(intact.isIntact && intact.recordedFileCount == 7)
        try Data([42]).write(to: other.appendingPathComponent("empty.bin"))
        #expect(try await run(root).changedPaths == ["Other/empty.bin"])
    }

    @Test(arguments: [false, true])
    func unknownAlgorithmIsExplicitAloneOrBesideMD5(withMD5: Bool) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        if withMD5 {
            try FileManager.default.copyItem(at: fixture("reference/md5"), to: root.appendingPathComponent("media"))
        }
        let content = xml().replacingOccurrences(of: "<md5>" + md5("A") + "</md5>", with: "<unknown>abcd</unknown>")
        try write(content, path: "ascmhl/0001_other.mhl", root: root)
        await #expect(throws: SavedChecksumCheck.CheckError.unsupportedEvidence) { _ = try await checker.discover(under: root) }
    }

    @Test func c4CaseMattersEvenWhenMD5Matches() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        let c4 = ASCMHLGenerator.c4(Data("A".utf8))
        let tags = "<md5>" + md5("A") + "</md5>"
        let index = try #require(c4.indices.dropFirst(2).first { "abcdefghjkmnpqrstuvwxyz".contains(c4[$0]) })
        var changedCase = c4
        changedCase.replaceSubrange(index...index, with: c4[index].uppercased())
        #expect(changedCase != c4)
        for value in [c4, changedCase, "c4" + String(repeating: "0", count: 88)] {
            let manifest = xml().replacingOccurrences(of: tags, with: tags + "<c4>" + value + "</c4>")
            try write(manifest, path: "ascmhl/input.mhl", root: root)
            if value.contains("0") {
                await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) { _ = try await run(root) }
            } else {
                let result = try await run(root)
                #expect(result.isIntact == (value == c4))
            }
        }
    }

    /// Plant: break XXH64's 32-byte lane loop or its 8/4/1-byte tails.
    @Test func officialXXH64BlockAndTailBoundaries() async throws {
        let container = try copyReference("xxh64-boundaries")
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("media")
        let before = try contents(container)
        let intact = try await run(root)
        #expect(intact.isIntact)
        #expect(intact.recordedFileCount == 9)
        #expect(try contents(container) == before)
        for size in [0, 1, 31, 32, 33, 255, 256, 257, 1025] {
            let name = String(format: "bytes-%04d.bin", size)
            let file = root.appendingPathComponent(name)
            let original = try Data(contentsOf: file)
            #expect(original.count == size)
            try Data(repeating: 0xff, count: max(1, size)).write(to: file)
            let damaged = try await run(root)
            #expect(!damaged.isIntact)
            #expect(damaged.changedPaths == [name])
            #expect(damaged.matchingPaths.count == 8)
            try original.write(to: file)
        }
        #expect(try contents(container) == before)
    }

    /// Plant: silently drop an invalid/unsupported verified report row, or leave
    /// a cut-short report out of `ReportCoverage.damaged`.
    @Test(arguments: ["unsupported-row", "corrupt-neighbour"])
    func reportsCannotSilentlyLoseRecordedFiles(kind: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        var rows: [[String: Any]] = [["target": root.appendingPathComponent("a.txt").path,
            "status": ResultOutcome.verified.statusText, "checksum": md5("A")]]
        if kind == "unsupported-row" {
            rows.append(["target": root.appendingPathComponent("b.txt").path,
                "status": ResultOutcome.verified.statusText, "checksum": "broken"])
        }
        let json: [String: Any] = ["timestamp": "2026-10-01T00:00:00Z", "mode": "copy-and-verify",
            "verification": ["algorithm": "MD5"], "results": rows]
        let data = try JSONSerialization.data(withJSONObject: json)
        try write(String(decoding: data, as: UTF8.self), path: "Reports/BitMatch_Report_good.json", root: root)
        if kind == "corrupt-neighbour" { try write("{truncated", path: "Reports/BitMatch_Report_bad.json", root: root) }
        if kind == "corrupt-neighbour" {
            let result = try await run(root)
            #expect(result.matchingPaths == ["a.txt"])
            #expect(result.unreadRecordPaths == ["Reports/BitMatch_Report_bad.json"])
            #expect(!result.isIntact)
            return
        }
        await #expect(throws: (any Error).self) { _ = try await checker.discover(under: root) }
    }

    /// Plant: interpret classic MHL as an ASC file inventory.
    @Test func classicMHLIsExplicitlyUnsupportedInsideASCHistory() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        try write(String(contentsOf: fixture("classic-v1.mhl"), encoding: .utf8), path: "ascmhl/classic.mhl", root: root)
        await #expect(throws: SavedChecksumCheck.CheckError.unsupportedEvidence) {
            _ = try await checker.discover(under: root)
        }
    }

    /// A supported neighbour cannot turn a legacy standalone-format record
    /// into an apparently complete ASC check.
    @Test func classicMHLBesideReferenceHistoryCannotBecomePartialGreen() async throws {
        let container = try copyReference("md5")
        defer { try? FileManager.default.removeItem(at: container) }
        let root = container.appendingPathComponent("media")
        try FileManager.default.copyItem(at: fixture("classic-v1.mhl"),
                                         to: root.appendingPathComponent("ascmhl/classic-v1.mhl"))
        let before = try contents(container)
        await #expect(throws: SavedChecksumCheck.CheckError.unsupportedEvidence) {
            _ = try await checker.discover(under: root)
        }
        #expect(try contents(container) == before)
    }

    /// Plant: resolve entity declarations or trust a nested metadata hash as a file digest.
    @Test(arguments: ["entity", "metadata"])
    func xmlExtensionsCannotInventFileEvidence(kind: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        var record = xml()
        if kind == "entity" {
            record = "<!DOCTYPE hashlist [<!ENTITY file 'a.txt'>]>" + record.replacingOccurrences(of: "a.txt", with: "&file;")
        } else {
            record = record.replacingOccurrences(of: "<md5>" + md5("A") + "</md5>", with: "<metadata><md5>" + md5("A") + "</md5></metadata>")
        }
        try write(record, path: "ascmhl/extension.mhl", root: root)
        await #expect(throws: (any Error).self) { _ = try await checker.discover(under: root) }
    }

    /// A root metadata element is schema-valid and other writers emit it. It
    /// is read past; a digest inside it is never file evidence.
    @Test func rootMetadataIsReadPastWithoutBecomingEvidence() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        let extra = "<metadata><v:seal xmlns:v=\"urn:example:vendor\" host=\"x\"><v:md5>" + md5("B") + "</v:md5></v:seal></metadata>"
        try write(xml().replacingOccurrences(of: "</hashlist>", with: extra + "</hashlist>"), path: "ascmhl/0001_a_2026-10-01_000000Z.mhl", root: root)
        let discovery = try await checker.discover(under: root)
        #expect(discovery.expectedFiles.keys.sorted() == ["a.txt"])
    }

    /// Plant: infer verified from result counts when the format does not establish it.
    @Test(arguments: ["current", "legacy-no-method", "future-fields", "quick", "unsafe", "unknown-method", "unknown-algorithm", "truncated"])
    func reportFormatCorpus(name: String) throws {
        let url = try fixture("reports/BitMatch_Report_\(name).json")
        let snapshot = EvidenceReader.snapshot(reportData: try Data(contentsOf: url), reportURL: url)
        if name == "truncated" { #expect(snapshot == nil); return }
        let report = try #require(snapshot)
        let mode = EvidenceReader.verificationMode(method: report.verification?.method, algorithm: report.verification?.algorithm)
        let verified = EvidenceReader.isVerified(matches: report.statistics.matches, issues: report.statistics.issues,
            mode: mode, totalResults: report.statistics.totalFiles, safeToErase: report.safeToErase)
        #expect(verified == ["current", "future-fields"].contains(name))
    }

    /// Plant: drop unreadable BitMatch reports from the scan without listing them as skipped.
    @Test func reportCorpusScanRetainsUnreadableNotice() async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let reports = root.appendingPathComponent("Reports")
        try FileManager.default.copyItem(at: fixture("reports"), to: reports)
        let day = Date(timeIntervalSince1970: 1_800_000_000)
        for file in try FileManager.default.contentsOfDirectory(at: reports, includingPropertiesForKeys: nil) {
            try FileManager.default.setAttributes([.modificationDate: day], ofItemAtPath: file.path)
        }
        let result = await EvidenceReader.scanReports(at: root, day: day)
        #expect(result.reports.count == 7)
        #expect(result.skipped.map(\.displayName) == ["Reports/BitMatch_Report_truncated.json"])
        #expect(result.skipped.first?.reason == .unreadable)
    }

    /// Plant: parse metadata companions as MHL, or skip every ._ filename without validation.
    @Test(arguments: ["metadata", "lookalike", "orphan", "data-fork", "legitimate-record"])
    func mhlMetadataCompanionsAreNotEvidence(kind: String) async throws {
        let root = try temporaryRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try write("A", path: "a.txt", root: root)
        try write(xml(), path: "ascmhl/0001.mhl", root: root)
        var bytes = [UInt8](repeating: 0, count: 42)
        func put(_ value: UInt32, _ offset: Int) {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        put(0x00051607, 0); put(0x00020000, 4); bytes[25] = 1
        put(kind == "data-fork" ? 1 : 2, 26); put(38, 30); put(4, 34)
        let name = kind == "orphan" ? "._missing.mhl" : "._0001.mhl"
        let companion = root.appendingPathComponent("ascmhl/" + name)
        if kind == "lookalike" { try Data("damaged MHL".utf8).write(to: companion) }
        else if kind == "legitimate-record" {
            try write("A", path: "b.txt", root: root)
            try Data(xml().replacingOccurrences(of: "a.txt", with: "b.txt").utf8).write(to: companion)
        }
        else { try Data(bytes).write(to: companion) }
        let before = try Data(contentsOf: companion)
        if kind == "metadata" || kind == "legitimate-record" {
            let result = try await run(root)
            #expect(result.isIntact)
            #expect(result.records.count == (kind == "metadata" ? 1 : 2))
        } else {
            await #expect(throws: (any Error).self) { _ = try await checker.discover(under: root) }
        }
        #expect(try Data(contentsOf: companion) == before)
    }

    /// Plant: treat any algorithm paired with "checksum" as Standard.
    @Test(arguments: ["BLAKE3", "future-SHA-256-ish", "", "SHA-256, UNKNOWN"])
    func unknownReportAlgorithmsAreNotVerified(algorithm: String) {
        #expect(EvidenceReader.verificationMode(method: "checksum", algorithm: algorithm) == nil)
    }
}
