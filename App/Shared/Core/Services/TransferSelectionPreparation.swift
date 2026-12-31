import Foundation
import BitMatchEngine

/// A selection-derived snapshot. URLs remain in the composer on MainActor;
/// these values are prepared off-main and accepted only by a matching caller.
/// Filesystem work associated with a user's current folder selection. Call
/// this through DriveAccessWorker so a stalled mount cannot block the UI or
/// create an unbounded number of concurrent filesystem jobs.
enum TransferSelectionPreparation {
    struct Prepared: Sendable {
        let sourceIdentity: LocalTransferResource?
        let destinationIdentities: [URL: LocalTransferResource]
        let orderedDestinationIdentities: [LocalTransferResource]
        let destinationNames: [String]
        var destinationCapacities: [URL: SetupLocationsPresentation.Capacity] = [:]
    }

    /// A running queue can still hold an older template. Refuse conflicting
    /// identities before reusing its backups for a newly detected card.
    static func indexDestinations(_ destinations: [LocalTransferResource]) throws -> [URL: LocalTransferResource] {
        try Dictionary(destinations.map { ($0.url, $0) }, uniquingKeysWith: { _, _ in
            throw FileOperationError.unsafeOperation("Destination folders must be unique")
        })
    }

    static func prepare(
        source: URL?,
        destinations: [URL],
        sourceIdentity: LocalTransferResource?,
        destinationIdentities: [URL: LocalTransferResource]
    ) throws -> Prepared {
        try Task.checkCancellation()
        let selectedURLs = ([source].compactMap { $0 }) + destinations
        let scopedURLs = selectedURLs.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }

        let preparedSource: LocalTransferResource?
        if let source {
            preparedSource = try namingMissingDrive(source) {
                guard let sourceIdentity, sourceIdentity.url == source else { return try LocalTransferResource(url: source) }
                try sourceIdentity.validateIdentity(at: source)
                return sourceIdentity
            }
        } else {
            preparedSource = nil
        }

        var preparedDestinations: [URL: LocalTransferResource] = [:]
        var orderedIdentities: [LocalTransferResource] = []
        var names: [String] = []
        var capacities: [URL: SetupLocationsPresentation.Capacity] = [:]
        for destination in destinations {
            try Task.checkCancellation()
            let identity = try namingMissingDrive(destination) {
                guard let existing = destinationIdentities[destination], existing.url == destination else {
                    return try LocalTransferResource(url: destination)
                }
                try existing.validateIdentity(at: destination)
                return existing
            }
            preparedDestinations[destination] = identity
            orderedIdentities.append(identity)
            names.append(DestinationVolumeLabel.resolve(for: destination))
            capacities[destination] = SetupLocationsPresentation.capacity(for: destination)
        }

        return Prepared(
            sourceIdentity: preparedSource,
            destinationIdentities: preparedDestinations,
            orderedDestinationIdentities: orderedIdentities,
            destinationNames: names, destinationCapacities: capacities
        )
    }

    struct DriveNotConnected: LocalizedError, Equatable {
        let name: String
        var errorDescription: String? { "\(name) is not connected. Reconnect it, or choose another folder." }
    }

    /// The system's message names the folder, which says nothing about the
    /// drive to look for. Any other failure keeps its own message.
    static func namingMissingDrive<Value>(
        _ url: URL, isMounted: (String) -> Bool = isMountPoint, _ body: () throws -> Value
    ) throws -> Value {
        do { return try body() } catch {
            guard !(error is CancellationError), let drive = DestinationVolumeLabel.mountedVolumeName(for: url),
                  !isMounted("/Volumes/" + drive) else { throw error }
            throw DriveNotConnected(name: drive)
        }
    }

    /// False only when nothing is mounted there. A drive that cannot be read counts as mounted.
    static func isMountPoint(_ path: String) -> Bool {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return errno != ENOENT }
        let mountedOn = withUnsafeBytes(of: &info.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return mountedOn == path
    }

    struct CardAlreadyInQueue: LocalizedError {
        var errorDescription: String? { "This card is already in the queue." }
    }

    /// The rule for choosing a card in Setup, once more when it is added.
    /// Cards share names, so two known, different volume IDs outrank the path.
    /// `adding` are cards that another path is still reading.
    static func refuseWaitingCard(
        _ source: LocalTransferResource, waiting: [LocalTransferResource], adding: [URL] = []
    ) throws {
        let path = BackupTargetPolicy.canonicalPath(source.url)
        guard !waiting.contains(where: { other in
            if let id = source.volumeID, let otherID = other.volumeID, id != otherID { return false }
            return BackupTargetPolicy.canonicalPath(other.url) == path
        }), !adding.contains(where: { BackupTargetPolicy.canonicalPath($0) == path }) else {
            throw CardAlreadyInQueue()
        }
    }

    /// Revalidates the prepared identities and performs admission checks while
    /// their security scopes remain active. The caller must pass these same
    /// resources to the journal commit after this succeeds.
    static func validate(
        sourceIdentity: LocalTransferResource,
        destinationIdentities: [LocalTransferResource],
        settings: CameraLabelSettings,
        requireNonempty: Bool,
        inUse: CardsInUse = CardsInUse()
    ) throws {
        let source = sourceIdentity.url
        let destinations = destinationIdentities.map(\.url)
        let selectedURLs = [source] + destinations
        let scopedURLs = selectedURLs.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopedURLs.forEach { $0.stopAccessingSecurityScopedResource() } }

        try Task.checkCancellation()
        try sourceIdentity.validateIdentity(at: source)
        for (identity, destination) in zip(destinationIdentities, destinations) {
            try Task.checkCancellation()
            try identity.validateIdentity(at: destination)
        }
        if let refusal = destinations.lazy.compactMap({
            BackupTargetPolicy.refusal(for: $0, origin: .userChoice, source: source)
        }).first ?? inUse.sourceRefusal(source) ?? destinations.lazy.compactMap({ inUse.backupRefusal($0) }).first {
            throw FileOperationError.unsafeOperation(refusal)
        }
        try SafetyValidator.validateResolvedDestinationRoots(
            source: source,
            destinations: destinations,
            settings: settings
        )
        if requireNonempty {
            guard try CardSource.containsRegularFile(base: source) else {
                throw FileOperationError.unsafeOperation("Source folder is empty. Choose a source that contains files.")
            }
        }
    }
}
