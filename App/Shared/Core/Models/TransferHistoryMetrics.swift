import Foundation
import BitMatchEngine

struct TransferHistoryMetric: Equatable, Identifiable {
    let title: String
    let value: String
    var id: String { title }
}

/// Recorded rows describe retained evidence, not an inferred complete source inventory.
enum TransferHistoryMetrics {
    static func activeWrites(_ record: LocalTransferRecord) -> [TransferHistoryMetric] {
        guard record.state == .completed, record.verificationMode != .quick, record.retryOf == nil,
              let writes = record.backupWrites, writes.count > 1, writes.count == record.destinations.count,
              let bytes = record.performanceTelemetry?.copyBytes, bytes > 0, bytes % Int64(writes.count) == 0,
              writes.allSatisfy({ $0.bytes == bytes / Int64(writes.count) }) else { return [] }
        return writes.indices.compactMap { index in
            guard let rate = writes[index].measuredRate else { return nil }
            let backup = record.destinations[index]
            let name = backup.displayName ?? DestinationIdentityPresentation.title(for: backup.url)
            let value = rate < 1_000_000 ? "<1 MB/s" : String(format: "%.1f MB/s", rate / 1_000_000)
            return .init(title: "Backup \(index + 1) · \(name)", value: value)
        }
    }

    static func make(_ record: LocalTransferRecord) -> [TransferHistoryMetric] {
        func date(_ date: Date?) -> String { date?.formatted(date: .abbreviated, time: .shortened) ?? "—" }
        func duration(_ seconds: TimeInterval?) -> String {
            guard let seconds, seconds.isFinite, seconds >= 0 else { return "—" }
            let formatter = DateComponentsFormatter()
            formatter.allowedUnits = [.hour, .minute, .second]
            formatter.unitsStyle = .abbreviated
            return formatter.string(from: seconds) ?? "—"
        }
        let files = Dictionary(grouping: record.results, by: \.path).values.compactMap(\.first)
        let bytes = TransferByteCount.total(files.lazy.map(\.size))
        let speed: String
        if let copyBytes = record.performanceTelemetry?.copyBytes, copyBytes >= 0,
           let seconds = record.copyDurationSeconds, seconds.isFinite, seconds > 0 {
            speed = String(format: "%.1f MB/s", Double(copyBytes) / seconds / 1_000_000)
        } else { speed = "—" }
        return [
            .init(title: "Started", value: date(record.startedAt)),
            .init(title: "Finished", value: date(record.endedAt)),
            .init(title: "Recorded source files", value: files.count.formatted()),
            .init(title: "Recorded source size", value: bytes.map(ByteCountPresentation.fileSize) ?? "—"),
            .init(title: "Copy", value: duration(record.copyDurationSeconds)),
            .init(title: "Verify", value: record.verificationMode == .quick ? "Not performed (Quick)" : duration(record.verifyDurationSeconds)),
            .init(title: "Average copy speed (all backups)", value: speed)
        ]
    }
}
