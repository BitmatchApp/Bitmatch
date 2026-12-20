#if SWIFT_PACKAGE && DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation

/// Read-only bridge to the existing marker and AppleDouble parsers for
/// Scripts/ascmhl/check_handoff.py. No marker grants transfer clearance.
extension ASCMHLGenerator {
    package static func inspectHandoff(at root: URL) throws -> [String: [String]] {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        let markers = files.filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
        let historyStatus = root.appendingPathComponent("ascmhl").appendingPathComponent(publicationStatusName)
        let hasStatus = fm.fileExists(atPath: historyStatus.path)
        guard markers.count <= 1, markers.isEmpty || hasStatus,
              markers.allSatisfy({ TransferStatusMarker.validatedStatus(at: $0, relativePath: $0.lastPathComponent) == .filesVerified })
        else { throw CocoaError(.fileReadCorruptFile) }
        if hasStatus {
            guard try publicationIsComplete(at: historyStatus) else { throw CocoaError(.fileReadCorruptFile) }
        }
        return ["markers": markers.map(\.lastPathComponent),
                "history": hasStatus ? ["ascmhl/" + publicationStatusName] : [],
                "companions": try AppleDoubleSelection.review(source: root)]
    }
}
#endif
