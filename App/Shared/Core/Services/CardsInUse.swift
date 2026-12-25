import Foundation
import BitMatchEngine

/// The cards that wait or are being copied, and their backups. A backup on
/// such a card would be erased with it, and a card that is still being written
/// to is not finished. Uses what the journal recorded about those drives, so
/// it never reads one of them.
struct CardsInUse: Sendable {
    struct Place: Sendable {
        let urls: [URL]
        let volumeID: String?
    }

    var sources: [Place] = []
    var backups: [Place] = []

    init(sources: [Place] = [], backups: [Place] = []) {
        self.sources = sources
        self.backups = backups
    }

    /// `except` is the card being started or edited.
    init(records: [LocalTransferRecord], except id: UUID?) {
        for record in records where record.state.showsInQueue && record.id != id {
            sources.append(Place(urls: [record.source.url] + [record.runSourceURL].compactMap { $0 },
                                 volumeID: record.source.volumeID))
            for (index, backup) in record.destinations.enumerated() {
                let run = record.runDestinationURLs ?? []
                backups.append(Place(urls: [backup.url] + (run.indices.contains(index) ? [run[index]] : []),
                                     volumeID: backup.volumeID))
            }
        }
    }

    typealias Facts = (URL) -> BackupTargetPolicy.VolumeFacts?

    /// Why `url` cannot be a backup now, or nil when it can.
    func backupRefusal(_ url: URL, facts: Facts = BackupTargetPolicy.VolumeFacts.read) -> String? {
        guard !sources.isEmpty else { return nil }
        let volume = facts(url)
        guard sources.contains(where: { card in
            Self.sharesVolume(url, volume, card)
                && (Self.isRemovable(volume) || card.urls.contains { PathContainment.isWithin(url.path, root: $0.path) })
        }) else { return nil }
        return "\(Self.name(url)) is on a card or drive that is waiting or being copied, so it can’t be a backup. Choose a different drive."
    }

    /// Why `url` cannot be the next card, or nil when it can.
    func sourceRefusal(_ url: URL, facts: Facts = BackupTargetPolicy.VolumeFacts.read) -> String? {
        guard !backups.isEmpty else { return nil }
        let volume = facts(url)
        guard backups.contains(where: { backup in
            Self.sharesVolume(url, volume, backup)
                && (Self.isRemovable(volume) || backup.urls.contains { PathContainment.isWithin($0.path, root: url.path) })
        }) else { return nil }
        return "\(Self.name(url)) is on a backup drive that the queue is using. Add it when those cards are finished."
    }

    /// Two folders on a fixed disk or a share are separate, as they are for
    /// one card. Without facts, only a drive under /Volumes counts.
    private static func isRemovable(_ volume: BackupTargetPolicy.VolumeFacts?) -> Bool {
        guard let volume else { return true }
        return volume.isRemovableMedia && !volume.isNetwork
    }

    /// Cards share names, so two known volume IDs outrank the path.
    private static func sharesVolume(_ url: URL, _ volume: BackupTargetPolicy.VolumeFacts?, _ place: Place) -> Bool {
        // The journal records some drives by name and size instead of an ID.
        if let id = volume?.volumeID, let other = place.volumeID, !other.hasPrefix("volume:") { return id == other }
        if let root = volume?.volumeRootPath {
            return place.urls.contains { PathContainment.isWithin($0.path, root: root) }
        }
        let mount = DriveAccessWorker.mountKey(for: url)
        return place.urls.contains { DriveAccessWorker.mountKey(for: $0) == mount }
    }

    private static func name(_ url: URL) -> String { VolumeRoute.cardName(for: url) }
}
