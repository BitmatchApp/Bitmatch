// LocalFileAccess.swift - File access for folders the process can already read.
import Foundation

/// Use for folders the host can already access, such as its temporary directory.
/// This adapter opens no security scopes. The sandboxed Mac, iPad and iPhone
/// apps supply their own services for user-selected folders.
public struct LocalFileAccess: FileAccess, Sendable {
    public init() {}

    public func validateFileAccess(url: URL) async -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    public func startAccessing(url: URL) -> Bool {
        true
    }

    public func stopAccessing(url: URL) {}

    public func getFileList(from folderURL: URL) async throws -> [URL] {
        try await inventory(from: folderURL).files.map(\.url)
    }

    public func comparisonInventory(from folderURL: URL) async throws -> CardSource.SourceEnumeration? {
        try await inventory(from: folderURL)
    }

    public func getUnsupportedEntries(from folderURL: URL) async throws -> [String] {
        try await inventory(from: folderURL).unsupported.map(\.relativePath)
    }

    private func inventory(from folderURL: URL) async throws -> CardSource.SourceEnumeration {
        try await BoundedBlockingExecutor.check.performCancellable { check in
            try CardSource.enumerateSource(base: folderURL, checkCancellation: check)
        }
    }

    public func getFileSize(for url: URL) throws -> Int64 {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return attributes[.size] as? Int64 ?? 0
    }

    public func createDirectory(at url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    public func freeSpace(at url: URL) -> Int64 {
        do {
            let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return Int64(values.volumeAvailableCapacity ?? 0)
        } catch {
            SharedLogger.error("Error checking free space: \(error)", category: .transfer)
            return 0
        }
    }
}
