import Foundation
import Combine
import BitMatchEngine

nonisolated struct DriveConnectionDetail: Identifiable, Equatable, Sendable {
    var id: URL { url }
    let url: URL
    let title: String
    let connection: DriveConnectionInfo

    var hasLimitedUSBRate: Bool {
        connection.bitsPerSecond.map { $0 <= 480_000_000 } ?? false
    }

    var connectionLabel: String {
        switch connection {
        case .usb2HighSpeed: "USB 2 connection (480 Mb/s)"
        case .usbLink(let rate, _) where rate >= 1_000_000_000: "USB · \(rate / 1_000_000_000) Gb/s"
        case .usbLink(let rate, _): "USB · \(rate / 1_000_000) Mb/s"
        case .sd(let mode): "SD · \(mode)"
        }
    }
}

/// Cleared on selection or mount changes. The mount UUID brackets the
/// lookup, and the provider independently checks the registry identity.
@MainActor
final class DriveConnectionDetailsModel: ObservableObject {
    @Published private(set) var rows: [DriveConnectionDetail] = []
    private let provider: any DriveConnectionInfoProviding
    private var worker: Task<[DriveConnectionDetail], Never>?
    private var generation: UInt64 = 0

    init(provider: any DriveConnectionInfoProviding = SystemDriveConnectionInfoProvider()) {
        self.provider = provider
    }

    deinit { worker?.cancel() }

    func refresh(destinations: [URL], expectedVolumes: [URL: String] = [:]) async {
        clear()
        guard !destinations.isEmpty, !Task.isCancelled else { return }
        let currentGeneration = generation
        let task = Task.detached(priority: .utility) { [provider] in
            var details: [DriveConnectionDetail] = []
            for url in destinations {
                guard !Task.isCancelled else { break }
                func matchesSelection() -> Bool {
                    guard let expected = expectedVolumes[url] else { return expectedVolumes.isEmpty }
                    var fresh = url
                    fresh.removeAllCachedResourceValues()
                    guard let id = try? fresh.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
                          let expectedID = UUID(uuidString: expected) else { return false }
                    return UUID(uuidString: id) == expectedID
                }
                guard matchesSelection(), let connection = provider.connectionInfo(for: url),
                      !Task.isCancelled, matchesSelection() else { continue }
                details.append(DriveConnectionDetail(
                    url: url,
                    title: DestinationIdentityPresentation.title(for: url),
                    connection: connection
                ))
            }
            return details
        }
        worker = task
        let details = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
        guard generation == currentGeneration else { return }
        worker = nil
        guard !Task.isCancelled, !task.isCancelled else { return }
        rows = details
    }

    /// The source may cap an otherwise fast backup. A port speed is not
    /// evidence that the card can sustain it, so this only rules samples out.
    func singleBackupRate(source: URL, destinations: [URL]) -> UInt64? {
        guard destinations.count == 1, let destination = destinations.first,
              let backup = rows.first(where: { $0.url == destination })?.connection,
              let rate = backup.bitsPerSecond else { return nil }
        if let card = rows.first(where: { $0.url == source })?.connection {
            if card.sharesUSBPath(with: backup) { return nil }
            if let input = card.bitsPerSecond, input < rate { return nil }
        }
        return rate
    }

    func clear() {
        generation &+= 1
        worker?.cancel()
        worker = nil
        rows = []
    }
}

/// Describe measured copies as past observations, including when only
/// a faster link has history. A new connection has no predicted speed.
nonisolated struct DriveSpeedAdvisory {
    let role: String
    let reading: USBCopyHistory.Reading
    let connectedLink: UInt64

    var heading: String {
        let files = switch reading.workload {
        case .small: "small files"
        case .medium: "medium files"
        case .large: "large files"
        }
        return "\(role) · \(files) · single backup"
    }

    var current: String? { reading.current.map(description) }
    var previous: String? { reading.faster.map(description) }

    var summary: String {
        guard let faster = reading.faster else { return current ?? "" }
        let active = reading.current.map { "\(speed($0)) on \(link($0.linkBitsPerSecond))" }
        let past = "\(speed(faster)) on \(link(faster.linkBitsPerSecond))"
        if let active { return "Previously \(active), \(past)" }
        return "\(link(connectedLink)) now · Previously \(past)"
    }

    var suggestion: String? {
        guard let rate = reading.faster?.linkBitsPerSecond else { return nil }
        if rate < 1_000_000_000 { return "Try a faster USB cable and port." }
        return "Try a \(rate / 1_000_000_000) Gb/s USB cable and port. If you use a hub, check its speed too."
    }

    private func description(_ average: USBCopyHistory.Average) -> String {
        let runs = average.count == 1 ? "1 copy" : "average of \(average.count) copies"
        return "\(link(average.linkBitsPerSecond)) · \(speed(average)) (\(runs))"
    }

    private func link(_ rate: UInt64) -> String {
        if rate == 480_000_000 { return "USB 2" }
        return rate < 1_000_000_000 ? "\(rate / 1_000_000) Mb/s USB" : "\(rate / 1_000_000_000) Gb/s USB"
    }

    private func speed(_ average: USBCopyHistory.Average) -> String {
        let mb = average.bytesPerSecond / 1_000_000
        return mb < 1 ? "<1 MB/s" : "\(Int(mb.rounded())) MB/s"
    }
}
