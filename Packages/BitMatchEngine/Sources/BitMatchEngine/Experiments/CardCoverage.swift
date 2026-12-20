#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation

/// A read-only snapshot. It cannot become transfer evidence, a retry plan,
/// a live card check, or permission to erase/eject. Never persisted.
public enum CardCoverage {
    public struct Difference: Sendable, Equatable {
        public enum Reason: String, Sendable {
            case unrecorded = "Not in this transfer"
            case sourceChanged = "Source differs from the record"
            case missing = "No regular file at the backup path"
            case changed = "Backup differs from the record"
            case unreadable = "Couldn’t check this file"
            case unsupported = "Unsupported source item"
            case emptyRecording = "Empty recording on source"
            case noLongerOnSource = "Recorded file absent from source"
        }
        public let path: String
        public let reason: Reason
    }

    public struct Backup: Sendable {
        public enum Status: Sendable, Equatable {
            case checked, partial, unavailable, insufficientRecord, changedDuringCheck
        }
        public let index: Int
        public let status: Status
        public let matched: Int
        public let differences: [Difference]

        static func skipped(_ index: Int, _ status: Status) -> Self {
            Self(index: index, status: status, matched: 0, differences: [])
        }
    }

    public struct Snapshot: Sendable {
        public let checkedAt: Date
        /// Nil when there was no eligible, connected backup to compare.
        public let sourceCount: Int?
        public let sourceDifferences: [Difference]
        public let backups: [Backup]
        /// Remaining regular source files with no confirmed copy among the
        /// folders actually checked. Nil if no comparison could be trusted.
        public let withoutMatch: [String]?
    }

    /// History is newest first. Never look through a newer failure, Quick
    /// run, or pending attempt to find an older, more encouraging result.
    public static func latest(for source: LocalTransferResource, in records: [LocalTransferRecord]) -> LocalTransferRecord? {
        guard let volume = source.volumeID, UUID(uuidString: volume) != nil,
              source.creationDate != nil, source.resourceID != nil else { return nil }
        return records.first { $0.source.namesSameFolder(as: source) }
    }

    /// The existing journal plan validates evidence and maps camera paths
    /// to their actual (including project/roll) locations on each backup.
    private struct Destination {
        let plan: BackupRecoveryPlan
        let access: LocalTransferReadAccess
        let root: PinnedDestinationDirectory
        var verified: [(String, VerifiedFileIdentity)] = []
        var differences: [Difference] = []

        func finish(sourceHasIssues: Bool, check: () throws -> Void) throws -> Backup {
            do {
                for (path, stamp) in verified {
                    try check()
                    guard try root.currentRegularFileIdentity(at: path) == stamp else {
                        return .skipped(plan.index, .changedDuringCheck)
                    }
                }
                try plan.resource.validateIdentity(at: access.url)
                guard root.logicalRootStillMatchesPinnedDirectory() else {
                    return .skipped(plan.index, .changedDuringCheck)
                }
                let partial = sourceHasIssues || verified.count + differences.count != plan.files.count
                return Backup(index: plan.index, status: partial ? .partial : .checked,
                              matched: verified.count, differences: differences)
            } catch is CancellationError { throw CancellationError() }
            catch { return .skipped(plan.index, .unavailable) }
        }
    }

    /// Never mount a missing volume, follow a moved bookmark to another
    /// folder or materialize provider files just because a card was selected.
    private static func localAccess(_ resource: LocalTransferResource) throws -> LocalTransferReadAccess {
        guard let id = resource.volumeID, UUID(uuidString: id) != nil,
              !BackupTargetPolicy.isCloudManagedPath(resource.url.path) else { throw BackupRecoveryError.storage }
        var stale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting, .withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = [.withoutUI]
        #endif
        let url = try URL(resolvingBookmarkData: resource.bookmark, options: options,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        // Bookmark resolution expands Darwin's /var and /tmp aliases.
        // Keep exact spelling for each component after alias expansion.
        guard !stale, url.isFileURL, PathContainment.comparableComponents(url.path).elementsEqual(
            PathContainment.comparableComponents(resource.url.path), by: { $0.utf8.elementsEqual($1.utf8) }
        ) else {
            throw BackupRecoveryError.storage
        }
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let info = try url.resourceValues(forKeys: [.volumeIsLocalKey, .isUbiquitousItemKey])
            guard info.volumeIsLocal == true, info.isUbiquitousItem != true,
                  !BackupTargetPolicy.isCloudManagedPath(url.resolvingSymlinksInPath().path) else {
                throw BackupRecoveryError.storage
            }
            try resource.validateIdentity(at: url)
            return LocalTransferReadAccess(url: url, scoped: scoped)
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
    }

    private static func inventory(_ scan: CardSource.SourceEnumeration) throws -> [Data: VerifiedFileIdentity] {
        var files = [Data: VerifiedFileIdentity]()
        for item in scan.files {
            guard let identity = item.identity, identity.inode != 0,
                  files.updateValue(identity, forKey: Data(item.relativePath.utf8)) == nil
            else { throw BackupRecoveryError.evidence }
        }
        return files
    }

    /// Blocking. Use a bounded drive worker. One source pass irrespective
    /// of backup count. Each successful read must match the *recorded*
    /// SHA-256, including when both drives now hold identical changed bytes.
    public static func inspect(
        source: LocalTransferResource, record: LocalTransferRecord,
        checkCancellation check: @Sendable () throws -> Void = { try Task.checkCancellation() },
        progress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) throws -> Snapshot {
        try check()
        guard latest(for: source, in: [record]) != nil, !record.hasPendingReportRecovery,
              record.state == .completed || record.state == .issues,
              record.verificationMode != .quick, !record.destinations.isEmpty else {
            throw BackupRecoveryError.evidence
        }
        let access = try localAccess(source)
        defer { access.release() }
        try record.source.validateIdentity(at: access.url)
        let card = try PinnedDestinationDirectory.open(destination: access.url, rootComponents: [], createMissing: false)
        var active: [Destination] = []
        defer { for item in active { item.access.release() } }
        var backups: [Backup] = []
        for index in record.destinations.indices {
            try check()
            let plan: BackupRecoveryPlan
            do { plan = try BackupRecoveryPlan(record: record, index: index) }
            catch is CancellationError { throw CancellationError() }
            catch {
                backups.append(.skipped(index, .insufficientRecord))
                continue
            }
            if let baseline = active.first?.plan.files, !plan.files.elementsEqual(baseline, by: {
                $0.path.utf8.elementsEqual($1.path.utf8) && $0.sha256 == $1.sha256 && $0.size == $1.size
            }) {
                backups.append(.skipped(index, .insufficientRecord))
                continue
            }
            try check()
            do {
                let drive = try localAccess(plan.resource)
                do {
                    guard SafetyValidator.folderOverlap(access.url, drive.url) == nil else {
                        throw BackupRecoveryError.storage
                    }
                    let root = try PinnedDestinationDirectory.open(destination: drive.url, rootComponents: [], createMissing: false)
                    active.append(Destination(plan: plan, access: drive, root: root))
                } catch { drive.release(); throw error }
            } catch { backups.append(.skipped(index, .unavailable)) }
        }
        try check()
        guard let baseline = active.first?.plan.files else {
            return Snapshot(checkedAt: Date(), sourceCount: nil, sourceDifferences: [], backups: backups,
                            withoutMatch: nil)
        }
        let scan = try CardSource.enumerateSource(base: access.url, checkCancellation: check)
        let initial = try inventory(scan)
        var issues = scan.unsupported.map { Difference(path: $0.relativePath, reason: .unsupported) }
        let recorded = Set(baseline.map { Data($0.path.utf8) })
        var eligible = Set<Data>()
        for (offset, file) in baseline.enumerated() {
            try check()
            progress(offset, baseline.count * (1 + active.count))
            let key = Data(file.path.utf8)
            guard let stamp = initial[key] else {
                issues.append(.init(path: file.path, reason: .noLongerOnSource))
                continue
            }
            do {
                _ = try file.read(from: card, at: file.path, expected: stamp, consume: { _ in try check() })
                eligible.insert(key)
            } catch is CancellationError { throw CancellationError() }
            catch BackupRecoveryError.changed { issues.append(.init(path: file.path, reason: .sourceChanged)) }
            catch { issues.append(.init(path: file.path, reason: .unreadable)) }
        }
        for item in scan.files {
            try check()
            let key = Data(item.relativePath.utf8)
            if SourceMediaInspection.inspect(relativePath: item.relativePath, kind: .regularFile,
                                             size: .logicalBytes(item.size)) == .emptyMedia {
                eligible.remove(key)
                issues.append(.init(path: item.relativePath, reason: .emptyRecording))
            } else if !recorded.contains(key) {
                issues.append(.init(path: item.relativePath, reason: .unrecorded))
            }
        }

        for i in active.indices {
            let drive = active[i]
            for (offset, file) in drive.plan.files.enumerated() {
                try check()
                progress((i + 1) * baseline.count + offset, baseline.count * (1 + active.count))
                guard eligible.contains(Data(file.path.utf8)) else { continue }
                do {
                    guard let stamp = try drive.root.currentRegularFileIdentity(at: file.backupPath) else {
                        active[i].differences.append(.init(path: file.path, reason: .missing))
                        continue
                    }
                    guard !CardSource.isDatalessFile(drive.access.url.appendingPathComponent(file.backupPath)) else {
                        active[i].differences.append(.init(path: file.path, reason: .unreadable))
                        continue
                    }
                    let identity = try file.read(from: drive.root, at: file.backupPath, expected: stamp,
                                                 consume: { _ in try check() })
                    active[i].verified.append((file.backupPath, identity))
                } catch is CancellationError { throw CancellationError() }
                catch BackupRecoveryError.changed { active[i].differences.append(.init(path: file.path, reason: .changed)) }
                catch { active[i].differences.append(.init(path: file.path, reason: .unreadable)) }
            }
        }
        for drive in active {
            try check()
            backups.append(try drive.finish(sourceHasIssues: !issues.isEmpty, check: check))
        }
        // Take the intersection of gaps, never the sum of matches.
        // Two drives can match the very same file and both miss another.
        var gaps: Set<Data>?
        for backup in backups where backup.status == .checked || backup.status == .partial {
            var missed = Set<Data>()
            for difference in backup.differences {
                try check()
                missed.insert(Data(difference.path.utf8))
            }
            if gaps == nil { gaps = missed } else { gaps?.formIntersection(missed) }
            if gaps?.isEmpty == true { break }
        }
        let withoutMatch = try gaps.map { missed in
            try scan.files.compactMap { entry -> String? in
                try check()
                let key = Data(entry.relativePath.utf8)
                return !eligible.contains(key) || missed.contains(key) ? entry.relativePath : nil
            }
        }
        let final = try CardSource.enumerateSource(base: access.url, checkCancellation: check)
        guard try inventory(final) == initial, Set(final.unsupported) == Set(scan.unsupported),
              card.logicalRootStillMatchesPinnedDirectory() else { throw BackupRecoveryError.conflict }
        try record.source.validateIdentity(at: access.url)
        try check()
        return Snapshot(checkedAt: Date(), sourceCount: scan.files.count, sourceDifferences: issues,
                        backups: backups.sorted { $0.index < $1.index }, withoutMatch: withoutMatch)
    }
}
#endif
