import Foundation

/// Single-drive copy speed and active multi-drive writes are different
/// measurements. Never average them together, even for the same SSD.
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

    public enum Basis: Equatable, Sendable {
        case singleCopy, activeWrites, sharedWrites
    }

    public struct Reading: Sendable, Equatable {
        public let basis: Basis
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

        let basis: Basis

        static func from(_ record: LocalTransferRecord) -> [Sample] {
            guard record.state == .completed, record.retryOf == nil, record.verificationMode != .quick,
                  let end = record.endedAt, let counts = record.plannedFileCounts,
                  counts.count == record.destinations.count,
                  let bytes = record.performanceTelemetry?.copyBytes, bytes > 0 else { return [] }

            func sample(_ write: BackupWriteMeasurement, volume: UUID, files: Int, basis: Basis) -> Sample? {
                guard let rate = write.usbLinkRate, let speed = write.measuredRate,
                      let workload = Workload(bytes: write.bytes, files: files) else { return nil }
                return Sample(volume: volume, link: rate, workload: workload, mode: record.verificationMode,
                              end: end, speed: speed, basis: basis)
            }

            let ids = record.destinations.map { $0.volumeID.flatMap(UUID.init(uuidString:)) }
            if ids.count == 1, let volume = ids[0], let link = record.copyUSBLinkRate,
               let seconds = record.performanceTelemetry?.copyDurationSeconds {
                let copy = BackupWriteMeasurement(bytes: bytes, seconds: seconds, usbLinkRate: link)
                return [sample(copy, volume: volume, files: counts[0], basis: .singleCopy)].compactMap { $0 }
            }

            guard let writes = record.backupWrites, writes.count > 1, writes.count == ids.count,
                  bytes % Int64(writes.count) == 0,
                  writes.allSatisfy({ $0.bytes == bytes / Int64(writes.count) }) else { return [] }
            let groups = Dictionary(grouping: ids.compactMap { $0 }, by: { $0 })
            return writes.indices.compactMap { index in
                guard let volume = ids[index], groups[volume]?.count == 1 else { return nil }
                let write = writes[index]
                return sample(write, volume: volume, files: counts[index],
                              basis: write.sharedUSBPath ? .sharedWrites : .activeWrites)
            }
        }
    }

    private let samples: [UUID: [Sample]]

    public init(records: [LocalTransferRecord]) {
        // Read only small journal fields. No file scans or old result rows.
        samples = Dictionary(grouping: records.flatMap(Sample.from), by: \.volume)
    }

    public func reading(volume: UUID, link: UInt64, mode: VerificationMode,
                        workload: Workload?, preferred: Basis = .singleCopy, now: Date = Date()) -> Reading? {
        guard DriveConnectionRegistryWalk.knownRates.contains(link), let samples = samples[volume] else { return nil }
        let recent = samples.filter {
            $0.mode == mode && (0...180 * 86_400).contains(now.timeIntervalSince($0.end))
        }.sorted { $0.end > $1.end }
        // Before a card is selected, describe the most recent comparable
        // workload explicitly. Never mix file sizes to fill a missing sample.
        guard let selected = workload ?? recent.first(where: { $0.link == link })?.workload
                ?? recent.first?.workload else { return nil }
        let comparable = recent.filter { $0.workload == selected }
        let order: [Basis] = switch preferred {
        case .singleCopy: [.singleCopy, .activeWrites, .sharedWrites]
        case .activeWrites: [.activeWrites, .singleCopy, .sharedWrites]
        case .sharedWrites: [.sharedWrites, .activeWrites, .singleCopy]
        }
        // Prefer a measurement on the connected link. When it is new, a
        // previously faster link can still be useful without guessing a rate.
        var fallback: Reading?
        for basis in order {
            let matching = comparable.filter { $0.basis == basis }
            guard !matching.isEmpty else { continue }
            let reading = Self.average(matching, link: link, workload: selected, basis: basis)
            if reading.current != nil { return reading }
            if fallback == nil, reading.faster != nil { fallback = reading }
        }
        return fallback
    }

    private static func average(_ samples: [Sample], link: UInt64, workload: Workload, basis: Basis) -> Reading {
        let byLink = Dictionary(grouping: samples, by: \.link)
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
        return Reading(basis: basis, workload: workload, current: averages[link], faster: faster)
    }
}
