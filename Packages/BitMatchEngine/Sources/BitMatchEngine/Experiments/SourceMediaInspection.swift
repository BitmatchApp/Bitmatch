#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
/// Metadata-only triage. None of these findings establishes playability, copy
/// fidelity or card clearance. This must never act as an exclusion filter.
enum SourceMediaInspection {
    static let policyVersion = 1

    enum Measurement: Sendable {
        case logicalBytes(Int64)
        case unavailable
        case placeholder
    }

    enum Finding: Equatable, Sendable {
        case emptyMedia
        case nonemptyMedia
        case outsideRule
        case unknown
    }

    private static let extensions: Set<String> = [
        "mov", "mp4", "m4v", "mxf", "braw", "r3d", "ari", "arx", "crm", "mts", "m2ts",
        "wav", "bwf", "aif", "aiff", "caf", "flac",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "jpg", "jpeg", "heic"
    ]
    private static let supportFiles: Set<String> = ["xmp", "xml", "txt", "cpi", "thm", "srt", "mhl"]

    static func inspect(relativePath: String, kind: CardSource.TreeEntryKind,
                        size: Measurement) -> Finding {
        guard kind == .regularFile else { return .outsideRule }
        guard let name = relativePath.split(separator: "/", omittingEmptySubsequences: false).last,
              !name.isEmpty else { return .unknown }
        guard !name.hasPrefix("._") else { return .outsideRule }
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return .unknown }
        let suffix = name[name.index(after: dot)...].lowercased()
        if supportFiles.contains(suffix) { return .outsideRule }
        guard extensions.contains(suffix), case .logicalBytes(let bytes) = size,
              bytes >= 0 else { return .unknown }
        return bytes == 0 ? .emptyMedia : .nonemptyMedia
    }
}
#endif
