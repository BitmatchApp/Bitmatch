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

    /// Best effort: some file systems cannot map a file, and another app can
    /// cache it again at any moment. A file with nothing in memory, the usual
    /// case, is left alone. Another app's unsaved changes are saved first
    /// (checked on APFS, HFS+, exFAT and FAT32). No page is read here, and
    /// this cannot clear a cache inside the drive itself.
    private static func dropCachedPages(_ fd: Int32) {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_size > 0 else { return }
        // In parts, so a very large clip never needs that much address space.
        let part = 1 << 30
        var offset: off_t = 0
        while offset < info.st_size {
            let length = Int(min(off_t(part), info.st_size - offset))
            guard let pages = mmap(nil, length, PROT_READ, MAP_SHARED, fd, offset), pages != MAP_FAILED else { return }
            defer { munmap(pages, length) }
            var resident = [CChar](repeating: 0, count: (length + Int(getpagesize()) - 1) / Int(getpagesize()))
            if mincore(pages, length, &resident) != 0 || resident.contains(where: { $0 & 1 != 0 }) {
                _ = msync(pages, length, MS_SYNC | MS_INVALIDATE)
            }
            offset += off_t(length)
        }
    }
}
