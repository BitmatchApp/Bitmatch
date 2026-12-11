import Darwin
import Foundation

extension FileHandle {
    /// A pathname can change after the scan. Open without waiting for a FIFO
    /// writer, then validate the actual descriptor before the first read.
    static func openRegularFile(at url: URL) throws -> FileHandle {
        guard url.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSFilePathErrorKey: url.path])
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            _ = Darwin.close(fd)
            throw FileOperationError.unsafeOperation("BitMatch can only read regular files.")
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}
