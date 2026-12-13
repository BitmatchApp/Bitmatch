import Foundation

/// Effective copy speed, including the source, reader and per-file work.
/// Never a benchmark, time estimate, drive-health signal or verification input.
public struct USBCopyHistory: Sendable {
    public enum Workload: Sendable, Equatable {
        case small, medium, large

        public init?(bytes: Int64, files: Int) {
            guard bytes > 0, files > 0 else { return nil }
            switch bytes / Int64(files) {
            case ..<1_000_000: self = .small
            case ..<32_000_000: self = .medium
            default: self = .large
            }
        }
    }

    public struct Average: Sendable, Equatable {
        public let linkBitsPerSecond: UInt64
        public let bytesPerSecond: Double
        public let count: Int
    }

    public struct Reading: Sendable, Equatable {
        public let workload: Workload
        public let current: Average?
        public let faster: Average?
    }

    struct Sample: Sendable {
        let volume: UUID
        let link: UInt64
        let workload: Workload
        let mode: VerificationMode
        let end: Date
        let speed: Double

        init?(_ record: LocalTransferRecord) {
            guard record.state == .completed, record.retryOf == nil, record.verificationMode != .quick,
                  record.destinations.count == 1,
                  let id = record.destinations[0].volumeID.flatMap(UUID.init(uuidString:)),
                  let rate = record.copyUSBLinkRate, DriveConnectionRegistryWalk.knownRates.contains(rate),
                  let end = record.endedAt, let counts = record.plannedFileCounts, counts.count == 1,
                  let bytes = record.performanceTelemetry?.copyBytes, bytes >= 32_000_000,
                  let seconds = record.performanceTelemetry?.copyDurationSeconds, seconds.isFinite, seconds >= 2,
                  let workload = Workload(bytes: bytes, files: counts[0]) else { return nil }
            let speed = Double(bytes) / seconds
            // Reject cache bursts and timing anomalies. Never substitute a
            // theoretical USB link limit for a measurement.
            guard speed > 0, speed <= Double(rate) / 8 else { return nil }
            volume = id
            link = rate
            mode = record.verificationMode
            self.workload = workload
            self.end = end
            self.speed = speed
        }
    }

    private let samples: [UUID: [Sample]]

    public init(records: [LocalTransferRecord]) {
        // Read only small journal fields. No file scans or old result rows.
        samples = Dictionary(grouping: records.compactMap(Sample.init), by: \.volume)
    }

    public func reading(volume: UUID, link: UInt64, mode: VerificationMode,
                        workload: Workload?, now: Date = Date()) -> Reading? {
        guard DriveConnectionRegistryWalk.knownRates.contains(link), let samples = samples[volume] else { return nil }
        let recent = samples.filter {
            $0.mode == mode && (0...180 * 86_400).contains(now.timeIntervalSince($0.end))
        }.sorted { $0.end > $1.end }
        // Before a card is selected, describe the most recent comparable
        // workload explicitly. Never mix file sizes to fill a missing sample.
        guard let selected = workload ?? recent.first(where: { $0.link == link })?.workload
                ?? recent.first?.workload else { return nil }
        let byLink = Dictionary(grouping: recent.filter { $0.workload == selected }, by: \.link)
        let averages = byLink.mapValues { runs -> Average in
            let latest = runs.prefix(10)
            var weight = 1.0, total = 0.0, weights = 0.0
            for run in latest {
                total += weight * run.speed
                weights += weight
                weight *= 0.85
            }
            return Average(linkBitsPerSecond: runs[0].link, bytesPerSecond: total / weights, count: latest.count)
        }
        // Recommend a different connection only if we have actually seen
        // this volume beat the current link's raw ceiling on comparable work.
        let faster = averages.values.filter {
            $0.linkBitsPerSecond > link && $0.bytesPerSecond > Double(link) / 8
        }.max { $0.bytesPerSecond < $1.bytesPerSecond }
        guard averages[link] != nil || faster != nil else { return nil }
        return Reading(workload: selected, current: averages[link], faster: faster)
    }
}
