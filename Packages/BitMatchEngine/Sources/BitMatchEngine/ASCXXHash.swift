import Foundation
internal import CXXHash

/// One state per requested ASC digest. XXH3-64 and the older XXH64 have
/// equally long hex strings but are different algorithms.
final class ASCXXHash {
    enum Width { case short, long }
    private let state: OpaquePointer
    private let width: Width

    init(_ width: Width) throws {
        guard let pointer = XXH3_createState() else { throw SavedChecksumCheck.CheckError.unreadableEvidence }
        let status = width == .long ? XXH3_128bits_reset(pointer) : XXH3_64bits_reset(pointer)
        guard status == XXH_OK else {
            XXH3_freeState(pointer)
            throw SavedChecksumCheck.CheckError.unreadableEvidence
        }
        self.state = pointer
        self.width = width
    }

    deinit { XXH3_freeState(state) }

    func update(_ data: Data) throws {
        guard !data.isEmpty else { return }
        let status = data.withUnsafeBytes { bytes in
            width == .long
                ? XXH3_128bits_update(state, bytes.baseAddress, bytes.count)
                : XXH3_64bits_update(state, bytes.baseAddress, bytes.count)
        }
        guard status == XXH_OK else { throw SavedChecksumCheck.CheckError.unreadableEvidence }
    }

    var hex: String {
        switch width {
        case .short: return String(format: "%016llx", UInt64(XXH3_64bits_digest(state)))
        case .long:
            let value = XXH3_128bits_digest(state)
            return String(format: "%016llx%016llx", UInt64(value.high64), UInt64(value.low64))
        }
    }
}
