import Darwin
import Foundation
import Security

/// ParaShoot's interactive API accepts one mount point terminated by LF.
/// There is no acknowledgement or erase result. Never retry a write.
final class ParaShootPipe: Sendable {
    static let bundleID = "io.ottomatic.parashoot"
    static let relativePath = "/Library/Application Support/ParaShoot/erase_mountpoint"

    enum Failure: Error {
        case unavailable, permission, invalidEndpoint, invalidMount, usedAsBackup, changed, timeout, write

        var message: String {
            switch self {
            case .unavailable: "Open ParaShoot on the Mac and review the card manually."
            case .permission: "BitMatch couldn’t access ParaShoot. Review the card manually."
            case .invalidEndpoint: "Couldn’t verify ParaShoot. Review the card manually."
            case .invalidMount: "ParaShoot needs a whole, detected camera card with a supported name."
            case .usedAsBackup: "This drive was used as a backup before. Nothing sent to ParaShoot."
            case .changed: "Card or queue changed. Nothing sent to ParaShoot."
            case .timeout: "ParaShoot check timed out. Nothing sent. Review the card on the Mac."
            case .write: "Couldn’t confirm delivery. Check ParaShoot on the Mac before trying manually."
            }
        }
    }

    private let descriptor: Int32
    private let line: Data
    @MainActor private var attempted = false

    /// The sandbox redirects Foundation's application support directory.
    /// The account home and this single entitlement path name the external FIFO.
    static func endpoint() throws -> String {
        var user = passwd()
        var result: UnsafeMutablePointer<passwd>?
        var buffer = [CChar](repeating: 0, count: 16_384)
        return try buffer.withUnsafeMutableBufferPointer { bytes in
            guard getpwuid_r(getuid(), &user, bytes.baseAddress!, bytes.count, &result) == 0,
                  result != nil, let directory = user.pw_dir,
                  let home = String(validatingCString: directory), home.hasPrefix("/") else {
                throw Failure.permission
            }
            return home + relativePath
        }
    }

    /// Check the running process, not just the name on disk. This is a
    /// compatibility check. The vendor's FIFO does not authenticate its reader.
    static func verifyReceiver(pid: pid_t) throws {
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: pid)] as CFDictionary
        let rule = "anchor apple generic and identifier \"\(bundleID)\" and certificate leaf[subject.OU] = \"V8C6P76W5U\""
        var guest: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest, SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(guest, [], requirement) == errSecSuccess else {
            throw Failure.invalidEndpoint
        }
    }

    static func request(for mount: String) throws -> Data {
        let name = mount.dropFirst("/Volumes/".count)
        guard mount.hasPrefix("/Volumes/"), !name.isEmpty, name != ".", name != "..",
              name == name.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.contains("/"), !name.contains("|"),
              name.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              mount.utf8.count < PIPE_BUF else { throw Failure.invalidMount }
        return Data((mount + "\n").utf8)
    }

    /// Settings may inspect the receiver without opening its pipe. Opening
    /// and closing a writer can wake the reader even if no bytes are sent.
    @discardableResult static func inspectEndpoint(at path: String) throws -> stat {
        var before = stat()
        guard lstat(path, &before) == 0 else { throw Self.openFailure(errno) }
        guard Self.isOwnedPipe(before) else { throw Failure.invalidEndpoint }
        return before
    }

    init(path: String, mount: String) throws {
        line = try Self.request(for: mount)
        let before = try Self.inspectEndpoint(at: path)
        // No create, truncate, blocking open or symlink traversal.
        let fd = open(path, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Self.openFailure(errno) }
        var after = stat()
        guard fstat(fd, &after) == 0, Self.isOwnedPipe(after),
              before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              fcntl(fd, F_SETNOSIGPIPE, 1) != -1 else {
            close(fd)
            throw Failure.invalidEndpoint
        }
        descriptor = fd
    }

    deinit { close(descriptor) }

    private static func isOwnedPipe(_ info: stat) -> Bool {
        (info.st_mode & S_IFMT) == S_IFIFO && info.st_uid == getuid() && info.st_nlink == 1
    }

    private static func openFailure(_ code: Int32) -> Failure {
        switch code {
        case ENOENT, ENXIO: .unavailable
        case EACCES, EPERM: .permission
        default: .invalidEndpoint
        }
    }

    /// One atomic nonblocking write. A disappearing reader must not deliver
    /// SIGPIPE to the transfer process.
    @MainActor func send() throws {
        guard !attempted else { throw Failure.write }
        attempted = true
        // An open reader can outlive a removed FIFO. Check the descriptor
        // itself after the last drive check, without reopening any path.
        var info = stat()
        guard fstat(descriptor, &info) == 0, Self.isOwnedPipe(info) else { throw Failure.invalidEndpoint }
        let written = line.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
        guard written == line.count else { throw Failure.write }
    }
}
