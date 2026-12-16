// ResultPathMatch.swift - Path text for matching written files to their backup.
import Foundation

/// Path text for deciding which backup a written file belongs to, without
/// touching the disk (the files may be gone, and there can be 100k rows).
public enum ResultPathMatch: Sendable {
    /// `/private/var`, `/private/tmp` and `/private/etc` are where macOS's
    /// `/var`, `/tmp` and `/etc` symlinks point, so both spellings compare equal.
    public static func comparablePath(_ path: String) -> String {
        PathContainment.comparablePath(path)
    }

    /// Both arguments are comparable paths. Keep the child's exact spelling
    /// even when a leading combining mark shares a Character with the slash.
    public static func relativePath(_ path: String, under root: String) -> String? {
        PathContainment.relativePath(path, under: root)
    }
}
