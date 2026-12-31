import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
/// Copying a CODEX HDE volume. Off in the app until it has been tried with a
/// real CODEX drive. The clips here announce no size and are produced while
/// they are read, with other bytes on every read, which is the hardest case.
@Suite(.serialized) struct HDECopyTests {
    /// Stands in for CODEX: one encoding per open, counted.
    private final class Encoder: Sendable {
        let opens = Mutex<[String: Int]>([:])
        let encoded = Mutex<[String: Data]>([:])
        let length: Int
        let failsAt: Int64?
        let repeats: Bool
        init(length: Int = 5_000_001, failsAt: Int64? = nil, repeats: Bool = false) {
            self.length = length; self.failsAt = failsAt; self.repeats = repeats
        }

        private static func pattern(_ length: Int, _ seed: UInt8) -> Data {
            let block = Data((0..<65_521).map { UInt8(truncatingIfNeeded: $0 / 7) ^ seed })
            var data = Data(capacity: length + block.count)
            while data.count < length { data.append(block) }
            return data.prefix(length)
        }

        func read(_ url: URL, _ offset: Int64, _ count: Int) throws -> Data {
            let name = url.lastPathComponent
            if offset == 0 {
                let open = opens.withLock { $0[name, default: 0] += 1; return $0[name]! }
                let seed = UInt8(truncatingIfNeeded: repeats ? 1 : open)
                encoded.withLock { $0[name] = Self.pattern(length, seed) }
            }
            if let failsAt, offset >= failsAt { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            let data = encoded.withLock { $0[name]! }
            // Short reads are ordinary.
            return data.dropFirst(Int(offset)).prefix(min(count, 1_000_003))
        }
    }

    private func volume(_ body: @escaping @Sendable (_ card: URL, _ backups: [URL]) async throws -> Void) async throws {
        try await FileOperationsTestLock.shared.run {
            let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("hde-copy-\(UUID())")
            defer { try? FileManager.default.removeItem(at: root) }
            let card = root.appendingPathComponent("A001_hde"), backups = ["one", "two"].map { root.appendingPathComponent($0) }
            for folder in backups + [card.appendingPathComponent("A001")] {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            let clip = card.appendingPathComponent("A001/A001C001.mxf")
            try Data().write(to: clip)
            try mark(clip, "15000000", "9000000")
            try Data(#"{"status": "built"}"#.utf8).write(to: card.appendingPathComponent(".codexvfs"))
            try Data("report".utf8).write(to: card.appendingPathComponent("A001/report.txt"))
            try await body(card, backups)
        }
    }

    private func mark(_ clip: URL, _ decoded: String?, _ estimate: String?) throws {
        for (name, value) in [("codex.decodedSize", decoded), ("codex.estimatedHDESize", estimate)] {
            removexattr(clip.path, name, 0)
            if let value { #expect(setxattr(clip.path, name, value, value.utf8.count, 0, 0) == 0) }
        }
    }

    private func run(_ card: URL, _ backups: [URL], _ encoder: Encoder, mode: VerificationMode = .standard, pipelined: Bool = true,
                     volumeRoot: URL? = nil, buffering: OffloadBuffering = .ordinary,
                     hooks: DestinationWriter.FanOutHooks = .init()) async throws -> FileOperation {
        var hooks = hooks
        hooks.readStream = { try encoder.read($0, $1, $2) }
        var settings = CameraLabelSettings()
        settings.copiesHDE = .init(volumeRoot: volumeRoot ?? card)
        settings.offloadBuffering = buffering
        return try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                                          pipelinedVerification: pipelined, fanOutHooks: hooks).performFileOperation(
            sourceURL: card, destinationURLs: backups, verificationMode: mode,
            settings: settings, progressCallback: { _ in }, onFileResult: nil)
    }

    private func clips(_ operation: FileOperation) -> [FileOperationResult] {
        operation.results.filter { $0.sourceURL.lastPathComponent == "A001C001.mxf" }
    }

    @Test(arguments: [true, false])
    func oneReadGoesToEveryBackupAndIsWhatTheyAreCheckedAgainst(pipelined: Bool) async throws {
        try await volume { card, backups in
            let encoder = Encoder()
            let operation = try await run(card, backups, encoder, pipelined: pipelined)
            #expect(operation.results.count == 6)
            #expect(operation.results.allSatisfy { $0.success }, "\(operation.results.compactMap { $0.error?.localizedDescription })")
            #expect(encoder.opens.withLock { $0 } == ["A001C001.mxf": 1])
            let expected = try #require(encoder.encoded.withLock { $0["A001C001.mxf"] })
            let sha = SHA256.hash(data: expected).map { String(format: "%02x", $0) }.joined()
            for row in clips(operation) {
                #expect(try Data(contentsOf: row.destinationURL) == expected)
                #expect(row.fileSize == Int64(expected.count))
                #expect(row.verificationResult?.fileSize == Int64(expected.count))
                #expect(row.verificationResult?.sourceChecksum == sha)
            }
            // The copy is sound. It is still not proof of the original card.
            #expect(operation.liveEvidence == nil)
            #expect(operation.sourceMediaConcern?.contains("Keep the original card") == true)
        }
    }

    /// The faster ways of feeding several backups plan from a file's size,
    /// which a stream does not have. The rest of the card still uses them.
    /// Plant: hand the streams to `relayFiles`, or skip their check.
    @Test(arguments: [OffloadBuffering.independent, .cascade])
    func aStreamIsReadOnceUnderEachWayOfFeedingBackups(buffering: OffloadBuffering) async throws {
        try await volume { card, backups in
            let encoder = Encoder()
            let operation = try await run(card, backups, encoder, buffering: buffering)
            #expect(operation.results.count == 6)
            #expect(operation.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true },
                    "\(operation.results.compactMap { $0.error?.localizedDescription })")
            #expect(encoder.opens.withLock { $0 } == ["A001C001.mxf": 1])
            let expected = try #require(encoder.encoded.withLock { $0["A001C001.mxf"] })
            for row in clips(operation) { #expect(try Data(contentsOf: row.destinationURL) == expected) }
        }
    }

    #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
    /// Plant: let the trial buffers hold back a stream's only block.
    @Test(arguments: ["window", "ahead"])
    func trialBuffersLeaveAShortStreamAlone(_ kind: String) async throws {
        try await volume { card, backups in
            let encoder = Encoder(length: 900_001)
            var hooks = DestinationWriter.FanOutHooks()
            if kind == "window" { hooks.experimentalWindow = { _ in } } else { hooks.readAheadLab = true }
            let operation = try await run(card, backups, encoder, hooks: hooks)
            let expected = try #require(encoder.encoded.withLock { $0["A001C001.mxf"] })
            #expect(clips(operation).count == 2)
            for row in clips(operation) {
                #expect(row.success)
                #expect(try Data(contentsOf: row.destinationURL) == expected)
            }
        }
    }
    #endif

    @Test func theRecordOnEachBackupGivesTheRealSizes() async throws {
        try await volume { card, backups in
            let operation = try await run(card, backups, Encoder())
            let plan = TransferCompletion.ascmhlPlan(results: operation.results, sourceFiles: operation.sourceManifest,
                                                     destinations: backups, source: card, settings: operation.settings)
            let issues = try TransferCompletion.writeASCMHL(plan.jobs, planIssues: plan.issues, startTime: Date(),
                                                            source: card, toolVersion: "test")
            #expect(plan.jobs.count == 2)
            #expect(issues.isEmpty, "\(issues)")
            let root = try #require(clips(operation).first).destinationURL.deletingLastPathComponent().deletingLastPathComponent()
            let checker = SavedChecksumCheck(fileAccess: LocalFileAccess(), checksum: ChecksumEngine.shared)
            #expect(try await checker.check(try await checker.discover(under: root)) { _ in }.isIntact)
        }
    }

    @Test func aDamagedBackupFailsWithoutEncodingAgain() async throws {
        try await volume { card, backups in
            let encoder = Encoder()
            let hit = Mutex(false)
            var hooks = DestinationWriter.FanOutHooks()
            hooks.afterPublish = { index, root in
                let url = root.appendingPathComponent("A001/A001C001.mxf")
                guard index == 1, FileManager.default.fileExists(atPath: url.path),
                      !hit.withLock({ let was = $0; $0 = true; return was }) else { return }
                let file = try FileHandle(forWritingTo: url)
                try file.seek(toOffset: 4_500_000); try file.write(contentsOf: Data([1, 2, 3])); try file.close()
            }
            let operation = try await run(card, backups, encoder, hooks: hooks)
            #expect(hit.withLock { $0 })
            #expect(clips(operation).map(\.success).filter { $0 }.count == 1, "the other backup is unaffected")
            #expect(clips(operation).first { !$0.success }?.failedOutputMarking == "marked")
            #expect(operation.sourceMediaConcern?.contains("match") == false, "one of them does not")
            #expect(encoder.opens.withLock { $0 } == ["A001C001.mxf": 1])
        }
    }

    @Test(arguments: [0, 4_500_000]) func aClipThatGivesNothingOrStopsIsNotCopied(failure: Int) async throws {
        try await volume { card, backups in
            let encoder = failure == 0 ? Encoder(length: 0) : Encoder(failsAt: Int64(failure))
            let operation = try await run(card, backups, encoder)
            #expect(clips(operation).count == 2)
            #expect(clips(operation).allSatisfy { !$0.success })
            #expect(clips(operation).allSatisfy { ResultFailureReason.isCardFault($0.error!) })
            for backup in backups {
                let names = FileManager.default.enumerator(at: backup, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.lastPathComponent } ?? []
                #expect(!names.contains("A001C001.mxf"), "\(names)")
            }
        }
    }

    /// Copying again reads the clip once. The backup is accepted only if it
    /// holds exactly what CODEX gives now, and is never replaced.
    @Test(arguments: [true, false]) func anEarlierCopyIsCheckedAgainstTheNewRead(repeats: Bool) async throws {
        try await volume { card, backups in
            let encoder = Encoder(repeats: repeats)
            let first = try await run(card, [backups[0]], encoder)
            let url = try #require(clips(first).first).destinationURL, before = try Data(contentsOf: url)
            let again = try await run(card, backups, encoder)
            let rows = clips(again)
            #expect(rows.first { $0.destinationURL == url }?.success == repeats)
            #expect(rows.first { $0.destinationURL != url }?.success == true)
            #expect(try Data(contentsOf: url) == before)
            #expect(encoder.opens.withLock { $0 } == ["A001C001.mxf": 2])
        }
    }

    @Test(arguments: [VerificationMode.quick, .thorough, .paranoid])
    func onlyStandardCanCheckIt(mode: VerificationMode) async throws {
        try await volume { card, backups in
            let encoder = Encoder()
            let error = await #expect(throws: HDEVolumeError.self) { _ = try await run(card, backups, encoder, mode: mode) }
            #expect(error?.localizedDescription.contains("Standard") == true)
            #expect(!HDEVolume.concern.contains("copied"), "History keeps this even when nothing was")
            #expect(encoder.opens.withLock { $0.isEmpty })
        }
    }

    @Test func aVolumeThatIsNotReadyIsRefused() async throws {
        try await volume { card, backups in
            let encoder = Encoder(), status = card.appendingPathComponent(".codexvfs")
            let clip = card.appendingPathComponent("A001/A001C001.mxf")
            for text in [nil, "", "not built", #"{"status": "building", "previous": "built"}"#, #"{"previous": {"status": "built"}}"#,
                         "<v><status>building</status><old>built</old></v>",
                         "<v><status>built</status><status>building</status></v>", "<v><status>built</status>",
                         "<v><!--<status>built</status>--><status state=\"current\">building</status></v>",
                         "<v><status>built<old>building</old></status></v>",
                         "<status>built<![CDATA[building]]></status>", "<status><status>built</status></status>",
                         "<status>built<old/></status>"] as [String?] {
                try? FileManager.default.removeItem(at: status)
                if let text { try Data(text.utf8).write(to: status) }
                let error = await #expect(throws: HDEVolumeError.self, "\(text ?? "no file")") { _ = try await run(card, backups, encoder) }
                #expect(error?.localizedDescription.contains("ready") == true)
            }
            try Data("<v><status>built</status></v>".utf8).write(to: status)
            // No usable size means no way to tell whether the backups have room.
            for (decoded, estimate) in [(nil, "9"), ("0", "0"), ("junk", "9"), ("-4", "9"), ("+4", "9"), ("9\0junk", "9"), ("99999999999999999999", "9")] as [(String?, String?)] {
                try mark(clip, decoded, estimate)
                await #expect(throws: HDEVolumeError.self) { _ = try await run(card, backups, encoder) }
            }
            try mark(clip, "15000000", nil)
            #expect(try await run(card, backups, encoder).results.allSatisfy { $0.success })
        }
    }

    /// The status is the volume's, wherever in it the source folder is.
    @Test func aFolderInsideTheVolumeNeedsTheVolumeToBeReady() async throws {
        try await volume { card, backups in
            let folder = card.appendingPathComponent("A001")
            #expect(try await run(folder, [backups[0]], Encoder(), volumeRoot: card).results.allSatisfy { $0.success })
            try Data(#"{"status": "building"}"#.utf8).write(to: card.appendingPathComponent(".codexvfs"))
            await #expect(throws: HDEVolumeError.self) { _ = try await run(folder, [backups[1]], Encoder(), volumeRoot: card) }
        }
    }

    /// Any file can be made while it is read, not only the two clip kinds.
    /// Copied as an empty file it would look complete.
    @Test func everyMarkedFileIsReadAsAStream() async throws {
        try await volume { card, backups in
            let sound = card.appendingPathComponent("A001/A001C001.wav")
            try Data().write(to: sound)
            try mark(sound, "15000000", nil)
            let encoder = Encoder()
            let operation = try await run(card, backups, encoder)
            #expect(operation.results.allSatisfy { $0.success })
            #expect(operation.results.filter { $0.sourceURL.lastPathComponent == "A001C001.wav" }.map(\.fileSize) == [5_000_001, 5_000_001])
            #expect(encoder.opens.withLock { $0 } == ["A001C001.mxf": 1, "A001C001.wav": 1])
            try FileManager.default.removeItem(at: card.appendingPathComponent("A001/A001C001.mxf"))
            #expect(throws: HDEVolumeError.self) { _ = try CardSource.enumerateSource(base: card) }
        }
    }

    @Test func aStopLeavesNoClipBehind() async throws {
        try await volume { card, backups in
            var hooks = DestinationWriter.FanOutHooks()
            hooks.beforeWrite = { _, root, index in
                if index == 1, root.path.contains("one") || root.path.contains("two") { throw CancellationError() }
            }
            await #expect(throws: CancellationError.self) { _ = try await run(card, backups, Encoder(), hooks: hooks) }
            for backup in backups {
                let names = FileManager.default.enumerator(at: backup, includingPropertiesForKeys: nil)?.compactMap { ($0 as? URL)?.lastPathComponent } ?? []
                #expect(!names.contains("A001C001.mxf"), "\(names)")
            }
        }
    }

    /// History says it from the start, and does not call the clip empty.
    @Test func historyKeepsTheCardBeforeAnythingIsCopied() async throws {
        try await volume { card, backups in
            let journal = TransferJournal(fileURL: card.deletingLastPathComponent().appendingPathComponent("journal.json"))
            let id = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                         cameraSettings: .init(), reportSettings: ReportPrefs())
            let operationID = UUID()
            try journal.markRunning(id: id, operationID: operationID)
            let review = try #require(journal.reviewingSource(.init(), id: id, operationID: operationID).reviewSource)
            let source = try CardSource.enumerateSource(base: card, copiesHDE: .init(volumeRoot: card))
            #expect(try review(source) == HDEVolume.concern)
            #expect(journal.records.first?.sourceMediaConcern == HDEVolume.concern)
        }
    }

    @Test func roomIsMeasuredByTheUnencodedSize() async throws {
        try await volume { card, backups in
            try mark(card.appendingPathComponent("A001/A001C001.mxf"), String(Int64.max / 4), "9")
            let encoder = Encoder()
            await #expect(throws: (any Error).self) { _ = try await run(card, backups, encoder) }
            #expect(encoder.opens.withLock { $0.isEmpty })
        }
    }
}
#endif
