import CryptoKit
import Foundation
import Testing
@testable import BitMatchEngine

struct SavedChecksumCheckTests {
    @Test func markedNamesKeepReportAndStagingRules() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "recorded", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("recorded"), date: date(2026, 2, 1))
        let extras = ["Reports/.unsettled-\u{0301}notes",
                      "Reports/.bitmatch-staging-\u{0301}foreign/\u{0301}partial"]
        for path in extras + ["Reports/\u{0301}inventory.txt", "ascmhl/\u{0301}notes.txt"] {
            _ = try writeFile(path, text: "extra", under: root)
        }
        let result = try await run(root)
        #expect(Set(result.newPaths) == Set(extras))
        #expect(result.matchingPaths == ["clip.mov"])
    }

    @Test func unrecordedAppleDoubleInReportsIsIgnored() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "recorded", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("recorded"), date: date(2026, 2, 1))
        _ = try writeFile("Reports/._x.bin", text: "extra", under: root)
        _ = try writeFile("Reports/.unsettled-notes", text: "extra", under: root)
        _ = try writeFile("Reports/.bitmatch-staging-foreign/file.bin", text: "extra", under: root)
        let result = try await run(root)
        #expect(!result.newPaths.contains("Reports/._x.bin"))
        #expect(result.newPaths.contains("Reports/.unsettled-notes"))
        #expect(result.newPaths.contains("Reports/.bitmatch-staging-foreign/file.bin"))
    }
    @Test(arguments: ["Reports/._clip.mov", "ascmhl/._clip.mov"])
    func recordedAppleDoubleInReservedTreeIsChecked(path: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile(path, text: "recorded", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("recorded"), date: date(2026, 2, 1))
        let result = try await run(root)
        #expect(result.matchingPaths == [path])
        #expect(result.missingPaths.isEmpty)
    }

    /// Discovery can finish well before the operator taps Check. A different
    /// report, including a new or withdrawn companion, needs a fresh selection.
    @Test(arguments: ["edit-json", "add-json", "remove-json", "edit-manifest", "add-manifest", "remove-manifest"], [false, true])
    func savedReportChangedBeforeOrDuringCheck(change: String, afterRead: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let digest = sha256("original")
        let report = try writeReport(root: root, target: file, checksum: digest, date: date(2026, 2, 1))
        let manifest = report.deletingPathExtension().appendingPathExtension("sha-256.txt")
        if change != "add-manifest" {
            try Data("\(digest)  \(file.path)\n".utf8).write(to: manifest)
        }
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        let replacement = sha256("tampered")
        let updated = try String(contentsOf: report, encoding: .utf8).replacingOccurrences(of: digest, with: replacement)
        let amend: @Sendable () throws -> Void = {
            switch change {
            case "edit-json": try Data(updated.utf8).write(to: report)
            case "add-json": try Data(updated.utf8).write(to: report.deletingLastPathComponent().appendingPathComponent("BitMatch_Report_two.json"))
            case "remove-json": try FileManager.default.removeItem(at: report)
            case "remove-manifest": try FileManager.default.removeItem(at: manifest)
            default: try Data("\(replacement)  \(file.path)\n".utf8).write(to: manifest)
            }
        }
        if !afterRead { try amend() }
        await #expect(throws: SavedChecksumCheck.CheckError.changedDuringCheck) {
            let result = try await checker.check(discovery) { progress in
                if !afterRead { Issue.record("Stale report reached media hashing") }
                if afterRead && progress.filesProcessed == 1 {
                    do { try amend() } catch { Issue.record("Could not change fixture: \(error)") }
                }
            }
            #expect(!result.isIntact)
        }
        #expect(try Data(contentsOf: file) == Data("original".utf8))
    }

    @Test(arguments: ["rewrite", "replace", "remove"])
    func reportMediaCannotChangeAfterItsDigestWasRead(change: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let saved = try Data(contentsOf: report)
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        await #expect(throws: SavedChecksumCheck.CheckError.changedDuringCheck) {
            let result = try await checker.check(discovery) { progress in
                guard progress.filesProcessed == 1 else { return }
                do {
                    switch change {
                    case "remove": try FileManager.default.removeItem(at: file)
                    case "replace": try Data("original".utf8).write(to: file, options: .atomic)
                    default: try Data("tampered".utf8).write(to: file)
                    }
                } catch { Issue.record("Could not change test file: \(error)") }
            }
            #expect(!result.isIntact)
        }
        #expect(try Data(contentsOf: report) == saved)
    }

    /// Plant: in `readReport`, drop the `withoutChecksums` branch, or in
    /// `includeWarnings` leave out `older`.
    @Test(arguments: ["report", "ascmhl", "classic", "alone"])
    func aReportFromBeforeChecksumsWereSavedIsNotDamaged(other: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("first.mov", text: "first", under: root)
        let second = try writeFile("second.mov", text: "second", under: root)
        let old = root.appendingPathComponent("Reports/BitMatch_Report_2026-08-01T12-00-00Z.json")
        func writeOldReport(_ files: [URL]) throws {
            // The fields 0.1.4 wrote for each file, and its list of bare names.
            let object: [String: Any] = [
                "reportVersion": "3.0", "timestamp": "2026-08-01T12:00:00Z", "mode": "copy-and-verify",
                "destinations": [["path": root.path]],
                "verification": ["method": "checksum", "algorithm": "SHA-256"],
                "results": files.map { ["path": "/card/" + $0.lastPathComponent, "target": $0.path,
                                        "status": "✅ Verified", "fileExtension": "MOV"] },
            ]
            try FileManager.default.createDirectory(at: old.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: old)
            try Data("# BitMatch Checksum Manifest\n\n\(sha256("first"))  first.mov\n".utf8)
                .write(to: old.deletingPathExtension().appendingPathExtension("sha-256.txt"))
        }
        try writeOldReport([first])
        switch other {
        case "alone":
            await #expect(throws: SavedChecksumCheck.CheckError.notFound) {
                _ = try await makeChecker().discover(under: root)
            }
            return
        case "report": try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 9, 1))
        default: try writeRecord(other, card: root, path: "first.mov", text: "first")
        }

        let covered = try await run(root)
        #expect(covered.matchingPaths == ["first.mov"])
        #expect(covered.isIntact, "Another record has a checksum for the only file the old report lists")

        try writeOldReport([first, second])
        let result = try await run(root)
        #expect(result.matchingPaths == ["first.mov"])
        #expect(result.unreadRecordPaths == ["Reports/" + old.lastPathComponent])
        #expect(!result.isIntact, "Nothing here can vouch for the second file")
    }

    /// Plant: in `readReport`, throw for a report that is cut short, or leave
    /// it out of `damaged`.
    @Test(arguments: ["report", "ascmhl", "classic", "alone"], ["", "{\"timestamp\": \"2026-0"])
    func aReportCutShortIsNamedAndTheRestIsChecked(other: String, contents: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let good = try writeFile("A001/good.mov", text: "good", under: root)
        let bad = try writeFile("A001/bad.mov", text: "bad", under: root)
        for (file, text) in [(good, "good"), (bad, "bad")] where other == "report" {
            try writeReport(root: root.appendingPathComponent("A001"), target: file, checksum: sha256(text),
                            date: date(2026, 2, 1), suffix: text)
        }
        if ["ascmhl", "classic"].contains(other) {
            try writeRecord(other, card: root.appendingPathComponent("A001"), path: "bad.mov", text: "bad")
        }
        try Data("BAD".utf8).write(to: bad)
        try writeFile("B001/Reports/BitMatch_Report_cut.json", text: contents, under: root)

        if other == "alone" {
            await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
                _ = try await makeChecker().discover(under: root)
            }
            return
        }
        let result = try await run(root)
        #expect(result.changedPaths == ["A001/bad.mov"])
        #expect(result.matchingPaths == (other == "report" ? ["A001/good.mov"] : []))
        #expect(result.unreadRecordPaths == ["B001/Reports/BitMatch_Report_cut.json"])

        try Data("bad".utf8).write(to: bad)
        #expect(try await !run(root).isIntact, "Nobody knows what the cut-short report listed")
    }

    /// Plant: in `check`, rethrow `unreadableMedia` instead of adding the
    /// path to `unreadable`.
    @Test(arguments: ["report", "ascmhl", "classic"])
    func anUnreadableClipDoesNotHideTheOtherResults(kind: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for name in ["a.mov", "b.mov", "c.mov", "d.mov"] { try writeFile(name, text: name, under: root) }
        if kind == "report" {
            for name in ["a.mov", "b.mov", "c.mov", "d.mov"] {
                try writeReport(root: root, target: root.appendingPathComponent(name), checksum: sha256(name),
                                date: date(2026, 2, 1), suffix: name)
            }
        } else {
            for name in ["a.mov", "b.mov", "c.mov", "d.mov"] {
                // One record per file, each beside the others.
                try writeRecord(kind, card: root, path: name, text: name)
                let written = root.appendingPathComponent(kind == "ascmhl" ? "ascmhl/0001_test.mhl" : "card.mhl")
                try FileManager.default.moveItem(
                    at: written, to: written.deletingLastPathComponent().appendingPathComponent(name + ".mhl"))
            }
        }
        let locked = root.appendingPathComponent("a.mov")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: locked.path) }
        try Data("B.mov".utf8).write(to: root.appendingPathComponent("b.mov"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("c.mov"))

        let result = try await run(root)

        #expect(result.unreadablePaths == ["a.mov"])
        #expect(result.changedPaths == ["b.mov"])
        #expect(result.missingPaths == ["c.mov"])
        #expect(result.matchingPaths == ["d.mov"])
        #expect(result.recordedFileCount == 4)
        #expect(!result.isIntact)
    }

    /// Plant: in `readReportedFile`, let the first `currentIdentity` error through.
    @Test func aPulledDriveIsNotBlamedOnTheSavedChecksums() async throws {
        let root = try makeRoot()
        let gone = root.appendingPathExtension("gone")
        defer { for url in [root, gone] { try? FileManager.default.removeItem(at: url) } }
        let file = try writeFile("clip.mov", text: "original", under: root)
        try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableMedia("clip.mov")) {
            _ = try await checker.check(discovery) { progress in
                guard progress.filesProcessed == 0 else { return }
                do { try FileManager.default.moveItem(at: root, to: gone) }
                catch { Issue.record("Could not move the folder: \(error)") }
            }
        }
    }

    @Test func freshReportDiscoveryAllowsTheOperatorToRetryAfterAChange() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        let manifest = report.deletingPathExtension().appendingPathExtension("md5.txt")
        let digest = Insecure.MD5.hash(data: Data("original".utf8)).map { String(format: "%02x", $0) }.joined()
        try Data("\(digest)  \(file.path)\n".utf8).write(to: manifest)
        await #expect(throws: SavedChecksumCheck.CheckError.changedDuringCheck) {
            _ = try await checker.check(discovery) { _ in }
        }
        let current = try await checker.discover(under: root)
        let match = try await checker.check(current) { _ in }
        #expect(match.matchingPaths == ["clip.mov"])
        try Data("tampered".utf8).write(to: file)
        let changed = try await checker.check(current) { _ in }
        #expect(changed.changedPaths == ["clip.mov"])
        #expect(!changed.isIntact)
    }

    @Test func newReportRequiresRediscoveryWhenAnInventoryWasSelected() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        try writeMHL(root: root, path: "clip.mov", sha256: sha256("original"))
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("different"), date: date(2026, 2, 1))
        await #expect(throws: SavedChecksumCheck.CheckError.changedDuringCheck) {
            _ = try await checker.check(discovery) { _ in }
        }
        let changed = try await run(root)
        #expect(changed.changedPaths == ["clip.mov"])
    }

    /// A failed first readback can leave a marked copy next to a successful
    /// retry. Its note must not silently remove that clip from a later Check.
    @Test func aRecoveredFileIsStillCheckedAlongsideUninterruptedFiles() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("first.mov", text: "original", under: root)
        let retry = try writeFile("retry.mov", text: "original", under: root)
        let digest = sha256("original")
        let report = try writeReport(root: root, target: first, checksum: digest, date: date(2026, 2, 1))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        var items = try #require(object["results"] as? [[String: Any]])
        let recovered = ResultRow(path: "/card/retry.mov", status: ResultOutcome.verified.statusText, size: 8,
                                  checksum: digest, destination: "Backup", destinationPath: retry.path,
                                  failedOutputMarking: "marked", recopyOutcome: "recovered")
        let bytes = try JSONEncoder().encode(JSONReportItem(from: recovered))
        let item = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(item["status"] as? String == ResultOutcome.verified.statusText)
        #expect(item["failedOutputMarking"] as? String == "marked")
        #expect(item["recopyOutcome"] as? String == "recovered")
        items.append(item)
        object["results"] = items
        try JSONSerialization.data(withJSONObject: object).write(to: report)
        let intact = try await run(root)
        #expect(intact.matchingPaths == ["first.mov", "retry.mov"])
        try Data("tampered".utf8).write(to: retry)
        let changed = try await run(root)
        #expect(!changed.isIntact)
        #expect(changed.changedPaths == ["retry.mov"])
        #expect(changed.matchingPaths == ["first.mov"])
        #expect(changed.newPaths.isEmpty)
    }

    @Test(arguments: ["legacy-note", "still-failed", "missing-retry", "read-failure", "prior-digest"])
    func ambiguousRetryCannotReduceTheRecordedSelection(change: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("first.mov", text: "original", under: root)
        let retry = try writeFile("retry.mov", text: "tampered", under: root)
        let report = try writeReport(root: root, target: first, checksum: sha256("original"), date: date(2026, 2, 1))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        var items = try #require(object["results"] as? [[String: Any]])
        var other = items[0]
        other["target"] = retry.path
        switch change {
        case "legacy-note": other["status"] = "✅ Verified · failed file renamed with .bitmatch-failed suffix"
        case "still-failed": other["recopyOutcome"] = "stillFailed"
        case "missing-retry": other["failedOutputMarking"] = "marked"
        case "read-failure": other["failureDetail"] = "source could not be read"
        default: other["recordedChecksumBeforeFailure"] = sha256("old")
        }
        items.append(other)
        object["results"] = items
        try JSONSerialization.data(withJSONObject: object).write(to: report)
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await makeChecker().discover(under: root)
        }
    }

    @Test func reportedRetryAndUnresolvedMarkingStayDistinct() throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        func row(retry: String?) -> ResultRow {
            ResultRow(path: "/card/clip.mov", status: ResultOutcome.verified.statusText, size: 8,
                      checksum: sha256("original"), destination: "Backup", destinationPath: "/backup/clip.mov",
                      failedOutputMarking: "marked", recopyOutcome: retry)
        }
        let recovered = row(retry: "recovered")
        let unresolved = row(retry: nil)
        let csv = try EvidenceWriter.makeEnhancedCSV(results: [recovered, unresolved], started: Date(),
            duration: 1, filesPerSecond: 2, project: nil, prefs: ReportPrefs(verificationMode: .standard))
        #expect(csv.contains("Verified after one re-copy"))
        #expect(csv.contains("Verified,1\n"))
        #expect(csv.contains("Issues,1\n"))
        #expect(JSONReportItem(from: unresolved).status == ResultOutcome.failed.statusText)
        let manifest = root.appendingPathComponent("checksums.txt")
        #expect(throws: ReportExportError.self) {
            try EvidenceWriter.writeRecordedChecksumManifest(results: [unresolved], algorithm: .sha256, to: manifest)
        }
        #expect(!FileManager.default.fileExists(atPath: manifest.path))
        try EvidenceWriter.writeRecordedChecksumManifest(results: [recovered], algorithm: .sha256, to: manifest)
        #expect(try String(contentsOf: manifest, encoding: .utf8).contains(sha256("original")))
    }

    @Test func unprovenWithdrawnReportIsDisclosed() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "recorded", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("recorded"), date: date(2026, 2, 1))
        let path = "Reports/.unsettled-\(UUID().uuidString)-BitMatch_Report_2026-11-27T12-00-00Z.pdf"
        _ = try writeFile(path, text: "foreign", under: root)
        let result = try await run(root)
        #expect(result.newPaths.contains(path))
    }

    @Test(arguments: [false, true])
    func adjacentChecksumManifestAcceptsLeadingUTF8BOM(withHeader: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let header = withHeader ? "# BitMatch Checksum Manifest\n" : ""
        let content = header + "\(sha256("original"))  \(file.path)\n"
        let manifest = report.deletingPathExtension().appendingPathExtension("sha-256.txt")
        let bytes = Data([0xef, 0xbb, 0xbf]) + Data(content.utf8)
        try bytes.write(to: manifest)
        let result = try await run(root)
        #expect(result.isIntact)
        #expect(try Data(contentsOf: manifest) == bytes)
    }

    /// Plant: ignore a damaged adjacent manifest and fall back to the JSON digest.
    @Test(arguments: ["oversized", "invalid-utf8", "malformed", "invalid-digest", "conflicting-duplicate"])
    func damagedAdjacentManifestCannotBeIgnored(kind: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let manifest = report.deletingPathExtension().appendingPathExtension("sha-256.txt")
        let validLine = "\(sha256("original"))  \(file.path)\n"
        var data = Data(validLine.utf8)
        switch kind {
        case "invalid-utf8": data.append(0xff)
        case "malformed": data.append(Data("not a checksum record\n".utf8))
        case "invalid-digest": data.append(Data("broken  \(file.path)\n".utf8))
        case "conflicting-duplicate": data.append(Data("\(sha256("different"))  \(file.path)\n".utf8))
        default: break
        }
        try data.write(to: manifest)
        if kind == "oversized" {
            let handle = try FileHandle(forWritingTo: manifest)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(EvidenceReader.maxReportBytes) + 1)
        }
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await makeChecker().discover(under: root)
        }
    }

    @Test(arguments: ["malformed", "oversized"])
    func damagedSecondAdjacentManifestCannotBeIgnored(kind: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let base = report.deletingPathExtension()
        try "\(sha256("original"))  \(file.path)\n".write(
            to: base.appendingPathExtension("sha-256.txt"), atomically: true, encoding: .utf8
        )
        let second = base.appendingPathExtension("md5.txt")
        try Data("broken manifest line\n".utf8).write(to: second)
        if kind == "oversized" {
            let handle = try FileHandle(forWritingTo: second)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(EvidenceReader.maxReportBytes) + 1)
        }

        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await makeChecker().discover(under: root)
        }
    }

    @Test(arguments: ["", "# BitMatch Checksum Manifest\n", "\u{feff}# BitMatch Checksum Manifest\n"])
    func emptyAdjacentManifestCannotBeIgnored(text: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        try text.write(
            to: report.deletingPathExtension().appendingPathExtension("sha-256.txt"),
            atomically: true, encoding: .utf8
        )

        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await makeChecker().discover(under: root)
        }
    }

    @Test(arguments: [ResultOutcome.failed, .checksumMismatch, .copiedUnverified, .skippedFinderMetadata, .excludedAppleDouble])
    func matchingSubsetCannotHideAnIncompleteReport(outcome: ResultOutcome) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        var rows = try #require(object["results"] as? [[String: Any]])
        rows.append(["status": outcome.statusText, "target": root.appendingPathComponent("other.mov").path])
        object["results"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: report)
        let result = try await run(root)
        #expect(result.matchingPaths == ["clip.mov"])
        let intentional = outcome == .skippedFinderMetadata || outcome == .excludedAppleDouble
        #expect(result.hasIncompleteReport == !intentional)
        #expect(result.isIntact == intentional)
    }

    @Test func headerOnlyManifestForFailedReportIsNotDamaged() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let report = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        var rows = try #require(object["results"] as? [[String: Any]])
        rows[0]["status"] = ResultOutcome.failed.statusText
        object["results"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: report)
        try "# BitMatch Checksum Manifest\n".write(
            to: report.deletingPathExtension().appendingPathExtension("sha-256.txt"),
            atomically: true, encoding: .utf8
        )

        await #expect(throws: SavedChecksumCheck.CheckError.notFound) {
            _ = try await makeChecker().discover(under: root)
        }
    }

    /// Plant: reject all duplicate lines or stop decoding GNU escaped paths.
    @Test func identicalDuplicateAndEscapedManifestPathsRemainUsable() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile(" padded\\clip\nname.mov ", text: "original", under: root)
        let digest = sha256("original")
        let report = try writeReport(root: root, target: file, checksum: digest, date: date(2026, 2, 1))
        let escaped = file.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\n", with: "\\n")
        let line = "\\\(digest)  \(escaped)\n"
        try Data(("# BitMatch Checksum Manifest\n\n" + line + line).utf8)
            .write(to: report.deletingPathExtension().appendingPathExtension("sha-256.txt"))
        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.matchingPaths == [file.lastPathComponent])
    }

    /// Plant: in `readAdjacentManifest`, split at every `isNewline` character.
    @Test(arguments: ["take\u{2028}one.mov", "take\u{2029}one.mov", "take\u{85}one.mov", "take\rone.mov", "take\u{0B}one.mov"])
    func aLineBreakInAFileNameDoesNotDamageTheList(name: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile(name, text: "original", under: root)
        // The report's own digest is wrong, so a match proves the list was read.
        let report = try writeReport(root: root, target: file, checksum: sha256("other"), date: date(2026, 2, 1))
        let row = ResultRow(path: "/card/" + name, status: ResultOutcome.verified.statusText, size: 8,
                            checksum: sha256("original"), destination: "Backup", destinationPath: file.path)
        let manifest = report.deletingPathExtension().appendingPathExtension("sha-256.txt")
        try EvidenceWriter.writeRecordedChecksumManifest(results: [row], algorithm: .sha256, to: manifest)

        let result = try await run(root)

        #expect(result.isIntact)
        #expect(result.matchingPaths == [name])
    }

    /// Plant: use an unbounded read, or reject files exactly at the limit.
    @Test(arguments: [0, 1, 7, 1_048_577])
    func boundedEvidenceReaderHonorsExactLimit(size: Int) throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("evidence.bin")
        let data = Data(repeating: 0x61, count: size)
        try data.write(to: file)
        #expect(try EvidenceReader.boundedData(from: file, maxBytes: size) == data)
        #expect(throws: EvidenceReader.BoundedReadError.self) {
            _ = try EvidenceReader.boundedData(from: file, maxBytes: size - 1)
        }
    }

    @Test func recordedWorkingNamesAreCheckedWhileOnlyProvenExtrasAreIgnored() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let recorded = "Reports/.unsettled-\(id.uuidString)-BitMatch_Report_2026-11-27T12-00-00Z-2.json-1"
        let file = try writeFile(recorded, text: "recorded", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("recorded"), date: date(2026, 2, 1))
        let staging = "Reports/.bitmatch-staging-\(id.uuidString)"
        _ = try writeFile(staging + "/.bitmatch-owner", text: id.uuidString, under: root)
        _ = try writeFile(staging + "/partial.json", text: "working", under: root)
        _ = try writeFile(staging + "/._foreign", text: "sidecar", under: root)
        _ = try writeFile(staging + "/nested/BitMatch_Report_2026-11-27T12-00-00Z.json", text: "nested", under: root)
        _ = try writeFile(".unsettled-notes", text: "extra", under: root)
        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.matchingPaths == [recorded])
        #expect(result.missingPaths.isEmpty)
        #expect(Set(result.newPaths) == [".unsettled-notes", staging + "/partial.json", staging + "/._foreign",
            staging + "/nested", staging + "/nested/BitMatch_Report_2026-11-27T12-00-00Z.json"])
        try Data("changed".utf8).write(to: file)
        let changed = try await run(root)
        #expect(changed.changedPaths == [recorded])
        #expect(changed.missingPaths.isEmpty)
    }

    @Test(arguments: ["Reports/clip.mov", "ascmhl/clip.mov"])
    func recordedOrdinaryReservedTreeFileIsChecked(path: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile(path, text: "recorded", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("recorded"), date: date(2026, 2, 1))
        let result = try await run(root)
        #expect(result.matchingPaths == [path])
        #expect(result.missingPaths.isEmpty)
        try Data("changed".utf8).write(to: file)
        let changed = try await run(root)
        #expect(changed.changedPaths == [path])
        #expect(changed.missingPaths.isEmpty)
    }

    @Test(arguments: ["Reports/clip.mov", "ascmhl/clip.mov"])
    func ascRecordedOrdinaryReservedTreeFileIsChecked(path: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile(path, text: "recorded", under: root)
        try writeMHL(root: root, path: path, sha256: sha256("recorded"))
        let result = try await run(root)
        #expect(result.matchingPaths == [path])
        #expect(result.missingPaths.isEmpty)
        try Data("changed".utf8).write(to: file)
        let changed = try await run(root)
        #expect(changed.changedPaths == [path])
        #expect(changed.missingPaths.isEmpty)
    }

    @Test func recordedFileInOwnedStagingDirectoryIsStillChecked() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let staging = "Reports/.bitmatch-staging-\(id.uuidString)"
        let path = staging + "/recorded.mov"
        let file = try writeFile(path, text: "recorded", under: root)
        _ = try writeFile(staging + "/.bitmatch-owner", text: id.uuidString, under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("recorded"), date: date(2026, 2, 1))
        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.matchingPaths == [path])
        #expect(result.missingPaths.isEmpty)
    }

    @Test func allRecordedFilesMatchAndReportsBeatMHL() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        let digest = sha256("original")
        let report = try writeReport(
            root: root,
            target: file,
            checksum: String(repeating: "f", count: 64),
            date: date(2026, 2, 1),
            suffix: "new"
        )
        try "\(digest)  \(file.path)\n".write(
            to: report.deletingPathExtension().appendingPathExtension("sha-256.txt"),
            atomically: true,
            encoding: .utf8
        )
        try writeMHL(root: root, path: "clip.mov", sha256: String(repeating: "0", count: 64))

        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        let result = try await checker.check(discovery) { _ in }

        #expect(result.isIntact)
        #expect(result.matchingPaths == ["clip.mov"])
        #expect(result.records.allSatisfy { $0.kind == .bitMatchReport })
    }

    /// Plant: in `discover(under:)`, build the discovery from `reportEntries`
    /// alone, so one report hides every other card on the drive.
    @Test(arguments: ["ascmhl", "classic"], ["intact", "damaged", "lost"])
    func aReportForOneCardDoesNotHideAnotherCardsRecord(kind: String, state: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 2, 1))
        let second = try writeFile("B001/clip.mov", text: "second", under: root)
        try writeRecord(kind, card: root.appendingPathComponent("B001"), path: "clip.mov", text: "second")
        if state == "damaged" { try Data("sec0nd".utf8).write(to: second) }
        if state == "lost" { try FileManager.default.removeItem(at: second) }

        let result = try await run(root)

        #expect(result.isIntact == (state == "intact"))
        #expect(result.matchingPaths == (state == "intact" ? ["A001/clip.mov", "B001/clip.mov"] : ["A001/clip.mov"]))
        #expect(result.changedPaths == (state == "damaged" ? ["B001/clip.mov"] : []))
        #expect(result.missingPaths == (state == "lost" ? ["B001/clip.mov"] : []))
        #expect(result.newPaths.isEmpty)
        #expect(result.records.count == 2)
        #expect(result.unreadRecords.isEmpty)
    }

    /// Plant: in `discover(reported:files:under:publicationStatuses:)`, drop
    /// `unread`, or keep it when the report lists every file it names.
    @Test(arguments: ["ascmhl", "classic"], [false, true])
    func anUnreadableRecordMattersOnlyForFilesTheReportLacks(kind: String, sameCard: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 2, 1))
        try writeFile("B001/clip.mov", text: "second", under: root)
        let folder = sameCard ? "A001" : "B001"
        let record = try writeUnsupportedRecord(kind, card: root.appendingPathComponent(folder), paths: ["clip.mov", ".DS_Store"])
        // BitMatch 0.1.4 wrote this beside its record.
        if kind == "classic" { try writeFile(folder + "/card.mhl.md5", text: "x", under: root) }

        let result = try await run(root)

        #expect(result.matchingPaths == ["A001/clip.mov"])
        #expect(result.isIntact == sameCard)
        #expect(result.unreadRecords.map(\.lastPathComponent) == (sameCard ? [] : [record.lastPathComponent]))
    }

    /// The report has one card, the other card has its own record, and an
    /// unusable record names both. Plant: in `discover(reported:…)` or in
    /// `discover(under:)`, pass only the report's files as `covered`.
    @Test(arguments: ["ascmhl", "classic", "unfinished"], [false, true])
    func anUnusableRecordAddsNothingWhenOtherRecordsHaveItsFiles(kind: String, namesMore: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 2, 1))
        try writeFile("B001/clip.mov", text: "second", under: root)
        try writeRecord("ascmhl", card: root.appendingPathComponent("B001"), path: "clip.mov", text: "second")
        try writeUnsupportedRecord(kind == "classic" ? kind : "ascmhl", card: root,
                                   paths: ["A001/clip.mov", "B001/clip.mov"] + (namesMore ? ["C001/clip.mov"] : []))
        if kind == "unfinished" {
            try writeFile("ascmhl/" + ASCMHLGenerator.publicationStatusName, text: "interrupted", under: root)
        }

        let result = try await run(root)

        #expect(result.matchingPaths == ["A001/clip.mov", "B001/clip.mov"])
        #expect(result.unreadRecords.count == (namesMore ? 1 : 0))
        #expect(result.isIntact == !namesMore)
    }

    /// Every clip that is left is in the report, so only the record shows
    /// that another card was here. Plant: in `recordsThatMatter`, judge by the
    /// files on the drive, or drop a record whose names cannot be read.
    @Test(arguments: ["ascmhl", "classic"], [true, false])
    func anUnusableRecordOfALostCardIsNamed(kind: String, namesCanBeRead: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 2, 1))
        let record = try writeUnsupportedRecord(kind, card: root, paths: ["A001/clip.mov", "B001/clip.mov"])
        if !namesCanBeRead {
            // Cut before the second card, as by a drive that was unplugged.
            let text = try String(contentsOf: record, encoding: .utf8)
            let cut = try #require(text.range(of: "B001"))
            try Data(text[..<cut.lowerBound].utf8).write(to: record)
        }

        let result = try await run(root)

        #expect(result.matchingPaths == ["A001/clip.mov"])
        #expect(result.unreadRecords.map(\.lastPathComponent) == [record.lastPathComponent])
        #expect(!result.isIntact)
    }

    /// Without a report, a classic MHL is not read beside ASC MHL. Plant: in
    /// `discover(under:)`, leave `unreadRecords` empty there, or name every
    /// classic MHL.
    @Test(arguments: ["same files", "other files", "lost card", "copied"])
    func aClassicRecordBesideASCHistoryIsNamedForItsOwnFiles(record: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let card = root.appendingPathComponent("A001")
        var path = "clip.mov", text = "first"
        try writeFile("A001/clip.mov", text: text, under: root)
        if record == "copied" {
            // The history lists the card's older record like a clip.
            try writeRecord("classic", card: card, path: "gone.mov", text: "gone")
            path = "card.mhl"
            text = try String(contentsOf: card.appendingPathComponent(path), encoding: .utf8)
        }
        try writeMHL(root: card, path: path, sha256: sha256(text))
        let hasOtherFiles = record == "other files" || record == "lost card"
        if record == "same files" { try writeRecord("classic", card: card, path: "clip.mov", text: "first") }
        if hasOtherFiles {
            let clip = try writeFile("B001/clip.mov", text: "second", under: root)
            try writeRecord("classic", card: root.appendingPathComponent("B001"), path: "clip.mov", text: "second")
            if record == "lost card" { try FileManager.default.removeItem(at: clip) }
        }

        let result = try await run(root)

        #expect(result.matchingPaths == ["A001/" + path])
        #expect(result.records.allSatisfy { $0.kind == .ascMHL })
        #expect(result.unreadRecordPaths == (hasOtherFiles ? ["B001/card.mhl"] : []))
        #expect(result.isIntact == !hasOtherFiles)
    }

    /// BitMatch was stopped just before it put the record in its place.
    /// Plant: in `recordsThatMatter`, leave out `stagingPrefix`, or drop every
    /// record in such a folder.
    @Test(arguments: [false, true])
    func aRecordLeftInItsWorkingFolderMattersOnlyForALostClip(isLost: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: clip, checksum: sha256("first"), date: date(2026, 2, 1))
        let card = root.appendingPathComponent("A001")
        try writeMHL(root: card, path: isLost ? "lost.mov" : "clip.mov", sha256: sha256("first"))
        try FileManager.default.moveItem(at: card.appendingPathComponent("ascmhl"),
                                         to: card.appendingPathComponent(ASCMHLGenerator.stagingPrefix + UUID().uuidString))

        let result = try await run(root)

        #expect(result.matchingPaths == ["A001/clip.mov"])
        #expect(result.unreadRecords.map(\.lastPathComponent) == (isLost ? ["0001_test.mhl"] : []))
        #expect(result.isIntact == !isLost)
    }

    /// A chain names records, not clips. Plant: in `recordsThatMatter`, leave
    /// out `histories`, or accept every chain.
    @Test(arguments: [false, true])
    func aChainMattersOnlyWhenARecordItNamesIsGone(isGone: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 2, 1))
        try writeUnsupportedRecord("ascmhl", card: root, paths: ["A001/clip.mov"])
        let names = ["0001_card.mhl"] + (isGone ? ["0002_card.mhl"] : [])
        let lists = names.map { "<hashlist><path>\($0)</path><c4>unknown</c4></hashlist>" }.joined()
        try writeFile("ascmhl/ascmhl_chain.xml", text: "<ascmhldirectory>\(lists)</ascmhldirectory>", under: root)

        let result = try await run(root)

        #expect(result.unreadRecordPaths == (isGone ? ["ascmhl/ascmhl_chain.xml"] : []))
        #expect(result.isIntact == !isGone)
    }

    /// The card's own record can list files that are never copied.
    @Test func systemFilesInAnotherRecordAreNotMissing() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: clip, checksum: sha256("first"), date: date(2026, 2, 1))
        for path in [".DS_Store", "._clip.mov", ".Spotlight-V100/store.db"] {
            try writeMHL(root: root.appendingPathComponent("A001"), path: path, sha256: sha256("gone"))
            let result = try await run(root)
            #expect(result.isIntact, "\(path): \(result.missingPaths)")
        }
    }

    /// The card's own record can be older than the copy, or write its paths in
    /// a way BitMatch can't match. The report lists the record like a clip.
    /// Plant: in `discover(reported:files:under:publicationStatuses:)`, read
    /// the records that `covered` contains too.
    @Test(arguments: ["ascmhl", "classic"], ["gone.mov", #"DCIM\clip.mov"#])
    func aRecordCopiedWithItsCardAddsNothing(kind: String, path: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A001/DCIM/clip.mov", text: "first", under: root)
        let card = root.appendingPathComponent("A001")
        try writeRecord(kind, card: card, path: path, text: "gone")
        let record = card.appendingPathComponent(kind == "ascmhl" ? "ascmhl/0001_test.mhl" : "card.mhl")
        try writeReport(root: root, target: clip, checksum: sha256("first"), date: date(2026, 2, 1))
        try writeReport(root: root, target: record, checksum: sha256(String(contentsOf: record, encoding: .utf8)),
                        date: date(2026, 2, 1), suffix: "two")

        let result = try await run(root)

        #expect(result.isIntact, "\(result.missingPaths) \(result.unreadRecords)")
        #expect(result.matchingPaths.count == 2)
    }

    /// Plant: in `discover(reported:files:under:publicationStatuses:)`, read
    /// all records of a kind together, so the first bad one stops the rest.
    @Test(arguments: ["ascmhl", "classic"], ["intact", "damaged", "lost"])
    func aBadRecordDoesNotHideAGoodOne(kind: String, state: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 2, 1))
        try writeUnsupportedRecord(kind, card: root.appendingPathComponent("A001"), paths: ["clip.mov"])
        let second = try writeFile("B001/clip.mov", text: "second", under: root)
        try writeRecord(kind, card: root.appendingPathComponent("B001"), path: "clip.mov", text: "second")
        if state == "damaged" { try Data("sec0nd".utf8).write(to: second) }
        if state == "lost" { try FileManager.default.removeItem(at: second) }

        let result = try await run(root)

        #expect(result.isIntact == (state == "intact"))
        #expect(result.changedPaths == (state == "damaged" ? ["B001/clip.mov"] : []))
        #expect(result.missingPaths == (state == "lost" ? ["B001/clip.mov"] : []))
        #expect(result.unreadRecords.isEmpty)
    }

    /// Plant: as above. The record at the top of the drive is the only trace
    /// of a lost clip, and the report lists every file that is left.
    @Test(arguments: ["ascmhl", "classic"])
    func aLossInAGoodRecordShowsBesideABadOne(kind: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: clip, checksum: sha256("first"), date: date(2026, 2, 1))
        try writeFile(kind == "ascmhl" ? "A001/ascmhl/0001_card.mhl" : "A001/card.mhl", text: "not XML", under: root)
        try writeRecord(kind, card: root, path: "lost.mov", text: "lost")

        let result = try await run(root)

        #expect(result.missingPaths == ["lost.mov"])
        #expect(!result.isIntact)
    }

    /// Plant: in `removeDisagreeing`, return an empty list at once.
    @Test(arguments: ["ascmhl", "classic"])
    func recordsThatDisagreeAreNamedAndTheOthersStillCount(kind: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        for card in ["A001", "B001", "C001"] { try writeFile(card + "/clip.mov", text: "clip", under: root) }
        try writeReport(root: root, target: root.appendingPathComponent("A001/clip.mov"), checksum: sha256("clip"), date: date(2026, 2, 1))
        try writeRecord(kind, card: root, path: "B001/clip.mov", text: "cl1p")
        try writeRecord(kind, card: root.appendingPathComponent("B001"), path: "clip.mov", text: "clip")
        try writeRecord(kind, card: root.appendingPathComponent("C001"), path: "clip.mov", text: "clip")

        let result = try await run(root)

        #expect(result.matchingPaths == ["A001/clip.mov", "C001/clip.mov"])
        #expect(result.changedPaths.isEmpty)
        #expect(result.unreadRecords.count == 2)
        #expect(!result.isIntact)
    }

    /// Plant: in `isSystemEntry`, leave out every `._` name, or allow every
    /// resource fork.
    @Test(arguments: ["ascmhl", "classic"])
    func onlyMacOSsOwnCompanionsAreLeftOutOfAnotherRecord(kind: String) async throws {
        let companions: [(data: Data, isMacOSsOwn: Bool)] = [
            (Data("changed".utf8), false),
            (FinderMetadataFixtures.appleDouble(), true),
            (FinderMetadataFixtures.appleDouble(forkData: []), true),
            (FinderMetadataFixtures.appleDouble(forkData: [0, 0, 0, 2, 7, 7]), false),
        ]
        for (data, isMacOSsOwn) in companions {
            let root = try makeRoot()
            defer { try? FileManager.default.removeItem(at: root) }
            let clip = try writeFile("A001/clip.mov", text: "first", under: root)
            try writeReport(root: root, target: clip, checksum: sha256("first"), date: date(2026, 2, 1))
            try writeFile("B001/clip.mov", text: "second", under: root)
            try data.write(to: root.appendingPathComponent("B001/._clip.mov"))
            try writeRecord(kind, card: root.appendingPathComponent("B001"), path: "._clip.mov", text: "as recorded")

            let result = try await run(root)

            #expect(result.changedPaths == (isMacOSsOwn ? [] : ["B001/._clip.mov"]))
        }
    }

    /// Well-formed, but in a version BitMatch does not know.
    @discardableResult
    private func writeUnsupportedRecord(_ kind: String, card: URL, paths: [String]) throws -> URL {
        let isASC = kind == "ascmhl"
        let tag = isASC ? "path" : "file"
        let entries = paths.map { "<hash><\(tag)>\($0)</\(tag)><new>1</new></hash>" }.joined()
        let text = isASC ? #"<hashlist xmlns="urn:ASC:MHL:v9.0" version="9.0"><hashes>"# + entries + "</hashes></hashlist>"
            : #"<hashlist version="9.0">"# + entries + "</hashlist>"
        return try writeFile(isASC ? "ascmhl/0001_card.mhl" : "card.mhl", text: text, under: card)
    }

    private func writeRecord(_ kind: String, card: URL, path: String, text: String) throws {
        guard kind == "classic" else { return try writeMHL(root: card, path: path, sha256: sha256(text)) }
        let md5 = Insecure.MD5.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
        try Data("""
            <?xml version="1.0" encoding="UTF-8"?>
            <hashlist version="1.1"><creatorinfo><name>Test</name><username>test</username>
            <hostname>host</hostname><tool>test data</tool><startdate>2026-10-20T00:00:00Z</startdate>
            <finishdate>2026-10-20T00:00:00Z</finishdate></creatorinfo>
            <hash><file>\(path)</file><size>\(text.utf8.count)</size><lastmodificationdate>2026-10-20T00:00:00Z</lastmodificationdate><md5>\(md5)</md5><hashdate>2026-10-20T00:00:00Z</hashdate></hash>
            </hashlist>
            """.utf8).write(to: card.appendingPathComponent("card.mhl"))
    }

    /// Plant: in `publications`, throw for an interrupted folder, or in
    /// `includeWarnings` leave out `interruptedHistories`, or in `check` drop
    /// `unfinished`, so the folder's own files are listed as new.
    @Test(arguments: ["ascmhl", "classic", "list", "alone"], [false, true])
    func anInterruptedHistoryBlocksOnlyItsOwnFolder(other: String, withStatus: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        try writeFile("A001/clip.mov", text: "first", under: root)
        let clip = try writeFile("B001/clip.mov", text: "second", under: root)
        try writeFile("A001/ascmhl/0001_BitMatch_FAT_2026-10-17_120000Z.mhl", text: "partial", under: root)
        if withStatus {
            try writeFile("A001/ascmhl/" + ASCMHLGenerator.publicationStatusName, text: "interrupted", under: root)
        }
        if other == "alone" {
            await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
                _ = try await makeChecker().discover(under: root)
            }
            return
        }
        let list = root.appendingPathComponent("crew.sha256")
        if other == "list" { try Data("\(sha256("second"))  B001/clip.mov\n".utf8).write(to: list) }
        else { try writeRecord(other, card: root.appendingPathComponent("B001"), path: "clip.mov", text: "second") }

        for text in ["second", "sec0nd"] {
            try Data(text.utf8).write(to: clip)
            let checker = makeChecker()
            let discovery = try await (other == "list" ? checker.discoverList(list, under: root)
                : checker.discover(under: root))
            let result = try await checker.check(discovery) { _ in }
            #expect(result.matchingPaths == (text == "second" ? ["B001/clip.mov"] : []))
            #expect(result.changedPaths == (text == "second" ? [] : ["B001/clip.mov"]))
            #expect(result.unreadRecordPaths == ["A001/ascmhl"])
            #expect(result.newPaths == ["A001/clip.mov"])
            #expect(!result.isIntact)
        }
    }

    private func expectOnlyTheReportCounts(_ root: URL, notUsed: [String]) async throws {
        let result = try await run(root)
        #expect(result.matchingPaths == ["clip.mov"])
        #expect(result.records.allSatisfy { $0.kind == .bitMatchReport })
        #expect(result.unreadRecordPaths == notUsed)
        #expect(!result.isIntact)
    }

    /// The advised retry without ASC MHL leaves the unfinished folder behind.
    /// Plant: in `discover(under:)`, call `includeWarnings` without
    /// `interrupted`, or pass it an empty list, or in `unfinishedThatMatter`
    /// judge by the files on the drive, or in `isOwnCutChain` return false, or
    /// ignore the size.
    @Test(arguments: ["same", "lost", "cut", "none", "chain", "lost chain", "longer chain"])
    func anInterruptedHistoryMattersUnlessTheReportListsItsFiles(record: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A001/DCIM/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: clip, checksum: sha256("first"), date: date(2026, 2, 1))
        let card = root.appendingPathComponent("A001")
        if record != "none" {
            try writeMHL(root: card, path: record.hasPrefix("lost") ? "DCIM/lost.mov" : "DCIM/clip.mov", sha256: sha256("first"))
            let written = card.appendingPathComponent("ascmhl/0001_test.mhl")
            if record == "cut" { try Data(Data(contentsOf: written).dropLast(20)).write(to: written) }
            let name = "0001_BitMatch_FAT_2026-10-17_120000Z.mhl"
            if record.hasSuffix("chain") {
                let end = "</ascmhldirectory>\n"
                let chain = ASCMHLGenerator.initialChain(name: name, manifest: try Data(contentsOf: written))
                try #require(chain.hasSuffix(end))
                // The longer one goes on to name a record that is gone.
                let more = record == "longer chain" ? #"<hashlist sequencenr="2"><path>0002_other.mhl</path>"# : ""
                try writeFile("A001/ascmhl/ascmhl_chain.xml", text: String(chain.dropLast(end.count)) + more, under: root)
            }
            try FileManager.default.moveItem(at: written, to: card.appendingPathComponent("ascmhl/" + name))
        }
        try writeFile("A001/ascmhl/" + ASCMHLGenerator.publicationStatusName, text: "interrupted", under: root)

        let result = try await run(root)

        #expect(result.matchingPaths == ["A001/DCIM/clip.mov"])
        #expect(result.newPaths.isEmpty)
        let addsNothing = record == "same" || record == "chain"
        #expect(result.unreadRecordPaths == (addsNothing ? [] : ["A001/ascmhl"]))
        #expect(result.isIntact == addsNothing)
    }

    /// The card was an earlier backup with an unfinished folder, and all of it
    /// was copied. Plant: in `unfinishedThatMatter`, drop `wasCopied`, or
    /// accept a folder when the report lists only some of its files.
    @Test(arguments: [false, true], [false, true])
    func anUnfinishedHistoryCopiedWithItsCardAddsNothing(withRecord: Bool, reportListsAll: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A001/clip.mov", text: "first", under: root)
        try writeReport(root: root, target: clip, checksum: sha256("first"), date: date(2026, 2, 1))
        let status = try writeFile("A001/ascmhl/" + ASCMHLGenerator.publicationStatusName, text: "interrupted", under: root)
        try writeFile("A001/ascmhl/.DS_Store", text: "Finder", under: root)
        if withRecord {
            let record = try writeFile("A001/ascmhl/0001_BitMatch_FAT_2026-10-17_120000Z.mhl", text: "partial", under: root)
            try writeReport(root: root, target: record, checksum: sha256("partial"), date: date(2026, 2, 1), suffix: "two")
        }
        if reportListsAll {
            try writeReport(root: root, target: status, checksum: sha256("interrupted"), date: date(2026, 2, 1), suffix: "three")
        }

        let result = try await run(root)

        #expect(result.unreadRecordPaths == (reportListsAll ? [] : ["A001/ascmhl"]))
        #expect(result.isIntact == reportListsAll)
    }

    @Test func markedIncompleteHistoryIsNamedBesideAReport() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let history = root.appendingPathComponent("ascmhl", isDirectory: true)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
        try Data("interrupted".utf8).write(to: history.appendingPathComponent(ASCMHLGenerator.publicationStatusName))
        try await expectOnlyTheReportCounts(root, notUsed: ["ascmhl"])
    }

    @Test func malformedFATCompletionNameCannotEscapeHistory() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let history = root.appendingPathComponent("ascmhl", isDirectory: true)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
        let manifest = Data("outside history".utf8)
        let chain = Data("chain".utf8)
        try chain.write(to: history.appendingPathComponent("ascmhl_chain.xml"))
        let prefixDirectory = history.appendingPathComponent("0001_BitMatch_FAT_2026", isDirectory: true)
        try FileManager.default.createDirectory(at: prefixDirectory, withIntermediateDirectories: false)
        try manifest.write(to: root.appendingPathComponent("outside.mhl"))
        let traversal = "0001_BitMatch_FAT_2026/../../outside.mhl"
        let trailingNewline = "0001_BitMatch_FAT_2026-10-17_120000Z.mhl\n"
        try manifest.write(to: history.appendingPathComponent(trailingNewline))
        let status = history.appendingPathComponent(ASCMHLGenerator.publicationStatusName)
        for invalidName in [traversal, trailingNewline] {
            let bytes = ASCMHLGenerator.publicationOpening
                + ASCMHLGenerator.publicationCompletion(name: invalidName, manifest: manifest, chain: chain)
            try bytes.write(to: status)
            #expect(try !ASCMHLGenerator.publicationIsComplete(at: status))
            try await expectOnlyTheReportCounts(root, notUsed: ["ascmhl", "outside.mhl"])
        }
    }

    @Test func markerAppearingAfterDiscoveryStopsTheSavedCheck() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writeFile("clip.mov", text: "original", under: root)
        try writeMHL(root: root, path: "clip.mov", sha256: sha256("original"))
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        try Data("interrupted".utf8).write(
            to: root.appendingPathComponent("ascmhl").appendingPathComponent(ASCMHLGenerator.publicationStatusName)
        )
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await checker.check(discovery) { _ in }
        }
    }

    @Test func caseChangedFATManifestWithoutStatusIsNamedBesideAReport() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "original", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("original"), date: date(2026, 2, 1))
        let history = root.appendingPathComponent("ascmhl", isDirectory: true)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: false)
        try Data("partial history".utf8).write(to: history.appendingPathComponent("0001_BITMATCH_FAT_2026-10-17.MHL"))
        try await expectOnlyTheReportCounts(root, notUsed: ["ascmhl"])
    }

    @Test func statusAppearingAfterCheckBeginsStopsIntactVerdict() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writeFile("clip.mov", text: "original", under: root)
        try writeMHL(root: root, path: "clip.mov", sha256: sha256("original"))
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        let status = root.appendingPathComponent("ascmhl").appendingPathComponent(ASCMHLGenerator.publicationStatusName)
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await checker.check(discovery) { progress in
                if progress.filesProcessed == 0 {
                    _ = FileManager.default.createFile(atPath: status.path, contents: Data("interrupted".utf8))
                }
            }
        }
        #expect(FileManager.default.fileExists(atPath: status.path))
    }

    @Test func oneChangedByteIsAMismatch() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "abc", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("abc"), date: date(2026, 2, 1))
        try Data("abd".utf8).write(to: file)

        let result = try await run(root)
        #expect(!result.isIntact)
        #expect(result.changedPaths == ["clip.mov"])
    }

    @Test func missingRecordedFileFailsTheCheck() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("missing.mov", text: "abc", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("abc"), date: date(2026, 2, 1))
        try FileManager.default.removeItem(at: file)

        let result = try await run(root)
        #expect(!result.isIntact)
        #expect(result.missingPaths == ["missing.mov"])
    }

    @Test func extraFileIsInformational() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("recorded.mov", text: "abc", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("abc"), date: date(2026, 2, 1))
        _ = try writeFile("added.mov", text: "later", under: root)

        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.newPaths == ["added.mov"])
    }

    @Test(arguments: [false, true])
    func newerSubsetCannotHideAnEarlierFailedClip(onlyFailure: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A.mov", text: "A", under: root)
        let old = try writeReport(root: root, target: clip, checksum: sha256("A"), date: date(2026, 1, 1), suffix: "old")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: old)) as? [String: Any])
        var rows = try #require(object["results"] as? [[String: Any]])
        if onlyFailure { rows.removeAll() }
        rows.append(["target": root.appendingPathComponent("B.mov").path, "status": ResultOutcome.failed.statusText])
        object["results"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: old)
        try writeReport(root: root, target: clip, checksum: sha256("A"), date: date(2026, 2, 1), suffix: "new")

        let result = try await run(root)
        #expect(result.matchingPaths == ["A.mov"])
        #expect(result.hasIncompleteReport)
        #expect(!result.isIntact)
    }

    @Test func relocatedReportCannotSilentlyFallThroughToANarrowerInventory() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Original")
        let moved = root.appendingPathComponent("Renamed")
        let clip = try writeFile("A.mov", text: "A", under: original)
        try writeReport(root: original, target: clip, checksum: sha256("A"), date: date(2026, 1, 1))
        try writeFile("B.mov", text: "B", under: original)
        try writeMHL(root: original, path: "B.mov", sha256: sha256("B"))
        try FileManager.default.moveItem(at: original, to: moved)
        try FileManager.default.removeItem(at: moved.appendingPathComponent("A.mov"))
        await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
            _ = try await makeChecker().discover(under: moved)
        }
    }

    @Test(arguments: [false, true])
    func supersedingFailureRequiresALaterCheckOfThatTarget(sameTime: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A.mov", text: "A", under: root)
        let old = try writeReport(root: root, target: clip, checksum: sha256("A"), date: date(2026, 1, 1), suffix: "failed")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: old)) as? [String: Any])
        object["results"] = [["target": clip.path, "status": ResultOutcome.failed.statusText]]
        try JSONSerialization.data(withJSONObject: object).write(to: old)
        try writeReport(root: root, target: clip, checksum: sha256("A"),
                        date: date(2026, 1, sameTime ? 1 : 2), suffix: "verified")

        let result = try await run(root)
        #expect(result.isIntact == !sameTime)
        #expect(result.hasIncompleteReport == sameTime)
    }

    @Test func failedOnlyReportStillWarnsBesideAnASCInventory() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let clip = try writeFile("A.mov", text: "A", under: root)
        let report = try writeReport(root: root, target: clip, checksum: sha256("A"), date: date(2026, 1, 1))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        object["results"] = [["status": ResultOutcome.failed.statusText]]
        try JSONSerialization.data(withJSONObject: object).write(to: report)
        try writeMHL(root: root, path: "A.mov", sha256: sha256("A"))
        let result = try await run(root)
        #expect(result.matchingPaths == ["A.mov"])
        #expect(result.hasIncompleteReport)
        #expect(!result.isIntact)
    }

    @Test(arguments: [true, false])
    func onlyDeclaredSecondaryBackupsCanBeOutsideCheck(declared: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let drive = root.appendingPathComponent("Drive")
        let clip = try writeFile("A.mov", text: "A", under: drive)
        let report = try writeReport(root: drive, target: clip, checksum: sha256("A"), date: date(2026, 1, 1))
        let other = root.appendingPathComponent("Drive 2")
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        var rows = try #require(object["results"] as? [[String: Any]])
        object["destinations"] = [["path": drive.path], ["path": other.path]]
        let secondary = declared ? other : root.appendingPathComponent("Drive 20")
        rows.append(["target": secondary.appendingPathComponent("A.mov").path,
                     "status": ResultOutcome.verified.statusText, "checksum": sha256("A")])
        object["results"] = rows
        try JSONSerialization.data(withJSONObject: object).write(to: report)
        if declared {
            let result = try await run(drive)
            #expect(result.matchingPaths == ["A.mov"])
            #expect(result.isIntact)
        } else {
            await #expect(throws: SavedChecksumCheck.CheckError.unreadableEvidence) {
                _ = try await makeChecker().discover(under: drive)
            }
        }
    }

    @Test(arguments: [false, true])
    func renamedBackupChecksItsOriginalReportAndManifest(missing: Bool) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = root.appendingPathComponent("Primary")
        let moved = root.appendingPathComponent("Primary 1")
        let file = try writeFile("DCIM/A.mov", text: "A", under: original)
        let report = try writeReport(root: original, target: file, checksum: sha256("other"), date: date(2026, 1, 1))
        var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
        object["destinations"] = [["path": original.path]]
        try JSONSerialization.data(withJSONObject: object).write(to: report)
        try "\(sha256("A"))  \(file.path)\n".write(to: report.deletingPathExtension().appendingPathExtension("sha-256.txt"),
                                                    atomically: true, encoding: .utf8)
        try writeFile("B.mov", text: "B", under: original)
        try writeMHL(root: original, path: "B.mov", sha256: sha256("B"))
        try FileManager.default.moveItem(at: original, to: moved)
        if missing { try FileManager.default.removeItem(at: moved.appendingPathComponent("DCIM/A.mov")) }
        // Even if another card takes the old name, Check must use the selected one.
        try writeFile("DCIM/A.mov", text: "A", under: original)
        let result = try await run(moved)
        #expect(Set(result.records.map(\.kind)) == [.bitMatchReport, .ascMHL])
        #expect(result.isIntact == !missing)
        #expect(result.missingPaths == (missing ? ["DCIM/A.mov"] : []))
        #expect(result.matchingPaths == (missing ? ["B.mov"] : ["B.mov", "DCIM/A.mov"]))
    }

    @Test(arguments: ["absent", "recovered", "wrongFolder", "badDigest"])
    func secondaryFailureNeedsItsOwnLaterVerification(retry: String) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let primary = root.appendingPathComponent("Primary")
        let other = root.appendingPathComponent("Secondary")
        let clip = try writeFile("clip.mov", text: "A", under: primary)
        for day in 1...2 {
            let report = try writeReport(root: primary, target: clip, checksum: sha256("A"),
                                         date: date(2026, 1, day), suffix: String(day))
            var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: report)) as? [String: Any])
            object["destinations"] = [["path": primary.path], ["path": other.path]]
            var rows = try #require(object["results"] as? [[String: Any]])
            if day == 1 || retry != "absent" {
                let path = day == 2 && retry == "wrongFolder" ? "B/clip.mov" : "A/clip.mov"
                rows.append(["target": other.appendingPathComponent(path).path,
                             "status": (day == 1 ? ResultOutcome.failed : .verified).statusText,
                             "checksum": retry == "badDigest" ? "" : sha256("A")])
            }
            object["results"] = rows
            try JSONSerialization.data(withJSONObject: object).write(to: report)
        }
        let result = try await run(primary)
        #expect(result.matchingPaths == ["clip.mov"])
        #expect(result.isIntact == (retry == "recovered"))
        #expect(result.hasIncompleteReport == (retry != "recovered"))
    }

    @Test func newestReportWinsForTheSamePath() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = try writeFile("clip.mov", text: "old", under: root)
        _ = try writeReport(root: root, target: file, checksum: sha256("old"), date: date(2026, 1, 1), suffix: "old")
        try Data("new".utf8).write(to: file)
        let newest = try writeReport(root: root, target: file, checksum: sha256("new"), date: date(2026, 2, 1), suffix: "new")

        let result = try await run(root)
        #expect(result.isIntact)
        #expect(result.records.map { $0.url.resolvingSymlinksInPath() } == [newest.resolvingSymlinksInPath()])
    }

    @Test func mhlOnlyRootUsesSHA256() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writeFile("clip.mov", text: "mhl", under: root)
        try writeMHL(root: root, path: "clip.mov", sha256: sha256("mhl"))

        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        let result = try await checker.check(discovery) { _ in }
        #expect(result.isIntact)
        #expect(result.records.first?.kind == .ascMHL)
    }

    /// Plant: use Dictionary(uniqueKeysWithValues:) for per-file record URLs.
    @Test(arguments: [SavedChecksumCheck.RecordKind.ascMHL, .bitMatchReport])
    func multiFileRecordIsDeduplicatedWithoutLosingFiles(kind: SavedChecksumCheck.RecordKind) async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try writeFile("first.mov", text: "first", under: root)
        let second = try writeFile("second.mov", text: "second", under: root)
        let record: URL
        if kind == .ascMHL {
            try writeMHL(root: root, path: "first.mov", sha256: sha256("first"))
            record = root.appendingPathComponent("ascmhl/0001_test.mhl")
            let xml = try String(contentsOf: record, encoding: .utf8)
                .replacingOccurrences(of: "</hashes>", with:
                    "<hash><path>second.mov</path><sha256>\(sha256("second"))</sha256></hash></hashes>")
            try xml.write(to: record, atomically: true, encoding: .utf8)
        } else {
            record = try writeReport(root: root, target: first, checksum: sha256("first"), date: date(2026, 2, 1))
            var object = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: record)) as? [String: Any])
            var rows = try #require(object["results"] as? [[String: Any]])
            rows.append(["target": second.path, "status": ResultOutcome.verified.statusText, "checksum": sha256("second")])
            object["results"] = rows
            try JSONSerialization.data(withJSONObject: object).write(to: record)
        }
        let originalRecord = try Data(contentsOf: record)
        let checker = makeChecker()
        let discovery = try await checker.discover(under: root)
        #expect(discovery.expectedFiles.count == 2)
        #expect(discovery.records.count == 1)
        #expect(discovery.records.first?.kind == kind)
        let matching = try await checker.check(discovery) { _ in }
        #expect(matching.isIntact)
        #expect(matching.matchingPaths == ["first.mov", "second.mov"])
        try Data("broken".utf8).write(to: second)
        let changed = try await checker.check(discovery) { _ in }
        #expect(!changed.isIntact)
        #expect(changed.matchingPaths == ["first.mov"])
        #expect(changed.changedPaths == ["second.mov"])
        #expect(try Data(contentsOf: record) == originalRecord)
    }

    @Test func rootWithoutRecordsReportsNotFound() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        _ = try writeFile("clip.mov", text: "unrecorded", under: root)

        await #expect(throws: SavedChecksumCheck.CheckError.notFound) {
            _ = try await makeChecker().discover(under: root)
        }
    }

    @Test func daysSinceCopyingUsesNaturalWording() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        #expect(SavedChecksumCheck.agePhrase(since: date(2026, 2, 1), now: date(2026, 2, 1), calendar: calendar) == "on the day it was copied")
        #expect(SavedChecksumCheck.agePhrase(since: date(2026, 2, 1), now: date(2026, 2, 2), calendar: calendar) == "1 day after copying")
        #expect(SavedChecksumCheck.agePhrase(since: date(2026, 2, 1), now: date(2026, 2, 3), calendar: calendar) == "2 days after copying")
    }

    private func run(_ root: URL) async throws -> SavedChecksumCheck.Result {
        let checker = makeChecker()
        return try await checker.check(try await checker.discover(under: root)) { _ in }
    }

    private func makeChecker() -> SavedChecksumCheck {
        SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
    }

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SavedChecksumCheck-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    @discardableResult
    private func writeFile(_ path: String, text: String, under root: URL) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    @discardableResult
    private func writeReport(
        root: URL,
        target: URL,
        checksum: String,
        date: Date,
        suffix: String = "one"
    ) throws -> URL {
        let directory = root.appendingPathComponent("Reports")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("BitMatch_Report_\(suffix).json")
        let formatter = ISO8601DateFormatter()
        let object: [String: Any] = [
            "timestamp": formatter.string(from: date),
            "mode": "copy-and-verify",
            "verification": ["algorithm": "SHA-256"],
            "results": [[
                "target": target.path,
                "status": ResultOutcome.verified.statusText,
                "checksum": checksum,
            ]],
        ]
        try JSONSerialization.data(withJSONObject: object).write(to: url)
        return url
    }

    private func writeMHL(root: URL, path: String, sha256: String) throws {
        let directory = root.appendingPathComponent("ascmhl")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <hashlist xmlns="urn:ASC:MHL:v2.0" version="2.0">
          <creatorinfo><creationdate>2026-01-01T00:00:00Z</creationdate></creatorinfo>
          <hashes><hash><path>\(path)</path><sha256>\(sha256)</sha256></hash></hashes>
        </hashlist>
        """
        try xml.write(to: directory.appendingPathComponent("0001_test.mhl"), atomically: true, encoding: .utf8)
    }

    private func sha256(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone(secondsFromGMT: 0)
        components.year = year
        components.month = month
        components.day = day
        return components.date!
    }
}
