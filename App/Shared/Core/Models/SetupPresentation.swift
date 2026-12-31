import Foundation
import BitMatchEngine

enum SetupStartPolicy {
    /// Every ready one-time card enters the journal-backed queue before it
    /// runs, including a single card that is still in the composer.
    static func startsSetupBatch(
        stagedCardCount: Int,
        hasComposerCard: Bool,
        isOperationInProgress: Bool
    ) -> Bool {
        (stagedCardCount > 0 || hasComposerCard) && !isOperationInProgress
    }
}

/// Each waiting card can fit on a backup alone while together they do not.
/// Then the last one fails, often hours later. A warning only: sizes are
/// measured when a card is added, and drives can change before it runs.
enum WaitingCardsSpace {
    struct Card: Equatable {
        /// Nil when not measured, or when some files may be on the backup already.
        let bytes: Int64?
        /// The drive of each of its backup folders. Two folders on one drive
        /// need the space twice.
        let drives: [String]
    }

    struct Drive: Equatable {
        let id: String
        let name: String
        let availableBytes: Int64
    }

    /// A retry goes on with the files that are already on its backup, unless
    /// it recovers in new folders. That is another full copy.
    static func bytesNeeded(by record: LocalTransferRecord) -> Int64? {
        record.retryOf == nil || record.recoversInNewFolders ? record.estimatedSourceBytes : nil
    }

    static func note(cards: [Card], drives: [Drive]) -> String? {
        var checked: Set<String> = []
        let tooSmall = drives.filter { drive in
            guard checked.insert(drive.id).inserted else { return false }
            let folders = cards.map { card in card.drives.filter { $0 == drive.id }.count }
            // One card alone is checked before it is added.
            guard folders.filter({ $0 > 0 }).count > 1 else { return false }
            let needed = zip(cards, folders).reduce(Double(TransferReadiness.requiredHeadroomBytes)) {
                $0 + Double(max(0, $1.0.bytes ?? 0)) * Double($1.1)
            }
            return Double(drive.availableBytes) <= needed
        }
        guard !tooSmall.isEmpty else { return nil }
        return "There may not be enough space for all cards on " + tooSmall.map(\.name).joined(separator: ", ") + "."
    }
}

/// The Start button on Setup, on every platform (UI plan step 4.8): its
/// title, whether it can be pressed, and the one line under it.
///
/// Rules, in order:
/// - A queued card open for editing keeps Start and Add off until the edit is
///   updated or cancelled.
/// - A running transfer changes the primary action to Add to queue once the
///   next card is ready.
/// - A source or backup not chosen yet is the next step: the button names it
///   and the empty box glows (`nextStepHighlight`). No banner, no reason line.
/// - Project chosen but no card prepared: Start stays disabled and names the
///   step, and the project setup card glows (thesis decision S-2, the iPad
///   rule: choosing Project never quietly runs a plain transfer).
/// - Otherwise the readiness rule decides (`OperationReadinessAssessment`,
///   through `TransferPlanPresentation`), plus the project card's own gate.
struct StartButtonPresentation: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case start
        case addToQueue
    }

    enum NextStep: Equatable, Sendable {
        case chooseSource
        case addBackup
        case prepareCard
    }

    static let pausedCardBlocker = "Review, skip, or remove the paused card first."

    let title: String
    let symbol: String
    let canStart: Bool
    let action: Action
    /// Starts through `startProjectOperation()` rather than a plain transfer.
    let startsProject: Bool
    /// The step not taken yet, highlighted instead of explained.
    let nextStep: NextStep?
    /// A real reason Start is disabled. Nil when the button already names
    /// the next step, or when Start is enabled.
    let blocker: String?
    /// Shown when Start is enabled: what will happen.
    let readyLine: String?
    let accessibilityHint: String
    /// How many backups a ready Start will copy to, for the action bar's
    /// "Start · 2 backups" label. Zero when no plan is ready.
    var backupCount: Int = 0
    var countsFolders = false
    /// Mobile omits the full readiness sentence, but the drive qualification
    /// must remain visible beside Start, including for a staged-only batch.
    var storageNote: String? = nil

    static func make(
        plan: TransferPlanPresentation,
        usesProjectWorkflow: Bool,
        hasPreparedCard: Bool,
        projectBlocker: String?,
        projectUnit: String,
        isOperationInProgress: Bool,
        isQueuePaused: Bool = false,
        isEditing: Bool = false,
        hasComposerCard: Bool,
        composerDestinationNames: [String] = [],
        composerDestinationIdentities: [String] = [],
        stagedCardCount: Int = 0,
        stagedDestinationNames: [[String]] = [],
        stagedDestinationIdentities: [[String]] = [],
        stagedVerificationModes: [VerificationMode] = [],
        sourceFileCount: Int?,
        sourceBytes: Int64?,
        destinationCount: Int,
        physicalSeparationNote: String? = nil,
        spaceNote: String? = nil,
        sharesStorage: Bool = false
    ) -> Self {
        let countsFolders = sharesStorage || (destinationCount > 1 && physicalSeparationNote != nil)
        let isProject = usesProjectWorkflow || hasPreparedCard
        let unit = projectUnit.lowercased()
        let cardCount = stagedCardCount + (hasComposerCard ? 1 : 0)
        let composerRoute = composerDestinationNames.isEmpty ? plan.destinationTitles : composerDestinationNames
        let destinationRoutes = stagedDestinationNames + (hasComposerCard ? [composerRoute] : [])
        let destinationRouteIdentities = stagedDestinationIdentities
            + (hasComposerCard ? [composerDestinationIdentities] : [])
        // A staged card stores its destinations but has no saved physical-disk
        // assessment until its run starts. Keep the quiet uncertainty note in
        // the batch caption even after the composer source is cleared.
        let storageUncertainty = (hasComposerCard ? physicalSeparationNote : nil)
            ?? (stagedDestinationNames.contains { $0.count > 1 }
                ? BackupIndependenceAssessment.unconfirmedStorageNote : nil)
        // Shown with it, because both belong beside Start on every platform.
        let separationNote = spaceNote.map { withSeparationNote($0, storageUncertainty) } ?? storageUncertainty

        // A queued card open in the composer is saved or left by its own
        // Update and Cancel buttons. Start and Add wait for that.
        if isEditing {
            return Self(
                title: isOperationInProgress ? "Add to queue" : "Start",
                symbol: isOperationInProgress ? "plus" : "play.fill",
                canStart: false,
                action: isOperationInProgress ? .addToQueue : .start,
                startsProject: isProject,
                nextStep: nil,
                blocker: "Update or cancel your edit first.",
                readyLine: nil,
                accessibilityHint: "Update or cancel your edit first"
            )
        }

        if isOperationInProgress {
            let canAdd = !isProject && hasComposerCard && plan.canStart
            let blocker = canAdd ? nil : addToQueueBlocker(plan: plan, isProject: isProject)
            return Self(
                title: "Add to queue",
                symbol: "plus",
                canStart: canAdd,
                action: .addToQueue,
                startsProject: isProject,
                nextStep: nil,
                blocker: blocker,
                readyLine: canAdd
                    ? withSeparationNote("Runs after the current card finishes.", physicalSeparationNote)
                    : nil,
                accessibilityHint: canAdd
                    ? "Adds this card after the transfer already running"
                    : (blocker ?? "Not ready to add"),
                storageNote: canAdd ? physicalSeparationNote : nil
            )
        }

        if isQueuePaused {
            // The bar must say why Start is off: a paused queue shows a live
            // card and backups, so a silent disabled button reads as broken.
            return Self(
                title: "Start",
                symbol: "play.fill",
                canStart: false,
                action: .start,
                startsProject: isProject,
                nextStep: nil,
                blocker: pausedCardBlocker,
                readyLine: nil,
                accessibilityHint: "Review, skip, or remove the paused card first"
            )
        }

        #if os(iOS)
        // Files does not expose the drive identities required by the project
        // finalizer. Never offer a Start that is guaranteed to fail at finish.
        if isProject {
            return Self(title: "Project requires a Mac", symbol: "desktopcomputer",
                        canStart: false, action: .start, startsProject: true, nextStep: nil,
                        blocker: nil, readyLine: nil,
                        accessibilityHint: "Use One-time for local copies or Remote for a project on the Mac")
        }
        #endif

        if sourceFileCount == 0 {
            return Self(
                title: "Card is empty",
                symbol: "tray",
                canStart: false,
                action: .start,
                startsProject: isProject,
                nextStep: nil,
                blocker: "Choose a card that contains files.",
                readyLine: nil,
                accessibilityHint: "The selected card or folder is empty"
            )
        }

        if let step = plan.nextStep {
            if step == .chooseSource, stagedCardCount > 0, !isProject {
                return Self(
                    title: startTitle(
                        cardCount: stagedCardCount,
                        fallback: singleTransferTitle(
                            verificationMode: stagedVerificationModes.first ?? plan.verificationMode
                        )
                    ),
                    symbol: "play.fill",
                    canStart: true,
                    action: .start,
                    startsProject: false,
                    nextStep: nil,
                    blocker: nil,
                    readyLine: withSeparationNote(readyCardsLine(
                        cardCount: stagedCardCount,
                        destinationRoutes: destinationRoutes,
                        destinationRouteIdentities: destinationRouteIdentities
                    ), separationNote),
                    accessibilityHint: "Starts each staged card in queue order and leaves every card unchanged",
                    backupCount: destinationRoutes.first?.count ?? destinationCount,
                    countsFolders: (destinationRoutes.first?.count ?? destinationCount) > 1,
                    storageNote: separationNote
                )
            }
            return Self(
                title: plan.actionTitle,
                symbol: "arrow.up",
                canStart: false,
                action: .start,
                startsProject: isProject,
                nextStep: step == .chooseSource ? NextStep.chooseSource : NextStep.addBackup,
                blocker: nil,
                readyLine: nil,
                accessibilityHint: step == .chooseSource
                    ? "Choose the card or folder to copy first"
                    : "Add a folder on a backup drive first"
            )
        }

        let planBlocker: String?
        if case .analyzing = plan.status {
            planBlocker = nil
        } else {
            planBlocker = plan.canStart ? nil : TransferPlanStatusDisplay.make(plan.status).detail
        }

        if isProject && !hasPreparedCard {
            return Self(
                title: "Set up the \(unit) to start",
                symbol: "arrow.up",
                canStart: false,
                action: .start,
                startsProject: true,
                nextStep: .prepareCard,
                // A real problem still gets its line; the missing card
                // setup is named by the button and the glow.
                blocker: planBlocker,
                readyLine: nil,
                accessibilityHint: "Fill in project setup and set up the \(unit) first"
            )
        }

        let canStart: Bool
        let blocker: String?
        let title: String
        if isProject {
            canStart = plan.canStart && projectBlocker == nil
            blocker = canStart ? nil : (planBlocker ?? projectBlocker)
            title = "Start project transfer"
        } else {
            canStart = plan.canStart
            blocker = planBlocker
            title = startTitle(cardCount: cardCount, fallback: plan.actionTitle)
        }

        // A temporary preflight is not a warning. The card's file count
        // may already be visible while the last readiness check is pending.
        if case .analyzing = plan.status, blocker == nil {
            return Self(
                title: "Preparing transfer…", symbol: "hourglass",
                canStart: false, action: .start, startsProject: isProject,
                nextStep: nil, blocker: nil, readyLine: nil,
                accessibilityHint: "Wait for the card and destinations to finish loading"
            )
        }

        return Self(
            title: title,
            symbol: canStart ? "play.fill" : "exclamationmark.triangle.fill",
            canStart: canStart,
            action: .start,
            startsProject: isProject,
            nextStep: nil,
            blocker: blocker,
            readyLine: canStart
                ? (cardCount > 1
                    ? withSeparationNote(readyCardsLine(
                        cardCount: cardCount,
                        destinationRoutes: destinationRoutes,
                        destinationRouteIdentities: destinationRouteIdentities
                    ), separationNote)
                    : withSeparationNote(
                        readyLine(fileCount: sourceFileCount, bytes: sourceBytes, destinationCount: destinationCount, countsFolders: countsFolders),
                        separationNote
                    ))
                : nil,
            accessibilityHint: canStart
                ? (cardCount > 1
                    ? "Starts each card in queue order and leaves every card unchanged"
                    : "Copies files to each backup and leaves the card unchanged")
                : (blocker ?? "Not ready to start"),
            backupCount: destinationCount,
            countsFolders: countsFolders,
            storageNote: canStart ? separationNote : nil
        )
    }

    /// The real reason the next card cannot be added while a copy runs.
    private static func addToQueueBlocker(plan: TransferPlanPresentation, isProject: Bool) -> String {
        if isProject {
            #if os(iOS)
            return "Project cards need a Mac."
            #else
            return "Project cards can start when the current transfers finish."
            #endif
        }
        switch plan.status {
        case .blocked: return TransferPlanStatusDisplay.make(plan.status).detail
        case .analyzing: return "Checking the card and backups…"
        case .incomplete, .ready, .warning:
            return plan.nextStep == .addBackup
                ? "Add a backup for the next transfer."
                : "Choose a card for the next transfer."
        }
    }

    private static func startTitle(cardCount: Int, fallback: String) -> String {
        cardCount > 1 ? "Start \(cardCount) transfers" : fallback
    }

    private static func withSeparationNote(_ line: String, _ note: String?) -> String {
        [line, note].compactMap { $0 }.joined(separator: "\n")
    }

    private static func singleTransferTitle(verificationMode: VerificationMode) -> String {
        verificationMode == .quick
            ? "Start copy without checksum verification"
            : "Start verified copy"
    }

    private static func readyCardsLine(
        cardCount: Int,
        destinationRoutes: [[String]],
        destinationRouteIdentities: [[String]]
    ) -> String {
        let cards = cardCount == 1 ? "1 card" : "\(cardCount) cards"
        guard let firstRoute = destinationRoutes.first else {
            return "Ready to copy \(cards). Card files stay in place."
        }
        let usesIdentities = destinationRouteIdentities.count == destinationRoutes.count
            && destinationRouteIdentities.allSatisfy { !$0.isEmpty }
        let routesForComparison = usesIdentities ? destinationRouteIdentities : destinationRoutes
        func normalized(_ route: [String]) -> [String] {
            usesIdentities ? route.sorted() : normalizedDestinationRoute(route)
        }
        let baseline = normalized(routesForComparison[0])
        let differentCount = routesForComparison.dropFirst().filter {
            normalized($0) != baseline
        }.count
        if differentCount > 0 {
            let verb = differentCount == 1 ? "goes" : "go"
            return "Ready to copy \(cards); \(differentCount) \(verb) to different backups."
        }
        let destinations = joinedDestinationNames(firstRoute)
        guard !destinations.isEmpty else {
            return "Ready to copy \(cards). Card files stay in place."
        }
        return "Ready to copy \(cards) to \(destinations). Card files stay in place."
    }

    private static func normalizedDestinationRoute(_ names: [String]) -> [String] {
        names.map {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        }.sorted()
    }

    private static func joinedDestinationNames(_ names: [String]) -> String {
        switch names.count {
        case 0: return ""
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + ", and \(names.last ?? "")"
        }
    }

    private static func readyLine(fileCount: Int?, bytes: Int64?, destinationCount: Int, countsFolders: Bool) -> String {
        let backups = destinationCount == 1 ? "1 backup" : (countsFolders ? "\(destinationCount) folders" : "\(destinationCount) backups")
        guard let fileCount else {
            return "Copies to \(backups). Card files stay in place."
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        let count = formatter.string(from: NSNumber(value: fileCount)) ?? "\(fileCount)"
        let files = fileCount == 1 ? "1 file" : "\(count) files"
        guard let bytes else {
            return "Ready to copy \(files) to \(backups). Card files stay in place."
        }
        let size = ByteCountPresentation.fileSize(bytes)
        return "Ready to copy \(files) (\(size)) to \(backups). Card files stay in place."
    }
}

/// Everything the Setup screen shows, built from values so every platform
/// renders the same thing for the same selection.
struct SetupPresentation: Equatable {
    let plan: TransferPlanPresentation
    let start: StartButtonPresentation
    let workflow: TransferWorkflowPresentation
    /// The selected mode's one line, shown under the mode row.
    var modeDescription: String = ""
    /// A prepared card keeps the workflow on Project until it runs.
    let isWorkflowLocked: Bool
    let workflowLockHint: String?
    let showsProjectSetup: Bool
    let showsProjectEvidence: Bool
    /// Setup always reserves its Start row. A paused queue keeps a disabled
    /// Start while its inline card owns all recovery actions.
    let showsStartArea: Bool
    /// Quiet context below preflight; never a blocker or success verdict.
    let informationalLines: [String]

    static func make(
        plan: TransferPlanPresentation,
        usesProjectWorkflow: Bool,
        hasPreparedCard: Bool,
        projectBlocker: String?,
        projectUnit: String,
        isOperationInProgress: Bool,
        isProjectRunInProgress: Bool = false,
        isQueuePaused: Bool = false,
        isEditing: Bool = false,
        hasComposerCard: Bool,
        composerDestinationNames: [String] = [],
        composerDestinationIdentities: [String] = [],
        stagedCardCount: Int = 0,
        stagedDestinationNames: [[String]] = [],
        stagedDestinationIdentities: [[String]] = [],
        stagedVerificationModes: [VerificationMode] = [],
        sourceFileCount: Int?,
        sourceBytes: Int64?,
        destinationCount: Int,
        hasProjectEvidence: Bool,
        physicalSeparationNote: String? = nil,
        spaceNote: String? = nil,
        sharesStorage: Bool = false,
        informationalLines: [String] = [],
        projectName: String? = nil,
        projectDay: String? = nil
    ) -> Self {
        let isProject = usesProjectWorkflow || hasPreparedCard || isProjectRunInProgress
        return Self(
            plan: plan,
            start: StartButtonPresentation.make(
                plan: plan,
                usesProjectWorkflow: usesProjectWorkflow || isProjectRunInProgress,
                hasPreparedCard: hasPreparedCard,
                projectBlocker: projectBlocker,
                projectUnit: projectUnit,
                isOperationInProgress: isOperationInProgress,
                isQueuePaused: isQueuePaused,
                isEditing: isEditing,
                hasComposerCard: hasComposerCard,
                composerDestinationNames: composerDestinationNames,
                composerDestinationIdentities: composerDestinationIdentities,
                stagedCardCount: stagedCardCount,
                stagedDestinationNames: stagedDestinationNames,
                stagedDestinationIdentities: stagedDestinationIdentities,
                stagedVerificationModes: stagedVerificationModes,
                sourceFileCount: sourceFileCount,
                sourceBytes: sourceBytes,
                destinationCount: destinationCount,
                physicalSeparationNote: physicalSeparationNote,
                spaceNote: spaceNote,
                sharesStorage: sharesStorage
            ),
            workflow: isProject ? .project : .quick,
            modeDescription: (isProject ? TransferWorkflowPresentation.project : .quick)
                .modeDescription(projectName: projectName, projectDay: projectDay),
            isWorkflowLocked: hasPreparedCard || isProjectRunInProgress,
            workflowLockHint: isProjectRunInProgress ? "Available when this card finishes" : nil,
            showsProjectSetup: isProject,
            showsProjectEvidence: hasProjectEvidence,
            showsStartArea: true,
            informationalLines: informationalLines
        )
    }
}

/// Decision S-3: at launch the Mac puts back the last-used backups only
/// when every one of them is still there. A partial set could quietly send
/// a card to fewer backups than last time, so it restores nothing instead.
/// The same holds when `BackupTargetPolicy` refuses one of them for a
/// restore (`refusal`): a saved temp folder or system volume is never put
/// back, and neither is the rest of that list.
enum LastBackupsRestorePolicy {
    static func backupsToRestore(
        savedPaths: [String],
        exists: (String) -> Bool,
        refusal: (URL) -> String? = { _ in nil }
    ) -> [URL] {
        guard !savedPaths.isEmpty, savedPaths.allSatisfy(exists) else { return [] }
        let urls = savedPaths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        for url in urls {
            if let reason = refusal(url) {
                SharedLogger.info("Not restoring last backups: \(url.path): \(reason)", category: .transfer)
                return []
            }
        }
        return urls
    }
}
