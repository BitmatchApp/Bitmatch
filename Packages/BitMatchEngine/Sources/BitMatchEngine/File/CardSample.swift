import CryptoKit
import Foundation

/// Standard reads the card once. A few small pieces of each larger file are
/// read again, to notice a card or reader that does not repeat itself. This
/// is a sample: one bad read elsewhere in the file goes unseen.
struct CardSample {
    static let pieceSize = 256 * 1024
    static let smallestFile: Int64 = 8 * 1024 * 1024

    private(set) var pieces: [(offset: Int64, count: Int, digest: SHA256.Digest)] = []
    private var targets: [Int64]
    private var position: Int64 = 0

    /// One random place in each third, so a retry looks somewhere else.
    init(fileSize: Int64, enabled: Bool) {
        let third = fileSize / 3
        targets = enabled && fileSize >= Self.smallestFile
            ? (0..<3).map { ($0 * third + Int64.random(in: 0..<third)) / 4096 * 4096 } : []
    }

    /// Takes the bytes as the card gave them, in order.
    mutating func observe(_ data: Data) {
        let end = position + Int64(data.count)
        while let target = targets.first, target < end {
            let start = data.startIndex + Int(max(target, position) - position)
            let piece = data[start..<min(start + Self.pieceSize, data.endIndex)]
            pieces.append((position + Int64(start - data.startIndex), piece.count, SHA256.hash(data: piece)))
            targets.removeFirst()
        }
        position = end
    }
}
