#if os(macOS)
import CryptoKit
import Darwin
import Foundation
import XCTest
import Synchronization
@testable import BitMatchEngine

/// Real destination filesystems; failures are injected only into marked fixtures.
final class MountedFilesystemFaultTests: XCTestCase {
    private var source: URL!
    private var destination: URL!
    private var ownedDestination: PinnedDestinationDirectory?
    private var scratch: URL!
    private let original = Data(repeating: 0x47, count: 65536)

    override func setUpWithError() throws {
        guard let path = ProcessInfo.processInfo.environment["BITMATCH_FAULT_MATRIX_MOUNT"],
              let expected = ProcessInfo.processInfo.environment["BITMATCH_FAULT_MATRIX_TYPE"] else {
            throw XCTSkip("Run Scripts/test-filesystem-fault-matrix.sh")
        }
        let mount = URL(fileURLWithPath: path)
        var marker = stat()
        guard lstat(mount.appendingPathComponent(".bitmatch-fault-owned").path, &marker) == 0,
              marker.st_mode & S_IFMT == S_IFREG, marker.st_size == 0 else {
            throw NSError(domain: "FaultFixtureOwnership", code: 1)
        }
        var info = statfs()
        guard statfs(mount.path, &info) == 0 else { throw POSIXError(.ENODEV) }
        let actual = withUnsafeBytes(of: info.f_fstypename) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        print("MOUNTED_FAULT_MATRIX f_fstypename=\(actual)")
        guard actual == expected else { throw NSError(domain: "FaultFixtureFilesystem", code: 2) }
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("bitmatch-real-fault-\(UUID())")
        source = scratch.appendingPathComponent("Card")
        destination = mount.appendingPathComponent("fault-\(UUID())")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        var created = stat()
        guard lstat(destination.path, &created) == 0, created.st_mode & S_IFMT == S_IFDIR else {
            throw NSError(domain: "FaultFixtureOwnership", code: 4)
        }
        do {
            ownedDestination = try PinnedDestinationDirectory.open(destination: destination, rootComponents: [], createMissing: false)
        } catch {
            // Nothing has been written yet. Only remove the same empty folder.
            var current = stat()
            if lstat(destination.path, &current) == 0, current.st_dev == created.st_dev,
               current.st_ino == created.st_ino, current.st_mode & S_IFMT == S_IFDIR {
                _ = rmdir(destination.path)
            }
            throw error
        }
        try original.write(to: source.appendingPathComponent("clip.bin"))
        try Data([1, 2, 3]).write(to: source.appendingPathComponent("sidecar.bin"))
    }

    override func tearDownWithError() throws {
        if let scratch { try FileManager.default.removeItem(at: scratch) }
        defer { ownedDestination = nil }
        if let destination, let ownedDestination {
            guard ownedDestination.logicalRootStillMatchesPinnedDirectory() else {
                throw NSError(domain: "FaultFixtureOwnership", code: 3)
            }
            try FileManager.default.removeItem(at: destination)
        }
    }

    /// Filesystems without hard links (FAT, and network shares such as SMB)
    /// publish by writing the final name directly under a visible status marker.
    func testDirectPublicationFilesystemsAndHandoff() async throws {
        let filesystem = ProcessInfo.processInfo.environment["BITMATCH_FAULT_MATRIX_TYPE"]
        guard ["exfat", "msdos", "smbfs"].contains(filesystem ?? "") else {
            throw XCTSkip("This handoff exercises mounted exFAT, FAT32 and SMB only")
        }
        let directoryFD = Darwin.open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(directoryFD, 0)
        guard directoryFD >= 0 else { return }
        defer { _ = Darwin.close(directoryFD) }
        guard filesystem != "smbfs" || PinnedDestinationDirectory.hardLinkSupport(directoryFD: directoryFD) == false else {
            throw XCTSkip("This share does not explicitly advertise a lack of hard links")
        }
        let probeName = "status-flush-probe-\(UUID().uuidString).txt"
        let probeFD = probeName.withCString {
            openat(directoryFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        XCTAssertGreaterThanOrEqual(probeFD, 0)
        guard probeFD >= 0 else { return }
        defer {
            _ = Darwin.close(probeFD)
            try? FileManager.default.removeItem(at: destination.appendingPathComponent(probeName))
        }
        let probeBytes = Data("visible incomplete warning".utf8)
        XCTAssertEqual(probeBytes.withUnsafeBytes { Darwin.write(probeFD, $0.baseAddress, $0.count) }, probeBytes.count)
        let fullSync = fcntl(probeFD, F_FULLFSYNC)
        let fullError = fullSync == 0 ? 0 : errno
        let fileSync = fsync(probeFD)
        let fileError = fileSync == 0 ? 0 : errno
        let rootSync = fsync(directoryFD)
        let rootError = rootSync == 0 ? 0 : errno
        print("MOUNTED_FAULT_MATRIX \(filesystem ?? "unknown") marker F_FULLFSYNC rc=\(fullSync) errno=\(fullError); marker fsync rc=\(fileSync) errno=\(fileError); root fsync rc=\(rootSync) errno=\(rootError)")
        XCTAssertEqual(fileSync, 0)
        XCTAssertEqual(rootSync, 0)

        let operation = try await run(destination, mode: .standard)
        XCTAssertEqual(operation.results.count, 2)
        XCTAssertTrue(operation.results.allSatisfy {
            $0.success && $0.verificationResult?.isValid == true
        }, "\(filesystem ?? "unknown"): \(operation.results.map { String(describing: $0.error) })")

        let output = SafetyValidator.resolvedDestinationRoot(
            source: source, destination: destination, settings: CameraLabelSettings()
        )
        let statuses = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
            .filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
        XCTAssertEqual(statuses.count, 1)
        let status = try XCTUnwrap(statuses.first)
        XCTAssertEqual(TransferStatusMarker.validatedStatus(
            at: status, relativePath: status.lastPathComponent
        ), .filesVerified)

        let handoff = TransferCompletion.ascmhlPlan(
            results: operation.results, sourceFiles: operation.sourceManifest,
            destinations: [destination], source: source, settings: CameraLabelSettings()
        )
        XCTAssertEqual(handoff.jobs.count, 1)
        XCTAssertTrue(handoff.issues.isEmpty)
        let issues = try TransferCompletion.writeASCMHL(
            handoff.jobs, planIssues: handoff.issues, startTime: operation.startTime,
            source: source, toolVersion: "fat-family-probe", progress: { _ in }
        )
        XCTAssertTrue(issues.isEmpty, "\(filesystem ?? "unknown") handoff: \(issues)")
        XCTAssertEqual(TransferStatusMarker.validatedStatus(
            at: status, relativePath: status.lastPathComponent
        ), .filesVerified)
    }

    /// A mounted FAT-family volume can change the file ID on rename or
    /// refuse exclusive rename. In either case the bad bytes must survive
    /// and nothing may be reported verified without a fresh good readback.
    func testNestedReadbackMismatchAndSingleRecopy() async throws {
        let filesystem = try XCTUnwrap(ProcessInfo.processInfo.environment["BITMATCH_FAULT_MATRIX_TYPE"])
        let fd = Darwin.open(destination.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.close(fd) }
        let direct = ["msdos", "exfat"].contains(filesystem)
            || (filesystem == "smbfs" && PinnedDestinationDirectory.hardLinkSupport(directoryFD: fd) == false)
        let path = "DCIM/100CAM/clip.mxf"
        let media = source.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: media.deletingLastPathComponent(), withIntermediateDirectories: true)
        try original.write(to: media, options: .withoutOverwriting)
        for pipelined in [false, true] {
            for repeatFault in [false, true] {
                let target = try freshDestination("readback-\(pipelined)-\(repeatFault)")
                let reads = Mutex(0)
                let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { url, data in
                    guard url.lastPathComponent == "clip.mxf" else { return data }
                    let count = reads.withLock { $0 += 1; return $0 }
                    if count == 1 { return Data(repeating: 0x28, count: data.count) }
                    return repeatFault ? Data(repeating: 0x29, count: data.count) : data
                })
                let pipeline = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                    pipelinedVerification: pipelined, fanOutHooks: hooks)
                let op = try await run(target, mode: .thorough, service: pipeline)
                let root = SafetyValidator.resolvedDestinationRoot(source: source, destination: target, settings: .init())
                let file = root.appendingPathComponent(path)
                let marked = file.appendingPathExtension("bitmatch-failed")
                let rows = op.results.filter { $0.sourceURL.lastPathComponent == "clip.mxf" }
                XCTAssertEqual(rows.count, 1)
                let row = try XCTUnwrap(rows.first)
                XCTAssertEqual(try Data(contentsOf: media), original)
                XCTAssertTrue(op.results.filter { $0.sourceURL.lastPathComponent != "clip.mxf" }.allSatisfy(\.success))
                let firstBad = Data(repeating: 0x28, count: original.count)
                if row.recopyOutcome != nil {
                    XCTAssertEqual(reads.withLock { $0 }, 2)
                    XCTAssertEqual(try Data(contentsOf: marked), firstBad)
                    XCTAssertEqual(try Data(contentsOf: file), repeatFault ? Data(repeating: 0x29, count: original.count) : original)
                    XCTAssertEqual(row.recopyOutcome, repeatFault ? "stillFailed" : "recovered")
                    XCTAssertEqual(row.failedOutputMarking, repeatFault ? "nameOccupied" : "marked")
                    XCTAssertEqual(row.success, !repeatFault)
                } else {
                    XCTAssertEqual(reads.withLock { $0 }, 1)
                    XCTAssertNotEqual(filesystem, "apfs", "The APFS control must exercise the automatic re-copy")
                    XCTAssertTrue(["exclusiveRenameUnavailable", "swapped"].contains(row.failedOutputMarking ?? ""))
                    XCTAssertFalse(row.success)
                    XCTAssertFalse(FileManager.default.fileExists(atPath: marked.path))
                    XCTAssertEqual(try Data(contentsOf: file), firstBad)
                }
                XCTAssertEqual(row.verificationResult?.isValid, row.success)
                let verdict = TransferCompletion.verdict(rows: TransferCompletion.rows(from: op), sourceFiles: op.sourceManifest,
                    destinations: [target], source: source, settings: .init(), mode: .thorough,
                    generateASCMHL: false, handoffIssues: [], reportIssue: nil, project: .init(didPersist: true, locallySafe: nil))
                XCTAssertEqual(verdict.success, row.success)
                let markers = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
                XCTAssertEqual(markers.count, direct ? 1 : 0)
                if let marker = markers.first {
                    XCTAssertEqual(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent),
                                   row.success ? .filesVerified : .incomplete)
                }
                print("MOUNTED_READBACK pipelined=\(pipelined) repeat=\(repeatFault) marking=\(row.failedOutputMarking ?? "none") recopy=\(row.recopyOutcome ?? "none")")
            }
        }
    }

    /// Even on the SMB job only the ENOTCONN is synthetic. Writes,
    /// conflict checks and verification still use the mounted filesystem.
    func testInterruptedDirectFileIsPreservedWhenTheShareReturns() async throws {
        let fs = ProcessInfo.processInfo.environment["BITMATCH_FAULT_MATRIX_TYPE"] ?? ""
        guard ["smbfs", "exfat", "msdos"].contains(fs) else { throw XCTSkip("Direct mounts only") }
        let fd = Darwin.open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { _ = Darwin.close(fd) }
        if fs == "smbfs" && PinnedDestinationDirectory.hardLinkSupport(directoryFD: fd) != false {
            throw XCTSkip("This share does not explicitly lack hard links")
        }
        let chunk = 4 * 1024 * 1024
        let content = Data(repeating: 0x45, count: chunk) + Data([0xff, 0xa0, 0x98])
        let cardFile = source.appendingPathComponent("clip.bin")
        try content.write(to: cardFile)
        let before = try freshDestination("dropped")
        let service = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
            fanOutHooks: .init(beforeWrite: { _, _, index in
                if index == 1 { throw POSIXError(.ENOTCONN) }
            }))
        let cut = try await run(before, mode: .standard, service: service)
        XCTAssertTrue(cut.results.contains { $0.sourceURL.lastPathComponent == "clip.bin" && !$0.success })
        let old = SafetyValidator.resolvedDestinationRoot(source: source, destination: before, settings: .init())
        let clip = old.appendingPathComponent("clip.bin")
        let partial = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)
            .first { $0.lastPathComponent.hasPrefix("clip.bin.") && $0.pathExtension == "bitmatch-failed" })
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.path))
        let marker = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: old, includingPropertiesForKeys: nil)
            .first { TransferStatusMarker.hasExactName($0.lastPathComponent) })
        let saved = try Data(contentsOf: marker)
        XCTAssertEqual(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent), .incomplete)
        XCTAssertEqual(try Data(contentsOf: partial), content.prefix(chunk))
        // The drive is still there: Retry completes beside the half copy.
        let retried = try await run(before, mode: .standard)
        XCTAssertEqual(retried.results.count, 2)
        XCTAssertTrue(retried.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        XCTAssertEqual(try Data(contentsOf: clip), content)
        // A crash or a lost drive leaves the half copy at the clip's name.
        // BitMatch cannot tell whose it is, so it stays.
        try FileManager.default.removeItem(at: clip)
        try content.prefix(chunk).write(to: clip)
        let conflict = try await run(before, mode: .standard)
        XCTAssertTrue(conflict.results.contains { $0.sourceURL.lastPathComponent == "clip.bin" && !$0.success })
        XCTAssertEqual(try Data(contentsOf: clip), content.prefix(chunk))
        let fresh = try freshDestination("fresh")
        let completed = try await run(fresh, mode: .standard)
        XCTAssertEqual(completed.results.count, 2)
        XCTAssertTrue(completed.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        let new = SafetyValidator.resolvedDestinationRoot(source: source, destination: fresh, settings: .init())
        XCTAssertEqual(try Data(contentsOf: new.appendingPathComponent("clip.bin")), content)
        XCTAssertEqual(try Data(contentsOf: cardFile), content)
        XCTAssertEqual(try Data(contentsOf: partial), content.prefix(chunk))
        XCTAssertEqual(try Data(contentsOf: marker), saved)
    }

    func testConflictingFilePreservedAcrossModes() async throws {
        for mode in VerificationMode.allCases {
            let root = try freshDestination(mode.rawValue)
            let copied = SafetyValidator.resolvedDestinationRoot(source: source, destination: root, settings: CameraLabelSettings())
            try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: true)
            let sentinel = Data(repeating: 0x99, count: original.count)
            let existing = copied.appendingPathComponent("clip.bin")
            try sentinel.write(to: existing)
            let op = try await run(root, mode: mode)
            XCTAssertTrue(op.results.contains { !$0.success }, "\(mode): conflict cannot be safe")
            XCTAssertEqual(try Data(contentsOf: existing), sentinel)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
        }
    }

    func testDestinationRemovedAfterPreflightFailsClosedAcrossModes() async throws {
        for mode in VerificationMode.allCases {
            let root = try freshDestination(mode.rawValue)
            let service = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                destinationSetupHook: { try FileManager.default.removeItem(at: $0) })
            let op = try await run(root, mode: mode, service: service)
            XCTAssertEqual(op.results.count, 2)
            XCTAssertTrue(op.results.allSatisfy { !$0.success })
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
        }
    }

    func testDestinationReplacedByFileAfterPreflightFailsClosedAcrossModes() async throws {
        for mode in VerificationMode.allCases {
            let root = try freshDestination(mode.rawValue)
            let service = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                destinationSetupHook: { url in
                    try FileManager.default.removeItem(at: url)
                    try Data("do not overwrite".utf8).write(to: url)
                })
            let op = try await run(root, mode: mode, service: service)
            XCTAssertTrue(op.results.allSatisfy { !$0.success })
            XCTAssertEqual(try Data(contentsOf: root), Data("do not overwrite".utf8))
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
        }
    }

    func testOneRemovedDestinationDoesNotInvalidateGoodCopiesAcrossModes() async throws {
        for mode in VerificationMode.allCases {
            let good = try freshDestination("good-" + mode.rawValue)
            let bad = try freshDestination("bad-" + mode.rawValue)
            let service = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                destinationSetupHook: { if $0.lastPathComponent.hasPrefix("bad-") { try FileManager.default.removeItem(at: $0) } })
            let op = try await service.performFileOperation(sourceURL: source, destinationURLs: [good, bad],
                verificationMode: mode, settings: CameraLabelSettings(), estimatedTotalBytes: nil,
                progressCallback: { _ in }, onFileResult: nil)
            XCTAssertEqual(op.results.count, 4)
            XCTAssertEqual(op.results.filter(\.success).count, 2)
            XCTAssertEqual(op.results.filter { !$0.success }.count, 2)
            let copied = SafetyValidator.resolvedDestinationRoot(source: source, destination: good, settings: CameraLabelSettings())
            XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("clip.bin")), original)
        }
    }

    func testPreCancelledTransferThrowsAcrossModes() async throws {
        for mode in VerificationMode.allCases {
            let root = try freshDestination(mode.rawValue)
            let card = source!
            let task = Task.detached {
                while !Task.isCancelled { await Task.yield() }
                return try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .performFileOperation(sourceURL: card, destinationURLs: [root], verificationMode: mode,
                        settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
            }
            task.cancel()
            do { _ = try await task.value; XCTFail("Cancelled transfer returned success") }
            catch is CancellationError { }
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
        }
    }

    func testExistingIncompleteMHLNeverOverwritten() throws {
        let media = destination.appendingPathComponent("clip.bin")
        try original.write(to: media)
        let history = destination.appendingPathComponent("ascmhl")
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        let sentinel = history.appendingPathComponent("incomplete.txt")
        try Data("preserve history".utf8).write(to: sentinel)
        XCTAssertThrowsError(try ASCMHLGenerator.generateInitialHistory(destinationURL: destination,
            files: [verifiedFile()], startTime: Date(), toolVersion: "matrix"))
        XCTAssertEqual(try Data(contentsOf: sentinel), Data("preserve history".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: history.appendingPathComponent("ascmhl_chain.xml").path))
    }

    func testTruncatedDestinationCannotPublishMHL() throws {
        try Data(original.prefix(100)).write(to: destination.appendingPathComponent("clip.bin"))
        XCTAssertThrowsError(try ASCMHLGenerator.generateInitialHistory(destinationURL: destination,
            files: [verifiedFile()], startTime: Date(), toolVersion: "matrix"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("ascmhl/ascmhl_chain.xml").path))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
    }

    func testWriteFlushCloseAndPublishErrorsIsolateTheBadDestination() async throws {
        for mode in VerificationMode.allCases {
            for stage in ["write-full", "flush-io", "close-io", "publish-denied"] {
                let good = try freshDestination("good-\(mode.rawValue)-\(stage)")
                let bad = try freshDestination("bad-\(mode.rawValue)-\(stage)")
                var hooks = DestinationWriter.FanOutHooks()
                switch stage {
                case "write-full": hooks.beforeWrite = { index, _, _ in if index == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) } }
                case "flush-io": hooks.beforeFlush = { index, _ in if index == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) } }
                case "close-io": hooks.beforeClose = { index, _ in if index == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) } }
                default: hooks.beforePublish = { index, _ in if index == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES)) } }
                }
                let op = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
                    .performFileOperation(sourceURL: source, destinationURLs: [good, bad], verificationMode: mode,
                        settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
                XCTAssertEqual(op.results.count, 4, stage)
                XCTAssertEqual(op.results.filter(\.success).count, 2, stage)
                XCTAssertEqual(op.results.filter { !$0.success }.count, 2, stage)
                let copied = SafetyValidator.resolvedDestinationRoot(source: source, destination: good, settings: CameraLabelSettings())
                XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("clip.bin")), original)
                XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
                try assertNoTemporaryFiles(bad)
            }
        }
    }

    func testVerificationReadErrorsNeverMakeTheBadDestinationVerified() async throws {
        for mode in [VerificationMode.standard, .thorough, .paranoid] {
            let good = try freshDestination("good-" + mode.rawValue)
            let bad = try freshDestination("bad-" + mode.rawValue)
            let hooks = DestinationWriter.FanOutHooks(beforeDestinationRead: { index, _ in
                if index == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            })
            let op = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
                .performFileOperation(sourceURL: source, destinationURLs: [good, bad], verificationMode: mode,
                    settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
            XCTAssertEqual(op.results.count, 4)
            XCTAssertEqual(op.results.filter(\.success).count, 2)
            XCTAssertEqual(op.results.filter { !$0.success }.count, 2)
            XCTAssertEqual(op.results.filter { $0.verificationResult?.isValid == true }.count, 2)
            XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
        }
    }

    func testCancellationDuringWriteOrVerificationPropagatesAndCleansTemps() async throws {
        for mode in VerificationMode.allCases {
            for stage in ["write", "verification"] where stage != "verification" || mode != .quick {
                let root = try freshDestination("\(mode.rawValue)-\(stage)")
                var hooks = DestinationWriter.FanOutHooks()
                if stage == "write" { hooks.beforeWrite = { _, _, _ in throw CancellationError() } }
                else { hooks.beforeDestinationRead = { _, _ in throw CancellationError() } }
                do {
                    _ = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
                        .performFileOperation(sourceURL: source, destinationURLs: [root], verificationMode: mode,
                            settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
                    XCTFail("Interrupted \(stage) returned an operation")
                } catch is CancellationError { }
                try assertNoTemporaryFiles(root)
                XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("clip.bin")), original)
            }
        }
    }

    private func assertNoTemporaryFiles(_ root: URL) throws {
        guard let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return XCTFail("Unable to inspect fixture cleanup") }
        for case let url as URL in files {
            XCTAssertFalse(url.lastPathComponent.hasPrefix(".bitmatch.tmp."), "Leaked temporary file")
        }
    }

    func testManyTinyDeepTreeAndLargeFilePayloadsThroughMHL() async throws {
        for workload in ["many-tiny", "deep-tree", "large-file"] {
            let card = scratch.appendingPathComponent(workload)
            try FileManager.default.createDirectory(at: card, withIntermediateDirectories: true)
            var expected: [String: String] = [:]
            let files: [(String, Data)]
            if workload == "many-tiny" {
                files = (0..<1000).map { ("file-\($0).bin", Data(repeating: UInt8(truncatingIfNeeded: $0), count: $0 % 65)) }
            } else if workload == "deep-tree" {
                files = (1...24).map { depth in
                    (Array(repeating: "Nested Folder", count: depth).joined(separator: "/") + "/日本語 café.bin", Data(repeating: UInt8(depth), count: 1024))
                }
            } else {
                files = [("large.bin", Data(repeating: 0x6A, count: 64 * 1024 * 1024)), ("empty.bin", Data())]
            }
            for (relative, bytes) in files {
                let url = card.appendingPathComponent(relative)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try bytes.write(to: url)
                expected[relative] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
            for mode in [VerificationMode.standard, .paranoid] {
                let root = try freshDestination("\(workload)-\(mode.rawValue)")
                let operation = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared)
                    .performFileOperation(sourceURL: card, destinationURLs: [root], verificationMode: mode,
                        settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
                XCTAssertEqual(operation.results.count, expected.count, workload)
                XCTAssertTrue(operation.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true }, workload)
                let plan = TransferCompletion.ascmhlPlan(results: operation.results, sourceFiles: operation.sourceManifest,
                    destinations: [root], source: card, settings: CameraLabelSettings())
                XCTAssertTrue(plan.issues.isEmpty)
                let issues = try TransferCompletion.writeASCMHL(plan.jobs, planIssues: plan.issues,
                    startTime: operation.startTime, source: card, toolVersion: "payload-matrix")
                XCTAssertTrue(issues.isEmpty, "\(workload): \(issues)")
                let copied = SafetyValidator.resolvedDestinationRoot(source: card, destination: root, settings: CameraLabelSettings())
                XCTAssertTrue(FileManager.default.fileExists(atPath: copied.appendingPathComponent("ascmhl/ascmhl_chain.xml").path))
                for (relative, digest) in expected {
                    for base in [card, copied] {
                        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: base.appendingPathComponent(relative))).map { String(format: "%02x", $0) }.joined(), digest)
                    }
                }
                print("PAYLOAD_CASE \(workload) \(mode.rawValue) files=\(expected.count)")
            }
        }
    }

    private func verifiedFile() -> ASCMHLGenerator.VerifiedFile {
        .init(relativePath: "clip.bin", size: Int64(original.count),
            expectedSHA256: SHA256.hash(data: original).map { String(format: "%02x", $0) }.joined())
    }

    private func freshDestination(_ name: String) throws -> URL {
        let url = destination.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func run(_ root: URL, mode: VerificationMode, service: TransferPipeline? = nil) async throws -> FileOperation {
        try await (service ?? TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared))
            .performFileOperation(sourceURL: source, destinationURLs: [root], verificationMode: mode,
                settings: CameraLabelSettings(), estimatedTotalBytes: nil, progressCallback: { _ in }, onFileResult: nil)
    }
}
#endif
