import Foundation
import BitMatchEngine

/// A scan must fail if its size cannot be represented. Presentation can
/// still show the file count and omit the unavailable size or estimate.
enum TransferByteCount {
    static func adding(_ size: Int64, to total: Int64) throws -> Int64 {
        let (sum, overflow) = total.addingReportingOverflow(size)
        guard size >= 0, total >= 0, !overflow else {
            throw FileOperationError.unsafeOperation("Source size exceeds the supported range")
        }
        return sum
    }

    static func total(_ sizes: some Sequence<Int64>) -> Int64? {
        try? sizes.reduce(Int64(0)) { try adding($1, to: $0) }
    }

    static func planned(sourceBytes: Int64?, destinations: Int) -> Int64? {
        guard let sourceBytes, sourceBytes >= 0, destinations > 0 else { return nil }
        let (bytes, overflow) = sourceBytes.multipliedReportingOverflow(by: Int64(destinations))
        return overflow ? nil : bytes
    }
}

/// File-size wording used by presentation models. Empty content is named,
/// rather than rendered as a zero-byte unit that varies by locale.
enum ByteCountPresentation {
    static func fileSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "Empty" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func capacity(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "No space" }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}
