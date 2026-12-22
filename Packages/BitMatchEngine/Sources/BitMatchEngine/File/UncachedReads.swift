import Darwin
import Foundation

/// Reads that must come from the drive. `F_NOCACHE` alone keeps this reader
/// from filling the cache, but macOS still answers from pages another app has
/// already cached (measured 2026-12-22 on APFS and exFAT), so drop those too.
enum UncachedReads {
    /// False, with `errno` set, when the file system refuses uncached reads.
    static func begin(_ fd: Int32) -> Bool {
        guard fcntl(fd, F_NOCACHE, 1) != -1 else { return false }
        dropCachedPages(fd)
        return true
    }

    /// Best effort: some file systems cannot map a file. Unsaved writes are
    /// written out, not lost, and no page is read here. This cannot clear a
    /// cache inside the drive itself.
    private static func dropCachedPages(_ fd: Int32) {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return }
        // In parts, so a very large clip never needs that much address space.
        let part = 1 << 30
        var offset: off_t = 0
        while offset < info.st_size {
            let length = Int(min(off_t(part), info.st_size - offset))
            guard let pages = mmap(nil, length, PROT_READ, MAP_SHARED, fd, offset), pages != MAP_FAILED else { return }
            _ = msync(pages, length, MS_INVALIDATE)
            munmap(pages, length)
            offset += off_t(length)
        }
    }
}
