#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Foundation

/// One choice per run. Neither a preset nor a durable recovery instruction.
public enum OffloadBuffering: Sendable, Equatable {
    case ordinary, adaptive, readAhead, independent, cascade

    func eligible(mode: VerificationMode, destinations: Int) -> Self {
        mode == .standard && destinations >= 2 ? self : .ordinary
    }

    // Bound the whole run, even for an explicit 16-worker preference.
    // At most 64 MiB of batch payload on Mac, 32 MiB on mobile.
    func copyWorkers(_ planned: Int) -> Int {
        guard self != .ordinary else { return planned }
        #if os(macOS)
        return min(planned, 4)
        #else
        return min(planned, 2)
        #endif
    }
}

/// One fan-out file. One immutable batch is shared across
/// the writers. A fast drive may advance independently inside the batch.
/// The structured task group drains all lanes before the next allocation.
struct AdaptiveWriteWindow {
    struct Sample: Sendable {
        let firstIndex: Int
        let chunks: Int
        let bytes: Int
        let destinations: Int
    }
    typealias Observer = @Sendable (Sample) -> Void
    static let chunkLimit = 4 * 1024 * 1024
    static let byteLimit = 4 * chunkLimit

    private(set) var depth = 2
    private var pending = [Data]()
    private var bytes = 0
    var isDrained: Bool { pending.isEmpty && bytes == 0 }

    mutating func take(_ chunk: Data, last: Bool, lanes: Int) throws -> [Data]? {
        // The caller limits each read to chunkLimit. Bound both the bytes
        // and the number of buffers, even if a provider returns short reads.
        guard !chunk.isEmpty, chunk.count <= Self.chunkLimit, lanes > 0 else {
            throw FileOperationError.unsafeOperation("Invalid experimental transfer window.")
        }
        pending.append(chunk)
        bytes += chunk.count
        guard last || lanes < 2 || pending.count >= depth || bytes > Self.byteLimit - Self.chunkLimit
        else { return nil }
        defer { pending = []; bytes = 0 }
        return pending
    }

    mutating func observe(seconds: [Double], lostLane: Bool) {
        guard !lostLane, seconds.count >= 2, let low = seconds.min(), let high = seconds.max(),
              low > 0, high.isFinite else {
            depth = 1
            return
        }
        // Only increase buffering for a sustained, measurable difference.
        // Re-evaluate after each drain, including when running one chunk.
        if high > low * 1.8 && high - low > 0.002 {
            depth = min(Self.byteLimit / Self.chunkLimit, depth + 1)
        } else if high < low * 1.3 || high - low <= 0.002 {
            depth = max(1, depth - 1)
        }
    }
}
#endif
