import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

/// A card that no longer agrees with its own ASC MHL record. The error alone
/// is not enough: only `cardConcern` follows the card through later retries.
@Suite(.serialized) struct ASCMHLCardConcernTests {
    private func verified(_ paths: [String], in root: URL) throws -> [ASCMHLGenerator.VerifiedFile] {
        try paths.map { path -> ASCMHLGenerator.VerifiedFile in
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            return ASCMHLGenerator.VerifiedFile(relativePath: path, size: Int64(data.count),
                         expectedSHA256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
        }
    }

    private func files(in root: URL) throws -> [ASCMHLGenerator.VerifiedFile] {
        try verified(CardSource.enumerateTree(base: root)
            .filter { !$0.url.hasDirectoryPath && !$0.url.lastPathComponent.hasPrefix("._") }.map(\.relativePath), in: root)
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
        // A folder under the clip's name is not the clip.
        let replaced = try concern { root in
            let clip = root.appendingPathComponent("A002.mov")
            try FileManager.default.removeItem(at: clip)
            try FileManager.default.createDirectory(at: clip, withIntermediateDirectories: false)
        }
        #expect(replaced?.contains("A002.mov") == true, "\(replaced ?? "nil")")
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

    // MARK: - Files the copy leaves out

    /// The smallest companion file macOS would write beside a clip.
    private var appleDouble: Data {
        var bytes = [UInt8](repeating: 0, count: 42)
        func put(_ value: UInt32, _ offset: Int) {
            for index in 0..<4 { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - 8 * index)) }
        }
        put(0x00051607, 0); put(0x00020000, 4); bytes[25] = 1
        put(2, 26); put(38, 30); put(4, 34)
        return Data(bytes)
    }

    /// A card whose record lists two clips and `extra`, copied with the default
    /// settings and then recorded on the backup, the way a run does it. `setup`
    /// is what was said about the record before the copy.
    private func copy(recording extra: [String: Data] = [:], change: (URL) throws -> Void,
                      afterCopy: (URL) throws -> Void = { _ in }) async throws -> (concern: String?, issues: [String], setup: String) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mhl-left-out-\(UUID())")
        let card = root.appendingPathComponent("card"), backup = root.appendingPathComponent("backup")
        defer { try? FileManager.default.removeItem(at: root) }
        for folder in [card, backup] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let recorded = extra.merging(["A001.mov": Data("first".utf8), "A002.mov": Data("second".utf8)]) { first, _ in first }
        for (path, data) in recorded {
            let file = card.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        _ = try ASCMHLGenerator.generateInitialHistory(
            destinationURL: card, files: try verified(Array(recorded.keys), in: card), startTime: Date(), toolVersion: "first")
        try change(card)
        let setup = String(describing: try ASCMHLGenerator.problemContinuingRecord(
            on: card, paths: CardSource.enumerateSource(base: card).files.map(\.relativePath)))
        var settings = CameraLabelSettings()
        settings.excludedAppleDoublePaths = try AppleDoubleSelection.review(source: card)
        let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
            .performFileOperation(sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
                                  settings: settings, estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
        try afterCopy(card)
        let plan = TransferCompletion.ascmhlPlan(
            results: operation.results, sourceFiles: operation.sourceManifest, destinations: [backup], source: card,
            settings: operation.settings, skippedFinderMetadataPaths: operation.skippedFinderMetadataPaths)
        #expect(plan.jobs.count == 1, "\(plan.issues)")
        var concern: String?
        let issues = try TransferCompletion.writeASCMHL(
            plan.jobs, planIssues: plan.issues, startTime: operation.startTime, source: card, toolVersion: "second",
            cardConcern: { concern = concern ?? $0 })
        return (concern, issues, setup)
    }

    /// BitMatch leaves some files out of every copy, by its settings or by its
    /// own rules. The card still has them, so nothing may say it lost one.
    /// Plant: call every recorded file the copy lacks missing from the card.
    @Test(arguments: ["._ file", "macOS folder", "link", "link on a card taken out since"])
    func aFileTheCopyLeavesOutIsNotMissingFromTheCard(kind: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let extra: [String: Data] = kind == "._ file" ? ["._A001.mov": appleDouble]
                : kind == "macOS folder" ? [".fseventsd/log": Data("log".utf8)] : [:]
            let run = try await copy(recording: extra, change: { card in
                guard kind.hasPrefix("link") else { return }
                let clip = card.appendingPathComponent("A002.mov")
                try FileManager.default.removeItem(at: clip)
                try FileManager.default.createSymbolicLink(at: clip, withDestinationURL: card.appendingPathComponent("A001.mov"))
            }, afterCopy: { card in
                guard kind == "link on a card taken out since" else { return }
                try FileManager.default.removeItem(at: card)
                try FileManager.default.createDirectory(at: card, withIntermediateDirectories: false)
            })
            #expect(run.concern == nil)
            #expect(!(run.issues + [run.setup]).contains { $0.contains("no longer has") }, "\(run.issues) \(run.setup)")
            if kind == "macOS folder" {
                #expect(run.issues.isEmpty, "\(run.issues)")
                #expect(run.setup == "nil")
            } else {
                #expect(run.issues.contains { $0.contains("not in this copy") }, "\(run.issues)")
            }
        }
    }

    /// The settings leave "._" files out by default, and then no entry can be
    /// added. Setup has to be able to say so before the copy.
    /// Plant: see nothing in the way while the card still has every file.
    @Test func setupIsToldAboutRecordedFilesTheSettingsMayLeaveOut() async throws {
        try await FileOperationsTestLock.shared.run {
            let run = try await copy(recording: ["._A001.mov": appleDouble], change: { _ in })
            #expect(run.setup.contains("It lists ._ files"), "\(run.setup)")
        }
    }

    /// Finder, Windows and other systems write and remove these on their own.
    /// One that is gone is not lost footage, so it may not hold the card.
    @Test func aFinderFileThatIsGoneDoesNotHoldTheCard() async throws {
        try await FileOperationsTestLock.shared.run {
            let own = ["._A001.mov": appleDouble, "Clips/.DS_Store": Data("view".utf8), "Clips/Thumbs.db": Data("pictures".utf8)]
            let run = try await copy(recording: own, change: { card in
                for path in own.keys { try FileManager.default.removeItem(at: card.appendingPathComponent(path)) }
            })
            #expect(run.concern == nil)
            #expect(run.issues.contains { $0.contains("not in this copy") }, "\(run.issues)")
        }
    }

    /// The card can have lost a clip as well, and that clip has to be named.
    @Test func aLostClipIsNamedBesideFilesTheCopyLeavesOut() async throws {
        try await FileOperationsTestLock.shared.run {
            let run = try await copy(recording: ["._A001.mov": appleDouble, ".fseventsd/log": Data("log".utf8)], change: { card in
                try FileManager.default.removeItem(at: card.appendingPathComponent("A002.mov"))
            })
            #expect(run.concern?.contains("lists A002.mov, which the card no longer has") == true, "\(run.concern ?? "nil")")
            #expect(run.concern?.contains("Keep the card.") == true)
            #expect(run.setup.contains("A002.mov"), "\(run.setup)")
        }
    }

    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    // MARK: - Runs with ASC MHL off

    private typealias Entry = (path: String, element: String, value: String, size: Int?)
    private static let clip = Data("first".utf8)
    private static let good: Entry = ("A001.mov", "md5", Insecure.MD5.hash(data: clip).map { String(format: "%02x", $0) }.joined(), nil)

    private func entry(_ path: String, _ digit: String) -> Entry { (path, "md5", String(repeating: digit, count: 32), nil) }

    /// What a run with ASC MHL off saves about a card that has A001.mov and
    /// brings this record, before anything is copied.
    private func savedConcern(_ record: [[Entry]], in folder: String? = nil,
                              change: (URL) throws -> Void = { _ in }) throws -> String? {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("mhl-off-\(UUID())")
        let card = root.appendingPathComponent("card"), backup = root.appendingPathComponent("backup")
        defer { try? FileManager.default.removeItem(at: root) }
        for location in [card, backup] { try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true) }
        try Self.clip.write(to: card.appendingPathComponent("A001.mov"))
        try ASCMHLExtensionTests().write(record, to: folder.map { card.appendingPathComponent($0) } ?? card)
        try change(card)
        let journal = TransferJournal(fileURL: root.appendingPathComponent("history.json"))
        let id = try journal.enqueue(sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
                                     cameraSettings: .init(), reportSettings: ReportPrefs(), generateASCMHL: false)
        let operation = UUID()
        try journal.markRunning(id: id, operationID: operation)
        let review = try #require(journal.reviewingSource(.init(), id: id, operationID: operation).reviewSource)
        let concern = try review(CardSource.enumerateSource(base: card))
        #expect(journal.records.first?.sourceMediaConcern == concern)
        return concern
    }

    /// An empty clip, and later a clip that differs from the card's record.
    /// Plant: in `recordCardConcern`, keep only the first, or always add.
    @Test func aSecondConcernIsSavedBesideTheFirst() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("two-concerns-\(UUID())")
        let card = root.appendingPathComponent("card"), backup = root.appendingPathComponent("backup")
        defer { try? FileManager.default.removeItem(at: root) }
        for location in [card, backup] { try FileManager.default.createDirectory(at: location, withIntermediateDirectories: true) }
        let file = root.appendingPathComponent("history.json")
        let journal = TransferJournal(fileURL: file)
        let id = try journal.enqueue(sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
                                     cameraSettings: .init(), reportSettings: ReportPrefs(), generateASCMHL: false)
        let operation = UUID()
        try journal.markRunning(id: id, operationID: operation)
        let first = "1 empty recording on the source.", second = "A001.mov does not match."
        for concern in [first, second, first, second] {
            try journal.recordCardConcern(concern, id: id, operationID: operation)
        }
        #expect(journal.records.first?.sourceMediaConcern == first + " " + second)
        #expect(journal.records.first?.summary == first + " " + second)
    }

    /// The switch decides whether BitMatch writes a record, not whether it
    /// looks at the card's. Plant: read the record only in the ASC MHL step.
    @Test(arguments: ["lost clip", "lost clip, and no entry can be added", "lost clip, and a folder has its name", "two different entries"])
    func everyRunKeepsWhatTheRecordShowsAboutTheCard(kind: String) throws {
        let contradicts = kind == "two different entries"
        let concern = try savedConcern(contradicts ? [[Self.good], [entry("A001.mov", "0")]] : [[Self.good, entry("lost.mov", "0")]]) { card in
            if kind.contains("a folder") {
                try FileManager.default.createDirectory(at: card.appendingPathComponent("lost.mov"), withIntermediateDirectories: false)
            }
            guard kind.contains("no entry") else { return }
            // Good XML, but not the closing tag BitMatch adds in front of.
            let chain = card.appendingPathComponent("ascmhl/ascmhl_chain.xml")
            try String(contentsOf: chain, encoding: .utf8)
                .replacingOccurrences(of: "</ascmhldirectory>", with: "</ascmhldirectory >")
                .write(to: chain, atomically: false, encoding: .utf8)
        }
        #expect(concern?.contains(contradicts ? "A001.mov" : "lost.mov") == true, "\(concern ?? "nil")")
        #expect(concern?.contains("Keep the card.") == true)
    }

    /// With ASC MHL off, cards with these records were always fine. One that
    /// cannot be read, or that is only wrong about files a system makes for
    /// itself, must not start holding them. Every record here also lists a
    /// file the card does not have.
    @Test(arguments: ["damaged", "unsupported", "inside a folder", "two records", "macOS folder", "Finder files",
                      "files of other systems", "backslash"])
    func aRecordThatProvesNothingHoldsNoCard(kind: String) throws {
        let lost = [[Self.good, entry("lost.mov", "0")]]
        let concern: String?
        switch kind {
        case "damaged":
            concern = try savedConcern(lost) { card in
                let manifest = card.appendingPathComponent("ascmhl/0001_test.mhl")
                try (Data(contentsOf: manifest) + Data("\n".utf8)).write(to: manifest)
            }
        case "unsupported":
            concern = try savedConcern([[Self.good, ("lost.mov", "crc32", "00000000", nil)]])
        case "inside a folder":
            concern = try savedConcern(lost, in: "Clips")
        case "two records":
            concern = try savedConcern(lost) { card in
                try ASCMHLExtensionTests().write(lost, to: card.appendingPathComponent("Clips"))
            }
        case "macOS folder":
            concern = try savedConcern([[Self.good, entry(".fseventsd/log", "0")], [entry(".fseventsd/log", "1")]])
        case "Finder files":
            let names = ["._A001.mov", "Clips/.DS_Store"]
            concern = try savedConcern([[Self.good] + names.map { entry($0, "0") }, names.map { entry($0, "1") }])
        case "files of other systems":
            let names = ["System Volume Information/IndexerVolumeGuid", "$RECYCLE.BIN/S-1/A002.mov", ".Trash-1000/files/A002.mov",
                         "Clips/Thumbs.db", "desktop.ini"]
            concern = try savedConcern([[Self.good] + names.map { entry($0, "0") }, names.map { entry($0, "1") }])
        default:
            concern = try savedConcern([[Self.good, entry("Clips\\A002.mov", "0")]])
        }
        #expect(concern == nil)
    }

    /// The review reads the card's record, so a card that stops answering
    /// blocks it. Stop has to end the run without waiting for that read.
    /// Plant: review the card on the thread that waits for Stop.
    @Test func stopDoesNotWaitForACardThatHangsDuringTheReview() async throws {
        try await FileOperationsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                .appendingPathComponent("mhl-hang-\(UUID())")
            let card = root.appendingPathComponent("card"), backup = root.appendingPathComponent("backup")
            for folder in [card, backup] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
            defer { try? FileManager.default.removeItem(at: root) }
            try Self.clip.write(to: card.appendingPathComponent("A001.mov"))
            let reading = Mutex(false), ended = Mutex(false)
            let answer = DispatchSemaphore(value: 0)
            defer { answer.signal() }
            var settings = CameraLabelSettings()
            settings.reviewSource = { _ in
                reading.withLock { $0 = true }
                answer.wait()
                return nil
            }
            let run = Task { [settings] in
                defer { ended.withLock { $0 = true } }
                _ = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .performFileOperation(sourceURL: card, destinationURLs: [backup], verificationMode: .standard,
                                          settings: settings, estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
            }
            #expect(await waitUntil(timeout: .seconds(10)) { reading.withLock { $0 } })
            run.cancel()
            #expect(await waitUntil(timeout: .seconds(3)) { ended.withLock { $0 } }, "the run still waits for the card")
            answer.signal()
            let result = await run.result
            #expect(throws: CancellationError.self) { try result.get() }
        }
    }
    #endif
}
