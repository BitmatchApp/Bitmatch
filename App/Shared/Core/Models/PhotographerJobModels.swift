import Foundation
import BitMatchEngine

/// A presentation-level workflow choice. The existing photographer data
/// model remains the persistence substrate while projects gain a broader
/// product identity.
/// Case order is the picker order: Video / DIT first (most offloads).
enum ProjectWorkflow: String, Codable, CaseIterable, Sendable {
    case videoDIT
    case photography
    case general

    var title: String {
        switch self {
        case .photography: "Photography"
        case .videoDIT: "Video / DIT"
        case .general: "General media"
        }
    }

    var contributorLabel: String {
        switch self {
        case .photography: "Photographer"
        case .videoDIT: "Operator"
        case .general: "Contributor"
        }
    }

    /// Placeholders that read as examples, never as filled-in values.
    var fieldExamples: (client: String, job: String, contributor: String, camera: String) {
        switch self {
        case .videoDIT: ("e.g. Northlight Films", "e.g. Day 3", "e.g. A-cam DIT", "e.g. Sony FX6")
        case .photography: ("e.g. Smith", "e.g. Smith Wedding", "e.g. Alex", "e.g. Sony A7 IV")
        case .general: ("e.g. Acme", "e.g. Spring Campaign", "e.g. Alex", "e.g. GoPro")
        }
    }

    var sourceUnitLabel: String {
        switch self {
        case .photography: "Card"
        case .videoDIT: "Media"
        case .general: "Package"
        }
    }
}

enum PhotographerEventType: String, Codable, CaseIterable, Sendable {
    case wedding = "Wedding"
    case event = "Event"
    case portrait = "Portrait"
    case commercial = "Commercial"
}

enum FolderLayerKind: String, Codable, CaseIterable, Hashable, Sendable {
    case dateAndJob
    case originals
    case photographer
    case camera
    case cardNumber
}

struct FolderLayer: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var kind: FolderLayerKind
    var isEnabled: Bool
}

struct FolderRecipe: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var layers: [FolderLayer]

    static let wedding = FolderRecipe(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!,
        name: "Wedding",
        layers: FolderLayerKind.allCases.map {
            FolderLayer(id: UUID(), kind: $0, isEnabled: true)
        }
    )

    static let videoDIT = FolderRecipe(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000002")!,
        name: "Video / DIT",
        layers: [
            .dateAndJob, .originals, .camera, .cardNumber
        ].map { FolderLayer(id: UUID(), kind: $0, isEnabled: true) }
    )

    static let generalMedia = FolderRecipe(
        id: UUID(uuidString: "00000000-0000-0000-0000-000000000003")!,
        name: "General media",
        layers: [
            .dateAndJob, .originals, .cardNumber
        ].map { FolderLayer(id: UUID(), kind: $0, isEnabled: true) }
    )

    static let builtInRecipes = [wedding, videoDIT, generalMedia]

    static func builtInRecipe(id: UUID) -> FolderRecipe? {
        builtInRecipes.first { $0.id == id }
    }
}

extension ProjectWorkflow {
    var defaultRecipe: FolderRecipe {
        switch self {
        case .photography: .wedding
        case .videoDIT: .videoDIT
        case .general: .generalMedia
        }
    }
}

struct FolderRecipeContext: Codable, Equatable, Sendable {
    let eventDate: Date
    let jobName: String
    let photographer: String
    let camera: String
    let cardNumber: Int
}

struct RenderedFolderRecipe: Codable, Equatable, Sendable {
    let components: [String]
    var relativePath: String { components.joined(separator: "/") }
}

enum FolderRecipeError: LocalizedError, Codable, Equatable, Sendable {
    case missingRequiredValue(String)
    case invalidCardNumber

    var errorDescription: String? {
        switch self {
        case .missingRequiredValue(let label): return "Enter a value for \(label)."
        case .invalidCardNumber: return "Card number must be greater than zero."
        }
    }
}

enum PhotographerLocalState: String, Codable, Sendable {
    case notStarted, copying, verifying, locallySafe, issues, cancelled
}

struct PhotographerIdentity: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
}

struct CardProvenance: Codable, Equatable, Sendable {
    var photographerID: UUID
    var photographerName: String
    var cameraName: String
    var cardNumber: Int
    var preliminaryFingerprint: String?
    var confirmedFingerprint: String?
}

struct CardIngest: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var provenance: CardProvenance
    var sourceDisplayName: String
    var renderedRelativePath: String
    var localState: PhotographerLocalState
    var startedAt: Date?
    var locallySafeAt: Date?
    var fileCount: Int
    var totalBytes: Int64
    var verifiedDestinationCount: Int
    var remoteBackupSummaries: [UUID: RemoteBackupCardSummary]
    /// Source paths of the skipped Finder view files the run proved, set only
    /// with `.locallySafe`. They are on the card (`fileCount`) but on no
    /// backup, so they are never part of the card's artifacts. Nil when none.
    var skippedFinderMetadataPaths: [String]? = nil
    /// Of `skippedFinderMetadataPaths`, how many the setup analysis counted
    /// in `fileCount`. A `.DS_Store` Finder wrote after the analysis is
    /// skipped but was never counted. Set with the paths; nil when none were
    /// skipped and for cards saved before this field (all counted).
    var countedSkippedFinderMetadataCount: Int? = nil
    /// Nil denotes cards saved before History settlement tracking was added.
    var historySettled: Bool? = nil

    init(
        id: UUID,
        provenance: CardProvenance,
        sourceDisplayName: String,
        renderedRelativePath: String,
        localState: PhotographerLocalState,
        startedAt: Date?,
        locallySafeAt: Date?,
        fileCount: Int,
        totalBytes: Int64,
        verifiedDestinationCount: Int = 0,
        remoteBackupSummaries: [UUID: RemoteBackupCardSummary] = [:]
    ) {
        self.id = id
        self.provenance = provenance
        self.sourceDisplayName = sourceDisplayName
        self.renderedRelativePath = renderedRelativePath
        self.localState = localState
        self.startedAt = startedAt
        self.locallySafeAt = locallySafeAt
        self.fileCount = fileCount
        self.totalBytes = totalBytes
        self.verifiedDestinationCount = verifiedDestinationCount
        self.remoteBackupSummaries = remoteBackupSummaries
    }

    private enum CodingKeys: String, CodingKey {
        case id, provenance, sourceDisplayName, renderedRelativePath, localState
        case startedAt, locallySafeAt, fileCount, totalBytes, verifiedDestinationCount, remoteBackupSummaries
        case skippedFinderMetadataPaths, countedSkippedFinderMetadataCount, historySettled
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        provenance = try values.decode(CardProvenance.self, forKey: .provenance)
        sourceDisplayName = try values.decode(String.self, forKey: .sourceDisplayName)
        renderedRelativePath = try values.decode(String.self, forKey: .renderedRelativePath)
        localState = try values.decode(PhotographerLocalState.self, forKey: .localState)
        startedAt = try values.decodeIfPresent(Date.self, forKey: .startedAt)
        locallySafeAt = try values.decodeIfPresent(Date.self, forKey: .locallySafeAt)
        fileCount = try values.decode(Int.self, forKey: .fileCount)
        totalBytes = try values.decode(Int64.self, forKey: .totalBytes)
        verifiedDestinationCount = try values.decodeIfPresent(Int.self, forKey: .verifiedDestinationCount) ?? 0
        remoteBackupSummaries = try values.decodeIfPresent([UUID: RemoteBackupCardSummary].self, forKey: .remoteBackupSummaries) ?? [:]
        skippedFinderMetadataPaths = try values.decodeIfPresent([String].self, forKey: .skippedFinderMetadataPaths)
        countedSkippedFinderMetadataCount = try values.decodeIfPresent(Int.self, forKey: .countedSkippedFinderMetadataCount)
        historySettled = try values.decodeIfPresent(Bool.self, forKey: .historySettled)
    }
}

#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
struct ProductionRollDraft: Codable, Equatable, Sendable {
    var day = 1
    var sound = false
    var roll = ""
    var layout: ProductionFolderPreview.Layout = .dayFirst

    // NFC and NFD may identify different media on byte-preserving volumes.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.day == rhs.day && lhs.sound == rhs.sound && lhs.layout == rhs.layout
            && lhs.roll.utf8.elementsEqual(rhs.roll.utf8)
    }

    func preview(job: String, camera: String) throws -> ProductionFolderPreview {
        try ProductionFolderPreview(production: job, day: day, department: sound ? .sound : .camera(camera),
                                    roll: roll, layout: layout)
    }
}
#endif

struct PhotographerSetupSignature: Codable, Equatable, Sendable {
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    var productionRoll: ProductionRollDraft? = nil

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.productionRoll == rhs.productionRoll && lhs.clientName == rhs.clientName
            && lhs.eventDate == rhs.eventDate && lhs.photographerName == rhs.photographerName
            && lhs.cardNumber == rhs.cardNumber && lhs.recipe == rhs.recipe
            && lhs.jobName.utf8.elementsEqual(rhs.jobName.utf8)
            && lhs.cameraName.utf8.elementsEqual(rhs.cameraName.utf8)
    }
    #endif
    let clientName: String
    let jobName: String
    let eventDate: Date
    let photographerName: String
    let cameraName: String
    let cardNumber: Int
    let recipe: FolderRecipe
}

struct PhotographerJob: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var eventDate: Date
    var clientName: String
    var jobName: String
    var eventType: PhotographerEventType
    var photographers: [PhotographerIdentity]
    var recipe: FolderRecipe
    var requiredLocalCopyCount: Int
    var cardIngests: [CardIngest]
    var remoteBackupConfiguration: RemoteBackupConfiguration? = nil
    var workflow: ProjectWorkflow = .photography
    var createdAt: Date
    var updatedAt: Date

    init(
        id: UUID,
        eventDate: Date,
        clientName: String,
        jobName: String,
        eventType: PhotographerEventType,
        photographers: [PhotographerIdentity],
        recipe: FolderRecipe,
        requiredLocalCopyCount: Int,
        cardIngests: [CardIngest],
        remoteBackupConfiguration: RemoteBackupConfiguration? = nil,
        workflow: ProjectWorkflow = .photography,
        createdAt: Date,
        updatedAt: Date
    ) {
        self.id = id
        self.eventDate = eventDate
        self.clientName = clientName
        self.jobName = jobName
        self.eventType = eventType
        self.photographers = photographers
        self.recipe = recipe
        self.requiredLocalCopyCount = requiredLocalCopyCount
        self.cardIngests = cardIngests
        self.remoteBackupConfiguration = remoteBackupConfiguration
        self.workflow = workflow
        self.createdAt = createdAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, eventDate, clientName, jobName, eventType, photographers, recipe
        case requiredLocalCopyCount, cardIngests, remoteBackupConfiguration, workflow, createdAt, updatedAt
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        eventDate = try values.decode(Date.self, forKey: .eventDate)
        clientName = try values.decode(String.self, forKey: .clientName)
        jobName = try values.decode(String.self, forKey: .jobName)
        eventType = try values.decode(PhotographerEventType.self, forKey: .eventType)
        photographers = try values.decode([PhotographerIdentity].self, forKey: .photographers)
        recipe = try values.decode(FolderRecipe.self, forKey: .recipe)
        requiredLocalCopyCount = try values.decode(Int.self, forKey: .requiredLocalCopyCount)
        cardIngests = try values.decode([CardIngest].self, forKey: .cardIngests)
        remoteBackupConfiguration = try values.decodeIfPresent(RemoteBackupConfiguration.self, forKey: .remoteBackupConfiguration)
        workflow = try values.decodeIfPresent(ProjectWorkflow.self, forKey: .workflow) ?? .photography
        createdAt = try values.decode(Date.self, forKey: .createdAt)
        updatedAt = try values.decode(Date.self, forKey: .updatedAt)
    }
}

struct PhotographerPreset: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    var name: String
    var eventType: PhotographerEventType
    var recipe: FolderRecipe
    var requiredLocalCopyCount: Int
    var workflow: ProjectWorkflow = .photography
}

struct PhotographerReportContext: Codable, Equatable, Sendable {
    let job: PhotographerJob
    let cardIngestID: UUID
    let analysis: CardAnalysis
    let verifiedDestinationCount: Int
    let warnings: [String]
    /// Caps verified destinations when several folders share one physical
    /// drive. Nil preserves records and call sites from older versions.
    var independentDestinationCount: Int? = nil
    /// An earlier attempt at this card could not read it, or failed without
    /// saying why. This run's backups may verify; the card is not safe.
    var priorSourceFault: Bool = false

    /// The same project identity, without its local-safety claim.
    var withholdingLocalSafety: Self {
        var job = self.job
        if let index = job.cardIngests.firstIndex(where: { $0.id == cardIngestID }) {
            job.cardIngests[index].localState = .issues
            job.cardIngests[index].locallySafeAt = nil
        }
        return Self(job: job, cardIngestID: cardIngestID, analysis: analysis,
            verifiedDestinationCount: verifiedDestinationCount, warnings: warnings,
            independentDestinationCount: independentDestinationCount, priorSourceFault: priorSourceFault)
    }
}

enum PhotographerReportError: Error, Equatable {
    case cardNotFound
    case cardNotReady
}

struct PhotographerReportPayload: Codable, Equatable, Sendable {
    struct RemoteBackupEvidence: Codable, Equatable, Sendable, Identifiable {
        let targetID: UUID
        let status: String
        let remotePath: String?
        let verificationEvidence: RemoteVerificationEvidence
        let errorSummary: String?
        let updatedAt: Date?

        var id: UUID { targetID }
    }
    struct CompanionCounts: Codable, Equatable, Sendable {
        let raw: Int
        let jpeg: Int
        let sidecar: Int
    }

    struct Result: Codable, Equatable, Sendable {
        let id: UUID
        let path: String
        let status: String
        let size: Int64
        let checksum: String?
        let destination: String?
        let destinationPath: String?
        let successful: Bool

        init(_ row: ResultRow) {
            id = row.id
            path = row.path
            status = row.status
            size = row.size
            checksum = row.checksum
            destination = row.destination
            destinationPath = row.destinationPath
            successful = row.isVerifiedStatus ? row.hasVerifiedCopyEvidence : row.isSuccessStatus
        }
    }

    struct FinalizedCard: Equatable {
        let card: CardIngest
        let verifiedDestinationCount: Int
    }

    private struct FinalEvidence {
        let destinationCount: Int
        let canonicalRows: [ResultRow]
    }

    let jobID: UUID
    let jobName: String
    let clientName: String
    let eventDate: Date
    let eventType: PhotographerEventType
    let card: CardIngest
    let analysis: CardAnalysis
    let companionCounts: CompanionCounts
    let requiredLocalCopyCount: Int
    let verifiedDestinationCount: Int
    let locallySafeAt: Date?
    let fullyBackedUpAt: Date?
    let remoteBackupEvidence: [RemoteBackupEvidence]
    let warnings: [String]
    let results: [Result]

    var isLocallySafe: Bool {
        card.localState == .locallySafe
            && card.historySettled != false
            && locallySafeAt != nil
            && card.locallySafeAt != nil
            && !(card.provenance.confirmedFingerprint ?? "").isEmpty
            && requiredLocalCopyCount > 0
            && verifiedDestinationCount >= requiredLocalCopyCount
            && card.verifiedDestinationCount == verifiedDestinationCount
    }

    static func make(
        context: PhotographerReportContext,
        results: [ResultRow]
    ) throws -> PhotographerReportPayload {
        try make(context: context, results: results, finishedAt: nil)
    }

    static func make(
        context: PhotographerReportContext,
        results: [ResultRow],
        finishedAt _: Date?
    ) throws -> PhotographerReportPayload {
        let finalized = try reportFinalizedCard(
            context: context,
            results: results
        )
        let card = finalized.card

        let groups = context.analysis.companionGroups
        return PhotographerReportPayload(
            jobID: context.job.id,
            jobName: context.job.jobName,
            clientName: context.job.clientName,
            eventDate: context.job.eventDate,
            eventType: context.job.eventType,
            card: card,
            analysis: context.analysis,
            companionCounts: CompanionCounts(
                raw: groups.reduce(0) { $0 + $1.rawPaths.count },
                jpeg: groups.reduce(0) { $0 + $1.jpegPaths.count },
                sidecar: groups.reduce(0) { $0 + $1.sidecarPaths.count }
            ),
            requiredLocalCopyCount: context.job.requiredLocalCopyCount,
            verifiedDestinationCount: finalized.verifiedDestinationCount,
            locallySafeAt: card.locallySafeAt,
            fullyBackedUpAt: fullyBackedUpAt(for: card, requiredLocalCopyCount: context.job.requiredLocalCopyCount),
            remoteBackupEvidence: remoteEvidence(for: card),
            warnings: context.warnings,
            results: results.map(Result.init)
        )
    }

    private static func fullyBackedUpAt(for card: CardIngest, requiredLocalCopyCount: Int) -> Date? {
        // Remote evidence survives a stale/failed local attempt for audit, but
        // cannot promote that attempt to a whole-card backed-up claim.
        guard card.localState == .locallySafe, card.historySettled != false, card.locallySafeAt != nil,
              nonblank(card.provenance.confirmedFingerprint) != nil,
              requiredLocalCopyCount > 0,
              card.verifiedDestinationCount >= requiredLocalCopyCount else { return nil }
        return card.remoteBackupSummaries.values
            .filter { RemoteBackupStatusPresentation.make(summary: $0).isFullyBackedUp }
            .compactMap(\.updatedAt)
            .max()
    }

    private static func remoteEvidence(for card: CardIngest) -> [RemoteBackupEvidence] {
        card.remoteBackupSummaries.values.map { summary in
            RemoteBackupEvidence(
                targetID: summary.targetID,
                status: RemoteBackupStatusPresentation.make(summary: summary).title,
                remotePath: summary.remotePath?.description,
                verificationEvidence: summary.verificationEvidence,
                errorSummary: summary.errorSummary,
                updatedAt: summary.updatedAt
            )
        }.sorted { $0.targetID.uuidString < $1.targetID.uuidString }
    }

    static func finalizedCard(
        context: PhotographerReportContext,
        results: [ResultRow],
        finishedAt: Date?,
        provenSkippedSourcePaths: Set<String> = []
    ) throws -> FinalizedCard {
        return try finalizedCard(
            context: context,
            results: results,
            finishedAt: finishedAt,
            confirmedFingerprint: PhotographerCardAnalyzer.confirmedFingerprint,
            provenSkippedSourcePaths: provenSkippedSourcePaths
        )
    }

    /// `provenSkippedSourcePaths` are the skipped Finder view files the
    /// executor proved with `TransferCompletion.finderMetadataSkipsProven`
    /// for this run (empty when they are not proven). Only those rows leave
    /// the card's expected files; any other skipped row is unverified, so
    /// the card stays unsafe.
    static func finalizedCard(
        context: PhotographerReportContext,
        results: [ResultRow],
        finishedAt: Date?,
        confirmedFingerprint: ([ResultRow]) throws -> String,
        provenSkippedSourcePaths: Set<String> = []
    ) throws -> FinalizedCard {
        guard var card = context.job.cardIngests.first(where: { $0.id == context.cardIngestID }) else {
            throw PhotographerReportError.cardNotFound
        }
        let skipped = provenSkippedSourcePaths
        if let evidence = finalEvidence(context: context, card: card, results: results,
                                        provenSkippedSourcePaths: skipped) {
            card.localState = .locallySafe
            card.locallySafeAt = card.locallySafeAt ?? finishedAt ?? context.job.updatedAt
            card.provenance.confirmedFingerprint = try confirmedFingerprint(evidence.canonicalRows)
            card.verifiedDestinationCount = evidence.destinationCount
            card.skippedFinderMetadataPaths = skipped.isEmpty ? nil : skipped.sorted()
            card.countedSkippedFinderMetadataCount = skipped.isEmpty ? nil
                : skipped.intersection(context.analysis.sourcePaths).count
            return FinalizedCard(
                card: card,
                verifiedDestinationCount: evidence.destinationCount
            )
        }

        return unsafeFinalizedCard(card)
    }

    static func reportFinalizedCard(
        context: PhotographerReportContext,
        results: [ResultRow]
    ) throws -> FinalizedCard {
        guard let card = context.job.cardIngests.first(where: { $0.id == context.cardIngestID }) else {
            throw PhotographerReportError.cardNotFound
        }
        // Only the skips the card recorded when it was finalized locally safe
        // (which required them to be proven); the evidence and fingerprint
        // below must still match exactly.
        let savedSkips = card.skippedFinderMetadataPaths ?? []
        let skipped = Set(savedSkips)
        let counted = card.countedSkippedFinderMetadataCount ?? savedSkips.count
        guard card.localState == .locallySafe, card.historySettled != false,
              card.locallySafeAt != nil,
              let fingerprint = nonblank(card.provenance.confirmedFingerprint),
              skipped.count == savedSkips.count,
              skipped.intersection(context.analysis.sourcePaths).count == counted,
              let evidence = finalEvidence(context: context, card: card, results: results,
                                           provenSkippedSourcePaths: skipped),
              card.verifiedDestinationCount == evidence.destinationCount,
              (try? PhotographerCardAnalyzer.confirmedFingerprint(results: evidence.canonicalRows)) == fingerprint else {
            return unsafeFinalizedCard(card)
        }
        return FinalizedCard(
            card: card,
            verifiedDestinationCount: evidence.destinationCount
        )
    }

    private static func unsafeFinalizedCard(_ card: CardIngest) -> FinalizedCard {
        var card = card
        card.localState = .issues
        card.locallySafeAt = nil
        card.provenance.confirmedFingerprint = nil
        card.verifiedDestinationCount = 0
        card.skippedFinderMetadataPaths = nil
        card.countedSkippedFinderMetadataCount = nil
        return FinalizedCard(card: card, verifiedDestinationCount: 0)
    }

    /// Conditional project evidence only. The executor must separately bind
    /// these excluded paths to the pipeline's reviewed AppleDouble selection.
    /// This never changes the persisted whole-card verdict or fingerprint.
    static func allowsQueueContinuationForExpectedExclusions(
        context: PhotographerReportContext,
        results: [ResultRow],
        excludedSourcePaths: Set<String>,
        provenSkippedSourcePaths: Set<String> = []
    ) -> Bool {
        guard !excludedSourcePaths.isEmpty, provenSkippedSourcePaths.isDisjoint(with: excludedSourcePaths),
              let card = context.job.cardIngests.first(where: { $0.id == context.cardIngestID }),
              card.localState == .copying || card.localState == .verifying,
              context.job.requiredLocalCopyCount > 0,
              let independentCount = context.independentDestinationCount,
              independentCount >= context.job.requiredLocalCopyCount else { return false }
        let originalPaths = context.analysis.sourcePaths
        let originalSet = Set(originalPaths)
        guard !originalPaths.isEmpty,
              originalSet.count == originalPaths.count,
              context.analysis.fileCount == originalPaths.count,
              card.fileCount == originalPaths.count,
              excludedSourcePaths.isSubset(of: originalSet),
              excludedSourcePaths.allSatisfy({ ($0 as NSString).lastPathComponent.hasPrefix("._") }) else { return false }
        let excludedRows = results.filter { ResultOutcome(statusText: $0.status) == .excludedAppleDouble }
        guard Set(excludedRows.map(\.path)) == excludedSourcePaths else { return false }
        let selectedRows = results.filter { ResultOutcome(statusText: $0.status) != .excludedAppleDouble }
        return finalEvidence(
            context: context, card: card, results: selectedRows,
            provenSkippedSourcePaths: provenSkippedSourcePaths, excludingSourcePaths: excludedSourcePaths
        ) != nil
    }

    private static func finalEvidence(
        context: PhotographerReportContext,
        card: CardIngest,
        results: [ResultRow],
        provenSkippedSourcePaths skipped: Set<String>,
        excludingSourcePaths: Set<String> = []
    ) -> FinalEvidence? {
        let originalPaths = context.analysis.sourcePaths
        let originalSet = Set(originalPaths)
        let expectedSet = originalSet.subtracting(excludingSourcePaths).subtracting(skipped)
        guard !expectedSet.isEmpty, originalPaths.count == originalSet.count,
              originalPaths.count == card.fileCount, originalPaths.count == context.analysis.fileCount,
              context.job.requiredLocalCopyCount > 0, !context.priorSourceFault,
              let packageComponents = PathContainment.validatedRelativeComponents(card.renderedRelativePath),
              TransferCompletion.verifiedEvidenceAgrees(results) else { return nil }

        // One output cannot prove two source files. Compare the recorded
        // paths lexically, even when the original drive is no longer mounted.
        var outputs = Set<String>()
        var groups: [String: [ResultRow]] = [:]
        var checksums: [String: String] = [:]
        var skippedByRoot: [String: Set<String>] = [:]
        var skipTargets: [String: String] = [:]
        for row in results {
            guard let identity = destinationIdentity(for: row, packageComponents: packageComponents),
                  outputs.insert(identity.output).inserted else { return nil }
            // A persisted list records what the executor proved at the time.
            // Every backup must still account for exactly those Finder files.
            if row.isSkippedFinderMetadata {
                let relative = String(identity.output.dropFirst(identity.root.count))
                guard skipped.contains(row.path), row.path.hasPrefix("/"),
                      relative.hasSuffix("/.DS_Store"),
                      PathContainment.comparablePath(row.path).hasSuffix(relative),
                      row.size >= 0, row.failureReason == nil, row.recordedChecksumBeforeFailure == nil,
                      row.recopyOutcome == nil, row.checksum == nil,
                      skippedByRoot[identity.root, default: []].insert(row.path).inserted else { return nil }
                if let first = skipTargets[row.path], first != relative { return nil }
                skipTargets[row.path] = relative
                continue
            }
            guard row.isVerifiedStatus, nonblank(row.path) != nil, let checksum = row.checksum else { return nil }
            // Reports bind the fingerprint to the exact recorded digest.
            if let first = checksums[row.path], first != checksum { return nil }
            checksums[row.path] = checksum
            groups[identity.root, default: []].append(row)
        }
        let independentCount = min(
            groups.count,
            max(0, context.independentDestinationCount ?? groups.count)
        )
        guard independentCount >= context.job.requiredLocalCopyCount,
              skippedByRoot.count == (skipped.isEmpty ? 0 : groups.count),
              groups.allSatisfy({ root, rows in
                  rows.count == expectedSet.count && Set(rows.map(\.path)) == expectedSet
                      && (skipped.isEmpty || skippedByRoot[root] == skipped)
              }),
              let first = groups.keys.min(), let canonicalRows = groups[first] else { return nil }
        return FinalEvidence(destinationCount: independentCount, canonicalRows: canonicalRows.sorted { $0.path < $1.path })
    }

    private static func destinationIdentity(
        for row: ResultRow, packageComponents: [String]
    ) -> (root: String, output: String)? {
        guard let destinationPath = nonblank(row.destinationPath), destinationPath.utf8.first == 0x2F else { return nil }
        let pathComponents = PathContainment.comparableComponents(destinationPath)
        guard let packageStart = pathComponents.firstSubsequenceIndex(of: packageComponents) else { return nil }
        let packageEnd = packageStart + packageComponents.count
        guard packageEnd < pathComponents.count else { return nil }
        return (NSString.path(withComponents: Array(pathComponents[..<packageEnd])),
                NSString.path(withComponents: pathComponents))
    }

    private static func nonblank(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

private extension Array where Element: Equatable {
    func firstSubsequenceIndex(of subsequence: [Element]) -> Int? {
        guard !subsequence.isEmpty, subsequence.count <= count else { return nil }
        for start in 0...(count - subsequence.count) {
            if Array(self[start..<(start + subsequence.count)]) == subsequence {
                return start
            }
        }
        return nil
    }
}
