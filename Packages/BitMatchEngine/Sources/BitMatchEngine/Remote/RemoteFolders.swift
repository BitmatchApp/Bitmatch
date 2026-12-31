// RemoteFolders.swift - What a paired device sees while it browses the Mac's folders.
import Foundation

public enum RemoteFolderUse: String, Codable, Hashable, Sendable, Identifiable {
    case source, backup
    public var id: String { rawValue }
}

/// One drive or folder. It has a name and an opaque ID, never a path.
public struct RemoteFolderEntry: Codable, Hashable, Sendable, Identifiable {
    public enum Kind: String, Codable, Hashable, Sendable { case drive, shared, folder }
    public let id: String
    public let name: String
    public let kind: Kind
    public let freeBytes: Int64?
    public let totalBytes: Int64?
    public let isCard: Bool
    public init(id: String, name: String, kind: Kind, freeBytes: Int64? = nil,
                totalBytes: Int64? = nil, isCard: Bool = false) {
        self.id = id
        self.name = name
        self.kind = kind
        self.freeBytes = freeBytes
        self.totalBytes = totalBytes
        self.isCard = isCard
    }
}

public struct RemoteFolderPage: Codable, Hashable, Sendable {
    public let entries: [RemoteFolderEntry]
    /// Send it back with the same folder for the next page; nil at the end.
    public let nextCursor: String?
    /// Visible files beside the listed folders. Nil for the list of drives.
    public let fileCount: Int?
    /// This is the top of a connected drive, so choosing it takes all of it.
    public let isWholeDrive: Bool
    /// The Mac has not been allowed to read its drives yet.
    public let needsDriveAccess: Bool
    public init(entries: [RemoteFolderEntry], nextCursor: String?, fileCount: Int?,
                isWholeDrive: Bool, needsDriveAccess: Bool) {
        self.entries = entries
        self.nextCursor = nextCursor
        self.fileCount = fileCount
        self.isWholeDrive = isWholeDrive
        self.needsDriveAccess = needsDriveAccess
    }
}
