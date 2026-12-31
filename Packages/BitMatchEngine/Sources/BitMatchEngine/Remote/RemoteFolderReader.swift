// RemoteFolderReader.swift - Lists the folders under a root without leaving it.
import Darwin
import Foundation

/// Walks from an opened root one folder at a time. It follows no symbolic
/// link and never crosses to another volume, so a link swapped in after a
/// listing cannot lead outside what the Mac offered. Blocking calls: run it
/// on a drive worker, never on the main actor.
public enum RemoteFolderReader {
    public static let folderLimit = 20_000

    public struct Listing: Hashable, Sendable {
        public let folders: [String]
        public let fileCount: Int
    }

    public enum Failure: Error, Hashable, Sendable {
        case unavailable, notPermitted, notAFolder, leavesVolume, tooManyFolders
    }

    /// `check` throws when nobody is waiting for the answer any more.
    public static func list(root: URL, components: [String],
                            check: () throws -> Void = {}) throws -> Listing {
        let descriptor = try open(root: root, components: components)
        guard let directory = fdopendir(descriptor) else {
            let failure = failure(errno)
            close(descriptor)
            throw failure
        }
        defer { closedir(directory) }
        var folders: [String] = []
        var files = 0
        while true {
            try check()
            errno = 0
            guard let entry = readdir(directory) else {
                if errno != 0 { throw failure(errno) }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            guard !name.hasPrefix(".") else { continue }
            var info = stat()
            // An entry removed since it was read is simply not listed.
            guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  info.st_flags & UInt32(UF_HIDDEN) == 0 else { continue }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                guard folders.count < folderLimit else { throw Failure.tooManyFolders }
                folders.append(name)
            case S_IFREG: files += 1
            default: break
            }
        }
        folders.sort {
            let order = $0.localizedStandardCompare($1)
            return order == .orderedSame ? $0 < $1 : order == .orderedAscending
        }
        return Listing(folders: folders, fileCount: files)
    }

    /// The folder is still there, still a folder and still on the root's volume.
    public static func validate(root: URL, components: [String]) throws {
        close(try open(root: root, components: components))
    }

    private static func open(root: URL, components: [String]) throws -> Int32 {
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var current = Darwin.open(root.path, flags)
        guard current >= 0 else { throw failure(errno) }
        do {
            let volume = try device(of: current)
            for component in components {
                guard !component.isEmpty, component != ".", component != "..",
                      !component.contains("/"), !component.utf8.contains(0) else { throw Failure.notAFolder }
                let next = openat(current, component, flags)
                guard next >= 0 else { throw failure(errno) }
                close(current)
                current = next
                guard try device(of: current) == volume else { throw Failure.leavesVolume }
            }
            return current
        } catch {
            close(current)
            throw error
        }
    }

    private static func device(of descriptor: Int32) throws -> dev_t {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure(errno) }
        return info.st_dev
    }

    private static func failure(_ code: Int32) -> Failure {
        switch code {
        case EACCES, EPERM: .notPermitted
        case ELOOP, ENOTDIR: .notAFolder
        default: .unavailable
        }
    }
}
