// IOSFileSystemService.swift - iOS-specific file system implementation
import Foundation
import UIKit
import UniformTypeIdentifiers
import BitMatchEngine

/// Stateless adapter. UIKit presentation runs on the main actor.
final class IOSFileSystemService: NSObject, FileSystemService, @unchecked Sendable {
    static let shared = IOSFileSystemService()
    
    private override init() {
        super.init()
    }
    
    // MARK: - FileSystemService Protocol Implementation
    
    @MainActor
    func selectSourceFolder() async -> URL? {
        return await selectFolder(allowMultiple: false).first
    }
    
    @MainActor
    func selectDestinationFolders() async -> [URL] {
        return await selectFolder(allowMultiple: true)
    }
    
    @MainActor
    func selectLeftFolder() async -> URL? {
        return await selectFolder(allowMultiple: false).first
    }
    
    @MainActor
    func selectRightFolder() async -> URL? {
        return await selectFolder(allowMultiple: false).first
    }
    
    func validateFileAccess(url: URL) async -> Bool {
        let canAccess = url.startAccessingSecurityScopedResource()
        defer { if canAccess { url.stopAccessingSecurityScopedResource() } }
        return FileManager.default.isReadableFile(atPath: url.path)
    }

    func startAccessing(url: URL) -> Bool {
        return url.startAccessingSecurityScopedResource()
    }

    func stopAccessing(url: URL) {
        url.stopAccessingSecurityScopedResource()
    }
    
    func getUnsupportedEntries(from folderURL: URL) async throws -> [String] {
        try await inventory(from: folderURL).unsupported.map(\.relativePath)
    }

    func comparisonInventory(from folderURL: URL) async throws -> CardSource.SourceEnumeration? {
        try await inventory(from: folderURL)
    }

    private func inventory(from folderURL: URL) async throws -> CardSource.SourceEnumeration {
        try await BoundedBlockingExecutor.transfer.performCancellable { check in
            let scoped = folderURL.startAccessingSecurityScopedResource()
            defer { if scoped { folderURL.stopAccessingSecurityScopedResource() } }
            return try CardSource.enumerateSource(base: folderURL, checkCancellation: check)
        }
    }

    func getFileList(from folderURL: URL) async throws -> [URL] {
        #if DEBUG
        let start = CFAbsoluteTimeGetCurrent()
        #endif

        // Enumeration can block on slow external storage; run it on the
        // engine's bounded blocking executor, not a cooperative thread. The
        // security scope is taken and released inside the job: a cancelled
        // caller returns at once while the enumeration may still be running,
        // and it must keep its access until it actually finishes.
        let fileURLs = try await BoundedBlockingExecutor.transfer.performCancellable { check in
            let scoped = folderURL.startAccessingSecurityScopedResource()
            defer { if scoped { folderURL.stopAccessingSecurityScopedResource() } }
            return try CardSource.enumerateRegularFiles(base: folderURL, checkCancellation: check)
        }.map(\.url)

        #if DEBUG
        let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        SharedLogger.debug("IOSFileSystemService: enumerated \(fileURLs.count) files in \(elapsedMs) ms")
        #endif

        return fileURLs
    }
    
    // NOTE: copyFile removed - all copying uses DestinationWriter.copyAllSafely() for atomic writes
    // The previous implementation was dangerous: it deleted destination before copy, risking data loss

    nonisolated func getFileSize(for url: URL) throws -> Int64 {
        // Compare holds the picked root's grant. Descendants and app-owned
        // files can already be readable without an individual extension.
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let size = attributes[.size] as? Int64 else { throw CocoaError(.fileReadUnknown) }
        return size
    }
    
    nonisolated func createDirectory(at url: URL) throws {
        #if os(iOS)
        // Attempt to acquire a security scope for the folder to be created,
        // or fall back to its parent directory.
        let didStartScope = url.startAccessingSecurityScopedResource()
        let parentDidStartScope: Bool = {
            if !didStartScope {
                let parent = url.deletingLastPathComponent()
                return parent.startAccessingSecurityScopedResource()
            }
            return false
        }()
        defer {
            if didStartScope { url.stopAccessingSecurityScopedResource() }
            if parentDidStartScope { url.deletingLastPathComponent().stopAccessingSecurityScopedResource() }
        }
        #endif

        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true
        )
    }
    
    nonisolated func freeSpace(at url: URL) -> Int64 {
        do {
            // iOS: Attempt to access security scoped resource if needed
            #if os(iOS)
            let didStart = url.startAccessingSecurityScopedResource()
            defer { if didStart { url.stopAccessingSecurityScopedResource() } }
            #endif
            
            let values = try url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
            return Int64(values.volumeAvailableCapacity ?? 0)
        } catch {
            SharedLogger.error("Error checking free space for \(url.path): \(error)")
            return 0
        }
    }
    
    @MainActor
    private func selectFolder(allowMultiple: Bool) async -> [URL] {
        await IOSDriverScanner.chooseFolders(allowMultiple: allowMultiple)
    }
}
