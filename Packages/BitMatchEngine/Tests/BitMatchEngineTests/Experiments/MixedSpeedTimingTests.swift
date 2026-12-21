#if os(macOS) && BITMATCH_OFFLOAD_PREVIEW && BITMATCH_TIMING
import CryptoKit
import Foundation
import Synchronization
import XCTest
@testable import BitMatchEngine

/// Local, opt-in measurement. The command and interpretation are in
/// docs/validation/transfer-methods.md. No external mount is needed.
final class MixedSpeedTimingTests: XCTestCase {
    private static let mib = 1024 * 1024
    private static func now() -> Double { ProcessInfo.processInfo.systemUptime }

    /// Share a rate limit across file workers on each simulated device.
    /// A slow lane cannot multiply its allowance by starting another file.
    private final class Pace: Sendable {
        private let interval: Double
        private let deadline = Mutex(0.0)
        init(_ milliseconds: Int) { interval = Double(milliseconds) / 1000 }

        func wait() async throws {
            guard interval > 0 else { return }
            let due = deadline.withLock { next in
                next = max(next, now()) + interval
                return next
            }
            try await Task.sleep(for: .seconds(max(0, due - now())))
        }
    }

    private struct Readings {
        var card = 0
        var relay = 0
        var writes = [0, 0, 0]
        var verified = Array(repeating: [String: Double](), count: 3)
    }

    private enum Failure: Error {
        case unexpectedPath, invalidResult, missingMeasurement, contentMismatch
    }

    private static func digest(_ url: URL) throws -> SHA256.Digest {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let data = try file.read(upToCount: mib), !data.isEmpty { hash.update(data: data) }
        return hash.finalize()
    }

    @MainActor
    func testVerifiedCompletionTimes() async throws {
        let environment = ProcessInfo.processInfo.environment
        let full = environment["BITMATCH_TIMING_SIZE"] == "full"
        let paced = environment["BITMATCH_TIMING_PACE"] != "none"
        let total = full ? 512 : 64
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("BitMatch-Timing-" + UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }

        let modes: [OffloadBuffering] = [.ordinary, .adaptive, .readAhead, .independent, .cascade]
        for count in [1, 8] {
            let card = root.appendingPathComponent("CARD-\(count)").resolvingSymlinksInPath()
            try fm.createDirectory(at: card, withIntermediateDirectories: false)
            var originals = [String: SHA256.Digest]()
            for index in 0..<count {
                let url = card.appendingPathComponent("C\(index).mov")
                var block = Data(count: Self.mib)
                block.withUnsafeMutableBytes { bytes in
                    if let address = bytes.baseAddress { arc4random_buf(address, bytes.count) }
                }
                try block.write(to: url, options: .withoutOverwriting)
                let handle = try FileHandle(forWritingTo: url)
                defer { try? handle.close() }
                try handle.seekToEnd()
                for _ in 1..<(total / count) { try handle.write(contentsOf: block) }
                try handle.synchronize()
                originals[url.lastPathComponent] = try Self.digest(url)
            }
            for (index, mode) in (modes + modes.reversed()).enumerated() {
                try await Self.measure(mode, index: index, paced: paced, card: card,
                                       expectedBytes: total * Self.mib, originals: originals)
            }
            for (file, hash) in originals {
                guard try Self.digest(card.appendingPathComponent(file)) == hash else { throw Failure.contentMismatch }
            }
        }
    }

    private static func measure(_ mode: OffloadBuffering, index: Int, paced: Bool, card: URL,
                                expectedBytes: Int, originals: [String: SHA256.Digest]) async throws {
        let fm = FileManager.default
        let job = card.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: job, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: job) }
        let destinations = (0..<3).map { job.appendingPathComponent("Drive-\($0)") }
        for dir in destinations { try fm.createDirectory(at: dir, withIntermediateDirectories: false) }
        let samples = Mutex(Readings())
        // The engine's adaptive timer covers the write syscall only. These
        // waits model scheduling pressure, never an observed bus speed.
        let clocks = (paced ? [30, 0, 21, 59] : [0, 0, 0, 0]).map(Pace.init)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.sourceDidRead = { url, data in
            if url.path.hasPrefix(card.path + "/") {
                samples.withLock { $0.card += data.count }
                try await clocks[0].wait()
            } else {
                guard url.path.hasPrefix(destinations[0].path + "/") else { throw Failure.unexpectedPath }
                samples.withLock { $0.relay += data.count }
            }
            return data
        }
        hooks.beforeWrite = { lane, _, _ in
            guard destinations.indices.contains(lane) else { throw Failure.unexpectedPath }
            samples.withLock { $0.writes[lane] += 1 }
            try await clocks[lane + 1].wait()
        }
        var settings = CameraLabelSettings()
        settings.offloadBuffering = mode
        let pipeline = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
            concurrency: { .init(copyWorkers: 2, verifyWorkers: 2) }, fanOutHooks: hooks)
        let start = now()
        let operation = try await pipeline.performFileOperation(
            sourceURL: card, destinationURLs: destinations, verificationMode: .standard,
            settings: settings, progressCallback: { _ in }, onFileResult: { row in
                guard row.success, row.verificationResult?.isValid == true,
                      let lane = destinations.firstIndex(where: { row.destinationURL.path.hasPrefix($0.path + "/") })
                else { return }
                samples.withLock { $0.verified[lane][row.sourceURL.lastPathComponent] = now() - start }
            })
        let finish = now() - start
        let results = samples.withLock { $0 }
        guard operation.results.count == originals.count * destinations.count, operation.liveEvidence != nil,
              operation.results.allSatisfy({ $0.success && !$0.wasReused && $0.verificationResult?.isValid == true })
        else { throw Failure.invalidResult }
        guard results.card == expectedBytes, results.relay == (mode == .cascade ? expectedBytes : 0),
              results.verified.allSatisfy({ Set($0.keys) == Set(originals.keys) }),
              results.writes.allSatisfy({ $0 > 0 }) else { throw Failure.missingMeasurement }
        for dir in destinations {
            for (file, hash) in originals {
                let copy = dir.appendingPathComponent(card.lastPathComponent).appendingPathComponent(file)
                guard try digest(copy) == hash else { throw Failure.contentMismatch }
            }
        }
        let complete = results.verified.compactMap { $0.values.max() }
        guard let first = complete.min(), complete.count == destinations.count else {
            throw Failure.missingMeasurement
        }
        let json: [String: Any] = [
            "index": index, "mode": String(describing: mode), "paced": paced, "clips": originals.count,
            "cardBytes": results.card, "relayBytes": results.relay, "writes": results.writes,
            "clipTimes": results.verified, "driveTimes": complete, "first": first, "finish": finish
        ]
        let data = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        print("OFFLOAD_TIMING " + String(decoding: data, as: UTF8.self))
    }
}
#endif
