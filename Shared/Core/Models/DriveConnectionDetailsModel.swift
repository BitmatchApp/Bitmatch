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
                    guard let id = try? url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString,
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

    func clear() {
        generation &+= 1
        worker?.cancel()
        worker = nil
        rows = []
    }
}
