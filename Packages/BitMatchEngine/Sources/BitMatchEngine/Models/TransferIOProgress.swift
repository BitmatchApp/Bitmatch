import Foundation
import Synchronization

/// Live measurements only. These numbers are never verification evidence or a
/// destination-health verdict. Indices match the selected destinations.
public struct DestinationIOProgress: Equatable, Sendable {
    public let writtenBytes: Int64
    public let readbackBytes: Int64
    public let writeBytesPerSecond: Double?
    public let readbackBytesPerSecond: Double?
    /// Earliest I/O call included in the displayed rate. A pause invalidates
    /// a rate window that still contains pre-pause work.
    public let writeRateWindowStartUptime: TimeInterval?
    public let readbackRateWindowStartUptime: TimeInterval?
    public let lastWriteUptime: TimeInterval?
    public let lastReadbackUptime: TimeInterval?

    public init(writtenBytes: Int64, readbackBytes: Int64,
                writeBytesPerSecond: Double?, readbackBytesPerSecond: Double?,
                writeRateWindowStartUptime: TimeInterval?, readbackRateWindowStartUptime: TimeInterval?,
                lastWriteUptime: TimeInterval?, lastReadbackUptime: TimeInterval?) {
        self.writtenBytes = writtenBytes
        self.readbackBytes = readbackBytes
        self.writeBytesPerSecond = writeBytesPerSecond
        self.readbackBytesPerSecond = readbackBytesPerSecond
        self.writeRateWindowStartUptime = writeRateWindowStartUptime
        self.readbackRateWindowStartUptime = readbackRateWindowStartUptime
        self.lastWriteUptime = lastWriteUptime
        self.lastReadbackUptime = lastReadbackUptime
    }
}

public struct TransferIOProgress: Equatable, Sendable {
    /// Lets an asynchronous UI consumer discard an older callback.
    public let sequence: UInt64
    public let destinations: [DestinationIOProgress]

    public init(sequence: UInt64, destinations: [DestinationIOProgress]) {
        self.sequence = sequence
        self.destinations = destinations
    }
}

enum TransferIOPhase: Sendable {
    case writing
    case readingBack
    case validatingExisting
    case sourceReading
    case sourceVerifying
    case sourceValidatingExisting
    case sourceHashing
    case sourceReuseHashing
    case sourceReuseComparing
    case destinationReuseComparing
}

/// Counts bytes only after an actual destination I/O call succeeds. A short
/// rolling window measures the union of each destination's active I/O calls.
/// It excludes fan-out waiting: the writer waits for its slowest destination
/// after each chunk, so dividing every destination's bytes by the same wall
/// time would give fast and slow destinations the same rate.
final class TransferIOMeter: Sendable {
    private struct Sample {
        let at: TimeInterval
        let bytes: Int64
        let seconds: TimeInterval

        var started: TimeInterval { at - seconds }
    }

    private struct Rate {
        let bytesPerSecond: Double
        let windowStartUptime: TimeInterval
    }

    private struct PhaseState {
        var bytes: Int64 = 0
        var lastUptime: TimeInterval?
        var samples: [Sample] = []

        mutating func add(bytes newBytes: Int, duration: TimeInterval, now: TimeInterval) {
            let (sum, overflow) = bytes.addingReportingOverflow(Int64(newBytes))
            bytes = overflow ? Int64.max : sum
            lastUptime = max(lastUptime ?? now, now)
            samples.append(Sample(at: now, bytes: Int64(newBytes), seconds: max(0, duration)))
            let newest = lastUptime ?? now
            samples.removeAll { newest - $0.at > 3 }
            if samples.count > 64 { samples.removeFirst(samples.count - 64) }
        }

        func rate(now: TimeInterval) -> Rate? {
            let recent = samples.filter { now - $0.at <= 3 }
            guard recent.count >= 2 else { return nil }
            // Copy workers and pipelined verifiers can issue calls to the
            // same destination concurrently. Summing call durations would
            // double-count overlap and understate that destination's rate.
            let intervals = recent.sorted { $0.started < $1.started }
            var intervalStart = intervals[0].started
            var intervalEnd = intervals[0].at
            var activeSeconds: TimeInterval = 0
            for sample in intervals.dropFirst() {
                if sample.started <= intervalEnd {
                    intervalEnd = max(intervalEnd, sample.at)
                } else {
                    activeSeconds += intervalEnd - intervalStart
                    intervalStart = sample.started
                    intervalEnd = sample.at
                }
            }
            activeSeconds += intervalEnd - intervalStart
            // Avoid timing noise on the first tiny calls, but let a sustained
            // fast destination converge even when 64 samples take <100 ms.
            guard activeSeconds.isFinite,
                  activeSeconds >= 0.01 || (recent.count >= 16 && activeSeconds > 0) else { return nil }
            let bytes = recent.reduce(Int64(0)) { $0 + $1.bytes }
            return Rate(bytesPerSecond: Double(bytes) / activeSeconds,
                        windowStartUptime: intervals[0].started)
        }
    }

    private struct DestinationState {
        var writing = PhaseState()
        var readingBack = PhaseState()
    }

    private struct State {
        var destinations: [DestinationState]
        var sequence: UInt64 = 0
        var lastPublishUptime: TimeInterval?
    }

    private let state: Mutex<State>

    init(destinationCount: Int) {
        state = Mutex(State(destinations: Array(repeating: DestinationState(), count: max(0, destinationCount))))
    }

    /// Returns at most one UI snapshot per 250 ms, plus the first event.
    func record(destination: Int, phase: TransferIOPhase, bytes: Int,
                duration: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TransferIOProgress? {
        guard bytes > 0, duration >= 0, duration.isFinite, now.isFinite else { return nil }
        return state.withLock { state in
            guard state.destinations.indices.contains(destination) else { return nil }
            switch phase {
            case .writing:
                state.destinations[destination].writing.add(bytes: bytes, duration: duration, now: now)
            case .readingBack, .validatingExisting, .destinationReuseComparing:
                state.destinations[destination].readingBack.add(bytes: bytes, duration: duration, now: now)
            case .sourceReading, .sourceVerifying, .sourceValidatingExisting, .sourceHashing,
                 .sourceReuseHashing, .sourceReuseComparing:
                return nil
            }
            guard state.lastPublishUptime.map({ now - $0 >= 0.25 }) ?? true else { return nil }
            state.lastPublishUptime = now
            return Self.snapshot(&state, now: now)
        }
    }

    func finalSnapshot(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> TransferIOProgress {
        state.withLock { state in Self.snapshot(&state, now: now) }
    }

    private static func snapshot(_ state: inout State, now: TimeInterval) -> TransferIOProgress {
        state.sequence &+= 1
        return TransferIOProgress(sequence: state.sequence, destinations: state.destinations.map { destination in
            let writeRate = destination.writing.rate(now: now)
            let readbackRate = destination.readingBack.rate(now: now)
            return DestinationIOProgress(
                writtenBytes: destination.writing.bytes,
                readbackBytes: destination.readingBack.bytes,
                writeBytesPerSecond: writeRate?.bytesPerSecond,
                readbackBytesPerSecond: readbackRate?.bytesPerSecond,
                writeRateWindowStartUptime: writeRate?.windowStartUptime,
                readbackRateWindowStartUptime: readbackRate?.windowStartUptime,
                lastWriteUptime: destination.writing.lastUptime,
                lastReadbackUptime: destination.readingBack.lastUptime
            )
        })
    }
}

/// One backup's active writes, including the final file flush. This can
/// differ substantially from both the short live rate and whole-job speed.
/// Indices in the journal always follow the original destination order.
public struct BackupWriteMeasurement: Codable, Equatable, Sendable {
    public let bytes: Int64
    public let seconds: TimeInterval
    public let usbLinkRate: UInt64?
    public let sharedUSBPath: Bool

    public init(bytes: Int64, seconds: TimeInterval, usbLinkRate: UInt64? = nil, sharedUSBPath: Bool = false) {
        self.bytes = bytes
        self.seconds = seconds
        self.usbLinkRate = usbLinkRate
        self.sharedUSBPath = sharedUSBPath
    }

    public var measuredRate: Double? {
        guard bytes >= 32_000_000, seconds.isFinite, seconds >= 2 else { return nil }
        let rate = Double(bytes) / seconds
        if let usbLinkRate {
            guard DriveConnectionRegistryWalk.knownRates.contains(usbLinkRate),
                  rate <= Double(usbLinkRate) / 8 else { return nil }
        }
        return rate
    }
}

/// One clock per destination. Concurrent files may write to the same disk.
/// Time runs from the first worker entering to the last one leaving, with
/// no lock held over I/O and no per-chunk sample list retained.
final class BackupWriteClock: Sendable {
    private struct State {
        var workers = 0
        var start: TimeInterval = 0
        var seconds: TimeInterval = 0
        var bytes: Int64 = 0
        var invalid = false
    }
    private let state = Mutex(State())
    private let now: @Sendable () -> TimeInterval

    init(now: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
    }

    func measure(bytes: Int, _ body: () throws -> Void) rethrows {
        state.withLock { value in
            if value.workers == 0 { value.start = now() }
            value.workers += 1
        }
        var succeeded = false
        defer {
            state.withLock { value in
                let (total, overflow) = value.bytes.addingReportingOverflow(Int64(bytes))
                value.bytes = total
                if !succeeded || overflow || bytes < 0 { value.invalid = true }
                value.workers -= 1
                if value.workers == 0 {
                    let duration = now() - value.start
                    if duration < 0 || !duration.isFinite { value.invalid = true }
                    value.seconds += duration
                }
            }
        }
        try body()
        succeeded = true
    }

    var measurement: BackupWriteMeasurement? {
        state.withLock { value in
            guard value.workers == 0, !value.invalid, value.bytes > 0,
                  value.seconds.isFinite, value.seconds > 0 else { return nil }
            return BackupWriteMeasurement(bytes: value.bytes, seconds: value.seconds)
        }
    }
}
