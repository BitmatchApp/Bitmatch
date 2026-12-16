import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

struct LooseChecksumTests {
    let checker = SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
    let sha = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
    let md5 = "900150983cd24fb0d6963f7d28e17f72"

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func mediaReadErrorDoesNotBlameTheChecksumList() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let list = root.appendingPathComponent("crew.sha256")
        try Data("\(sha)  clip.mov\n".utf8).write(to: list)
        try Data("abc".utf8).write(to: root.appendingPathComponent("clip.mov"))
        let check = SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared,
                                      inventoryChunkRead: { _, _ in throw CocoaError(.fileReadNoPermission) })
        let found = try await check.discoverList(list, under: root)
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableMedia("clip.mov")) {
            try await check.check(found) { _ in }
        }
    }

    @Test(arguments: ["sha256", "md5"])
    func readsBothDialectsAndPreservesSpaces(ext: String) async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let list = root.appendingPathComponent("crew." + ext)
        let digest = ext == "sha256" ? sha : md5
        let content = "\u{feff}\(digest)   take one.wav\r\n\(digest) *./take two.wav\r\n\(ext.uppercased()) (Å.mov) = \(digest)\r\n"
        try Data(content.utf8).write(to: list)
        for name in [" take one.wav", "take two.wav", "Å.mov"] {
            try Data("abc".utf8).write(to: root.appendingPathComponent(name))
        }
        let found = try await checker.discoverList(list, under: root)
        let result = try await checker.check(found) { _ in }
        #expect(result.isIntact && result.matchingPaths.count == 3 && result.newPaths.isEmpty)
        try Data("xyz".utf8).write(to: root.appendingPathComponent("Å.mov"))
        let changed = try await checker.check(found) { _ in }
        #expect(changed.changedPaths == ["Å.mov"])
        try Data("\(digest)  another.mov".utf8).write(to: list)
        await #expect(throws: SavedChecksumCheck.CheckError.changedDuringCheck) {
            try await checker.check(found) { _ in }
        }
    }

    @Test(arguments: ["sha256", "md5"])
    func systemChecksumNamesKeepTheirExactBytes(ext: String) async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let list = root.appendingPathComponent("crew." + ext)
        let digest = (ext == "sha256" ? sha : md5).uppercased()
        // shasum text, binary and BSD tagged forms. Every delimiter
        // immediately precedes a combining mark in at least one record.
        let names = ["\u{0301}first.mov", "\u{0301}second.wav", "\u{0301}roll (1) = 2.mxf",
                     "\u{0301}last.mov", "A\u{030A} take.wav "]
        let lines = ["\(digest)  \(names[0])", "\(digest) *\(names[1])",
                     "\(ext.uppercased()) (\(names[2])) = \(digest)",
                     "\(digest)  ./\(names[3])", "\(digest)  \(names[4])"]
        for name in names { try Data("abc".utf8).write(to: root.appendingPathComponent(name)) }
        try Data(("\u{feff}" + lines.joined(separator: "\r\n")).utf8).write(to: list)
        let found = try await checker.discoverList(list, under: root)
        for name in names {
            let stored = try #require(found.expectedFiles[name])
            #expect(stored.relativePath.utf8.elementsEqual(name.utf8))
        }
        let result = try await checker.check(found) { _ in }
        #expect(result.isIntact && Set(result.matchingPaths) == Set(names))
    }

    @Test func rejectsMalformedOrUnsafeLists() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let list = root.appendingPathComponent("crew.md5")
        for bad in ["", "bad", "\(md5)  Clip", "\(md5)  clip", "\(md5)  ../file", "\(md5)  a//b",
                    "\(md5)  /file", "\(md5)  crew.md5", "\(md5)  a\\b", "\(sha)  extra", "\(md5)  \0",
                    "\(md5)  /\u{0301}file", "\(md5)  ../\u{0301}file", "\(md5)  x/\u{0301}dir/..",
                    "\(md5)  a:\u{0301}b", "\(md5)  a\\\u{0301}b",
                    "\(md5)  Å.mov\n\(md5)  A\u{030A}.mov"] {
            let text = bad.isEmpty ? "" : "\(md5)  clip\n" + bad
            try Data(text.utf8).write(to: list)
            await #expect(throws: SavedChecksumCheck.CheckError.invalidList) {
                try await checker.discoverList(list, under: root)
            }
        }
    }

    @Test func matchingContentOnlyHintsAtUniqueMoves() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let reports = root.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: reports, withIntermediateDirectories: false)
        let report = reports.appendingPathComponent("BitMatch_Report_20261002_123456.json")
        func writeReport(_ names: [String]) throws {
            let rows = names.map { ["target": root.appendingPathComponent($0).path, "byteCount": 3,
                                    "status": ResultOutcome.verified.statusText, "checksum": sha] as [String: Any] }
            let payload: [String: Any] = ["timestamp": "2026-10-02T12:34:56Z", "results": rows,
                                           "verification": ["algorithm": "SHA-256"]]
            try JSONSerialization.data(withJSONObject: payload).write(to: report)
        }
        func check() async throws -> SavedChecksumCheck.Result {
            let discovery = try await checker.discover(under: root)
            return try await checker.check(discovery) { _ in }
        }
        try writeReport(["old"])
        try Data("abc".utf8).write(to: root.appendingPathComponent("moved"))
        let events = Mutex<[OperationProgress]>([])
        let discovery = try await checker.discover(under: root)
        let result = try await checker.check(discovery) { progress in
            events.withLock { $0.append(progress) }
        }
        let updates = events.withLock { $0 }
        #expect(updates.contains { $0.currentFile?.contains("possible move") == true })
        #expect(updates.dropLast().allSatisfy { $0.overallProgress < 1 })
        #expect(updates.last?.overallProgress == 1)
        #expect(!result.isIntact && result.missingPaths == ["old"] && result.newPaths == ["moved"])
        #expect(result.possibleMoves == ["old": "moved"])
        let second = root.appendingPathComponent("second")
        try Data("abc".utf8).write(to: second)
        #expect(try await check().possibleMoves.isEmpty)
        try Data("def".utf8).write(to: second)
        #expect(try await check().possibleMoves["old"] == "moved")
        try writeReport(["old", "older"])
        #expect(try await check().possibleMoves.isEmpty)
        try Data("abc".utf8).write(to: root.appendingPathComponent("older"))
        #expect(try await check().possibleMoves.isEmpty)
    }
}
