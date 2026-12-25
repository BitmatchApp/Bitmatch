// EngineProtocols.swift - What the engine needs from the platform, and what it returns.
import Foundation

// MARK: - File Access (engine)

/// What the engine needs from the file system: access scopes, listing,
/// sizes, directory creation and free space. No pickers.
public protocol FileAccess: Sendable {
    func validateFileAccess(url: URL) async -> Bool
    func startAccessing(url: URL) -> Bool
    func stopAccessing(url: URL)
    func getFileList(from folderURL: URL) async throws -> [URL]
    /// Local providers can return regular files, their identities and special
    /// entries in one walk. Other providers keep their separate listing APIs.
    func comparisonInventory(from folderURL: URL) async throws -> CardSource.SourceEnumeration?
    /// Relative paths of the entries under a folder that are not regular
    /// files (links, pipes, devices). A comparison cannot vouch for them, so
    /// it must name them instead of dropping them.
    func getUnsupportedEntries(from folderURL: URL) async throws -> [String]
    // DestinationWriter's descriptor-pinned fan-out path handles every local
    // copy with atomic writes, resume support, and streaming enumeration.
    nonisolated func getFileSize(for url: URL) throws -> Int64
    nonisolated func createDirectory(at url: URL) throws
    nonisolated func freeSpace(at url: URL) -> Int64
}

public extension FileAccess {
    func comparisonInventory(from folderURL: URL) async throws -> CardSource.SourceEnumeration? { nil }

    /// A file access that cannot see non-regular entries reports none.
    func getUnsupportedEntries(from folderURL: URL) async throws -> [String] { [] }
}

// MARK: - Checksum Service Protocol
public protocol ChecksumService: Sendable {
    typealias ProgressCallback = @Sendable (Double, String?) -> Void
    
    func generateChecksum(for fileURL: URL, type: ChecksumAlgorithm, progressCallback: ProgressCallback?) async throws -> String
    func verifyFileIntegrity(sourceURL: URL, destinationURL: URL, type: ChecksumAlgorithm, progressCallback: ProgressCallback?) async throws -> VerificationResult
    func performByteComparison(sourceURL: URL, destinationURL: URL, progressCallback: ProgressCallback?) async throws -> Bool
}

// MARK: - File Operations Service Protocol
public protocol FileOperationsService: Sendable {
    typealias ProgressCallback = @Sendable (OperationProgress) -> Void
    typealias IOProgressCallback = @Sendable (TransferIOProgress) -> Void
    typealias FileResultCallback = @Sendable (FileOperationResult) async -> Void
    
    func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL], 
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation

    /// Optional live telemetry channel. Existing service implementations can
    /// keep the original operation method; telemetry never affects the result.
    func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        ioProgressCallback: @escaping IOProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation
    
    func cancelOperation()
    func pauseOperation() async
    func resumeOperation() async
}

public extension FileOperationsService {
    func performFileOperation(
        sourceURL: URL,
        destinationURLs: [URL],
        verificationMode: VerificationMode,
        settings: CameraLabelSettings,
        estimatedTotalBytes: Int64?,
        progressCallback: @escaping ProgressCallback,
        ioProgressCallback: @escaping IOProgressCallback,
        onFileResult: FileResultCallback?
    ) async throws -> FileOperation {
        try await performFileOperation(
            sourceURL: sourceURL, destinationURLs: destinationURLs,
            verificationMode: verificationMode, settings: settings,
            estimatedTotalBytes: estimatedTotalBytes,
            progressCallback: progressCallback, onFileResult: onFileResult
        )
    }
}

// MARK: - Shared Result Types

public struct FileOperation: Sendable {
    public let id = UUID()
    public let sourceURL: URL
    public let destinationURLs: [URL]
    public let startTime: Date
    public var endTime: Date?
    public internal(set) var results: [FileOperationResult]
    /// The fail-closed source manifest used by this run. Completion is never
    /// successful when this authoritative coverage is unavailable.
    public let sourceManifest: [URL]?
    /// Canonical path/size/modification-date fingerprint of the manifest.
    public let sourceFingerprint: String?
    /// Bound to this verification, never reconstructed from a History row.
    public internal(set) var liveEvidence: LiveTransferEvidence?

    /// Keep the live check valid across BitMatch's own ASC MHL entries.
    public mutating func accept(_ extensions: [ASCMHLChainExtension]) {
        for item in extensions {
            liveEvidence?.acceptExtendedChain(item)
            let chain = ResultPathMatch.comparablePath(item.root.appendingPathComponent("ascmhl/ascmhl_chain.xml").path)
            for index in results.indices where ResultPathMatch.comparablePath(results[index].destinationURL.path) == chain {
                results[index].verificationResult?.published = item.published
            }
        }
    }

    /// Fails the copies that the ASC MHL step read again and found different.
    /// Returns the positions in `results` that changed.
    public mutating func failChangedCopies(_ copies: [URL]) -> [Int] {
        let paths = Set(copies.map { ResultPathMatch.comparablePath($0.path) })
        guard !paths.isEmpty else { return [] }
        // The live check covers the whole transfer, so it no longer holds.
        liveEvidence = nil
        let changed = results.indices.filter {
            results[$0].success && paths.contains(ResultPathMatch.comparablePath(results[$0].destinationURL.path))
        }
        for index in changed {
            let row = results[index]
            var failure = FileOperationResult(
                sourceURL: row.sourceURL, destinationURL: row.destinationURL, success: false,
                error: completionGateError(
                    "\(row.destinationURL.lastPathComponent) changed on the backup after verification. Keep the source media.",
                    reason: .destinationChangedAfterCheck),
                fileSize: row.fileSize, verificationResult: nil, processingTime: 0)
            failure.recordedChecksumBeforeFailure = row.verifiedChecksum
            results[index] = failure
        }
        return changed
    }
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    public internal(set) var sourceMediaConcern: String? = nil

    public mutating func noteCardConcern(_ concern: String) { sourceMediaConcern = sourceMediaConcern ?? concern }
    #endif
    public let verificationMode: VerificationMode
    public let settings: CameraLabelSettings
    /// Classifier-backed paths for this run. Public/manual operations have no
    /// such fact; only the pipeline can record it after validating the review.
    public internal(set) var reviewedAppleDoubleExclusionPaths: [String]? = nil
    /// Card-relative paths of the Finder view files (`.DS_Store`) this run
    /// skipped. Empty when the setting was on and none were found; nil when
    /// the setting was off or the run predates it. Only the pipeline records it.
    public internal(set) var skippedFinderMetadataPaths: [String]? = nil
    /// The copy and verify workers this run used, decided from the user's
    /// choice and the storage it found. Only the pipeline records it.
    public internal(set) var concurrency: TransferConcurrencyPlan? = nil
    /// Active write and flush intervals, in destination order. Advisory only.
    public internal(set) var backupWrites: [BackupWriteMeasurement]? = nil
    public let estimatedTotalBytes: Int64? // For improved ETA calculation
    
    public var duration: TimeInterval? {
        guard let endTime = endTime else { return nil }
        return endTime.timeIntervalSince(startTime)
    }

    public init(sourceURL: URL, destinationURLs: [URL], startTime: Date, endTime: Date?, results: [FileOperationResult], sourceManifest: [URL]? = nil, sourceFingerprint: String? = nil, verificationMode: VerificationMode, settings: CameraLabelSettings, estimatedTotalBytes: Int64?) {
        self.sourceURL = sourceURL
        self.destinationURLs = destinationURLs
        self.startTime = startTime
        self.endTime = endTime
        self.results = results
        self.sourceManifest = sourceManifest
        self.sourceFingerprint = sourceFingerprint
        self.verificationMode = verificationMode
        self.settings = settings
        self.estimatedTotalBytes = estimatedTotalBytes
    }
}

public struct FileOperationResult: Sendable {
    public let sourceURL: URL
    public let destinationURL: URL
    public let success: Bool
    public let error: Error?
    public let fileSize: Int64
    public internal(set) var verificationResult: VerificationResult?
    public let processingTime: TimeInterval
    /// Advisory only. A verified copy remains verified when its source clip
    /// appears incomplete, because the destination still matches the card.
    public let clipIntegrity: ClipIntegrityFinding?
    /// True when the destination file already existed and was proven identical,
    /// so this run verified it without writing a new copy.
    public let wasReused: Bool
    /// Failed-readback marking outcome (`marked`, `nameOccupied`,
    /// `fileChanged`, `fileMissing`, `nameTooLong`, `swapped`) when a
    /// checksum mismatch triggered marking; otherwise nil.
    public let failedOutputMarking: String?
    /// One-time re-copy outcome after a failed readback: `recovered`
    /// (re-copy verified) or `stillFailed`. Nil when no re-copy ran.
    public let recopyOutcome: String?
    
    public var excludedAppleDouble: Bool = false
    /// A Finder view file (`.DS_Store`) skipped by the user's setting. Never
    /// copied, never a success.
    public var skippedFinderMetadata: Bool = false
    /// Set only on a row an end-of-run check failed after this backup's
    /// readback had verified the file: the checksum that readback recorded.
    /// Never makes the row verified (`verificationResult` stays nil).
    public var recordedChecksumBeforeFailure: String? = nil

    /// Canonical `ResultFailureReason` token the writer set on `error`.
    public var failureDetail: String? {
        (error as NSError?)?.userInfo["BitMatchFailureDetail"] as? String
    }

    public var failureReason: String? {
        (error as NSError?)?.userInfo[ResultFailureReason.userInfoKey] as? String
    }

    public var outcome: ResultOutcome {
        if excludedAppleDouble { return .excludedAppleDouble }
        if skippedFinderMetadata { return .skippedFinderMetadata }
        if let verification = verificationResult {
            return verification.isValid ? .verified : .checksumMismatch
        }
        // A second I/O error must not erase the initial readback mismatch.
        // Its specific reason stays attached to the failed re-copy. Do not
        // assign the first file's digests to an unverified replacement.
        if !success, recopyOutcome == "stillFailed" { return .checksumMismatch }
        return success ? .copiedUnverified : .failed
    }

    public var statusDescription: String { outcome.statusText }

    /// The checksum a successful readback recorded; nil unless this row verified.
    var verifiedChecksum: String? {
        guard success, let verification = verificationResult, verification.isValid else { return nil }
        return verification.sourceChecksum
    }

    public init(sourceURL: URL, destinationURL: URL, success: Bool, error: Error?, fileSize: Int64, verificationResult: VerificationResult?, processingTime: TimeInterval, clipIntegrity: ClipIntegrityFinding? = nil, wasReused: Bool = false, failedOutputMarking: String? = nil, recopyOutcome: String? = nil) {
        self.sourceURL = sourceURL
        self.destinationURL = destinationURL
        self.success = success
        self.error = error
        self.fileSize = fileSize
        self.verificationResult = verificationResult
        self.processingTime = processingTime
        self.clipIntegrity = clipIntegrity
        self.wasReused = wasReused
        self.failedOutputMarking = failedOutputMarking
        self.recopyOutcome = recopyOutcome
    }

    func preservingReuse(_ reused: Bool) -> Self {
        var result = Self(
            sourceURL: sourceURL, destinationURL: destinationURL, success: success,
            error: error, fileSize: fileSize, verificationResult: verificationResult,
            processingTime: processingTime, clipIntegrity: clipIntegrity,
            wasReused: success && (wasReused || reused),
            failedOutputMarking: failedOutputMarking,
            recopyOutcome: recopyOutcome
        )
        result.excludedAppleDouble = excludedAppleDouble
        result.skippedFinderMetadata = skippedFinderMetadata
        result.recordedChecksumBeforeFailure = recordedChecksumBeforeFailure
        return result
    }
}
