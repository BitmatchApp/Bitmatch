#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import CryptoKit
import Darwin
import Foundation

/// A private, local hint from a flushed direct write. The old backup root
/// must be supplied separately by the caller. Never discover or import a
/// ticket from the media. A ticket cannot establish verification.
struct PartialCheckpoint: Codable, Sendable {
    let path: String
    let source: VerifiedFileIdentity
    let partial: VerifiedFileIdentity
    let birthSeconds: Int
    let birthNanoseconds: Int
    let prefixSHA256: Data
    let directory: OffloadFolderReservation.DirectoryIdentity
    let marker: String
    let markerIdentity: VerifiedFileIdentity
    let sourceFolder: FolderStamp?
    let backupFolder: FolderStamp?
    /// The name a failed copy was moved to, in the same folder. Nil while the
    /// half copy still has the clip's own name.
    var heldAs: String? = nil

    /// Where the half copy is now. A held name is one plain name that BitMatch
    /// gives only to failed copies, so a ticket cannot point anywhere else.
    func heldPath() throws -> String {
        guard let heldAs else { return path }
        guard heldAs.hasSuffix(".bitmatch-failed"), !heldAs.contains("/") else { throw Refusal.stale }
        return (path.split(separator: "/", omittingEmptySubsequences: false).dropLast().map(String.init) + [heldAs])
            .joined(separator: "/")
    }

    /// A local Mac remount can change st_dev. Require the same volume,
    /// durable folder ID and birth time before ignoring just that field.
    /// Never serialize a bookmark or use a supplied path from the ticket.
    struct FolderStamp: Codable, Equatable, Sendable {
        let volume: String
        let id: UInt64
        let birth: Date

        init?(_ url: URL) {
            #if os(macOS)
            var fresh = url
            fresh.removeAllCachedResourceValues()
            guard let values = try? fresh.resourceValues(forKeys: LocalTransferResource.identityKeys),
                  values.isDirectory == true, let uuid = values.volumeUUIDString, !uuid.isEmpty,
                  let created = values.creationDate,
                  let identifier = LocalTransferResource.fileIDIfTrusted(fileIdentifier: values.fileIdentifier,
                      volumeIsLocal: values.volumeIsLocal, isUbiquitous: values.isUbiquitousItem,
                      creationDate: created, path: fresh.resolvingSymlinksInPath().path) else { return nil }
            volume = uuid
            id = identifier
            birth = created
            #else
            return nil
            #endif
        }
    }

    private static func matches(_ saved: VerifiedFileIdentity, _ current: VerifiedFileIdentity,
                                folder: FolderStamp?, at url: URL) -> Bool {
        if let folder {
            guard folder == FolderStamp(url) else { return false }
        } else if saved.device != current.device { return false }
        return saved.inode == current.inode && saved.size == current.size
            && saved.modificationSeconds == current.modificationSeconds
            && saved.modificationNanoseconds == current.modificationNanoseconds
            && saved.changeSeconds == current.changeSeconds && saved.changeNanoseconds == current.changeNanoseconds
    }

    enum Refusal: LocalizedError {
        case stale, changed, shortRead
        var errorDescription: String? {
            "BitMatch couldn’t confirm the saved portion against the original. Keep the card and start a new transfer."
        }
    }

    /// For steps that touch only the earlier attempt's backup. Without a reason
    /// the failure could be the card's, and no later retry could clear it.
    static func blamingEarlierCopy<T>(_ body: () throws -> T) throws -> T {
        do { return try body() } catch is CancellationError { throw CancellationError() } catch {
            let original = error as NSError
            guard original.userInfo[ResultFailureReason.userInfoKey] == nil else { throw error }
            var info = ResultFailureReason.details(of: error)
            info[ResultFailureReason.userInfoKey] = ResultFailureReason.earlierCopyUnusable.rawValue
            throw NSError(domain: original.domain, code: original.code, userInfo: info)
        }
    }

    static func capture(root: PinnedDestinationDirectory, parent: Int32, fd: Int32, name: String,
                        path: String, sourceURL: URL, source: VerifiedFileIdentity, length: Int64, digest: SHA256) throws -> Self {
        try PinnedDestinationDirectory.flushToMedium(fd)
        try PinnedDestinationDirectory.synchronizeDirectory(parent)
        try root.requireIncompletePublicationStatus()
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_nlink == 1, info.st_size == length,
              length > 0, length < source.size, let marker = root.incompleteMarkerName,
              root.logicalRootStillMatchesPinnedDirectory(),
              try root.currentRegularFileIdentity(at: path) == VerifiedFileIdentity(info),
              let warning = try root.currentRegularFileIdentity(at: marker) else { throw Refusal.stale }
        try PinnedDestinationDirectory.namedFileMatchesOpenFile(fd, named: name, relativeTo: parent)
        return Self(path: path, source: source, partial: VerifiedFileIdentity(info),
                    birthSeconds: info.st_birthtimespec.tv_sec, birthNanoseconds: info.st_birthtimespec.tv_nsec,
                    prefixSHA256: Data(digest.finalize()), directory: try root.reservationIdentity(),
                    marker: marker, markerIdentity: warning,
                    sourceFolder: FolderStamp(sourceURL.deletingLastPathComponent()),
                    backupFolder: FolderStamp(root.logicalRootURL))
    }

    struct Reader {
        let ticket: PartialCheckpoint
        let root: PinnedDestinationDirectory
        let file: PinnedDestinationFile
        let initial: stat
        let handle: FileHandle
        private let heldPath: String

        init(ticket: PartialCheckpoint, root: PinnedDestinationDirectory, sourceURL: URL, source: VerifiedFileIdentity,
             path: String, components: [String]) throws {
            guard ticket.path.utf8.elementsEqual(path.utf8),
                  components.joined(separator: "/").utf8.elementsEqual(path.utf8),
                  PartialCheckpoint.matches(ticket.source, source, folder: ticket.sourceFolder,
                      at: sourceURL.deletingLastPathComponent()),
                  ticket.partial.size > 0, ticket.partial.size < source.size,
                  ticket.prefixSHA256.count == SHA256.Digest.byteCount,
                  TransferStatusMarker.hasExactName(ticket.marker) else { throw Refusal.stale }
            self.ticket = ticket
            self.root = root
            (heldPath, file, initial, handle) = try PartialCheckpoint.blamingEarlierCopy {
                try Self.open(ticket, in: root, source: source)
            }
            try validate()
        }

        private static func open(_ ticket: PartialCheckpoint, in root: PinnedDestinationDirectory,
                                 source: VerifiedFileIdentity) throws -> (String, PinnedDestinationFile, stat, FileHandle) {
            guard try ticket.directory.matches(root.reservationIdentity()) else { throw Refusal.stale }
            let heldPath = try ticket.heldPath()
            guard PathContainment.validatedRelativeComponents(heldPath) != nil else { throw Refusal.stale }
            let file = try root.openExistingRegularFile(at: heldPath)
            let initial = try file.snapshot()
            let current = VerifiedFileIdentity(initial)
            // A crash may leave more than the synced prefix. Ignore every
            // extra byte. Never truncate the previous attempt or append to it.
            let sameMount = current.device == ticket.partial.device
            guard initial.st_nlink == 1, current.inode != 0,
                  sameMount || (ticket.backupFolder != nil && ticket.birthSeconds != 0),
                  initial.st_birthtimespec.tv_sec == ticket.birthSeconds,
                  initial.st_birthtimespec.tv_nsec == ticket.birthNanoseconds,
                  current.inode == ticket.partial.inode, current.size >= ticket.partial.size,
                  // The last block can be written before the file is finished.
                  current.size <= source.size else { throw Refusal.stale }
            return (heldPath, file, initial, try file.readingHandle())
        }

        func validate() throws { try PartialCheckpoint.blamingEarlierCopy { try checkEarlierCopy() } }

        private func checkEarlierCopy() throws {
            let live = try file.snapshot()
            guard live.st_nlink == 1, VerifiedFileIdentity(live) == VerifiedFileIdentity(initial),
                  root.logicalRootStillMatchesPinnedDirectory(),
                  let warning = try root.currentRegularFileIdentity(at: ticket.marker),
                  PartialCheckpoint.matches(ticket.markerIdentity, warning, folder: ticket.backupFolder,
                                            at: root.logicalRootURL),
                  TransferStatusMarker.validatedStatus(at: root.destinationURL(for: ticket.marker),
                      relativePath: ticket.marker) == .incomplete,
                  file.nameStillMatchesPinnedFile(initial),
                  try root.currentRegularFileIdentity(at: heldPath) == VerifiedFileIdentity(initial)
            else { throw Refusal.changed }
        }

        func readPrefix(at offset: Int64, limit: Int) throws -> Data {
            try Task.checkCancellation()
            return try PartialCheckpoint.blamingEarlierCopy { try readEarlierCopy(at: offset, limit: limit) }
        }

        private func readEarlierCopy(at offset: Int64, limit: Int) throws -> Data {
            guard offset >= 0, offset < ticket.partial.size, limit > 0,
                  try handle.offset() == UInt64(offset) else { throw Refusal.stale }
            let count = Int(min(Int64(limit), ticket.partial.size - offset))
            guard let data = try handle.read(upToCount: count), !data.isEmpty, data.count <= count
            else { throw Refusal.shortRead }
            return data
        }
    }
}
#endif
