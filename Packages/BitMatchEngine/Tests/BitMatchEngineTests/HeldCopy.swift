import Foundation

/// Where a failed direct copy went. BitMatch moves it off the clip's name, so
/// a retry can use that name and nobody takes the half copy for the clip.
func heldCopy(of clip: URL) throws -> URL {
    let held = try FileManager.default
        .contentsOfDirectory(at: clip.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        .filter {
            $0.lastPathComponent.hasPrefix(clip.lastPathComponent + ".") && $0.pathExtension == "bitmatch-failed"
        }
    guard held.count == 1 else {
        throw CocoaError(.fileNoSuchFile, userInfo: [NSLocalizedDescriptionKey: "\(held.count) held copies of \(clip.path)"])
    }
    return held[0]
}
