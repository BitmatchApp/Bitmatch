import Foundation
import Combine
import CryptoKit
import Darwin
import XCTest
import PDFKit
@testable import BitMatch
import BitMatchEngine

@MainActor
final class CopyVerifyExecutorIntegrityTests: XCTestCase {
    func testQuickCompletionPublishesOneFinalCopiedNotVerifiedState() async throws {
        let copied = FileOperationResult(
            sourceURL: URL(fileURLWithPath: "/source/clip.mov"),
            destinationURL: URL(fileURLWithPath: "/destination/source/clip.mov"),
            success: true,
            error: nil,
            fileSize: 10,
            verificationResult: nil,
            processingTime: 0
        )
        let harness = ExecutorHarness(
            returnedResults: [copied],
            emittedResults: [],
            verificationMode: .quick
        )

        _ = try await harness.execute()

        XCTAssertEqual(harness.publishedTerminalStates.count, 1)
        guard let terminalState = harness.publishedTerminalStates.first,
              case .completed(let info) = terminalState else {
            return XCTFail("Expected one completed state")
        }
        XCTAssertFalse(info.success)
        XCTAssertTrue(info.copiedNotVerified)
    }

    func testMissingSecondBackupResultDowngradesExecutorCompletion() async throws {
        let harness = ExecutorHarness(
            returnedResults: [verifiedResult()],
            emittedResults: [],
            destinationURLs: [
                URL(fileURLWithPath: "/destination"),
                URL(fileURLWithPath: "/backups/Shuttle B"),
            ]
        )

        _ = try await harness.execute()

        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertEqual(harness.terminalInfo?.copiedNotVerified, false)
        XCTAssertTrue(harness.terminalInfo?.message.contains("Shuttle B: 1 file has no result") == true)
    }

    func testReturnedOperationFailureControlsCompletionWithoutPresentationCallback() async throws {
        let failure = FileOperationResult(
            sourceURL: URL(fileURLWithPath: "/source/clip.mov"),
            destinationURL: URL(fileURLWithPath: "/destination/source/clip.mov"),
            success: false,
            error: NSError(domain: "test", code: 1),
            fileSize: 10,
            verificationResult: nil,
            processingTime: 0
        )
        let harness = ExecutorHarness(returnedResults: [failure], emittedResults: [])

        _ = try await harness.execute()

        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertFalse(harness.completedRows[0].isSuccessStatus)
        XCTAssertEqual(harness.terminalInfo?.success, false)
    }

    func testLifecycleFailureDowngradesCompletionAndStillPublishesAuthoritativeRows() async throws {
        let success = FileOperationResult(
            sourceURL: URL(fileURLWithPath: "/source/clip.mov"),
            destinationURL: URL(fileURLWithPath: "/destination/source/clip.mov"),
            success: true,
            error: nil,
            fileSize: 10,
            verificationResult: VerificationResult(
                sourceChecksum: "checksum",
                destinationChecksum: "checksum",
                matches: true,
                checksumType: .sha256,
                processingTime: 0,
                fileSize: 10
            ),
            processingTime: 0
        )
        let harness = ExecutorHarness(
            returnedResults: [success],
            emittedResults: [],
            lifecycleCompletion: { _ in throw ExecutorFixtureError.persistence }
        )

        _ = try await harness.execute()

        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertTrue(harness.completedRows[0].isSuccessStatus)
        XCTAssertEqual(harness.terminalInfo?.success, false)
    }

    func testUnsafePersistedPhotographerVerdictDowngradesCompletionWithoutDiscardingRows() async throws {
        let success = FileOperationResult(
            sourceURL: URL(fileURLWithPath: "/source/clip.mov"),
            destinationURL: URL(fileURLWithPath: "/destination/source/clip.mov"),
            success: true,
            error: nil,
            fileSize: 10,
            verificationResult: VerificationResult(
                sourceChecksum: "checksum",
                destinationChecksum: "checksum",
                matches: true,
                checksumType: .sha256,
                processingTime: 0,
                fileSize: 10
            ),
            processingTime: 0
        )
        let harness = ExecutorHarness(
            returnedResults: [success],
            emittedResults: [],
            lifecycleCompletion: { _ in
                PhotographerFinalizationResult(context: nil, locallySafe: false)
            }
        )

        _ = try await harness.execute()

        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertTrue(harness.completedRows[0].isSuccessStatus)
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertTrue(harness.terminalInfo?.message.contains("the card is not yet verified on all the project's destinations") == true)
    }
    func testEmptyAuthoritativeResultsCannotCompleteSuccessfully() async throws {
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [])
        _ = try await harness.execute()
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertEqual(harness.terminalInfo?.message, "No files were copied")
    }

    func testFailedRequestedReportDowngradesCompletionButKeepsVerifiedRows() async throws {
        let fixture = try reportFixture(blockReportsFolder: true)
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], makeReport: true)
        _ = try await harness.execute()
        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertTrue(harness.completedRows[0].isSuccessStatus)
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertTrue(harness.terminalInfo?.message.contains("All files copied and verified") == true)
        XCTAssertTrue(harness.terminalInfo?.message.contains("the report could not be saved") == true)
    }

    func testSuccessfulRequestedReportKeepsSuccessfulCompletion() async throws {
        let fixture = try reportFixture(blockReportsFolder: false)
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], makeReport: true)
        _ = try await harness.execute()
        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertTrue(harness.completedRows[0].isSuccessStatus)
        XCTAssertEqual(harness.terminalInfo?.success, true)
        XCTAssertTrue(harness.terminalInfo?.message.contains("report export failed") == false)
        let saved = try FileManager.default.contentsOfDirectory(
            at: fixture.destination.appendingPathComponent("Reports"), includingPropertiesForKeys: nil)
        XCTAssertTrue(saved.contains { $0.pathExtension == "csv" })
        XCTAssertTrue(saved.contains { $0.pathExtension == "json" })
    }

    func testInitialReportRejectsChangedDestinationIdentity() async throws {
        let fixture = try reportFixture(blockReportsFolder: false)
        var encoded = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(LocalTransferResource(url: fixture.destination))) as? [String: Any])
        encoded["volumeID"] = "replaced-volume"
        let destination = try JSONDecoder().decode(LocalTransferResource.self, from: JSONSerialization.data(withJSONObject: encoded))
        var record = LocalTransferRecord(id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: fixture.source),
            destinations: [destination], verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        record.runDestinationURLs = [fixture.destination]
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], makeReport: true, initialPublicationRecord: record)
        _ = try await harness.execute()
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Reports").path))
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertTrue(harness.terminalInfo?.message.localizedCaseInsensitiveContains("report") == true)
    }

    func testVerifiedDestinationPublishesASCMHLBeforeSuccessfulCompletion() async throws {
        let fixture = try ascFixture()
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], generateASCMHL: true)
        _ = try await harness.execute()
        XCTAssertEqual(harness.terminalInfo?.success, true)
        XCTAssertTrue(harness.terminalInfo?.message.contains("ASC MHL handoff records saved") == true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.history.appendingPathComponent("ascmhl_chain.xml").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.source.appendingPathComponent("ascmhl").path))
        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertTrue(harness.completedRows[0].isSuccessStatus)
    }

    /// The whole run on a card that brought its own record: success, a live
    /// check that still holds, and a later Check of the report that agrees.
    func testCardsOwnRecordIsContinuedAndStaysCheckable() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("executor-card-record-\(UUID())")
        let source = root.appendingPathComponent("Card"), backup = root.appendingPathComponent("Backup")
        for folder in [source, backup] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        let clip = Data("clip".utf8)
        try clip.write(to: source.appendingPathComponent("A001.mov"))
        _ = try ASCMHLGenerator.generateInitialHistory(destinationURL: source, files: [.init(
            relativePath: "A001.mov", size: Int64(clip.count),
            expectedSHA256: SHA256.hash(data: clip).map { String(format: "%02x", $0) }.joined())], startTime: Date(), toolVersion: "first")
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source, destinationURLs: [backup],
            generateASCMHL: true, makeReport: true,
            realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
            estimatedFiles: 3, estimatedBytes: 4096)
        let executed = try await harness.execute()
        XCTAssertEqual(harness.terminalInfo?.success, true, harness.terminalInfo?.message ?? "")
        let copy = SafetyValidator.resolvedDestinationRoot(source: source, destination: backup, settings: CameraLabelSettings())
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: copy.appendingPathComponent("ascmhl").path).filter { $0.hasSuffix(".mhl") }.count, 2)
        let live = try XCTUnwrap(executed?.liveEvidence)
        XCTAssertTrue(try live.unchanged(source: LocalTransferResource(url: source), destinations: [LocalTransferResource(url: backup)], checkCancellation: {}))

        let checker = SavedChecksumCheck(fileAccess: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)
        let result = try await checker.check(try await checker.discover(under: backup)) { _ in }
        XCTAssertTrue(result.isIntact, "changed: \(result.changedPaths) missing: \(result.missingPaths)")

        let chain = copy.appendingPathComponent("ascmhl/ascmhl_chain.xml")
        let card = try Data(contentsOf: source.appendingPathComponent("ascmhl/ascmhl_chain.xml"))
        let digest = SHA256.hash(data: card).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(try ASCMHLExtension.original(at: chain, relativePath: "ascmhl/ascmhl_chain.xml", size: Int64(card.count), sha256: digest), card)
    }

    /// Stop arrives after the run was handed over and before the engine took
    /// it, so the engine has nothing to cancel yet.
    /// Plant: in `CopyVerifyExecutor.cancel`, drop `pipelineTask?.cancel()`.
    func testStopJustBeforeTheEngineTakesTheRunCopiesNothing() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("executor-early-stop-\(UUID())")
        let source = root.appendingPathComponent("Card"), backup = root.appendingPathComponent("Backup")
        for folder in [source, backup] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        try Data("clip".utf8).write(to: source.appendingPathComponent("A001.mov"))
        let operations = HeldBeforeEngineOperations()
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source, destinationURLs: [backup],
                                      realFileOperations: operations, estimatedFiles: 1, estimatedBytes: 4)
        let run = Task { () async throws -> Void in _ = try await harness.execute() }
        let entered = await waitUntil(timeout: .seconds(10)) { operations.entered.isSet }
        XCTAssertTrue(entered)

        harness.cancel()
        _ = operations.released.setOnce()

        do {
            try await run.value
            XCTFail("A stopped run must not finish")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        let copy = SafetyValidator.resolvedDestinationRoot(source: source, destination: backup, settings: CameraLabelSettings())
        XCTAssertFalse(fm.fileExists(atPath: copy.appendingPathComponent("A001.mov").path))
        XCTAssertNil(harness.terminalInfo)
    }

    func testRealDestinationProgressSurvivesMHLAndReportHandoffs() async throws {
        for includeMHL in [false, true] {
            try await assertRealDestinationHandoff(includeMHL: includeMHL, failSecondDestination: false)
        }
    }

    func testFailedDestinationKeepsItsMeasuredProgressThroughHandoff() async throws {
        try await assertRealDestinationHandoff(includeMHL: true, failSecondDestination: true)
    }

    private func assertRealDestinationHandoff(includeMHL: Bool, failSecondDestination: Bool) async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("executor-handoff-progress-\(UUID())")
        let source = root.appendingPathComponent("Card")
        let destinations = [root.appendingPathComponent("Backup A"), root.appendingPathComponent("Backup B")]
        for folder in [source] + destinations { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        defer { try? fm.removeItem(at: root) }
        let payloads = ["tiny.bin": Data("small payload".utf8),
                        "large.bin": Data(repeating: 0xA7, count: 4 * 1_024 * 1_024 + 17)]
        for (name, data) in payloads { try data.write(to: source.appendingPathComponent(name)) }
        let rejected = destinations[1]
        let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared,
            pipelinedVerification: true, destinationSetupHook: { url in
                if failSecondDestination && url == rejected { throw NSError(domain: "SyntheticDestination", code: 5) }
            })
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source,
            destinationURLs: destinations, generateASCMHL: includeMHL, makeReport: true,
            realFileOperations: pipeline, estimatedFiles: payloads.count,
            estimatedBytes: payloads.values.reduce(Int64(0)) { $0 + Int64($1.count) })
        let executed = try await harness.execute()
        let operation = try XCTUnwrap(executed)
        let firstHandoff = try XCTUnwrap(harness.observedProgress.firstIndex { $0.currentStage == .generating })
        let lastMedia = try XCTUnwrap(harness.observedProgress[..<firstHandoff].last)
        let mediaFractions = try XCTUnwrap(lastMedia.perDestinationProgress)
        XCTAssertEqual(mediaFractions.count, destinations.count)
        XCTAssertGreaterThan(mediaFractions[0], 0)
        if failSecondDestination { XCTAssertLessThan(mediaFractions[1], mediaFractions[0]) }
        let handoff = Array(harness.observedProgress[firstHandoff...])
        XCTAssertEqual(handoff.contains { $0.isASCMHL == true }, includeMHL)
        XCTAssertTrue(handoff.contains { $0.currentStage == .generating && $0.isASCMHL != true }, "Report phase must execute")
        XCTAssertTrue(handoff.allSatisfy { $0.perDestinationTotals == lastMedia.perDestinationTotals }, "Handoff dropped selected-file counts")
        XCTAssertTrue(handoff.allSatisfy { $0.perDestinationCompleted == lastMedia.perDestinationCompleted }, "Handoff dropped processed-file counts")
        XCTAssertTrue(handoff.allSatisfy { $0.perDestinationProgress == mediaFractions }, "Handoff reset or fabricated destination work")
        let mediaRows = TransferProgressPresentation.rows(destinations: destinations, progress: lastMedia, phase: .finishing)
        for progress in handoff {
            let view = TransferProgressPresentation.make(state: .verifying, isRunning: true, progress: progress,
                sourceName: "Card", destinations: destinations, speed: nil, timeRemaining: nil,
                elapsed: nil, issueCount: failSecondDestination ? payloads.count : 0, device: .mac(isLaptop: false))
            XCTAssertEqual(view.destinations.map(\.fraction), mediaRows.map(\.fraction))
            XCTAssertEqual(view.destinations.map(\.countText), mediaRows.map(\.countText))
            XCTAssertFalse(view.destinations.contains { $0.state == .waiting })
            XCTAssertTrue(view.destinations.allSatisfy { $0.stateLabel != "Verified" })
        }
        XCTAssertTrue(harness.observedProgress.allSatisfy { $0.overallProgress < 1 })
        XCTAssertTrue(zip(harness.observedProgress, harness.observedProgress.dropFirst()).allSatisfy { pair in
            pair.0.overallProgress <= pair.1.overallProgress
        })
        XCTAssertEqual(operation.results.count, payloads.count * destinations.count)
        XCTAssertEqual(harness.terminalInfo?.success, !failSecondDestination)
        XCTAssertEqual(harness.publishedTerminalStates.count, 1)
        for (name, data) in payloads {
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent(name)), data)
            for (index, destination) in destinations.enumerated() where !failSecondDestination || index == 0 {
                let copied = SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: CameraLabelSettings())
                XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent(name)), data)
            }
        }
        for (index, destination) in destinations.enumerated() {
            let copied = SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: CameraLabelSettings())
            XCTAssertEqual(fm.fileExists(atPath: copied.appendingPathComponent("ascmhl/ascmhl_chain.xml").path),
                includeMHL && (!failSecondDestination || index == 0))
        }
        let reports = try fm.contentsOfDirectory(at: destinations[0].appendingPathComponent("Reports"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        for ext in ["pdf", "csv", "json"] { XCTAssertTrue(reports.contains { $0.pathExtension == ext }) }
    }

    func testHandoffFailurePreservesSuccessfulFileRowsWithoutMarkingProjectSafe() async throws {
        let fixture = try ascFixture()
        // The record's place is taken; the copy itself is fine.
        try Data("in the way".utf8).write(to: fixture.history)
        var finalizations = 0
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [], lifecycleCompletion: { _ in
            finalizations += 1
            return PhotographerFinalizationResult(context: nil, locallySafe: true)
        }, sourceURL: fixture.source, destinationURLs: [fixture.destination], generateASCMHL: true)
        _ = try await harness.execute()
        XCTAssertEqual(finalizations, 0)
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertTrue(harness.terminalInfo?.message.contains("ASC MHL") == true)
        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertTrue(harness.completedRows[0].isSuccessStatus)
        XCTAssertEqual(try Data(contentsOf: fixture.history), Data("in the way".utf8))
    }

    /// Plant: drop the `failChangedCopies` call in `handleSuccess`.
    func testACopyThatChangedBeforeTheHandoffFailsItsRowAndTheReport() async throws {
        let fixture = try ascFixture()
        try Data("corrupted".utf8).write(to: fixture.result.destinationURL)
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], generateASCMHL: true, makeReport: true)
        let operation = try await harness.execute()
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertEqual(harness.completedRows.first?.isSuccessStatus, false)
        XCTAssertEqual(harness.completedRows.first?.failureReason, "destinationChangedAfterCheck")
        XCTAssertEqual(harness.completedRows.first?.recordedChecksumBeforeFailure,
                       fixture.result.verificationResult?.sourceChecksum)
        XCTAssertEqual(operation?.results.first?.success, false)
        let reports = try FileManager.default.contentsOfDirectory(
            at: fixture.destination.appendingPathComponent("Reports"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let json = try XCTUnwrap(reports.first { $0.pathExtension == "json" })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        XCTAssertEqual((object["statistics"] as? [String: Any])?["matches"] as? Int, 0)
    }

    /// Once Stop is pressed, the coordinator refuses the second set of
    /// authoritative results. The failed row must have been handed over before.
    /// Plant: drop `onResult` from the `failed` loop in `handleSuccess`.
    func testAStopAfterTheHandoffStillRecordsTheChangedCopy() async throws {
        let fixture = try ascFixture()
        try Data("corrupted".utf8).write(to: fixture.result.destinationURL)
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], generateASCMHL: true)
        var calls = 0
        harness.onAuthoritativeResults = {
            calls += 1
            if calls == 2 { throw CancellationError() }
        }
        do {
            _ = try await harness.execute()
            XCTFail("A stopped transfer must throw")
        } catch is CancellationError { }
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(harness.receivedRows.last?.isSuccessStatus, false)
        XCTAssertEqual(harness.receivedRows.last?.failureReason, "destinationChangedAfterCheck")
    }

    func testFailedCopyDoesNotPublishShortenedASCInventory() async throws {
        let fixture = try ascFixture()
        let failure = FileOperationResult(sourceURL: fixture.source.appendingPathComponent("missing.mov"),
            destinationURL: fixture.result.destinationURL.deletingLastPathComponent().appendingPathComponent("missing.mov"),
            success: false, error: ExecutorFixtureError.persistence, fileSize: 10, verificationResult: nil, processingTime: 0)
        let harness = ExecutorHarness(returnedResults: [fixture.result, failure], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], generateASCMHL: true)
        _ = try await harness.execute()
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertEqual(harness.completedRows.count, 2)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.history.path))
    }

    func testQuickModeKeepsFailureAndUnverifiedWarningWithoutASC() async throws {
        let fixture = try ascFixture()
        let failure = FileOperationResult(sourceURL: fixture.result.sourceURL, destinationURL: fixture.result.destinationURL,
            success: false, error: ExecutorFixtureError.persistence, fileSize: 10, verificationResult: nil, processingTime: 0)
        let harness = ExecutorHarness(returnedResults: [failure], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], verificationMode: .quick, generateASCMHL: true)
        _ = try await harness.execute()
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertTrue(harness.terminalInfo?.message.contains("1 file failed") == true)
        XCTAssertTrue(harness.terminalInfo?.message.lowercased().contains("quick mode only compares file sizes") == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.history.path))
    }

    func testAutomaticChecksumManifestRetainsVerifiedEvidenceAndDistinctPaths() throws {
        let fixture = TestFixture()
        let output = fixture.directory.appendingPathComponent("checksums.txt")
        let rows = [
            ResultRow(path: "/source/a/clip.mov", status: "✅ Match", size: 10, checksum: "first",
                      destination: "Backup", destinationPath: "/backup/a/clip.mov"),
            ResultRow(path: "/source/b/clip.mov", status: "✅ Match", size: 10, checksum: "second",
                      destination: "Backup", destinationPath: "/backup/b/clip.mov")
        ]
        // No source or destination files are needed: export must preserve the
        // recorded verification, not silently recalculate or omit missing media.
        try EvidenceWriter.writeRecordedChecksumManifest(results: rows, algorithm: .sha256, to: output)
        let text = try String(contentsOf: output, encoding: .utf8)
        XCTAssertTrue(text.contains("first  /backup/a/clip.mov"))
        XCTAssertTrue(text.contains("second  /backup/b/clip.mov"))
        XCTAssertThrowsError(try EvidenceWriter.writeRecordedChecksumManifest(
            results: rows, algorithm: .sha256, to: fixture.directory.appendingPathComponent("missing/report.txt")))
    }

    func testMissingChecksumCannotProduceSuccessfulManifest() throws {
        let fixture = TestFixture()
        let output = fixture.directory.appendingPathComponent("checksums.txt")
        let row = ResultRow(path: "/source/clip.mov", status: "✅ Match", size: 10, checksum: nil, destination: "Backup")
        XCTAssertThrowsError(try EvidenceWriter.writeRecordedChecksumManifest(results: [row], algorithm: .sha256, to: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testCancellationAfterVerificationDoesNotPublishCompletionOrReports() async throws {
        let fixture = try reportFixture(blockReportsFolder: false)
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], makeReport: true)
        harness.onAuthoritativeResults = { harness.cancel() }
        do {
            _ = try await harness.execute()
            XCTFail("Cancelled finalization must throw")
        } catch is CancellationError { }
        XCTAssertNil(harness.terminalInfo)
        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Reports").path))
    }

    func testMissingSavedPlanStopsAutomaticReportBeforeItCanClaimCompletion() async throws {
        let fixture = try reportFixture(blockReportsFolder: false)
        var projectFinalizations = 0
        let harness = ExecutorHarness(returnedResults: [fixture.result], emittedResults: [],
            lifecycleCompletion: { _ in
                projectFinalizations += 1
                return PhotographerFinalizationResult(context: nil, locallySafe: true)
            },
            sourceURL: fixture.source, destinationURLs: [fixture.destination],
            generateASCMHL: true, makeReport: true)
        harness.onAuthoritativeResults = { throw TransferPlanPersistenceError.missingSavedPlan }

        do {
            _ = try await harness.execute()
            XCTFail("A missing saved plan must interrupt report publication")
        } catch is TransferPlanPersistenceError { }

        XCTAssertEqual(harness.completedRows.count, 1)
        XCTAssertNil(harness.terminalInfo)
        XCTAssertEqual(harness.lastState, .failed)
        XCTAssertEqual(projectFinalizations, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("ascmhl").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.destination.appendingPathComponent("Reports").path))
    }

    func testUnexpectedCancellationErrorIsNotAnIntentionalCancellation() async throws {
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [], thrownError: CancellationError())
        do { _ = try await harness.execute(); XCTFail("Must propagate interruption") }
        catch is CancellationError { }
        XCTAssertEqual(harness.lastState, .failed)
        XCTAssertNil(harness.terminalInfo)
    }

    func testAuthoritativeIdentityFailureCannotBecomeSuccessfulHandoff() async throws {
        let harness = ExecutorHarness(returnedResults: [verifiedResult()], emittedResults: [])
        harness.onAuthoritativeResults = { throw TransferInterruption.runSuperseded }
        do { _ = try await harness.execute(); XCTFail("Must propagate identity failure") }
        catch let error as TransferInterruption { XCTAssertEqual(error, .runSuperseded) }
        XCTAssertEqual(harness.lastState, .failed)
        XCTAssertNil(harness.terminalInfo)
    }

    func testParentTaskCancellationIsAnInterruption() async throws {
        let harness = ExecutorHarness(returnedResults: [verifiedResult()], emittedResults: [])
        harness.onAuthoritativeResults = { withUnsafeCurrentTask { $0?.cancel() } }
        let work = Task { try await harness.execute() }
        do { _ = try await work.value; XCTFail("Parent cancellation must propagate") }
        catch is CancellationError { }
        XCTAssertEqual(harness.lastState, .failed)
        XCTAssertNil(harness.terminalInfo)
        XCTAssertFalse(Task.isCancelled, "Only the operation task was cancelled")
    }

    func testExplicitCancelRemainsCancelled() async throws {
        let harness = ExecutorHarness(returnedResults: [verifiedResult()], emittedResults: [])
        harness.onAuthoritativeResults = { harness.cancel() }
        do { _ = try await harness.execute(); XCTFail("Must propagate cancel") }
        catch is CancellationError { }
        XCTAssertEqual(harness.lastState, .cancelled)
    }

    func testImmediateFinalCallbackReachesAuthoritativeResultsWithoutWaitingForUITask() async throws {
        let final = OperationProgress(overallProgress: 1, currentFile: nil,
            filesProcessed: 1, totalFiles: 1, currentStage: .completed, speed: nil,
            elapsedTime: nil, averageSpeed: nil, peakSpeed: nil, bytesProcessed: 10,
            totalBytes: 10, workBytesProcessed: 30, totalWorkBytes: 30)
        let harness = ExecutorHarness(returnedResults: [verifiedResult()], emittedResults: [], terminalProgress: final)
        harness.onAuthoritativeResults = {
            XCTAssertEqual(harness.observedProgress.last?.totalWorkBytes, 30)
            XCTAssertEqual(harness.observedProgress.last?.overallProgress, 0.99)
        }
        _ = try await harness.execute()
        XCTAssertEqual(harness.terminalInfo?.success, true)
    }

    func testMHLReadProgressIsNotFinishedBeforePublication() {
        let update = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 50, totalBytes: 100,
                                                         filesProcessed: 0, totalFiles: 1, published: false))
        XCTAssertEqual(update.overallProgress, 0.5)
        XCTAssertEqual(update.bytesProcessed, 50)
        XCTAssertEqual(update.currentStage, .generating)
        let publishing = CopyVerifyExecutor.mhlProgress(.init(bytesProcessed: 100, totalBytes: 100,
                                                             filesProcessed: 1, totalFiles: 1, published: false))
        XCTAssertLessThan(publishing.overallProgress, 1)
    }

    // MARK: - Mac keep-awake

    // Plant: delete `defer { keepAwake.release() }` in CopyVerifyExecutor.execute.
    func testKeepAwakeIsHeldDuringOperationAndReleasedOnCompletion() async throws {
        let preventer = RecordingSleepPreventer()
        let harness = ExecutorHarness(returnedResults: [verifiedResult()], emittedResults: [], sleepPreventer: preventer)
        harness.onAuthoritativeResults = { XCTAssertEqual(preventer.activeCount, 1, "Held while results are finalized") }

        _ = try await harness.execute()

        XCTAssertEqual(harness.terminalInfo?.success, true)
        XCTAssertEqual(preventer.beginCount, 1)
        XCTAssertEqual(preventer.endCount, 1)
        XCTAssertEqual(preventer.activeCount, 0)
    }

    // Plant: delete `defer { keepAwake.release() }` in CopyVerifyExecutor.execute.
    func testKeepAwakeIsReleasedWhenOperationCompletesWithIssues() async throws {
        let preventer = RecordingSleepPreventer()
        let failure = FileOperationResult(
            sourceURL: URL(fileURLWithPath: "/source/clip.mov"),
            destinationURL: URL(fileURLWithPath: "/destination/source/clip.mov"),
            success: false, error: NSError(domain: "test", code: 1), fileSize: 10,
            verificationResult: nil, processingTime: 0
        )
        let harness = ExecutorHarness(returnedResults: [failure], emittedResults: [], sleepPreventer: preventer)

        _ = try await harness.execute()

        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertEqual(preventer.beginCount, 1)
        XCTAssertEqual(preventer.activeCount, 0)
    }

    // A presenter must never block the executor from returning its failure.
    func testExecutorReleasesKeepAwakeAndLeavesAlertToJournalOwner() async throws {
        let preventer = RecordingSleepPreventer()
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [],
            thrownError: ExecutorFixtureError.persistence, sleepPreventer: preventer)
        var activeWhenAlerted: Int?
        harness.onPresentError = { activeWhenAlerted = preventer.activeCount }

        do {
            _ = try await harness.execute()
            XCTFail("A failed operation must throw")
        } catch ExecutorFixtureError.persistence { }

        XCTAssertNil(activeWhenAlerted, "Only the coordinator knows when failure evidence is saved")
        XCTAssertEqual(preventer.beginCount, 1)
        XCTAssertEqual(preventer.activeCount, 0)
    }

    // Plant: in TransferKeepAwake.release(), delete `self.activity = nil`
    // (the catch-block release and the defer then both end the activity).
    func testKeepAwakeIsEndedExactlyOnceOnFailure() async throws {
        let preventer = RecordingSleepPreventer()
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [],
            thrownError: ExecutorFixtureError.persistence, sleepPreventer: preventer)

        _ = try? await harness.execute()

        XCTAssertEqual(preventer.beginCount, 1)
        XCTAssertEqual(preventer.endCount, 1)
    }

    // Plant: delete `defer { keepAwake.release() }` in CopyVerifyExecutor.execute
    // and `keepAwake.release()` in its catch block.
    func testKeepAwakeIsReleasedOnCancellation() async throws {
        let preventer = RecordingSleepPreventer()
        let harness = ExecutorHarness(returnedResults: [verifiedResult()], emittedResults: [], sleepPreventer: preventer)
        harness.onAuthoritativeResults = { harness.cancel() }

        do {
            _ = try await harness.execute()
            XCTFail("Cancelled operation must throw")
        } catch is CancellationError { }

        XCTAssertEqual(preventer.beginCount, 1)
        XCTAssertEqual(preventer.endCount, 1)
        XCTAssertEqual(preventer.activeCount, 0)
    }

    private func verifiedResult() -> FileOperationResult {
        FileOperationResult(
            sourceURL: URL(fileURLWithPath: "/source/clip.mov"),
            destinationURL: URL(fileURLWithPath: "/destination/source/clip.mov"),
            success: true, error: nil, fileSize: 10,
            verificationResult: VerificationResult(sourceChecksum: "checksum", destinationChecksum: "checksum",
                matches: true, checksumType: .sha256, processingTime: 0, fileSize: 10),
            processingTime: 0
        )
    }

    private func reportFixture(blockReportsFolder: Bool) throws -> (source: URL, destination: URL, result: FileOperationResult) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("executor-report-\(UUID())")
        addTeardownBlock { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("card")
        let destination = root.appendingPathComponent("backup")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        let bytes = Data("verified bytes for report outcome".utf8)
        try bytes.write(to: source.appendingPathComponent("clip.mov"))
        if blockReportsFolder {
            // A file where the Reports folder belongs makes the requested export fail.
            try bytes.write(to: destination.appendingPathComponent("Reports"))
        }
        let result = FileOperationResult(sourceURL: source.appendingPathComponent("clip.mov"),
            destinationURL: destination.appendingPathComponent("card/clip.mov"),
            success: true, error: nil, fileSize: Int64(bytes.count),
            verificationResult: VerificationResult(sourceChecksum: "report", destinationChecksum: "report",
                matches: true, checksumType: .sha256, processingTime: 0, fileSize: Int64(bytes.count)),
            processingTime: 0)
        return (source, destination, result)
    }

    /// Full executor cross-product on four real, disposable filesystem drivers.
    /// Run with Scripts/test-full-transfer-matrix.sh; no physical media is touched.
    func testFullSyntheticFilesystemMatrix() async throws {
        guard let path = ProcessInfo.processInfo.environment["BITMATCH_MATRIX_ROOT"] else {
            throw XCTSkip("Run Scripts/test-full-transfer-matrix.sh")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: path)
        guard fm.fileExists(atPath: root.appendingPathComponent(".bitmatch-matrix-owned").path) else {
            return XCTFail("Disposable matrix ownership marker missing")
        }
        try validateMatrixMounts(root)
        let names = ["apfs", "hfs", "exfat", "apfsx", "fat"]
        let mounts = names.map { root.appendingPathComponent("destination-" + $0) }
        let sourceMounts = names.map { root.appendingPathComponent("source-" + $0) }
        for (index, mount) in mounts.enumerated() {
            var info = statfs()
            XCTAssertEqual(statfs(mount.path, &info), 0)
            let type = withUnsafePointer(to: &info.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
            }
            XCTAssertEqual(type, index == 1 ? "hfs" : index == 2 ? "exfat" : index == 4 ? "msdos" : "apfs")
        }
        var sources: [URL] = []
        var inventories: [[String: String]] = []
        var sourceBytes: [Int64] = []
        for mount in sourceMounts {
            let source = mount.appendingPathComponent("Matrix Card")
            try fm.createDirectory(at: source.appendingPathComponent("DCIM/Nested Folder"), withIntermediateDirectories: true)
            try fm.createDirectory(at: source.appendingPathComponent("Empty Sidecars"), withIntermediateDirectories: true)
            let special = ["empty.bin", "one byte.bin", "DCIM/clip 001.bin", "DCIM/Nested Folder/日本語 café.bin", ".camera-metadata", "DCIM/Large.bin"]
            let sizes = [0, 1, 4096, 131072, 37, 1048576]
            for (index, name) in special.enumerated() {
                try Data(repeating: UInt8(index + 17), count: sizes[index]).write(to: source.appendingPathComponent(name))
            }
            for index in 0..<20 {
                try Data(repeating: UInt8(index), count: index * 17).write(to: source.appendingPathComponent("DCIM/tiny-\(index).bin"))
            }
            sources.append(source)
            inventories.append(try matrixHashes(source))
            sourceBytes.append(try CardSource.enumerateRegularFiles(base: source).reduce(0) { $0 + $1.size })
        }
        let selectedKey = ProcessInfo.processInfo.environment["BITMATCH_MATRIX_KEY"]
        var completed = 0
        var quickMetadataRefusals = 0
        for si in mounts.indices {
            for di in mounts.indices {
                for mode in VerificationMode.allCases {
                    for count in [1, 2] {
                        for options in 0..<4 {
                            let key = "\(names[si])-\(names[di])-\(mode.rawValue)-\(count)-\(options)"
                            if let selectedKey, selectedKey != key { continue }
                            let mhl = options & 1 != 0
                            let reports = options & 2 != 0
                            let destinationIndices = count == 1 ? [di] : [di, (di + 1) % mounts.count]
                            let destinations = destinationIndices.map { mounts[$0].appendingPathComponent("run-\(key)") }
                            for destination in destinations { try fm.createDirectory(at: destination, withIntermediateDirectories: true) }
                            do {
                                let inventory = inventories[si]
                                let harness = ExecutorHarness(returnedResults: [], emittedResults: [],
                                    sourceURL: sources[si], destinationURLs: destinations, verificationMode: mode,
                                    generateASCMHL: mhl, makeReport: reports,
                                    realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared,
                                        fanOutHooks: ProcessInfo.processInfo.environment["BITMATCH_MATRIX_TRACE"] == "1" ? .init(
                                            temporaryFileDidDisableCache: { index, fd in
                                                var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
                                                if fcntl(fd, F_GETPATH, &buffer) == 0 {
                                                    let path = String(cString: buffer)
                                                    let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
                                                    let names = (try? FileManager.default.contentsOfDirectory(atPath: parent.path)) ?? []
                                                    print("MATRIX_TEMP_OPEN dest=\(index) temp=\(path) names=\(names.sorted())")
                                                }
                                            }, afterPublish: { index, root in
                                                let names = (try? CardSource.enumerateRegularFiles(base: root).map(\.relativePath)) ?? []
                                                print("MATRIX_AFTER_PUBLISH dest=\(index) names=\(names.sorted())")
                                            }) : nil),
                                    estimatedFiles: inventory.count, estimatedBytes: sourceBytes[si])
                                let executed = try await harness.execute()
                                let operation = try XCTUnwrap(executed, key)
                                XCTAssertEqual(operation.results.count, inventory.count * count, key)
                                for row in operation.results where !row.success {
                                    print("MATRIX_INITIAL_FAILURE \(key) \(String(describing: row))")
                                }
                                let failures = operation.results.filter { !$0.success }
                                if mode == .quick && !failures.isEmpty {
                                    // macOS may create an AppleDouble companion while
                                    // publishing media. Quick must refuse to reuse it;
                                    // the independent byte checks below still prove the
                                    // fixture contents and no success verdict is allowed.
                                    XCTAssertTrue(failures.allSatisfy { row in
                                        row.sourceURL.lastPathComponent.hasPrefix("._") &&
                                        (row.error as NSError?)?.domain == "DestinationWriter" &&
                                        (row.error as NSError?)?.code == NSFileWriteFileExistsError &&
                                        row.error?.localizedDescription.contains("Quick mode cannot prove") == true
                                    }, "Unexpected Quick failure: \(key)")
                                    quickMetadataRefusals += 1
                                } else {
                                    XCTAssertTrue(failures.isEmpty, key)
                                }
                                XCTAssertEqual(harness.publishedTerminalStates.count, 1, key)
                                XCTAssertEqual(harness.terminalInfo?.success, mode != .quick, key)
                                XCTAssertEqual(try matrixHashes(sources[si]), inventory, "Source altered: \(key)")
                                for (backupIndex, destination) in destinations.enumerated() {
                                    let copied = SafetyValidator.resolvedDestinationRoot(source: sources[si], destination: destination, settings: CameraLabelSettings())
                                    XCTAssertTrue(fm.fileExists(atPath: copied.appendingPathComponent("Empty Sidecars").path), key)
                                    for (relative, digest) in inventory {
                                        let bytes = try Data(contentsOf: copied.appendingPathComponent(relative))
                                        XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), digest, "Destination mismatch: \(key) \(relative)")
                                    }
                                    XCTAssertEqual(fm.fileExists(atPath: copied.appendingPathComponent("ascmhl/ascmhl_chain.xml").path), mhl && mode != .quick, key)
                                    let reportRoot = destination.appendingPathComponent("Reports")
                                    XCTAssertEqual(fm.fileExists(atPath: reportRoot.path), reports && backupIndex == 0, key)
                                    if reports && backupIndex == 0 {
                                        let saved = try fm.contentsOfDirectory(at: reportRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                                        for ext in ["pdf", "csv", "json"] { XCTAssertTrue(saved.contains { $0.pathExtension == ext }, "Missing \(ext): \(key)") }
                                    }
                                }
                                // Repeat into the same destinations: prove reuse without attempting
                                // to create a second initial MHL history or replace existing reports.
                                let repeated = ExecutorHarness(returnedResults: [], emittedResults: [],
                                    sourceURL: sources[si], destinationURLs: destinations, verificationMode: mode,
                                    realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
                                    estimatedFiles: inventory.count, estimatedBytes: sourceBytes[si])
                                let repeatExecuted = try await repeated.execute()
                                let repeatOperation = try XCTUnwrap(repeatExecuted, key)
                                XCTAssertEqual(repeatOperation.results.count, inventory.count * count, key)
                                if mode == .quick {
                                    // Size-only Quick cannot prove reuse; it must refuse overwrite.
                                    XCTAssertTrue(repeatOperation.results.allSatisfy { !$0.success && !$0.wasReused }, key)
                                } else {
                                    XCTAssertTrue(repeatOperation.results.allSatisfy { $0.success && $0.wasReused }, "Repeat failed/re-copied: \(key)")
                                }
                                XCTAssertEqual(repeated.terminalInfo?.success, mode != .quick, key)
                                XCTAssertEqual(try matrixHashes(sources[si]), inventory, key)
                                completed += 1
                                print("MATRIX_CASE \(key) completed=\(completed) rows=\(operation.results.count) repeatRows=\(repeatOperation.results.count)")
                            } catch {
                                XCTFail("MATRIX_CASE \(key) threw \(error)")
                                print("MATRIX_CASE_ERROR \(key) \(error)")
                            }
                            for destination in destinations { try fm.removeItem(at: destination) }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(completed, selectedKey == nil ? 800 : 1)
        print("MATRIX_SUMMARY combinations=\(completed) transfers=\(completed * 2) quickMetadataRefusalCases=\(quickMetadataRefusals)")
    }

    func testCaseCollisionsAcrossRealFilesystems() async throws {
        guard let path = ProcessInfo.processInfo.environment["BITMATCH_MATRIX_ROOT"] else {
            throw XCTSkip("Run MATRIX_FOCUS=collision Scripts/test-full-transfer-matrix.sh")
        }
        let root = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(".bitmatch-matrix-owned").path) else {
            return XCTFail("Disposable matrix ownership marker missing")
        }
        try validateMatrixMounts(root)
        let source = root.appendingPathComponent("source-apfsx/Case Card")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("first distinct file".utf8).write(to: source.appendingPathComponent("Clip.bin"))
        try Data("second distinct file".utf8).write(to: source.appendingPathComponent("clip.bin"))
        let original = try matrixHashes(source)
        XCTAssertEqual(original.count, 2, "Fixture must actually be case-sensitive")
        var cases = 0
        for name in ["apfs", "hfs", "exfat", "apfsx", "fat"] {
            for mode in VerificationMode.allCases {
                let destination = root.appendingPathComponent("destination-\(name)/case-\(mode.rawValue)")
                try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                let harness = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source,
                    destinationURLs: [destination], verificationMode: mode, generateASCMHL: true, makeReport: true,
                    realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
                    estimatedFiles: 2, estimatedBytes: 39)
                // The portable manifest rejects ambiguous source names before
                // the first write, including when the target is case-sensitive.
                let before = try FileManager.default.contentsOfDirectory(atPath: destination.path)
                do {
                    _ = try await harness.execute()
                    XCTFail("Expected to refuse the two case variants before copying to \(name)")
                } catch FileOperationError.unsafeOperation(let message) {
                    XCTAssertTrue(message.contains("Clip.bin") && message.contains("clip.bin"),
                                  "The refusal must identify both names: \(message)")
                }
                XCTAssertFalse(harness.terminalInfo?.success == true)
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path).sorted(),
                               before.sorted(), "A rejected manifest left output on \(name)")
                XCTAssertEqual(try matrixHashes(source), original, "Source altered")
                try FileManager.default.removeItem(at: destination)
                cases += 1
                print("COLLISION_CASE \(name) \(mode.rawValue)")
            }
        }
        XCTAssertEqual(cases, 20)
        print("COLLISION_SUMMARY cases=\(cases)")
    }

    func testFAT32LargeFileLimitKeepsOtherBackupVerified() async throws {
        guard let path = ProcessInfo.processInfo.environment["BITMATCH_MATRIX_ROOT"] else {
            throw XCTSkip("Run MATRIX_FOCUS=limits Scripts/test-full-transfer-matrix.sh")
        }
        let root = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent(".bitmatch-matrix-owned").path) else {
            return XCTFail("Disposable matrix ownership marker missing")
        }
        try validateMatrixMounts(root)
        let source = root.appendingPathComponent("source-apfs/Large Card")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let clip = source.appendingPathComponent("large.mov")
        let fd = open(clip.path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        let size: Int64 = 4 * 1024 * 1024 * 1024 + 1
        XCTAssertEqual(ftruncate(fd, off_t(size)), 0)
        XCTAssertEqual(fsync(fd), 0)
        close(fd)
        let destinations = ["apfs", "fat"].map { root.appendingPathComponent("destination-" + $0).appendingPathComponent("large-limit") }
        for destination in destinations { try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true) }
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source,
            destinationURLs: destinations, verificationMode: .standard, generateASCMHL: true, makeReport: true,
            realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
            estimatedFiles: 1, estimatedBytes: size)
        let executed = try await harness.execute()
        let operation = try XCTUnwrap(executed)
        XCTAssertEqual(operation.results.count, 2)
        XCTAssertEqual(operation.results.filter(\.success).count, 1)
        XCTAssertFalse(harness.terminalInfo?.success == true)
        let failed = try XCTUnwrap(operation.results.first { !$0.success })
        XCTAssertTrue(failed.destinationURL.path.contains("destination-fat"))
        let error = try XCTUnwrap(failed.error) as NSError
        print("FAT32_LIMIT_ERROR domain=\(error.domain) code=\(error.code)")
        XCTAssertEqual(error.domain, NSPOSIXErrorDomain)
        XCTAssertEqual(error.code, Int(EFBIG), "Must reach FAT32's file limit, not run out of image space")
        let good = try XCTUnwrap(operation.results.first(where: \.success))
        XCTAssertTrue(good.verificationResult?.isValid == true)
        let sourceDigest = try await ChecksumEngine.shared.generateChecksum(for: clip, type: .sha256, progressCallback: nil)
        let backupDigest = try await ChecksumEngine.shared.generateChecksum(for: good.destinationURL, type: .sha256, progressCallback: nil)
        XCTAssertEqual(sourceDigest, backupDigest)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: clip.path)[.size] as? Int64, size)
        let badRoot = SafetyValidator.resolvedDestinationRoot(source: source, destination: destinations[1], settings: CameraLabelSettings())
        XCTAssertFalse(FileManager.default.fileExists(atPath: badRoot.appendingPathComponent("ascmhl/ascmhl_chain.xml").path))
        print("FAT32_LIMIT_SUMMARY bytes=\(size) goodBackups=1 failedBackups=1")
    }

    func testCameraRenameFilesystemMatrix() async throws {
        guard let path = ProcessInfo.processInfo.environment["BITMATCH_MATRIX_ROOT"] else {
            throw XCTSkip("Run MATRIX_FOCUS=rename Scripts/test-full-transfer-matrix.sh")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: path)
        guard fm.fileExists(atPath: root.appendingPathComponent(".bitmatch-matrix-owned").path) else {
            return XCTFail("Disposable matrix ownership marker missing")
        }
        try validateMatrixMounts(root)
        let source = root.appendingPathComponent("source-apfs/Rename Card")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try Data(repeating: 83, count: 4096).write(to: source.appendingPathComponent("original clip.mov"))
        let inventory = try matrixHashes(source)
        var cases = 0
        for name in ["apfs", "hfs", "exfat", "apfsx", "fat"] {
            for position in CameraLabelSettings.LabelPosition.allCases {
                for separator in CameraLabelSettings.Separator.allCases {
                    for group in [false, true] {
                        for label in ["A Cam", "../日本語%2Fcafé"] {
                            for mode in [VerificationMode.quick, .standard] {
                                let settings = CameraLabelSettings(label: label, position: position, separator: separator, groupByCamera: group)
                                let destination = root.appendingPathComponent("destination-" + name).appendingPathComponent("rename-\(cases)")
                                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                                let harness = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source,
                                    destinationURLs: [destination], verificationMode: mode, generateASCMHL: true,
                                    cameraSettings: settings,
                                    realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
                                    estimatedFiles: 1, estimatedBytes: 4096)
                                let executed = try await harness.execute()
                                let operation = try XCTUnwrap(executed)
                                XCTAssertEqual(operation.results.count, 1)
                                XCTAssertTrue(operation.results.allSatisfy(\.success))
                                XCTAssertEqual(harness.terminalInfo?.success, mode != .quick)
                                let copied = SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: settings)
                                XCTAssertTrue(PathContainment.isWithin(copied.path, root: destination.path))
                                XCTAssertEqual(try matrixHashes(source), inventory)
                                for (relative, hash) in inventory {
                                    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: copied.appendingPathComponent(relative))).map { String(format: "%02x", $0) }.joined(), hash)
                                }
                                XCTAssertEqual(fm.fileExists(atPath: copied.appendingPathComponent("ascmhl/ascmhl_chain.xml").path), mode != .quick)
                                cases += 1
                                print("RENAME_MATRIX_CASE \(name) \(position.rawValue) \(separator.rawValue) group=\(group) mode=\(mode.rawValue) completed=\(cases)")
                            }
                        }
                    }
                }
            }
        }
        XCTAssertEqual(cases, 320)
        print("RENAME_MATRIX_SUMMARY cases=\(cases)")
    }

    /// Real project preparation → renamed recipe → transfer → report scan → master PDF.
    func testProjectAndReportFilesystemMatrix() async throws {
        guard let path = ProcessInfo.processInfo.environment["BITMATCH_MATRIX_ROOT"] else {
            throw XCTSkip("Run MATRIX_FOCUS=features Scripts/test-full-transfer-matrix.sh")
        }
        let fm = FileManager.default
        let root = URL(fileURLWithPath: path)
        guard fm.fileExists(atPath: root.appendingPathComponent(".bitmatch-matrix-owned").path) else {
            return XCTFail("Disposable matrix ownership marker missing")
        }
        try validateMatrixMounts(root)
        let names = ["apfs", "hfs", "exfat", "apfsx", "fat"]
        let source = root.appendingPathComponent("source-apfs/Feature Card")
        try fm.createDirectory(at: source.appendingPathComponent("DCIM/Sidecars"), withIntermediateDirectories: true)
        for (name, bytes) in [("DCIM/clip.mov", Data(repeating: 71, count: 131072)),
                              ("DCIM/Sidecars/clip.xml", Data("<clip>日本語</clip>".utf8)),
                              ("empty.raw", Data())] {
            try bytes.write(to: source.appendingPathComponent(name))
        }
        let inventory = try matrixHashes(source)
        let entries = try CardSource.enumerateRegularFiles(base: source)
        let labels = ["Day 3", "日本語 café", "../Job%2FName"]
        var cases = 0
        for (di, name) in names.enumerated() {
            for workflow in ProjectWorkflow.allCases {
                for (li, label) in labels.enumerated() {
                    for mode in [VerificationMode.standard, .thorough, .paranoid] {
                        for count in [1, 2] {
                            let key = "feature-\(name)-\(workflow.rawValue)-\(li)-\(mode.rawValue)-\(count)"
                            let indices = count == 1 ? [di] : [di, (di + 1) % names.count]
                            let destinations = indices.map { root.appendingPathComponent("destination-" + names[$0]).appendingPathComponent(key) }
                            for destination in destinations { try fm.createDirectory(at: destination, withIntermediateDirectories: true) }
                            let suite = "BitMatchFeatureMatrix-" + UUID().uuidString
                            let defaults = UserDefaults(suiteName: suite)!
                            defer { defaults.removePersistentDomain(forName: suite) }
                            let store = InMemoryPhotographerJobStore()
                            let project = PhotographerJobViewModel(store: store, workflowDefaults: defaults)
                            project.selectWorkflow(workflow)
                            let signature = PhotographerSetupSignature(clientName: "Synthetic Client", jobName: label, eventDate: Date(),
                                photographerName: "Operator", cameraName: "A Cam", cardNumber: 1, recipe: project.draftRecipe)
                            project.startPreparingDraftCard(sourceURL: source, setupSignature: signature)
                            await project.waitForSetupForTesting()
                            XCTAssertNil(project.preparationError, key)
                            let rendered = try XCTUnwrap(project.renderedRecipe)
                            let settings = PhotographerDestinationResolver.operationSettings(
                                base: CameraLabelSettings(label: label, position: li == 1 ? .suffix : .prefix,
                                    separator: .dash, groupByCamera: li == 2), renderedRecipe: rendered)
                            // A project needs two copies by default. One-backup cases exercise
                            // transfer evidence without claiming the project is fully backed up.
                            let started = project.beginIngest(destinationCount: count, sourceURL: source, verificationMode: mode)
                            XCTAssertEqual(started, count == 2, key)
                            let finalizer: (@MainActor ([ResultRow]) throws -> PhotographerFinalizationResult)?
                            if started { finalizer = { rows in try project.completeIngest(results: rows) } }
                            else { finalizer = nil }
                            let harness = ExecutorHarness(returnedResults: [], emittedResults: [],
                                lifecycleCompletion: finalizer,
                                sourceURL: source, destinationURLs: destinations, verificationMode: mode,
                                generateASCMHL: true, makeReport: true,
                                reportPrefs: ReportPrefs(notes: "Card 01 · 日本語 & <notes>", operatorName: "Alex & Sam"),
                                cameraSettings: settings,
                                realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
                                estimatedFiles: entries.count, estimatedBytes: entries.reduce(0) { $0 + $1.size })
                            let executed = try await harness.execute()
                            let operation = try XCTUnwrap(executed, key)
                            XCTAssertTrue(operation.results.allSatisfy(\.success), key)
                            XCTAssertEqual(operation.results.count, entries.count * count, key)
                            XCTAssertEqual(try matrixHashes(source), inventory, "Source changed: \(key)")
                            for destination in destinations {
                                let copied = try SafetyValidator.resolvedDestinationRootChecked(source: source, destination: destination, settings: settings)
                                XCTAssertTrue(PathContainment.isWithin(copied.path, root: destination.path), key)
                                for (relative, hash) in inventory {
                                    XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: copied.appendingPathComponent(relative))).map { String(format: "%02x", $0) }.joined(), hash, key)
                                }
                                XCTAssertTrue(fm.fileExists(atPath: copied.appendingPathComponent("ascmhl/ascmhl_chain.xml").path), key)
                            }
                            let reportRoot = destinations[0].appendingPathComponent("Reports")
                            let files = try fm.contentsOfDirectory(at: reportRoot, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
                            let pdf = try XCTUnwrap(files.first { $0.pathExtension == "pdf" }, key)
                            let document = try XCTUnwrap(PDFDocument(url: pdf), key)
                            XCTAssertGreaterThan(document.pageCount, 0)
                            XCTAssertTrue(document.string?.contains("BitMatch") == true, key)
                            XCTAssertTrue(document.string?.contains("Operator: Alex & Sam") == true, key)
                            let detailJSONURL = try XCTUnwrap(files.first { $0.pathExtension == "json" }, key)
                            let detailJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: detailJSONURL)) as? [String: Any], key)
                            XCTAssertEqual(detailJSON["operatorName"] as? String, "Alex & Sam", key)
                            XCTAssertTrue((detailJSON["notes"] as? String)?.contains("Card 01 · 日本語 & <notes>") == true, key)
                            XCTAssertTrue(files.contains { $0.pathExtension == "csv" }, key)
                            let scan = await ReportScanner.scanReports(at: destinations[0])
                            XCTAssertTrue(scan.skipped.isEmpty, key)
                            XCTAssertEqual(scan.cards.count, 1, key)
                            let master = try await SharedReportGenerationService().generateMasterReport(transfers: scan.cards, configuration: .default())
                            XCTAssertEqual(master.reportData.summary.totalTransfers, 1, key)
                            XCTAssertEqual(master.reportData.summary.totalFiles, entries.count, key)
                            let masterPDF = try XCTUnwrap(PDFDocument(data: master.pdfData), key)
                            XCTAssertGreaterThan(masterPDF.pageCount, 0)
                            XCTAssertFalse(master.jsonData.isEmpty)
                            XCTAssertEqual(project.activeCard?.localState, count == 2 ? .locallySafe : .notStarted, key)
                            let savedJob = try XCTUnwrap(try store.jobs().first)
                            let encoded = try JSONEncoder().encode(savedJob)
                            XCTAssertEqual(try JSONDecoder().decode(PhotographerJob.self, from: encoded), savedJob)
                            // The owning script disposes these unique case folders after unmount.
                            cases += 1
                            print("FEATURE_MATRIX_CASE \(key) completed=\(cases)")
                        }
                    }
                }
            }
        }
        XCTAssertEqual(cases, 270)
        print("FEATURE_MATRIX_SUMMARY cases=\(cases)")
    }

    private func validateMatrixMounts(_ root: URL) throws {
        var devices = Set<dev_t>()
        for role in ["source", "destination"] {
            for (name, expected) in [("apfs", "apfs"), ("hfs", "hfs"), ("exfat", "exfat"), ("apfsx", "apfs"), ("fat", "msdos")] {
                let mount = root.appendingPathComponent(role + "-" + name)
                var info = statfs()
                guard statfs(mount.path, &info) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                let actual = withUnsafePointer(to: &info.f_fstypename) {
                    $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
                }
                guard actual == expected else {
                    throw NSError(domain: "MatrixFilesystemMismatch", code: 1, userInfo: [NSLocalizedDescriptionKey: "\(role)-\(name): expected \(expected), got \(actual)"])
                }
                var identity = stat()
                guard stat(mount.path, &identity) == 0, devices.insert(identity.st_dev).inserted else {
                    throw NSError(domain: "MatrixNeedsSeparateMountedImages", code: 1)
                }
            }
        }
    }

    private func matrixHashes(_ root: URL) throws -> [String: String] {
        var hashes: [String: String] = [:]
        // Foundation enumeration can hide AppleDouble sidecars on exFAT.
        // Snapshot the complete authoritative manifest, including those files.
        for entry in try CardSource.enumerateRegularFiles(base: root) {
            hashes[entry.relativePath] = SHA256.hash(data: try Data(contentsOf: entry.url)).map { String(format: "%02x", $0) }.joined()
        }
        return hashes
    }

    /// Closer issue #10 reproduction: actual mounted source/destination drivers,
    /// real pipeline, executor, independent readback, optional MHL and reports.
    func testIssue10JournaledHFSToExFATFullExecutor() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let sourcePath = environment["BITMATCH_ISSUE10_SOURCE"],
              let destinationPath = environment["BITMATCH_ISSUE10_DESTINATION"] else {
            throw XCTSkip("Run Scripts/test-issue10-filesystem-pair.sh to provision disposable mounted images")
        }
        let sourceMount = URL(fileURLWithPath: sourcePath)
        let destinationMount = URL(fileURLWithPath: destinationPath)
        for (mount, expected) in [(sourceMount, "hfs"), (destinationMount, "exfat")] {
            var fs = statfs()
            XCTAssertEqual(statfs(mount.path, &fs), 0)
            let type = withUnsafePointer(to: &fs.f_fstypename) { $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) } }
            XCTAssertEqual(type, expected)
            if expected == "hfs" { XCTAssertNotEqual(fs.f_flags & UInt32(MNT_JOURNALED), 0) }
        }
        let source = sourceMount.appendingPathComponent("Card")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let chunk = Data(repeating: 0xA7, count: 1024 * 1024)
        var originals: [URL: String] = [:]
        for index in 0..<12 {
            let file = source.appendingPathComponent("fixture-\(index).bin")
            FileManager.default.createFile(atPath: file.path, contents: nil)
            let handle = try FileHandle(forWritingTo: file)
            // Mixed 1 KiB / 1 MiB / 64 MiB files; total 260 MiB + 4 KiB.
            let data = index % 3 == 0 ? Data(chunk.prefix(1024)) : chunk
            for _ in 0..<(index % 3 == 2 ? 64 : 1) { try handle.write(contentsOf: data) }
            try handle.synchronize()
            try handle.close()
            originals[file] = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        }
        for mhl in [false, true] {
            let destination = destinationMount.appendingPathComponent(mhl ? "WithMHL" : "WithoutMHL")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let harness = ExecutorHarness(returnedResults: [], emittedResults: [],
                sourceURL: source, destinationURLs: [destination], generateASCMHL: mhl,
                makeReport: true, realFileOperations: TransferPipeline(
                    fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
                estimatedFiles: 12, estimatedBytes: 272633856)
            let started = Date()
            let operation: FileOperation?
            do { operation = try await harness.execute() }
            catch {
                XCTFail("Synthetic run mhl=\(mhl) failed: \(error); parentCancelled=\(Task.isCancelled); rows=\(harness.completedRows.count); state=\(String(describing: harness.lastState)); progress=\(harness.observedProgress.last.map { String(describing: $0) } ?? "none")")
                throw error
            }
            XCTAssertEqual(operation?.results.count, 12)
            XCTAssertTrue(operation?.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true } == true)
            XCTAssertEqual(harness.terminalInfo?.success, true)
            XCTAssertEqual(harness.publishedTerminalStates.count, 1)
            let reports = try FileManager.default.contentsOfDirectory(at: destination.appendingPathComponent("Reports"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
            XCTAssertTrue(reports.contains { $0.pathExtension == "csv" })
            XCTAssertTrue(reports.contains { $0.pathExtension == "json" })
            let copied = SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: CameraLabelSettings())
            XCTAssertEqual(FileManager.default.fileExists(atPath: copied.appendingPathComponent("ascmhl/ascmhl_chain.xml").path), mhl)
            XCTAssertEqual(harness.observedProgress.contains { $0.isASCMHL == true }, mhl)
            for (file, digest) in originals {
                XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined(), digest)
                let backup = copied.appendingPathComponent(file.lastPathComponent)
                XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: backup)).map { String(format: "%02x", $0) }.joined(), digest)
            }
            print("ISSUE10 full_executor source=hfs_journaled destination=exfat files=12 bytes=272633856 mhl=\(mhl) reports=true success=\(harness.terminalInfo?.success == true) cancelled=\(Task.isCancelled) seconds=\(Date().timeIntervalSince(started))")
        }
    }

    func testAutomaticReportCountsBytesOnlyForSuccessfulSelectedRows() async throws {
        let fixture = try ascFixture()
        let failed = FileOperationResult(sourceURL: fixture.source.appendingPathComponent("failed.mov"),
            destinationURL: fixture.result.destinationURL.deletingLastPathComponent().appendingPathComponent("failed.mov"),
            success: false, error: NSError(domain: "CopyFailure", code: 1), fileSize: 8192,
            verificationResult: nil, processingTime: 0)
        let harness = ExecutorHarness(returnedResults: [fixture.result, failed], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination], makeReport: true)
        _ = try await harness.execute()
        let reports = try FileManager.default.contentsOfDirectory(at: fixture.destination.appendingPathComponent("Reports"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let json = try XCTUnwrap(reports.first { $0.pathExtension == "json" })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        let statistics = try XCTUnwrap(object["statistics"] as? [String: Any])
        XCTAssertEqual(statistics["totalFiles"] as? Int, 2)
        XCTAssertEqual((statistics["totalBytes"] as? NSNumber)?.int64Value, fixture.result.fileSize)
        XCTAssertEqual(((object["source"] as? [String: Any])?["totalSize"] as? NSNumber)?.int64Value, fixture.result.fileSize + 8192)
    }

    /// The one Shared call of `finderMetadataSkipsProven`: the project
    /// finalizer gets the skipped paths only when the run proved them.
    func testFinalizerReceivesSkippedFinderViewFilesOnlyWhenProven() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("executor-finder-proof-\(UUID())")
        addTeardownBlock { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("card")
        let destination = root.appendingPathComponent("backup")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("clip contents".utf8).write(to: source.appendingPathComponent("A001.mov"))
        try Self.finderViewFile().write(to: source.appendingPathComponent(".DS_Store"))

        var proven: [Set<String>] = []
        let real = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source, destinationURLs: [destination],
            makeReport: true,
            realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared),
            estimatedFiles: 2, estimatedBytes: 6161,
            finalizerWithProvenSkips: { _, skipped in
                proven.append(skipped)
                return PhotographerFinalizationResult(context: nil, locallySafe: true)
            })
        let operation = try await real.execute()
        XCTAssertEqual(operation?.results.filter(\.skippedFinderMetadata).count, 1)
        XCTAssertEqual(proven.count, 1)
        XCTAssertEqual(proven.first?.map { URL(fileURLWithPath: $0).lastPathComponent }, [".DS_Store"])
        // The report states the run's setting and carries the summary line.
        let reports = try fm.contentsOfDirectory(at: destination.appendingPathComponent("Reports"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let csv = try String(contentsOf: try XCTUnwrap(reports.first { $0.pathExtension == "csv" }), encoding: .utf8)
        XCTAssertTrue(csv.contains("Finder View Files Setting,Finder view files (.DS_Store): skipped when proven"), csv)
        XCTAssertTrue(csv.contains("1 Finder view file (.DS_Store) skipped: not card content; Finder recreates them"), csv)
        // The totals count the copied file only, so the Master Report reads
        // this safe run as verified.
        XCTAssertTrue(csv.contains("Total Files,1"), csv)
        let json = try XCTUnwrap(reports.first { $0.pathExtension == "json" })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        let statistics = try XCTUnwrap(object["statistics"] as? [String: Any])
        XCTAssertEqual(statistics["totalFiles"] as? Int, 1)
        XCTAssertEqual(statistics["matches"] as? Int, 1)
        XCTAssertEqual(statistics["successRate"] as? Double, 100)
        XCTAssertEqual((object["source"] as? [String: Any])?["fileCount"] as? Int, 1)
        XCTAssertEqual(object["safeToErase"] as? Bool, true)
        let cards = await ReportScanner.scan(at: destination)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.verified, true)

        // The same skipped row with no engine proof: nothing is handed over.
        let fixture = try ascFixture()
        var skipped = FileOperationResult(sourceURL: fixture.source.appendingPathComponent(".DS_Store"),
            destinationURL: fixture.result.destinationURL.deletingLastPathComponent().appendingPathComponent(".DS_Store"),
            success: false, error: nil, fileSize: 6148, verificationResult: nil, processingTime: 0)
        skipped.skippedFinderMetadata = true
        var unproven: [Set<String>] = []
        let fake = ExecutorHarness(returnedResults: [fixture.result, skipped], emittedResults: [],
            sourceURL: fixture.source, destinationURLs: [fixture.destination],
            finalizerWithProvenSkips: { _, skipped in
                unproven.append(skipped)
                return PhotographerFinalizationResult(context: nil, locallySafe: true)
            })
        _ = try await fake.execute()
        XCTAssertEqual(unproven, [[]])
        XCTAssertEqual(fake.terminalInfo?.success, false)
    }

    /// A skipped Finder view file rewritten into ordinary bytes mid-run fails
    /// at the final gate. Its failed row is not a planned file, so the
    /// saved-plan gate lets the verdict say the card changed instead of
    /// stopping with a plan-save alert.
    func testAMidRunRewriteOfASkippedFinderFileReachesTheChangedCardVerdict() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("executor-finder-rewrite-\(UUID())")
        addTeardownBlock { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("card")
        let destination = root.appendingPathComponent("backup")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        try Data("first clip".utf8).write(to: source.appendingPathComponent("A001.mov"))
        let dsStore = source.appendingPathComponent(".DS_Store")
        try Self.finderViewFile().write(to: dsStore)

        let rewritten = OnceFlag()
        let hooks = DestinationWriter.FanOutHooks(beforePublish: { _, _ in
            guard rewritten.setOnce() else { return }
            try? Data((0..<6148).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: dsStore)
        })
        var journalRecord = LocalTransferRecord(
            id: UUID(), createdAt: Date(), source: try LocalTransferResource(url: source),
            destinations: [try LocalTransferResource(url: destination)], verificationMode: .standard,
            cameraSettings: CameraLabelSettings(), reportSettings: ReportPrefs(), generateASCMHL: false, projectID: nil)
        journalRecord.state = .running
        journalRecord.plannedFileCounts = [1]
        let record = journalRecord
        let harness = ExecutorHarness(returnedResults: [], emittedResults: [], sourceURL: source, destinationURLs: [destination],
            makeReport: true,
            realFileOperations: TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared,
                                                 fanOutHooks: hooks),
            estimatedFiles: 1, estimatedBytes: 10)
        harness.onAuthoritativeResults = { [unowned harness] in
            try SavedTransferPlanGate.requireSavedPlan(record, destinationCount: 1,
                authoritativeRows: harness.completedRows, skippedAtStartSourcePaths: harness.completedSkippedAtStart,
                priorWriteError: nil)
        }
        let operation = try await harness.execute()
        XCTAssertTrue(rewritten.isSet)
        let rows = try XCTUnwrap(operation?.results.filter { $0.sourceURL.lastPathComponent == ".DS_Store" })
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.failureReason, ResultFailureReason.sourceUnstable.rawValue)
        XCTAssertEqual(harness.completedSkippedAtStart.map { URL(fileURLWithPath: $0).lastPathComponent }, [".DS_Store"])
        XCTAssertEqual(harness.terminalInfo?.success, false)
        XCTAssertTrue(harness.terminalInfo?.message.contains("the card changed") == true,
                      harness.terminalInfo?.message ?? "no verdict")
        let reports = try fm.contentsOfDirectory(at: destination.appendingPathComponent("Reports"), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        let json = try XCTUnwrap(reports.first { $0.pathExtension == "json" })
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: json)) as? [String: Any])
        let statistics = try XCTUnwrap(object["statistics"] as? [String: Any])
        XCTAssertEqual(statistics["totalFiles"] as? Int, 1)
        XCTAssertEqual(statistics["totalBytes"] as? Int, 10)
        XCTAssertEqual(statistics["issues"] as? Int, 1)
        XCTAssertEqual((object["source"] as? [String: Any])?["fileCount"] as? Int, 1)
        XCTAssertEqual(object["safeToErase"] as? Bool, false)
        let jsonRows = try XCTUnwrap(object["results"] as? [[String: Any]])
        XCTAssertTrue(jsonRows.contains { ($0["path"] as? String)?.hasSuffix("/.DS_Store") == true })
        let csv = try String(contentsOf: try XCTUnwrap(reports.first { $0.pathExtension == "csv" }), encoding: .utf8)
        XCTAssertTrue(csv.contains("Total Files,1"), csv)
        XCTAssertTrue(csv.contains(".DS_Store"), csv)
        let pdf = try XCTUnwrap(PDFDocument(url: try XCTUnwrap(reports.first { $0.pathExtension == "pdf" })))
        let pdfText = (0..<pdf.pageCount).compactMap { pdf.page(at: $0)?.string }.joined(separator: " ")
        XCTAssertTrue(pdfText.contains("1 file"), pdfText)
        XCTAssertTrue(pdfText.contains(".DS_Store"), pdfText)
    }

    /// A Finder view file: a buddy-allocator header whose root block holds
    /// the `DSDB` directory entry.
    static func finderViewFile(size: Int = 6148) -> Data {
        var bytes: [UInt8] = [0, 0, 0, 1] + Array("Bud1".utf8)
        for value: UInt32 in [0x800, 0x800, 0x800] {
            for shift: UInt32 in [24, 16, 8, 0] { bytes.append(UInt8(truncatingIfNeeded: value >> shift)) }
        }
        bytes += [UInt8](repeating: 0, count: size - bytes.count)
        let root = 0x804
        bytes[root + 3] = 2 // two blocks; the next word is reserved
        bytes.replaceSubrange(root + 8..<root + 12, with: [0, 0, 0x10, 0x05])
        bytes.replaceSubrange(root + 12..<root + 16, with: [0, 0, 0x12, 0x05])
        bytes.replaceSubrange(0x1004..<0x1014, with: [0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1])
        let directory = root + 8 + 256 * 4
        let entry: [UInt8] = [0, 0, 0, 1, 4] + Array("DSDB".utf8) + [0, 0, 0, 0]
        bytes.replaceSubrange(directory..<directory + entry.count, with: entry)
        return Data(bytes)
    }

    private func ascFixture() throws -> (source: URL, destination: URL, history: URL, result: FileOperationResult) {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("executor-asc-\(UUID())")
        addTeardownBlock { try? fm.removeItem(at: root) }
        let source = root.appendingPathComponent("card")
        let destination = root.appendingPathComponent("backup")
        let copiedRoot = SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: CameraLabelSettings())
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: copiedRoot, withIntermediateDirectories: true)
        let sourceFile = source.appendingPathComponent("clip.mov")
        let copyFile = copiedRoot.appendingPathComponent("clip.mov")
        let bytes = Data("Real bytes for executor handoff verification".utf8)
        try bytes.write(to: sourceFile)
        try bytes.write(to: copyFile)
        let checksum = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let result = FileOperationResult(sourceURL: sourceFile, destinationURL: copyFile, success: true, error: nil,
            fileSize: Int64(bytes.count), verificationResult: VerificationResult(sourceChecksum: checksum,
                destinationChecksum: checksum, matches: true, checksumType: .sha256, processingTime: 0,
                fileSize: Int64(bytes.count)), processingTime: 0)
        return (source, destination, copiedRoot.appendingPathComponent("ascmhl"), result)
    }

}

@MainActor
private final class ExecutorHarness {
    private let executor: CopyVerifyExecutor
    private let config: CopyVerifyConfig
    private let stateService: OperationStateService
    private var cancellables: Set<AnyCancellable> = []

    private(set) var observedProgress: [OperationProgress] = []
    private(set) var completedRows: [ResultRow] = []
    private(set) var receivedRows: [ResultRow] = []
    private(set) var completedSkippedAtStart: Set<String> = []
    private(set) var terminalInfo: OperationCompletionInfo?
    private(set) var publishedTerminalStates: [OperationState] = []
    var onAuthoritativeResults: (() throws -> Void)?
    private(set) var lastState: OperationState?
    var onPresentError: (() -> Void)? {
        get { platform.onPresentError }
        set { platform.onPresentError = newValue }
    }
    private let platform: ExecutorPlatformManager

    func cancel() { executor.cancel() }

    init(
        returnedResults: [FileOperationResult],
        emittedResults: [FileOperationResult],
        lifecycleCompletion: (@MainActor ([ResultRow]) throws -> PhotographerFinalizationResult)? = nil,
        sourceURL: URL = URL(fileURLWithPath: "/source"),
        destinationURLs: [URL] = [URL(fileURLWithPath: "/destination")],
        verificationMode: VerificationMode = .standard,
        generateASCMHL: Bool = false,
        makeReport: Bool = false,
        reportPrefs: ReportPrefs? = nil,
        cameraSettings: CameraLabelSettings = CameraLabelSettings(),
        thrownError: Error? = nil,
        terminalProgress: OperationProgress? = nil,
        realFileOperations: FileOperationsService? = nil,
        estimatedFiles: Int? = nil,
        estimatedBytes: Int64? = nil,
        sleepPreventer: TransferSleepPreventing = RecordingSleepPreventer(),
        finalizerWithProvenSkips: PhotographerReportFinalizer? = nil,
        initialPublicationRecord: LocalTransferRecord? = nil
    ) {
        let fileOperations = ExecutorFileOperationsService(
            returnedResults: returnedResults,
            emittedResults: emittedResults,
            thrownError: thrownError,
            terminalProgress: terminalProgress
        )
        let platform = ExecutorPlatformManager(fileOperations: realFileOperations ?? fileOperations)
        self.platform = platform
        let stateService = OperationStateService()
        self.stateService = stateService
        executor = CopyVerifyExecutor(
            platformManager: platform,
            timingService: OperationTimingService(),
            errorService: ErrorReportingService(),
            stateService: stateService,
            backgroundTaskService: IOSBackgroundTaskService.shared,
            sleepPreventer: sleepPreventer
        )
        var finalizer: PhotographerReportFinalizer? = finalizerWithProvenSkips
        if let lifecycleCompletion {
            finalizer = { @MainActor rows, _ in try lifecycleCompletion(rows) }
        }
        config = CopyVerifyConfig(
            operationId: UUID(),
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            verificationMode: verificationMode,
            cameraLabelSettings: cameraSettings,
            reportSettings: reportPrefs ?? ReportPrefs(makeReport: makeReport),
            estimatedFiles: estimatedFiles ?? returnedResults.count,
            estimatedBytes: estimatedBytes ?? returnedResults.reduce(0) { $0 + $1.fileSize },
            currentMode: .copyAndVerify,
            photographerReportFinalizer: finalizer,
            generateASCMHL: generateASCMHL,
            initialPublicationRecord: initialPublicationRecord
        )
        stateService.$currentState
            .dropFirst()
            .sink { [weak self] state in
                if case .completed = state {
                    self?.publishedTerminalStates.append(state)
                }
            }
            .store(in: &cancellables)
    }

    func execute() async throws -> FileOperation? {
        try await executor.execute(
            config: config,
            callbacks: CopyVerifyCallbacks(
                onProgress: { [weak self] progress in self?.observedProgress.append(progress) },
                onResult: { [weak self] row in self?.receivedRows.append(row) },
                onStateChange: { [weak self] state in
                    self?.lastState = state
                    self?.stateService.adopt(state)
                    guard case .completed(let info) = state else { return }
                    self?.terminalInfo = info
                },
                onAuthoritativeResultsAndSkips: { [weak self] rows, skippedAtStart in
                    guard let self else { return }
                    self.completedRows = rows
                    self.completedSkippedAtStart = skippedAtStart
                    try self.onAuthoritativeResults?()
                }
            )
        )
    }
}

private enum ExecutorFixtureError: Error {
    case persistence
}

/// True once, for the first caller of `setOnce()`.
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func setOnce() -> Bool {
        lock.withLock {
            guard !value else { return false }
            value = true
            return true
        }
    }
}

private final class ExecutorFileOperationsService: FileOperationsService {
    private let returnedResults: [FileOperationResult]
    private let emittedResults: [FileOperationResult]
    private let thrownError: Error?
    private let terminalProgress: OperationProgress?

    init(returnedResults: [FileOperationResult], emittedResults: [FileOperationResult], thrownError: Error? = nil, terminalProgress: OperationProgress? = nil) {
        self.returnedResults = returnedResults
        self.emittedResults = emittedResults
        self.thrownError = thrownError
        self.terminalProgress = terminalProgress
    }

    func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        for result in emittedResults {
            await onFileResult?(result)
        }
        if let thrownError { throw thrownError }
        if let terminalProgress { progressCallback(terminalProgress) }
        let sourceManifest = returnedResults.reduce(into: [URL]()) { files, result in
            if !files.contains(result.sourceURL) { files.append(result.sourceURL) }
        }
        return FileOperation(
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            startTime: Date(),
            endTime: Date(),
            results: returnedResults,
            sourceManifest: sourceManifest,
            verificationMode: verificationMode,
            settings: settings,
            estimatedTotalBytes: estimatedTotalBytes
        )
    }

    func cancelOperation() {}
    func pauseOperation() async {}
    func resumeOperation() async {}
}

/// Holds a run just before the real engine takes it.
private final class HeldBeforeEngineOperations: FileOperationsService, @unchecked Sendable {
    let entered = OnceFlag()
    let released = OnceFlag()
    private let pipeline = TransferPipeline(fileSystem: MacOSFileSystemService.shared, checksum: ChecksumEngine.shared)

    func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        _ = entered.setOnce()
        while !released.isSet { try? await Task.sleep(for: .milliseconds(5)) }
        return try await pipeline.performFileOperation(
            sourceURL: sourceURL, destinationURLs: destinationURLs, verificationMode: verificationMode,
            settings: settings, estimatedTotalBytes: estimatedTotalBytes,
            progressCallback: progressCallback, onFileResult: onFileResult
        )
    }

    func cancelOperation() { pipeline.cancelOperation() }
    func pauseOperation() async {}
    func resumeOperation() async {}
}

/// `@unchecked Sendable`: `onPresentError` is set once, before the run.
private final class ExecutorPlatformManager: PlatformManager, @unchecked Sendable {
    nonisolated let fileSystem: FileSystemService = FakeFileSystemService()
    nonisolated let checksum: ChecksumService = ExecutorChecksumService()
    nonisolated let fileOperations: FileOperationsService
    nonisolated let cameraDetection: CameraDetectionService = ExecutorCameraDetectionService()
    nonisolated let supportsDragAndDrop = false
    var onPresentError: (() -> Void)?

    init(fileOperations: FileOperationsService) {
        self.fileOperations = fileOperations
    }

    func presentAlert(title: String, message: String) async {}
    func presentError(_ error: Error) async { onPresentError?() }
    func openURL(_ url: URL) async -> Bool { false }
}

/// Records activity begin/end instead of taking real power assertions.
private final class RecordingSleepPreventer: TransferSleepPreventing {
    private(set) var beginCount = 0
    private(set) var endCount = 0
    var activeCount: Int { beginCount - endCount }

    func beginActivity(reason: String) -> NSObjectProtocol? {
        beginCount += 1
        return NSObject()
    }

    func endActivity(_ activity: NSObjectProtocol) {
        endCount += 1
    }
}

private final class ExecutorChecksumService: ChecksumService {
    func generateChecksum(
        for fileURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> String { "" }

    func verifyFileIntegrity(
        sourceURL: URL,
        destinationURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> VerificationResult {
        VerificationResult(
            sourceChecksum: "",
            destinationChecksum: "",
            matches: true,
            checksumType: type,
            processingTime: 0,
            fileSize: 0
        )
    }

    func performByteComparison(
        sourceURL: URL,
        destinationURL: URL,
        progressCallback: ProgressCallback?
    ) async throws -> Bool { true }
}

private final class ExecutorCameraDetectionService: CameraDetectionService {
    func detectCamera(from folderURL: URL) async -> CameraDetectionResult {
        CameraDetectionResult(
            cameraCard: nil,
            confidence: 0,
            metadata: [:],
            detectionMethod: "test",
            processingTime: 0
        )
    }

    func analyzeFolderStructure(at url: URL) async throws -> [String: Any] { [:] }
    func extractVideoMetadata(from fileURL: URL) async throws -> [String: Any] { [:] }
    func parseXMLMetadata(from fileURL: URL) async throws -> [String: Any] { [:] }
}
