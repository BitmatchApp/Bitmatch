import Foundation
import Synchronization

/// A location described the way a person names it: the volume's own name and
/// the folders below its root.
///
/// iOS mounts an external card or drive at a folder named for the volume's
/// identifier (`…/userfsd/4ABA3EE4-…`), so the last path component of a card
/// chosen there is an identifier, not "A001". Everything that shows a card's
/// name, and the folder a backup is filed under, asks here instead.
public enum VolumeRoute {
    public struct Route: Equatable, Sendable {
        public let volumeName: String
        /// Folder names from the volume root down to the location; empty at the root.
        public let folders: [String]
    }

    /// Nil when the volume cannot be read right now (unplugged, no access).
    public static func route(for url: URL) -> Route? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var fresh = url
        fresh.removeAllCachedResourceValues()
        guard let values = try? fresh.resourceValues(forKeys: [.volumeURLKey, .volumeNameKey]),
              let root = values.volume,
              let name = values.volumeName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty
        else { return nil }
        return route(path: url.resolvingSymlinksInPath().standardizedFileURL.pathComponents,
                     volumeRoot: root.resolvingSymlinksInPath().standardizedFileURL.pathComponents,
                     volumeName: name)
    }

    static func route(path: [String], volumeRoot: [String], volumeName: String) -> Route? {
        guard path.starts(with: volumeRoot) else { return nil }
        return Route(volumeName: volumeName, folders: Array(path.dropFirst(volumeRoot.count)))
    }

    /// The name to show, and to file a backup under, for a chosen card or
    /// folder. This is the folder's own name except at a volume root whose
    /// folder name is only an identifier, where it is the volume's name.
    ///
    /// The first name read for such a volume is kept for good. A retry must
    /// file under the folder the first attempt used whether or not the card
    /// is connected or has been renamed since, and progress updates must not
    /// query removable media each time they draw.
    public static func cardName(for url: URL) -> String {
        let last = url.lastPathComponent
        guard isIdentifier(last) else { return last }
        let key = url.standardizedFileURL.path
        if let kept = remembered(for: key) { return kept }
        let live = route(for: url)
        let name = cardName(lastComponent: last, volumeName: live?.volumeName,
                            atVolumeRoot: live?.folders.isEmpty == true)
        if name != last { remember(name, for: key) }
        return name
    }

    /// Restores a name a transfer record carries. A recorded name wins over
    /// whatever the cache held: the record is what a retry must agree with.
    public static func adopt(_ name: String, for url: URL) {
        guard isIdentifier(url.lastPathComponent), !name.isEmpty else { return }
        remember(name, for: url.standardizedFileURL.path)
    }

    static func forget(_ url: URL) {
        let key = url.standardizedFileURL.path
        names.withLock { cache in
            if cache == nil { cache = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:] }
            guard cache?.removeValue(forKey: key) != nil else { return }
            UserDefaults.standard.set(cache, forKey: defaultsKey)
        }
    }

    static func cardName(lastComponent: String, volumeName: String?, atVolumeRoot: Bool) -> String {
        guard atVolumeRoot, isIdentifier(lastComponent),
              let raw = volumeName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty
        else { return lastComponent }
        return CameraLabelSettings.sanitizePathComponent(raw)
    }

    static func isIdentifier(_ component: String) -> Bool { UUID(uuidString: component) != nil }

    private static let defaultsKey = "BitMatchVolumeRouteNames"
    private static let names = Mutex<[String: String]?>(nil)

    private static func remembered(for key: String) -> String? {
        names.withLock { cache in
            if cache == nil { cache = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:] }
            return cache?[key]
        }
    }

    private static func remember(_ name: String, for key: String) {
        names.withLock { cache in
            if cache == nil { cache = UserDefaults.standard.dictionary(forKey: defaultsKey) as? [String: String] ?? [:] }
            guard cache?[key] != name else { return }
            cache?[key] = name
            UserDefaults.standard.set(cache, forKey: defaultsKey)
        }
    }
}
