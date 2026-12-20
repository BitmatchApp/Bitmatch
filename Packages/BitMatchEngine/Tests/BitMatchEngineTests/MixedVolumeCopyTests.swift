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
        for pass in ["ordinary", "window", "drop", "cascade", "queuedDrop", "resume"] {
            let interrupted = pass == "drop" || pass == "queuedDrop"
            let windowed = pass == "window" || pass == "drop"
            let backups = images.dropFirst().map { $0.mount.appendingPathComponent(pass) }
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
            if pass == "cascade" || pass == "queuedDrop" {
                hooks.independentWritersLab = true
                hooks.cascadeLab = pass == "cascade"
            }
            if pass == "queuedDrop" {
                hooks.checkpointStrideLab = Int64(block)
                hooks.checkpointLab = { index, ticket in
                    if index == 1 { saved.withLock { $0 = ticket } }
                }
            }
            if pass == "resume" {
                let ticket = try XCTUnwrap(saved.withLock { $0 })
                let old = try XCTUnwrap(interruptedRoot)
                hooks.resumeLab = { path in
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
            let expectedPayload = pass == "cascade" ? 2 * original.count : original.count - (pass == "resume" ? block : 0)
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
                XCTAssertEqual(markers.count, index == 0 ? 0 : 1)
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
    }
}
#endif
