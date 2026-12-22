#if os(macOS) && DEBUG && BITMATCH_EXPERIMENTAL_DIT
import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import BitMatchEngine

/// A real card-to-three-volumes copy on four private images. All images
/// share a physical host, so this cannot establish backup independence.
final class MixedVolumeCopyTests: XCTestCase {
    func testThreeFilesystemsAndOneLostBackup() async throws {
        guard ProcessInfo.processInfo.environment["BITMATCH_RECONNECT_IMAGES"] == "1" else {
            throw XCTSkip("Set BITMATCH_RECONNECT_IMAGES=1 to create disposable disk images")
        }
        let fm = FileManager.default
        let scratch = fm.temporaryDirectory.appendingPathComponent("bitmatch-three-\(UUID())")
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false)
        var images: [DiskImage] = []
        defer {
            for image in images.reversed() {
                do { try image.detach() } catch { XCTFail("Could not detach private image \(error)") }
            }
            if images.allSatisfy({ !$0.mounted }) { try? fm.removeItem(at: scratch) }
        }
        for (i, fs) in ["FAT32", "APFS", "ExFAT", "FAT32"].enumerated() {
            let image = try DiskImage(scratch: scratch, name: "image\(i)", fs: fs, volname: "BM\(i)",
                                      size: i == 0 ? "96m" : "1200m")
            images.append(image)
            try image.attach()
        }
        let source = images[0].mount.appendingPathComponent("A018")
        let media = source.appendingPathComponent("DCIM/001/clip.mov")
        try fm.createDirectory(at: media.deletingLastPathComponent(), withIntermediateDirectories: true)
        let block = AdaptiveWriteWindow.chunkLimit
        let original = Data(repeating: 0x32, count: block) + Data(repeating: 0x76, count: block + 191)
        try original.write(to: media, options: .withoutOverwriting)
        let expected = SHA256.hash(data: original)
        let saved = Mutex<PartialCheckpoint?>(nil)
        var interruptedRoot: URL?
        for pass in ["ordinary", "window", "drop", "cascade", "cascadeExFAT", "cascadeFAT32", "queuedDrop", "resume"] {
            let interrupted = pass == "drop" || pass == "queuedDrop"
            let windowed = pass == "window" || pass == "drop"
            let cascade = pass.hasPrefix("cascade")
            let apfs = pass == "cascadeExFAT" ? 1 : pass == "cascadeFAT32" ? 2 : 0
            var backups = images.dropFirst().map { $0.mount.appendingPathComponent(pass) }
            if apfs != 0 { backups.swapAt(0, apfs) }
            for backup in backups { try fm.createDirectory(at: backup, withIntermediateDirectories: false) }
            let bytes = Mutex(0)
            let windowCount = Mutex(0)
            var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { file, data in
                if file.lastPathComponent == "clip.mov" { bytes.withLock { $0 += data.count } }
                return data
            }, beforeWrite: { index, _, chunk in
                if index == 1 {
                    if interrupted && chunk == 1 { throw POSIXError(.ENOTCONN) }
                    try await Task.sleep(for: .milliseconds(12))
                }
            })
            if cascade || pass == "queuedDrop" {
                hooks.useIndependentWriters = true
                hooks.useVerifiedRelay = cascade
            }
            if pass == "queuedDrop" {
                hooks.checkpointStride = Int64(block)
                hooks.saveCheckpoint = { index, ticket in
                    if index == 1 { saved.withLock { $0 = ticket } }
                }
            }
            if pass == "resume" {
                let ticket = try XCTUnwrap(saved.withLock { $0 })
                let old = try XCTUnwrap(interruptedRoot)
                hooks.readCheckpoint = { path in
                    guard path == ticket.path else { return nil }
                    return (ticket, try .open(destination: old, rootComponents: [], createMissing: false))
                }
            }
            if windowed {
                hooks.experimentalWindow = { sample in
                    if sample.chunks > 1 { windowCount.withLock { $0 += 1 } }
                }
            }
            let service = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
            let operation = try await service.performFileOperation(sourceURL: source, destinationURLs: backups,
                verificationMode: .standard, settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            let clips = operation.results.filter { $0.sourceURL.lastPathComponent == "clip.mov" }
            XCTAssertEqual(clips.count, 3)
            XCTAssertEqual(clips.filter { $0.success && $0.verificationResult?.isValid == true }.count,
                           interrupted ? 2 : 3)
            let expectedPayload = cascade ? 2 * original.count : original.count - (pass == "resume" ? block : 0)
            XCTAssertEqual(bytes.withLock { $0 }, expectedPayload, pass)
            XCTAssertEqual(windowCount.withLock { $0 }, windowed ? 1 : 0)
            for (index, backup) in backups.enumerated() {
                let root = SafetyValidator.resolvedDestinationRoot(source: source, destination: backup, settings: .init())
                let data = try Data(contentsOf: root.appendingPathComponent("DCIM/001/clip.mov"))
                let dropped = index == 1 && interrupted
                if dropped && pass == "queuedDrop" { interruptedRoot = root }
                if dropped { XCTAssertEqual(data, original.prefix(block)) }
                else { XCTAssertEqual(SHA256.hash(data: data), expected) }
                let markers = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
                XCTAssertEqual(markers.count, index == apfs ? 0 : 1)
                for marker in markers {
                    XCTAssertEqual(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent),
                                   dropped ? .incomplete : .filesVerified)
                }
            }
            XCTAssertEqual(try Data(contentsOf: media), original)
            if let old = interruptedRoot {
                XCTAssertEqual(try Data(contentsOf: old.appendingPathComponent("DCIM/001/clip.mov")), original.prefix(block))
                let marker = try XCTUnwrap(saved.withLock { $0?.marker })
                XCTAssertEqual(TransferStatusMarker.validatedStatus(at: old.appendingPathComponent(marker),
                    relativePath: marker), .incomplete)
            }
            print("MIXED_VOLUME \(pass) source payload \(bytes.withLock { $0 }) windows \(windowCount.withLock { $0 })")
        }

        // Lose the primary warning after readback, while its bytes feed two
        // followers. The atomic target must take its copy from the card, and
        // the direct target must not receive the final block.
        let targets = [2, 1, 3].map { images[$0].mount.appendingPathComponent("lostMarker") }
        for target in targets { try fm.createDirectory(at: target, withIntermediateDirectories: false) }
        let primary = SafetyValidator.resolvedDestinationRoot(source: source, destination: targets[0], settings: .init())
        let removed = Mutex(false)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        hooks.useIndependentWriters = true
        hooks.sourceDidRead = { url, data in
            if url.lastPathComponent == "clip.mov", url.path.hasPrefix(primary.path + "/"),
               !removed.withLock({ $0 }) {
                let warning = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: primary,
                    includingPropertiesForKeys: nil).first { TransferStatusMarker.hasExactName($0.lastPathComponent) })
                try FileManager.default.removeItem(at: warning)
                removed.withLock { $0 = true }
            }
            return data
        }
        let engine = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
        let op = try await engine.performFileOperation(sourceURL: source, destinationURLs: targets,
            verificationMode: .standard, settings: .init(), progressCallback: { _ in }, onFileResult: nil)
        XCTAssertTrue(removed.withLock { $0 })
        XCTAssertNil(op.liveEvidence)
        let rows = op.results.filter { $0.sourceURL.lastPathComponent == "clip.mov" }
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows.filter(\.success).count <= 2)
        for (index, target) in targets.enumerated().dropFirst() {
            let root = SafetyValidator.resolvedDestinationRoot(source: source, destination: target, settings: .init())
            let url = root.appendingPathComponent("DCIM/001/clip.mov")
            let row = try XCTUnwrap(rows.first { $0.destinationURL.standardizedFileURL == url.standardizedFileURL })
            if index == 1 {
                // Nothing was published here, so the card supplied the copy.
                XCTAssertTrue(row.success)
                XCTAssertEqual(row.verificationResult?.isValid, true)
                XCTAssertEqual(try Data(contentsOf: url), original)
            } else {
                // Its partial file already has the final name: never rewritten.
                XCTAssertFalse(row.success)
                XCTAssertNotEqual(row.verificationResult?.isValid, true)
                XCTAssertEqual(row.failureReason, "destinationUnavailable")
                XCTAssertLessThan(try Data(contentsOf: url).count, original.count)
                let marker = try XCTUnwrap(fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .first { TransferStatusMarker.hasExactName($0.lastPathComponent) })
                XCTAssertEqual(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent),
                               .incomplete)
            }
        }
        XCTAssertEqual(try Data(contentsOf: media), original)
    }
}
#endif
