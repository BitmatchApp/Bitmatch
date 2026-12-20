#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import CryptoKit
import Darwin
import Foundation

/// File-backed experiment, deliberately incapable of opening a caller-supplied
/// directory or of creating a transfer result. Keep the trusted ticket
/// separate from the workspace. Its checksum detects changes, it is not a
/// signature. No path in the checkpoint is ever interpreted.
struct InterruptedCopyTrial: Codable {
    enum Mode: CaseIterable { case restart, reusePrefix, relaySuffix }
    enum Refusal: Error { case invalidRange, changed, invalidCheckpoint, noDonor, shortRead }
    struct Measurement {
        let prefixBytes: Int64
        let sourcePayloadBytes: Int64
        let donorPayloadBytes: Int64
        let digest: Data
    }
    private struct Checkpoint: Codable {
        let version: Int
        let attempt: UUID
        let source: VerifiedFileIdentity
        let partial: VerifiedFileIdentity
        let donor: VerifiedFileIdentity?
        let originalDigest: Data
        let prefixDigest: Data
    }
    private struct Input {
        let file: PinnedDestinationFile
        let initial: stat
        var identity: VerifiedFileIdentity { VerifiedFileIdentity(initial) }

        init(_ root: PinnedDestinationDirectory, _ name: String) throws {
            file = try root.openExistingRegularFile(at: name)
            initial = try file.snapshot()
            guard initial.st_nlink == 1 else { throw Refusal.changed }
        }

        func validate() throws {
            guard file.nameStillMatchesPinnedFile(initial),
                  VerifiedFileIdentity(try file.snapshot()) == identity else { throw Refusal.changed }
        }

        /// Always reopens with F_NOCACHE. No whole-clip mapping or allocation.
        func read(_ range: Range<Int64>, to writer: FileHandle? = nil) throws -> Data {
            guard range.lowerBound >= 0, range.upperBound <= initial.st_size else { throw Refusal.invalidRange }
            try validate()
            let handle = try file.readingHandle()
            defer { try? handle.close() }
            try handle.seek(toOffset: UInt64(range.lowerBound))
            var remaining = range.upperBound - range.lowerBound
            var hash = SHA256()
            while remaining > 0 {
                try Task.checkCancellation()
                guard let data = try handle.read(upToCount: Int(min(remaining, 1024 * 1024))),
                      !data.isEmpty else { throw Refusal.shortRead }
                hash.update(data: data)
                try writer?.write(contentsOf: data)
                remaining -= Int64(data.count)
            }
            try validate()
            return Data(hash.finalize())
        }
    }

    private let id: UUID
    private let directory: OffloadFolderReservation.DirectoryIdentity
    private let checkpointSeal: Data
    // Only a private local ticket is serializable. It cannot supply a path
    // from a removable drive or override the scratch parent on reopen.
    var workspace: URL { Self.location(id) }
    private static func location(_ id: UUID) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("BitMatchLab-\(id)")
    }

    private init(id: UUID, directory: OffloadFolderReservation.DirectoryIdentity, seal: Data) {
        self.id = id
        self.directory = directory
        self.checkpointSeal = seal
    }

    private static func exclusive(_ name: String, in root: PinnedDestinationDirectory,
                                  write: (FileHandle) throws -> Void) throws -> Input {
        let parent = try root.openOrCreateDirectory(at: [])
        defer { _ = Darwin.close(parent) }
        let fd = try PinnedDestinationDirectory.createTemporaryFile(named: name, relativeTo: parent)
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var flushed = stat()
        try write(handle)
        try Task.checkCancellation()
        try PinnedDestinationDirectory.flushToMedium(fd)
        guard fstat(fd, &flushed) == 0, flushed.st_nlink == 1 else { throw Refusal.changed }
        try PinnedDestinationDirectory.namedFileMatchesOpenFile(fd, named: name, relativeTo: parent)
        try handle.close()
        try PinnedDestinationDirectory.synchronizeDirectory(parent)
        let reopened = try Input(root, name)
        guard reopened.identity == VerifiedFileIdentity(flushed), root.logicalRootStillMatchesPinnedDirectory()
        else { throw Refusal.changed }
        return reopened
    }

    /// Finish and flush a real partial write. All descriptors are closed
    /// before the caller can attempt recovery. No checkpoint precedes fsync.
    static func interrupt(clip: Data, after offset: Int, stageDonor: Bool = false) throws -> Self {
        guard offset > 0, offset < clip.count else { throw Refusal.invalidRange }
        let id = UUID()
        let workspace = location(id)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let root = try PinnedDestinationDirectory.open(destination: workspace, rootComponents: [], createMissing: false)
        let directory = try root.reservationIdentity()
        var issued = false
        defer {
            if !issued, root.logicalRootStillMatchesPinnedDirectory(),
               let current = try? root.reservationIdentity(), directory.matches(current) {
                try? FileManager.default.removeItem(at: workspace)
            }
        }
        let source = try exclusive("card", in: root) { try $0.write(contentsOf: clip) }
        let whole = 0..<Int64(clip.count)
        let prefix = 0..<Int64(offset)
        let authority = try source.read(whole)
        guard authority == Data(SHA256.hash(data: clip)) else { throw Refusal.changed }
        var donor: Input?
        if stageDonor {
            let primary = try exclusive("primary", in: root) { _ = try source.read(whole, to: $0) }
            guard try primary.read(whole) == authority else { throw Refusal.changed }
            donor = primary
        }
        let partial = try exclusive("partial", in: root) { _ = try source.read(prefix, to: $0) }
        let prefixHash = try partial.read(prefix)
        guard try source.read(prefix) == prefixHash else { throw Refusal.changed }
        let record = Checkpoint(version: 1, attempt: id, source: source.identity, partial: partial.identity,
                                donor: donor?.identity, originalDigest: authority, prefixDigest: prefixHash)
        let encoded = try JSONEncoder().encode(record)
        let marker = try exclusive("checkpoint.json", in: root) { try $0.write(contentsOf: encoded) }
        let seal = Data(SHA256.hash(data: encoded))
        guard try marker.read(0..<Int64(encoded.count)) == seal else { throw Refusal.invalidCheckpoint }
        issued = true
        return Self(id: id, directory: directory, seal: seal)
    }

    private func ownedRoot() throws -> PinnedDestinationDirectory {
        let root = try PinnedDestinationDirectory.open(destination: workspace, rootComponents: [], createMissing: false)
        guard try directory.matches(root.reservationIdentity()), root.logicalRootStillMatchesPinnedDirectory()
        else { throw Refusal.changed }
        return root
    }

    /// Compare the same workload with and without prefix/primary reuse.
    /// Payload counters deliberately exclude validation reads. All modes
    /// pay for a complete independent source and output check.
    /// A failed attempt retains its bytes. A subsequent attempt can use a
    /// fresh UUID, never a caller-selected pathname or an occupied name.
    func recover(_ mode: Mode, freshAttempt: UUID? = nil,
                 afterPrefix: (() throws -> Void)? = nil,
                 beforeReadback: (() throws -> Void)? = nil) throws -> Measurement {
        let root = try ownedRoot()
        let marker = try Input(root, "checkpoint.json")
        guard marker.identity.size > 0, marker.identity.size <= 8192 else { throw Refusal.invalidCheckpoint }
        let handle = try marker.file.readingHandle()
        defer { try? handle.close() }
        guard let encoded = try handle.read(upToCount: 8193), encoded.count == marker.identity.size,
              Data(SHA256.hash(data: encoded)) == checkpointSeal else { throw Refusal.invalidCheckpoint }
        let checkpoint = try JSONDecoder().decode(Checkpoint.self, from: encoded)
        let source = try Input(root, "card")
        let partial = try Input(root, "partial")
        let size = source.identity.size
        let offset = partial.identity.size
        guard checkpoint.version == 1, checkpoint.attempt == id, checkpoint.source == source.identity,
              checkpoint.partial == partial.identity, offset > 0, offset < size else { throw Refusal.invalidCheckpoint }
        let whole = 0..<size
        let prefix = 0..<offset
        guard try source.read(prefix) == checkpoint.prefixDigest,
              try partial.read(prefix) == checkpoint.prefixDigest else { throw Refusal.changed }
        var donor: Input?
        if mode == .relaySuffix {
            guard let expected = checkpoint.donor else { throw Refusal.noDonor }
            let candidate = try Input(root, "primary")
            guard expected == candidate.identity, expected.size == size,
                  try candidate.read(whole) == checkpoint.originalDigest else { throw Refusal.changed }
            donor = candidate
        }
        let start = mode == .restart ? 0 : offset
        let name = freshAttempt.map { "recovered-" + $0.uuidString } ?? "recovered"
        let output = try Self.exclusive(name, in: root) { writer in
            if start > 0 {
                guard try partial.read(prefix, to: writer) == checkpoint.prefixDigest else { throw Refusal.changed }
            }
            try afterPrefix?()
            try Task.checkCancellation()
            _ = try (donor ?? source).read(start..<size, to: writer)
        }
        try beforeReadback?()
        guard output.identity.size == size,
              try output.read(prefix) == checkpoint.prefixDigest,
              try output.read(whole) == checkpoint.originalDigest,
              try source.read(whole) == checkpoint.originalDigest else { throw Refusal.changed }
        try Task.checkCancellation()
        for input in [source, partial, marker, output] { try input.validate() }
        try donor?.validate()
        guard root.logicalRootStillMatchesPinnedDirectory() else { throw Refusal.changed }
        return Measurement(prefixBytes: start, sourcePayloadBytes: donor == nil ? size - start : 0,
                           donorPayloadBytes: donor == nil ? 0 : size - start, digest: checkpoint.originalDigest)
    }
}
#endif
