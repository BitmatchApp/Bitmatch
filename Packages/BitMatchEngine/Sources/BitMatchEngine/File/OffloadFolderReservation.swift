import Darwin
import Foundation

/// Recorded in History before the pipeline opens any footage for writing.
public struct OffloadFolderReservation: Codable, Sendable {
    public let components: [String]
    let directories: [DirectoryIdentity]

    struct DirectoryIdentity: Codable, Equatable, Sendable {
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int
        let device: Int32

        init(fd: Int32) throws {
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_ino != 0 else {
                throw FileOperationError.unsafeOperation("Could not identify the backup folder.")
            }
            inode = info.st_ino
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
            device = info.st_dev
        }

        func matches(_ current: Self) -> Bool {
            inode == current.inode && birthSeconds == current.birthSeconds
                && birthNanoseconds == current.birthNanoseconds
                && (birthSeconds != 0 || device == current.device)
        }
    }

    private static func candidate(_ base: String, index: Int) -> String {
        let suffix = index == 1 ? "" : String(format: "-%02d", index)
        var stem = base
        while stem.utf8.count + suffix.utf8.count > 255 { stem.removeLast() }
        return stem + suffix
    }

    /// A read-only hint for Setup. Admission repeats occupancy checks and exclusively
    /// creates the chosen leaf because another station can start after this preview.
    public static func preview(source: URL, destinations: [URL], settings: CameraLabelSettings) throws -> [String] {
        let scopes = destinations.filter { $0.startAccessingSecurityScopedResource() }
        defer { scopes.forEach { $0.stopAccessingSecurityScopedResource() } }
        let recipe = SafetyValidator.destinationRootComponents(source: source, settings: settings)
        guard let base = recipe.last else { throw LocalTransferJournalError.invalidState }
        let prefix = Array(recipe.dropLast())
        let parents = destinations.map { target in prefix.reduce(target) { $0.appendingPathComponent($1) } }
        for index in 1...9999 {
            try Task.checkCancellation()
            let name = candidate(base, index: index)
            let free = try parents.allSatisfy { parent in
                var info = stat()
                if lstat(parent.appendingPathComponent(name).path, &info) == 0 { return false }
                if errno == ENOENT { return true }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if free { return prefix + [name] }
        }
        throw FileOperationError.unsafeOperation("No available backup folder name was found for this card.")
    }

    static func reserve(source: URL, destinations: [URL], settings: CameraLabelSettings,
                        exact: Bool, validate: ([String]) throws -> Void) throws -> Self {
        try SafetyValidator.validateResolvedDestinationRoots(source: source, destinations: destinations, settings: settings)
        let recipe = SafetyValidator.destinationRootComponents(source: source, settings: settings)
        guard let base = recipe.last, !destinations.isEmpty else { throw LocalTransferJournalError.invalidState }
        let prefix = Array(recipe.dropLast())
        // Keep every parent open while inspecting and claiming the leaf on all targets.
        let parents = try destinations.map { try PinnedDestinationDirectory.open(destination: $0, rootComponents: prefix) }
        for index in 1...9999 {
            try Task.checkCancellation()
            let name = candidate(base, index: index)
            let components = prefix + [name]
            if try parents.allSatisfy({ try !$0.containsEntry(named: name) }) {
                try validate(components)
                var identities: [DirectoryIdentity] = []
                for parent in parents {
                    guard let identity = try parent.reserveChild(named: name) else { break }
                    identities.append(identity)
                }
                if identities.count == parents.count {
                    return Self(components: components, directories: identities)
                }
                // Another writer won a race. Any empty directories already
                // claimed are harmless. Never unlink a pathname another process can replace.
            }
            if exact {
                throw FileOperationError.unsafeOperation("The project folder “\(name)” already exists. Choose another card number or backup location.")
            }
        }
        throw FileOperationError.unsafeOperation("No available backup folder name was found for this card.")
    }

    func verify(_ directory: PinnedDestinationDirectory, at index: Int) throws {
        guard directories.indices.contains(index),
              try directories[index].matches(directory.reservationIdentity()) else {
            throw FileOperationError.unsafeOperation("The reserved backup folder changed. Review the backup location before copying.")
        }
    }
}
