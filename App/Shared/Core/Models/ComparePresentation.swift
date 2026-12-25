import Foundation
import BitMatchEngine

// Compare readiness and outcome, shared by Mac, iPad and iPhone (UI plan
// step 4.1). Every rule that decides whether Compare can start, and what the
// finished compare says, lives here as a pure function so the platforms cannot
// drift apart and each rule can be tested without a view.

// MARK: - What each verification mode checks in Compare

// MARK: - Folder slots

enum CheckAgainstChoice: String, CaseIterable, Identifiable, Equatable, Sendable {
    case savedChecksums = "Its saved checksums"
    case anotherFolder = "Another folder"

    var id: String { rawValue }
}

enum SavedChecksumAvailability: Equatable, Sendable {
    case checking
    case found(fileCount: Int)
    case notFound
    case unreadable(message: String)

    var hasRecords: Bool {
        if case .found = self { return true }
        return false
    }
}

extension CheckAgainstChoice {
    static func defaultChoice(for availability: SavedChecksumAvailability) -> Self {
        availability.hasRecords ? .savedChecksums : .anotherFolder
    }
}

/// One side of the compare, as the screen shows it.
struct CompareFolderSlot: Equatable, Sendable {
    let url: URL?
    let fileCount: Int?
    let totalSize: Int64?
    /// Folder details are still being read for `url`.
    let isLoading: Bool

    var name: String? { url?.lastPathComponent }
    var path: String? { url?.path }

    /// `infoURL` is the folder the details were read from. Details left over
    /// from a previous pick are ignored, so a slot never shows another
    /// folder's counts and never counts as loaded early.
    static func make(
        url: URL?,
        infoURL: URL?,
        fileCount: Int?,
        totalSize: Int64?,
        isFetching: Bool
    ) -> Self {
        guard let url else {
            return Self(url: nil, fileCount: nil, totalSize: nil, isLoading: false)
        }
        let infoIsCurrent = infoURL.map { $0.standardizedFileURL == url.standardizedFileURL } ?? false
        let hasInfo = infoIsCurrent && fileCount != nil
        return Self(
            url: url,
            fileCount: hasInfo ? fileCount : nil,
            totalSize: hasInfo ? totalSize : nil,
            isLoading: isFetching && !hasInfo
        )
    }

    var fileCountText: String? {
        fileCount.map { count in
            let formatted = NumberFormatter.localizedString(from: NSNumber(value: count), number: .decimal)
            return count == 1 ? "1 file" : "\(formatted) files"
        }
    }

    var sizeText: String? {
        totalSize.map(ByteCountPresentation.fileSize)
    }

    /// Shown when a folder is chosen but its details could not be read.
    /// Compare still runs: it opens the folder itself and reports failures.
    var detailsUnavailable: Bool { url != nil && !isLoading && fileCount == nil }
}

// MARK: - Readiness

/// Why two chosen folders cannot be compared.
enum CompareBlock: Equatable, Sendable {
    case sameFolder
    case rightInsideLeft
    case leftInsideRight

    /// Same or nested folders. A folder compared with itself always "matches",
    /// which would be a false green (THESIS promise 2, decision C-1).
    static func check(left: URL, right: URL) -> CompareBlock? {
        switch SafetyValidator.folderOverlap(left, right) {
        case .same: return CompareBlock.sameFolder
        case .secondInsideFirst: return CompareBlock.rightInsideLeft
        case .firstInsideSecond: return CompareBlock.leftInsideRight
        case nil: return nil
        }
    }

    var message: String {
        switch self {
        case .sameFolder:
            "You chose the same folder twice. Choose a different folder to compare with."
        case .rightInsideLeft:
            "The folder under “\(ComparePresentation.anotherFolderLabel)” is inside the folder you’re checking. Choose a separate folder."
        case .leftInsideRight:
            "The folder you’re checking is inside the one under “\(ComparePresentation.anotherFolderLabel)”. Choose a separate folder."
        }
    }
}

enum CompareReadiness: Equatable, Sendable {
    case needsLeft
    case needsRight
    case blocked(CompareBlock)
    /// A folder's details are still loading.
    case loading
    /// The first folder is being searched for saved evidence.
    case checkingRecords
    /// A compare (or any other operation) is running.
    case running
    case ready

    var canStart: Bool { self == .ready }

    static func resolve(
        left: CompareFolderSlot,
        right: CompareFolderSlot,
        choice: CheckAgainstChoice = .anotherFolder,
        savedAvailability: SavedChecksumAvailability = .notFound,
        isRunning: Bool
    ) -> Self {
        if isRunning { return .running }
        guard let leftURL = left.url else { return .needsLeft }
        if savedAvailability == .checking { return .checkingRecords }
        if choice == .savedChecksums {
            switch savedAvailability {
            case .checking: return .checkingRecords
            case .found: return .ready
            case .notFound, .unreadable: return .needsRight
            }
        }
        guard let rightURL = right.url else { return .needsRight }
        if let block = CompareBlock.check(left: leftURL, right: rightURL) { return .blocked(block) }
        if left.isLoading || right.isLoading { return .loading }
        return .ready
    }

    /// The reason line under a disabled Compare button. Nil when ready.
    var message: String? {
        switch self {
        case .needsLeft: "Choose the folder or drive to check."
        case .needsRight: "Choose another folder to compare against."
        case .blocked(let block): block.message
        case .loading: "Reading folder details…"
        case .checkingRecords: "Looking for saved checksums…"
        case .running: "A check is running."
        case .ready: nil
        }
    }
}

// MARK: - Outcome

/// How the last compare ended, recorded by `SharedAppCoordinator`. Kept apart
/// from the shared `operationState`, which a transfer also writes, so a
/// finished transfer can never show up as a compare outcome.
enum CompareRunEnd: Equatable, Sendable {
    case completed
    case cancelled
    case failed(String)
}

enum CompareOutcome: Equatable, Sendable {
    /// Every file matched, and contents were verified.
    case match
    /// Every file has the same size, but contents were not read (Quick).
    case sizesMatchNotVerified
    /// Something differs.
    case differ
    /// Nothing differs, but neither folder held a file to compare.
    case nothingCompared
    case cancelled
    case failed(String)

    static func resolve(stats: CompareStats?, end: CompareRunEnd?, mode: VerificationMode) -> Self? {
        switch end {
        case .cancelled:
            return .cancelled
        case .failed(let message):
            return .failed(message)
        case .completed, nil:
            guard let stats else { return nil }
            return completed(stats: stats, mode: mode)
        }
    }

    static func completed(stats: CompareStats, mode: VerificationMode) -> Self {
        if !stats.isClean { return .differ }
        if stats.comparedNothing { return .nothingCompared }
        return CompareCheckPlan.make(for: mode).verifiesContents ? .match : .sizesMatchNotVerified
    }
}

/// Tone of the outcome headline. Green is only for verified matches; a
/// size-only match is amber (THESIS decision: "Sizes match, not verified").
enum CompareTone: Equatable, Sendable {
    case verified
    case notVerified
    case differ
    case failed
    case cancelled
}

struct CompareVerdictPresentation: Equatable, Sendable {
    let title: String
    let detail: String
    let symbol: String
    let tone: CompareTone

    /// Text for a VoiceOver announcement when the compare finishes.
    var announcement: String { detail.isEmpty ? title : "\(title). \(detail)" }

    static func make(
        _ outcome: CompareOutcome,
        leftName: String,
        rightName: String,
        mode: VerificationMode,
        stats: CompareStats?,
        choice: CheckAgainstChoice = .anotherFolder
    ) -> Self {
        let plan = CompareCheckPlan.make(for: mode)
        let hidden = stats.flatMap { hiddenNote($0, leftName: leftName, rightName: rightName) }
        let compared = stats?.hiddenDifferPaths.isEmpty == false ? "All other files" : "All shared files"
        switch outcome {
        case .match:
            return Self(
                title: hidden == nil ? "Folders match" : "\(compared) match",
                detail: (hidden ?? "Every file in \(leftName) matches \(rightName).") + " Checked with: \(plan.summary).",
                symbol: "checkmark.seal.fill",
                tone: .verified
            )
        case .sizesMatchNotVerified:
            return Self(
                title: "Sizes match, not verified",
                detail: (hidden.map { "\(compared) have the same size. \($0)" }
                    ?? "Every file in \(leftName) has the same size in \(rightName).") + " Quick mode does not read file contents, so a damaged copy of the same size would not be caught.",
                symbol: "exclamationmark.shield.fill",
                tone: .notVerified
            )
        case .differ:
            if let stats, let records = recordsOnlyNote(stats, leftName: leftName, rightName: rightName) {
                return Self(
                    title: plan.verifiesContents ? "All other files match" : "Sizes match, not verified",
                    detail: [records, hidden, plan.verifiesContents ? nil : "Quick mode does not read file contents."]
                        .compactMap { $0 }.joined(separator: " "),
                    symbol: "exclamationmark.shield.fill",
                    tone: .notVerified
                )
            }
            var parts: [String] = []
            if let stats {
                if stats.mismatchedCount > 0 {
                    parts.append("\(stats.mismatchedCount) \(plan.verifiesContents ? "with different contents" : "with different sizes")")
                }
                if !stats.unreadablePaths.isEmpty { parts.append("\(stats.unreadablePaths.count) couldn’t be read") }
                if stats.onlyInLeftCount > 0 { parts.append("\(stats.onlyInLeftCount) only in \(leftName)") }
                if stats.onlyInRightCount > 0 { parts.append("\(stats.onlyInRightCount) only in \(rightName)") }
                if !stats.notComparedPaths.isEmpty {
                    let count = stats.notComparedPaths.count
                    parts.append("\(count) \(count == 1 ? "item" : "items") that could not be compared")
                }
            }
            let onlyUncompared = stats.map {
                !($0.notComparedPaths.isEmpty && $0.unreadablePaths.isEmpty) && $0.mismatchedCount == 0 &&
                    $0.onlyInLeftCount == 0 && $0.onlyInRightCount == 0
            } ?? false
            return Self(
                title: onlyUncompared ? "Some entries couldn’t be compared" : "Folders differ",
                detail: parts.isEmpty ? "The folders are not the same." : parts.joined(separator: ", ") + ".",
                symbol: "xmark.octagon.fill",
                tone: .differ
            )
        case .nothingCompared:
            return Self(
                title: "Nothing to compare",
                detail: "No files were compared. Choose folders that contain the files you want to check.",
                symbol: "exclamationmark.shield.fill",
                tone: .notVerified
            )
        case .cancelled:
            return Self(
                title: "Check cancelled",
                detail: "Nothing was concluded. Check again when ready.",
                symbol: "stop.circle",
                tone: .cancelled
            )
        case .failed(let message):
            let fallback = choice == .savedChecksums
                ? "BitMatch couldn’t check the saved checksums."
                : "The folders could not be compared."
            return Self(
                title: "Check failed",
                detail: message.isEmpty ? fallback : message,
                symbol: "exclamationmark.triangle.fill",
                tone: .failed
            )
        }
    }

    /// Another tool's checksum record at the top of one folder is usually what
    /// that tool added to its backup. It could also be the card's own, so it is
    /// named and never green. Nil when anything else differs.
    private static func recordsOnlyNote(_ stats: CompareStats, leftName: String, rightName: String) -> String? {
        let paths = stats.onlyInLeftPaths + stats.onlyInRightPaths
        guard stats.commonCount > 0, stats.mismatchedCount == 0, stats.notComparedPaths.isEmpty,
              stats.unreadablePaths.isEmpty, !paths.isEmpty,
              paths.count == stats.onlyInLeftCount + stats.onlyInRightCount,
              stats.onlyInLeftCount == 0 || stats.onlyInRightCount == 0,
              paths.allSatisfy(isRootChecksumRecord) else { return nil }
        let name = stats.onlyInLeftCount > 0 ? leftName : rightName
        return "Only in \(name): \(paths.count) checksum \(paths.count == 1 ? "record" : "records")."
    }

    private static func isRootChecksumRecord(_ path: String) -> Bool {
        let parts = path.lowercased().split(separator: "/")
        guard let name = parts.last, !name.hasPrefix("._") else { return false }
        if parts.count == 2, parts[0] == "ascmhl" { return name.hasSuffix(".mhl") || name == "ascmhl_chain.xml" }
        return parts.count == 1 && (name.hasSuffix(".mhl") || name.hasSuffix(".mhl.md5"))
    }

    /// Names the folder that has hidden files the other lacks, and counts those
    /// that differ. They are not a difference, but "every file" would not be true.
    private static func hiddenNote(_ stats: CompareStats, leftName: String, rightName: String) -> String? {
        var parts = [(leftName, stats.hiddenOnlyInLeftPaths.count), (rightName, stats.hiddenOnlyInRightPaths.count)]
            .filter { $0.1 > 0 }
            .map { name, count in
                "Only in \(name): \(count) hidden Mac \(count == 1 ? "file or checksum record" : "files or checksum records")."
            }
        let differ = stats.hiddenDifferPaths.count
        if differ > 0 { parts.append("\(differ) hidden Mac \(differ == 1 ? "file differs" : "files differ").") }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    static func makeSaved(
        _ result: SavedChecksumCheck.Result,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> Self {
        let fileCount = NumberFormatter.localizedString(
            from: NSNumber(value: result.recordedFileCount),
            number: .decimal
        )
        let fileWord = result.recordedFileCount == 1 ? "file" : "files"
        let ascDirectories = Set(result.records.filter { $0.kind == .ascMHL }
            .map { $0.url.deletingLastPathComponent().standardizedFileURL.path })
        let hasList = result.records.contains { $0.kind == .checksumList }
        let hasClassic = result.records.contains { $0.kind == .classicMHL }
        var scope: String
        if ascDirectories.isEmpty {
            scope = ""
        } else if ascDirectories.isSubset(of: Set(result.validatedHistoryDirectories.map { $0.standardizedFileURL.path })) {
            scope = " File contents and supported MHL inventory chains checked; directory structure and authenticity were not verified."
        } else if result.validatedHistoryDirectories.isEmpty {
            scope = " File contents checked; MHL history and directory structure were not verified."
        } else {
            scope = " File contents and supported MHL inventory chains checked; other history chains, directory structure and authenticity were not verified."
        }
        if hasList {
            scope += " Only listed files were checked. The list cannot establish complete card coverage."
        }
        if hasClassic {
            scope += " File contents checked against classic MHL; copy history and authenticity were not verified."
        }
        if !result.recordedAlgorithms.isEmpty {
            scope += " Recorded checksums include " + result.recordedAlgorithms.map(\.rawValue).joined(separator: ", ") + "."
        }
        if result.hasIncompleteReport {
            let warning = "The original report contains failed or unverified files. Keep the source."
            if !result.hasProblemFiles {
                let extras = result.newPaths.isEmpty ? "" : " \(result.newPaths.count) new \(result.newPaths.count == 1 ? "file" : "files") outside the record."
                return Self(title: "Incomplete report · \(fileCount) \(fileWord) matched",
                            detail: warning + extras + scope,
                            symbol: "exclamationmark.triangle.fill", tone: .notVerified)
            }
            scope = " " + warning + scope
        }
        if let first = result.unreadRecordPaths.first {
            let others = result.unreadRecords.count - 1
            let more = others == 0 ? "" : " and \(others) other checksum \(others == 1 ? "record" : "records")"
            let note = "Couldn’t use “\(first)”\(more). Files listed only there were not checked."
            if !result.hasProblemFiles {
                return Self(title: "\(fileCount) \(fileWord) matched, some not checked", detail: note + scope,
                            symbol: "exclamationmark.triangle.fill", tone: .notVerified)
            }
            scope = " " + note + scope
        }
        if result.isIntact {
            let newFiles = result.newPaths.isEmpty
                ? ""
                : " \(result.newPaths.count) new \(result.newPaths.count == 1 ? "file is" : "files are") not in the record."
            let title: String
            if hasList {
                title = "\(fileCount) listed \(fileWord) matched"
            } else if hasClassic {
                // Manifest/hash dates do not establish that a copy occurred.
                title = "\(result.root.lastPathComponent) matches recorded checksums: \(fileCount) \(fileWord)"
            } else {
                let age = SavedChecksumCheck.agePhrase(since: result.newestRecordDate, now: now, calendar: calendar)
                title = "\(result.root.lastPathComponent) still matches: \(fileCount) \(fileWord) intact, \(age)"
            }
            return Self(
                title: title,
                detail: "\(newFiles)\(scope)".trimmingCharacters(in: .whitespacesAndNewlines),
                symbol: "checkmark.seal.fill",
                tone: .verified
            )
        }

        var parts: [String] = []
        if !result.changedPaths.isEmpty {
            parts.append("\(result.changedPaths.count) \(result.changedPaths.count == 1 ? "file" : "files") changed")
        }
        if !result.missingPaths.isEmpty { parts.append("\(result.missingPaths.count) missing") }
        if !result.unreadablePaths.isEmpty { parts.append("\(result.unreadablePaths.count) couldn’t be read") }
        let onlyUnreadable = result.changedPaths.isEmpty && result.missingPaths.isEmpty
        if !result.newPaths.isEmpty {
            parts.append("\(result.newPaths.count) new \(result.newPaths.count == 1 ? "file" : "files") not in the record")
        }
        return Self(
            title: onlyUnreadable ? "Some files couldn’t be read" : "Saved checksum check found differences",
            detail: parts.joined(separator: ", ") + "." + scope,
            symbol: "xmark.octagon.fill",
            tone: .differ
        )
    }
}

// MARK: - Progress

struct CompareProgressPresentation: Equatable, Sendable {
    let fraction: Double
    let filesProcessed: Int
    let totalFiles: Int
    let currentFile: String?

    static let starting = Self(fraction: 0, filesProcessed: 0, totalFiles: 0, currentFile: nil)

    var displayFraction: Double? { fraction.isFinite ? min(max(fraction, 0), 1) : nil }
    var percentText: String {
        displayFraction.map { "\(Int(($0 * 100).rounded(.down)))%" } ?? "Checking…"
    }

    var countText: String {
        totalFiles == 0 ? "Listing files…" : "\(filesProcessed) of \(totalFiles) files checked"
    }
}

// MARK: - Screen

/// Which empty folder box Compare highlights (see `ComparePresentation.nextStep`).
enum CompareNextStep: Equatable, Sendable {
    case chooseLeft
    case chooseRight
}

enum ComparePhase: Equatable, Sendable {
    case setup
    case running(CompareProgressPresentation)
    case finished(CompareOutcome)
    case savedFinished(SavedChecksumCheck.Result)
}

struct ComparePresentation: Equatable, Sendable {
    static let title = "Check"
    static let nonDestructiveMessage = "Check does not change your files."
    static let noSavedChecksumsMessage = "No saved checksums found here. Compare with another folder or choose a checksum list."
    static let iOSBackgroundLimit = "Keep BitMatch open. iOS may pause this check in the background."
    static let keepOriginalsMessage = "Keep the originals until you’ve checked the differences."
    /// Names every kind `CardSource` lists as unsupported.
    static let notComparedTitle = "Not compared (links, special files or resource forks)"
    /// Under "Export report". `FolderComparer` and `SavedChecksumCheck` decide
    /// which of these files are in no list.
    static let reportNote = "Lists each file and its result, except some hidden macOS files, checksum records, reports and BitMatch status files."
    static let maxListedMoves = 200
    static let folderToCheckLabel = "Folder or drive to check"
    static let anotherFolderLabel = "Compare with"

    let left: CompareFolderSlot
    let right: CompareFolderSlot
    let choice: CheckAgainstChoice
    let savedAvailability: SavedChecksumAvailability
    let mode: VerificationMode
    let readiness: CompareReadiness
    let phase: ComparePhase
    let stats: CompareStats?
    /// When the saved-checksum check finished, for its report.
    let savedCheckedAt: Date?
    /// When the check on screen finished, of either kind.
    var checkedAt: Date? = nil

    /// The folders can change after a check, so its result says when it was.
    func checkedLine(now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard isFinished, let checkedAt else { return nil }
        let time = checkedAt.formatted(date: .omitted, time: .shortened)
        if calendar.isDate(checkedAt, inSameDayAs: now) { return "Checked at \(time)" }
        return "Checked \(checkedAt.formatted(date: .abbreviated, time: .omitted)) at \(time)"
    }

    /// Shown under a saved-checksum result with changed, missing or unreadable files.
    static func keepOriginals(for result: SavedChecksumCheck.Result) -> String? {
        result.hasProblemFiles ? keepOriginalsMessage : nil
    }

    /// Says when the list of possible moves is cut short.
    static func movesNote(count: Int) -> String? {
        count > maxListedMoves ? "Showing the first \(maxListedMoves) of \(count) possible moves." : nil
    }

    var checkPlan: CompareCheckPlan { CompareCheckPlan.make(for: mode) }

    /// The empty folder box to highlight, as Setup does for its source and
    /// backups: Left first, then Right. A missing folder is a step not taken
    /// yet, not an error, so it gets a highlight rather than a warning line.
    var nextStep: CompareNextStep? {
        switch readiness {
        case .needsLeft: .chooseLeft
        case .needsRight: .chooseRight
        case .blocked, .loading, .checkingRecords, .running, .ready: nil
        }
    }

    /// The Compare button names what happens next, so no hint line is
    /// needed under it.
    var actionTitle: String {
        switch readiness {
        case .needsLeft: "Choose a folder or drive"
        case .needsRight: "Choose another folder"
        case .blocked: "Choose two separate folders"
        case .loading: "Reading folder details…"
        case .checkingRecords: "Looking for saved checksums…"
        case .running: choice == .savedChecksums ? "Checking…" : "Comparing…"
        case .ready:
            if choice == .savedChecksums { isFinished ? "Check again" : "Check saved checksums" }
            else { isFinished ? "Compare again" : "Compare folders" }
        }
    }

    var isFinished: Bool {
        switch phase {
        case .finished, .savedFinished: true
        case .setup, .running: false
        }
    }

    /// Only a real problem (same or nested folders) gets a line of its own.
    /// Missing folders are shown by `nextStep` and `actionTitle` instead.
    var blockMessage: String? {
        if case .blocked(let block) = readiness { return block.message }
        return nil
    }

    var isRunning: Bool {
        if case .running = phase { return true }
        return false
    }

    /// Folder pickers, drops, clear buttons and the verification picker are
    /// all locked while anything runs.
    var allowsEditing: Bool { !isRunning }

    var leftName: String { folderNames.left }
    var rightName: String { folderNames.right }

    /// Two backups often end in the same roll/DCIM suffix. Name the first
    /// distinguishing parent without querying a volume or exposing a home path.
    private var folderNames: (left: String, right: String) {
        let a = left.name ?? Self.folderToCheckLabel
        let b = right.name ?? Self.anotherFolderLabel
        guard choice == .anotherFolder, a.localizedCaseInsensitiveCompare(b) == .orderedSame,
              let first = left.url, let second = right.url else { return (a, b) }
        let parents = zip(first.pathComponents.reversed().dropFirst(), second.pathComponents.reversed().dropFirst())
        for (depth, pair) in parents.enumerated() {
            let (x, y) = pair
            guard x != "/", y != "/" else { break }
            if x.localizedCaseInsensitiveCompare(y) != .orderedSame {
                let joiner = depth == 0 ? "/" : "/…/"
                return (x + joiner + a, y + joiner + b)
            }
        }
        return ("\(a) (to check)", "\(b) (reference)")
    }

    var verdict: CompareVerdictPresentation? {
        switch phase {
        case .finished(let outcome):
            return CompareVerdictPresentation.make(outcome, leftName: leftName, rightName: rightName, mode: mode, stats: stats, choice: choice)
        case .savedFinished(let result):
            // A result says how old the copy was when it was checked.
            return CompareVerdictPresentation.makeSaved(result, now: savedCheckedAt ?? Date())
        case .setup, .running:
            return nil
        }
    }

    /// - Parameters:
    ///   - isRunning: any operation is in progress (a compare or a transfer).
    ///   - end: how the last compare ended, if one finished for this selection.
    static func make(
        left: CompareFolderSlot,
        right: CompareFolderSlot,
        choice: CheckAgainstChoice = .anotherFolder,
        savedAvailability: SavedChecksumAvailability = .notFound,
        mode: VerificationMode,
        isRunning: Bool,
        progress: CompareProgressPresentation?,
        stats: CompareStats?,
        savedResult: SavedChecksumCheck.Result? = nil,
        savedCheckedAt: Date? = nil,
        checkedAt: Date? = nil,
        end: CompareRunEnd?
    ) -> Self {
        let readiness = CompareReadiness.resolve(
            left: left,
            right: right,
            choice: choice,
            savedAvailability: savedAvailability,
            isRunning: isRunning
        )
        let phase: ComparePhase
        if isRunning {
            phase = .running(progress ?? .starting)
        } else if choice == .savedChecksums, let savedResult, end == .completed {
            phase = .savedFinished(savedResult)
        } else if let outcome = CompareOutcome.resolve(stats: stats, end: end, mode: mode) {
            phase = .finished(outcome)
        } else {
            phase = .setup
        }
        return Self(
            left: left,
            right: right,
            choice: choice,
            savedAvailability: savedAvailability,
            mode: mode,
            readiness: readiness,
            phase: phase,
            stats: stats,
            savedCheckedAt: savedCheckedAt,
            checkedAt: checkedAt
        )
    }
}

@MainActor
extension ComparePresentation {
    /// Builds the one Compare presentation used by every platform.
    static func make(coordinator: SharedAppCoordinator) -> Self {
        make(
            left: folderSlot(
                url: coordinator.leftURL,
                info: coordinator.leftFolderInfo,
                loadingState: coordinator.folderInfoLoadingState
            ),
            right: folderSlot(
                url: coordinator.rightURL,
                info: coordinator.rightFolderInfo,
                loadingState: coordinator.folderInfoLoadingState
            ),
            choice: coordinator.checkAgainst,
            savedAvailability: coordinator.savedChecksumAvailability,
            mode: coordinator.verificationMode,
            isRunning: coordinator.isOperationInProgress,
            progress: coordinator.progress.map {
                CompareProgressPresentation(
                    fraction: $0.overallProgress,
                    filesProcessed: $0.filesProcessed,
                    totalFiles: $0.totalFiles,
                    currentFile: $0.currentFile
                )
            },
            stats: coordinator.lastCompareStats,
            savedResult: coordinator.lastSavedChecksumResult,
            savedCheckedAt: coordinator.lastSavedChecksumCheckedAt,
            checkedAt: coordinator.lastCheckedAt,
            end: coordinator.lastCompareEnd
        )
    }

    /// Starts only when the shared readiness rule says so.
    static func startIfReady(_ coordinator: SharedAppCoordinator) {
        guard make(coordinator: coordinator).readiness.canStart else { return }
        coordinator.switchMode(to: .compareFolders)
        Task { await coordinator.startCurrentMode() }
    }

    private static func folderSlot(
        url: URL?,
        info: EnhancedFolderInfo?,
        loadingState: [URL: Bool]
    ) -> CompareFolderSlot {
        CompareFolderSlot.make(
            url: url,
            infoURL: info?.url,
            fileCount: info?.fileCount,
            totalSize: info?.totalSize,
            // A newly picked folder has no entry until its scan starts. Treat
            // that gap as loading so Compare cannot start with stale details.
            isFetching: url.map { loadingState[$0] != false } ?? false
        )
    }
}

// MARK: - Mode switching

/// Decision C-2: the app-mode switcher is locked while anything runs, on
/// every platform, so a running compare or transfer is never hidden behind
/// another mode's screen.
enum ModeSwitchPolicy {
    static func isLocked(isOperationInProgress: Bool, queueIsRunning: Bool) -> Bool {
        isOperationInProgress || queueIsRunning
    }
}
