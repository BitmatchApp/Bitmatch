import Foundation
import XCTest
@testable import BitMatch
import BitMatchEngine

final class OperationOwnershipTests: XCTestCase {
    func testSecondOperationIsRejectedWhileFirstIsActive() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try OwnershipTransferFixture(destinationCount: 2)
            defer { fixture.cleanup() }
            // Standard takes the source digest from the fan-out copy read, so
            // no checksum-service call can hold the first operation open. The
            // verifier is held at the pinned destination readback instead,
            // which every checksum mode reaches.
            let gate = ReadbackGate()
            let service = TransferPipeline(
                fileSystem: MacOSFileSystemService.shared,
                checksum: ChecksumEngine.shared,
                fanOutHooks: .init(beforeDestinationRead: { _, _ in
                    try await gate.waitInReadback()
                })
            )
            let firstFinished = AsyncFlag()

            let first = Task { () -> Result<FileOperation, Error> in
                let result: Result<FileOperation, Error>
                do {
                    result = .success(try await service.performFileOperation(
                        sourceURL: fixture.source,
                        destinationURLs: [fixture.destinations[0]],
                        verificationMode: .standard,
                        settings: CameraLabelSettings(),
                        estimatedTotalBytes: nil,
                        progressCallback: { _ in },
                        onFileResult: nil
                    ))
                } catch {
                    result = .failure(error)
                }
                await firstFinished.set()
                return result
            }

            let verifierStarted = await waitUntil { await gate.didEnter }
            XCTAssertTrue(verifierStarted, "The first operation never reached its verifier")

            let secondError: Error?
            do {
                _ = try await service.performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: [fixture.destinations[1]],
                    verificationMode: .quick,
                    settings: CameraLabelSettings(),
                    estimatedTotalBytes: nil,
                    progressCallback: { _ in },
                    onFileResult: nil
                )
                secondError = nil
            } catch {
                secondError = error
            }

            let firstWasStillActive = !(await firstFinished.value)
            await gate.release()
            let firstReturned = await waitUntil(timeout: .seconds(10)) { await firstFinished.value }
            XCTAssertTrue(firstReturned, "The first operation did not return after its verifier was released")
            guard firstReturned else { return }
            let firstResult = await first.value
            let firstVerifierWasCancelled = await gate.didObserveCancellation

            XCTAssertEqual(
                secondError?.localizedDescription,
                "Another file operation is already active or cancelling."
            )
            XCTAssertTrue(firstWasStillActive, "The rejected start must not finish or replace the active operation")
            switch firstResult {
            case .success(let operation):
                XCTAssertEqual(operation.results.count, 1)
                XCTAssertTrue(operation.results.allSatisfy(\.success))
            case .failure(let error):
                XCTFail("Rejecting the second operation disturbed the first: \(error)")
            }
            XCTAssertFalse(firstVerifierWasCancelled, "Rejecting B must not cancel A's verifier")
        }
    }

    func testCallerCancellationOwnsVerifierCleanupBeforeReturning() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try OwnershipTransferFixture(destinationCount: 1)
            defer { fixture.cleanup() }
            let gate = ReadbackGate()
            let service = TransferPipeline(
                fileSystem: MacOSFileSystemService.shared,
                checksum: ChecksumEngine.shared,
                fanOutHooks: .init(beforeDestinationRead: { _, _ in
                    try await gate.waitInReadback()
                })
            )
            let callbackCount = AsyncCounter()
            let callerFinished = AsyncFlag()

            let caller = Task { () -> Result<FileOperation, Error> in
                let result: Result<FileOperation, Error>
                do {
                    result = .success(try await service.performFileOperation(
                        sourceURL: fixture.source,
                        destinationURLs: fixture.destinations,
                        verificationMode: .standard,
                        settings: CameraLabelSettings(),
                        estimatedTotalBytes: nil,
                        progressCallback: { _ in },
                        onFileResult: { _ in await callbackCount.increment() }
                    ))
                } catch {
                    result = .failure(error)
                }
                await callerFinished.set()
                return result
            }

            let verifierStarted = await waitUntil { await gate.didEnter }
            XCTAssertTrue(verifierStarted, "The caller never reached its verifier")

            caller.cancel()
            let verifierSawCancellation = await waitUntil(timeout: .milliseconds(300)) { await gate.didObserveCancellation }
            let callerReturnedBeforeRelease = await callerFinished.value
            let callbacksBeforeRelease = await callbackCount.value

            await gate.release()
            let callerReturned = await waitUntil(timeout: .seconds(10)) { await callerFinished.value }
            XCTAssertTrue(callerReturned, "The caller did not return after its verifier was released")
            guard callerReturned else { return }
            let callerResult = await caller.value
            // Quiet window: no callback may arrive after return, so there is
            // no condition to poll for.
            try? await Task<Never, Never>.sleep(nanoseconds: 100_000_000)
            let callbacksAfterReturn = await callbackCount.value

            XCTAssertTrue(verifierSawCancellation, "Cancelling the caller must cancel its owned operation task")
            XCTAssertFalse(callerReturnedBeforeRelease, "Caller returned before cancellation-resistant verifier cleanup")
            if case .failure(let error) = callerResult {
                XCTAssertTrue(error is CancellationError, "Expected CancellationError, got \(error)")
            } else {
                XCTFail("Direct caller cancellation completed as success")
            }
            XCTAssertEqual(callbacksAfterReturn, callbacksBeforeRelease, "A callback escaped caller return")
        }
    }

    func testCancellationWaitsForVerifierCleanupBeforeOperationReturns() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try OwnershipTransferFixture(destinationCount: 2)
            defer { fixture.cleanup() }
            let gate = ReadbackGate()
            let failingRoot = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source,
                destination: fixture.destinations[1],
                settings: CameraLabelSettings()
            )
            let fileSystem = BlockingFailureFileSystem(failingDirectory: failingRoot)
            let failingDestination = fixture.destinations[1].standardizedFileURL
            let service = TransferPipeline(
                fileSystem: fileSystem,
                checksum: ChecksumEngine.shared,
                destinationSetupHook: { destination in
                    guard destination.standardizedFileURL == failingDestination else { return }
                    try fileSystem.enterFailingDirectory()
                },
                fanOutHooks: .init(beforeDestinationRead: { _, _ in
                    try await gate.waitInReadback()
                })
            )
            let callbackCount = AsyncCounter()
            let operationFinished = AsyncFlag()

            let operation = Task { () -> Result<FileOperation, Error> in
                let result: Result<FileOperation, Error>
                do {
                    result = .success(try await service.performFileOperation(
                        sourceURL: fixture.source,
                        destinationURLs: fixture.destinations,
                        verificationMode: .standard,
                        settings: CameraLabelSettings(),
                        estimatedTotalBytes: nil,
                        progressCallback: { _ in },
                        onFileResult: { _ in await callbackCount.increment() }
                    ))
                } catch {
                    result = .failure(error)
                }
                await operationFinished.set()
                return result
            }

            // Fan-out pins every destination before the source-once copy, so no
            // verifier can start while a destination setup is still blocked.
            // Unblock setup first (it then fails fast) and only then wait for
            // the verifier to block in the destination-readback gate.
            let failingDirectoryEntered = await waitUntil { fileSystem.didEnterFailingDirectory }
            XCTAssertTrue(failingDirectoryEntered)
            fileSystem.releaseFailingDirectory()

            let verifierStarted = await waitUntil { await gate.didEnter }
            XCTAssertTrue(verifierStarted, "The operation never reached its verifier")

            service.cancelOperation()

            let returnedBeforeVerifierRelease = await waitUntil(timeout: .milliseconds(300)) { await operationFinished.value }
            let verifierSawCancellation = await gate.didObserveCancellation
            let callbacksBeforeVerifierRelease = await callbackCount.value
            await gate.release()
            let operationReturned = await waitUntil(timeout: .seconds(10)) { await operationFinished.value }
            XCTAssertTrue(operationReturned, "The operation did not return after its verifier was released")
            guard operationReturned else { return }
            _ = await operation.value
            // Quiet window: no callback may arrive after return, so there is
            // no condition to poll for.
            try? await Task<Never, Never>.sleep(nanoseconds: 100_000_000)
            let callbacksAfterReturn = await callbackCount.value

            XCTAssertFalse(returnedBeforeVerifierRelease, "Operation returned before verifier cleanup finished")
            XCTAssertTrue(verifierSawCancellation, "Cancelling the operation must cancel its verifier tasks")
            XCTAssertEqual(
                callbacksAfterReturn,
                callbacksBeforeVerifierRelease,
                "A verifier callback escaped operation return"
            )
        }
    }

    func testCancellationDuringDestinationSetupDoesNotFabricateFailureRows() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try OwnershipTransferFixture(destinationCount: 2)
            defer { fixture.cleanup() }
            let service = TransferPipeline(
                fileSystem: FakeFileSystemService(),
                checksum: ChecksumEngine.shared,
                destinationSetupHook: { _ in throw CancellationError() }
            )
            let callbackCount = AsyncCounter()

            do {
                _ = try await service.performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: .standard,
                    settings: CameraLabelSettings(),
                    estimatedTotalBytes: nil,
                    progressCallback: { _ in },
                    onFileResult: { _ in await callbackCount.increment() }
                )
                XCTFail("Cancellation during destination setup must propagate")
            } catch is CancellationError {
                // Expected.
            }

            let rows = await callbackCount.value
            XCTAssertEqual(rows, 0, "Cancellation must not be reported as per-file destination failures")
        }
    }

    @MainActor
    func testCoordinatorDoesNotEnableRestartUntilCancellationUnwinds() async throws {
        let fixture = try OwnershipTransferFixture(destinationCount: 1)
        defer { fixture.cleanup() }
        let fileOperations = BlockingFileOperationsService()
        let coordinator = SharedAppCoordinator(
            platformManager: OwnershipPlatformManager(fileOperations: fileOperations),
            transferJournal: LocalTransferJournal(fileURL: fixture.root.appendingPathComponent("history.json")),
            defaults: fixture.defaults
        )
        coordinator.sourceURL = fixture.source
        coordinator.destinationURLs = fixture.destinations

        let first = Task { @MainActor in await coordinator.startOperation() }
        // Cancellation must hit the blocked operation, even when preflight
        // takes longer than the default two-second polling window.
        guard await waitUntil(timeout: .seconds(15), { await fileOperations.startCount == 1 }) else {
            first.cancel()
            await fileOperations.release()
            await first.value
            XCTFail("The first operation never reached the blocking file service")
            return
        }

        coordinator.cancelOperation()
        let second = Task { @MainActor in await coordinator.startOperation() }
        let startedTwiceBeforeUnwind = await waitUntil(timeout: .milliseconds(300)) { await fileOperations.startCount == 2 }

        await fileOperations.release()
        await first.value
        await second.value

        XCTAssertFalse(startedTwiceBeforeUnwind, "Coordinator allowed restart before cancellation unwound")
        let finalStartCount = await fileOperations.startCount
        XCTAssertEqual(finalStartCount, 1)
    }
}

private struct OwnershipTransferFixture {
    let root: URL
    let source: URL
    let destinations: [URL]
    let defaultsSuiteName: String
    /// Built on demand from the suite name so the fixture stays Sendable.
    var defaults: UserDefaults { UserDefaults(suiteName: defaultsSuiteName)! }

    init(destinationCount: Int) throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-ownership-\(UUID().uuidString)", isDirectory: true)
        let sourceURL = rootURL.appendingPathComponent("source", isDirectory: true)
        let destinationURLs = (0..<destinationCount).map {
            rootURL.appendingPathComponent("destination-\($0)", isDirectory: true)
        }
        root = rootURL
        source = sourceURL
        destinations = destinationURLs
        defaultsSuiteName = "BitMatchTests.\(UUID().uuidString)"
        UserDefaults(suiteName: defaultsSuiteName)!.removePersistentDomain(forName: defaultsSuiteName)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for destination in destinations {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }
        try Data("ownership fixture".utf8).write(to: source.appendingPathComponent("clip.mov"))
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: defaultsSuiteName)
    }
}

/// Holds a verifier at the pinned destination readback until `release()`.
/// Standard takes the source digest from the fan-out copy read and Thorough
/// from its own re-read, so neither routes through the checksum service any
/// more; `beforeDestinationRead` is the hook every checksum mode reaches.
private actor ReadbackGate {
    private var entered = false
    private var released = false
    private var cancellationObserved = false

    var didEnter: Bool { entered }
    var didObserveCancellation: Bool { cancellationObserved }

    func release() { released = true }

    /// Records entry, then parks until `release()`. Cancellation is recorded
    /// but never ends the wait, so a run that returns before its verifiers
    /// finish is caught. Throws `ReadbackGateError.timedOut` after 5 seconds
    /// so a forgotten release fails the test instead of hanging it.
    func waitInReadback() async throws {
        entered = true
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(5))
        while !released {
            if Task.isCancelled { cancellationObserved = true }
            if clock.now >= deadline { throw ReadbackGateError.timedOut }
            try? await Task.sleep(for: .milliseconds(10))
        }
        try Task.checkCancellation()
    }
}

private enum ReadbackGateError: Error {
    case timedOut
}

private final class BlockingFailureFileSystem: FakeFileSystemService {
    private let base = MacOSFileSystemService.shared
    private let failingPath: String
    private let condition = NSCondition()
    private var entered = false
    private var released = false

    init(failingDirectory: URL) {
        failingPath = failingDirectory.standardizedFileURL.path
        super.init()
    }

    var didEnterFailingDirectory: Bool {
        condition.lock()
        defer { condition.unlock() }
        return entered
    }

    func releaseFailingDirectory() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }

    override func getFileList(from folderURL: URL) async throws -> [URL] { try await base.getFileList(from: folderURL) }
    override nonisolated func getFileSize(for url: URL) throws -> Int64 { try base.getFileSize(for: url) }

    override nonisolated func createDirectory(at url: URL) throws {
        try base.createDirectory(at: url)
    }

    /// Blocks the caller until released, then fails, simulating a destination
    /// whose setup hangs and then errors out.
    nonisolated func enterFailingDirectory() throws {
        condition.lock()
        entered = true
        condition.broadcast()
        while !released { condition.wait() }
        condition.unlock()
        throw NSError(domain: "OperationOwnershipTests", code: 41)
    }
}

private actor AsyncFlag {
    private(set) var value = false
    func set() { value = true }
}

private actor AsyncCounter {
    private(set) var value = 0
    func increment() { value += 1 }
}

private actor CoordinatorOperationGate {
    private var count = 0
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var startCount: Int { count }

    func startAndWait() async {
        count += 1
        guard !released else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

private final class BlockingFileOperationsService: FileOperationsService, @unchecked Sendable {
    private let gate = CoordinatorOperationGate()

    var startCount: Int { get async { await gate.startCount } }
    func release() async { await gate.release() }

    func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        await gate.startAndWait()
        return FileOperation(
            sourceURL: sourceURL,
            destinationURLs: destinationURLs,
            startTime: Date(),
            endTime: Date(),
            results: [],
            verificationMode: verificationMode,
            settings: settings,
            estimatedTotalBytes: estimatedTotalBytes
        )
    }

    func cancelOperation() {}
    func pauseOperation() async {}
    func resumeOperation() async {}
}

private final class OwnershipPlatformManager: PlatformManager {
    nonisolated let fileSystem: FileSystemService = FakeFileSystemService()
    nonisolated let checksum: ChecksumService = OwnershipChecksumService()
    nonisolated let fileOperations: FileOperationsService
    nonisolated let cameraDetection: CameraDetectionService = OwnershipCameraDetectionService()
    nonisolated let supportsDragAndDrop = false

    init(fileOperations: FileOperationsService) {
        self.fileOperations = fileOperations
    }

    func presentAlert(title: String, message: String) async {}
    func presentError(_ error: Error) async {}
    func openURL(_ url: URL) async -> Bool { false }
}

private final class OwnershipChecksumService: ChecksumService {
    func generateChecksum(
        for fileURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> String { "hash" }

    func verifyFileIntegrity(
        sourceURL: URL,
        destinationURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> VerificationResult {
        VerificationResult(
            sourceChecksum: "hash",
            destinationChecksum: "hash",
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

private final class OwnershipCameraDetectionService: CameraDetectionService {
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
