import Foundation
import BitMatchEngine

/// The cards that wait or are being copied, and their backups. A backup on
/// such a card would be erased with it, and a card that is still being written
/// to is not finished. Separate folders on a drive that is not a camera card
/// are fine: card to SSD, then another folder on that SSD to a RAID. Uses what
/// the journal recorded about those drives, and reads only the chosen one.
struct CardsInUse: Sendable {
    struct Place: Sendable {
        let urls: [URL]
        let volumeID: String?
    }

    var sources: [Place] = []
    var backups: [Place] = []
    /// Backup folders of every transfer, finished ones too. Clips in them are
    /// copies, so they do not make their drive a camera card.
    var copies: [Place] = []

    init(sources: [Place] = [], backups: [Place] = [], copies: [Place] = []) {
        self.sources = sources
        self.backups = backups
        self.copies = copies
    }

    /// `except` is the card being started or edited.
    init(records: [LocalTransferRecord], except id: UUID?) {
        for record in records {
            let run = record.runDestinationURLs ?? []
            let places = record.destinations.enumerated().map { index, backup in
                Place(urls: [backup.url] + (run.indices.contains(index) ? [run[index]] : []),
                      volumeID: backup.volumeID)
            }
            copies += places
            guard record.state.showsInQueue, record.id != id else { continue }
            sources.append(Place(urls: [record.source.url] + [record.runSourceURL].compactMap { $0 },
                                 volumeID: record.source.volumeID))
            backups += places
        }
    }

    typealias Facts = (URL) -> BackupTargetPolicy.VolumeFacts?
    typealias CardCheck = (URL, BackupTargetPolicy.VolumeFacts) -> Bool

    /// Why `url` cannot be a backup now, or nil when it can.
    func backupRefusal(_ url: URL, facts: Facts = BackupTargetPolicy.VolumeFacts.read,
                       isCard: CardCheck? = nil) -> String? {
        guard !sources.isEmpty else { return nil }
        guard conflicts(url, facts(url), with: sources, isCard: isCard, onFixedDisk: { card in
            card.urls.contains { PathContainment.isWithin(url.path, root: $0.path) }
        }) else { return nil }
        return "\(Self.name(url)) is on a card or drive that is waiting or being copied, so it can’t be a backup. Choose a different drive."
    }

    /// Why `url` cannot be the next card, or nil when it can.
    func sourceRefusal(_ url: URL, facts: Facts = BackupTargetPolicy.VolumeFacts.read,
                       isCard: CardCheck? = nil) -> String? {
        guard !backups.isEmpty else { return nil }
        guard conflicts(url, facts(url), with: backups, isCard: isCard, onFixedDisk: { backup in
            backup.urls.contains { PathContainment.isWithin($0.path, root: url.path) }
        }) else { return nil }
        return "\(Self.name(url)) is on a backup drive that the queue is using. Add it when those cards are finished."
    }

    /// Two folders on a fixed disk or a share are separate, as they are for
    /// one card. Without facts, only a drive under /Volumes counts.
    private func conflicts(_ url: URL, _ volume: BackupTargetPolicy.VolumeFacts?, with places: [Place],
                           isCard: CardCheck?, onFixedDisk: (Place) -> Bool) -> Bool {
        let shared = places.filter { Self.sharesVolume(url, volume, $0) }
        guard !shared.isEmpty else { return false }
        guard let volume else { return true }
        guard volume.isRemovableMedia, !volume.isNetwork else { return shared.contains(where: onFixedDisk) }
        if shared.contains(where: { !Self.areSeparateFolders(url, $0, on: volume) }) { return true }
        if let isCard { return isCard(url, volume) }
        return Self.mayBeCard(url, volume, copies: copies.filter { Self.sharesVolume(url, volume, $0) }.flatMap(\.urls))
    }

    /// True only when neither folder is, or is inside, the other. The root of
    /// the drive holds every folder. A place that is not found on the drive as
    /// it is mounted now is unknown, and a camera's own folder means a card.
    private static func areSeparateFolders(_ url: URL, _ place: Place, on volume: BackupTargetPolicy.VolumeFacts) -> Bool {
        // Most drives ignore case.
        func path(_ url: URL) -> String { BackupTargetPolicy.canonicalPath(url).lowercased() }
        let root = volume.volumeRootPath.lowercased()
        let chosen = path(url)
        let others = place.urls.map(path).filter { PathContainment.isWithin($0, root: root) }
        guard !others.isEmpty, PathContainment.isWithin(chosen, root: root) else { return false }
        let depth = PathContainment.comparableComponents(root).count
        return others.allSatisfy {
            !PathContainment.isWithin($0, root: chosen) && !PathContainment.isWithin(chosen, root: $0)
        } && !([chosen] + others).contains {
            PathContainment.comparableComponents($0).dropFirst(depth).first.map(CardListing.isCameraFolder) ?? false
        }
    }

    /// Whether the removable drive holding `url` is, or could be, a camera
    /// card. The sizes are the ones Mac drive discovery uses: up to 512 GB a
    /// drive that cannot be told apart counts as a card. Larger drives often
    /// hold copied clips, so only what a camera writes at the root counts,
    /// unless the media itself comes out of a reader. What is in `copies` was
    /// put there by BitMatch and does not count. `capacity` is for tests.
    static func mayBeCard(_ url: URL, _ volume: BackupTargetPolicy.VolumeFacts, copies: [URL] = [],
                          capacity knownCapacity: Int64? = nil) -> Bool {
        let capacity = knownCapacity
            ?? (try? url.resourceValues(forKeys: [.volumeTotalCapacityKey]))?.volumeTotalCapacity.map { Int64($0) }
        let isSmall = (capacity ?? 0) <= 512 * 1_024 * 1_024 * 1_024
        if isSmall && volume.isRemovable { return true }
        let listing = CardListing.scan(URL(fileURLWithPath: volume.volumeRootPath, isDirectory: true))
        // A look that was cut short proves nothing.
        guard !Task.isCancelled else { return true }
        // iPhone and iPad may only open the chosen folder, not the whole drive.
        if listing.directories.isEmpty && listing.files.isEmpty { return isSmall || volume.isRemovable }
        let root = volume.volumeRootPath
        let depth = PathContainment.comparableComponents(root).count
        let own = listing.leavingOut(Set(copies.filter { PathContainment.isStrictlyWithin($0.path, root: root) }.map {
            PathContainment.comparableComponents($0.path).dropFirst(depth).joined(separator: "/").uppercased()
        }))
        guard let match = CardLayoutClassifier.classify(isSmall || volume.isRemovable ? own : own.atCardRootOnly) else { return false }
        // Any drive can have a folder called Video with clips in it.
        return volume.isRemovable || match.cameraType != .genericMedia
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
