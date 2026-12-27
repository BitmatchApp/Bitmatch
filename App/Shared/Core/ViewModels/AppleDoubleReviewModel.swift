import Foundation
import Combine
import BitMatchEngine

/// Owns the preview scan. Source changes invalidate the old review at once;
/// Start independently re-proves these paths in the engine before any writes.
@MainActor
final class AppleDoubleReviewModel: ObservableObject {
    private static let reviewWorker = DriveAccessWorker(maxConcurrent: 2, maxQueued: 8, useBlockingThreads: true)
    @Published var enabled: Bool {
        didSet {
            if !suspendsSaving { saveChoice() }
            if oldValue != enabled { refresh(source: source) }
        }
    }
    @Published private var review: AppleDoubleSelection.Review?
    /// While `.DS_Store` files are skipped, so are their own companions. Those
    /// are not left out by this switch and cost the card nothing.
    @Published var skipsFinderFiles = true
    var paths: [String]? { review?.paths(skippingFinderFiles: skipsFinderFiles) }
    @Published private(set) var error: String?
    /// While true, Setup shows a record's choice, which is not saved.
    var suspendsSaving = false
    private let defaults: UserDefaults
    private var source: URL?
    private var generation = 0
    private var task: Task<Void, Never>?
    private let workerKey = "apple-double-review-\(UUID().uuidString)"

    init(defaults: UserDefaults) {
        self.defaults = defaults
        enabled = defaults.object(forKey: "BitMatchExcludeAppleDouble") == nil
            ? true : defaults.bool(forKey: "BitMatchExcludeAppleDouble")
    }
    deinit { task?.cancel() }

    func saveChoice() { defaults.set(enabled, forKey: "BitMatchExcludeAppleDouble") }

    var summaryLine: String? {
        guard enabled, let paths else { return nil }
        return paths.isEmpty ? nil : SettingsText.companionFilesLeftOut(paths.count)
    }

    /// The switch costs the chosen card its verdict, so Settings warns. For
    /// any other card the same words are only information.
    var leavesOutFilesOfChosenCard: Bool { enabled && paths?.isEmpty == false }

    var isReviewing: Bool { enabled && source != nil && paths == nil && error == nil }

    var readinessIssue: String? {
        guard enabled, source != nil else { return nil }
        return error ?? (paths == nil ? SettingsText.lookingForCompanionFiles : nil)
    }

    func refresh(source: URL?) {
        task?.cancel()
        generation += 1
        let token = generation
        self.source = source
        review = nil
        error = nil
        guard enabled, let source else { return }
        let workerKey = workerKey
        task = Task { [weak self] in
            do {
                let found = try await Self.reviewWorker.performCancellable(
                    mountKeys: [DriveAccessWorker.mountKey(for: source)], jobKey: workerKey
                ) { check in
                    let access = source.startAccessingSecurityScopedResource()
                    defer { if access { source.stopAccessingSecurityScopedResource() } }
                    return try AppleDoubleSelection.reviewCard(source, checkCancellation: check)
                }
                guard !Task.isCancelled, let self, self.generation == token else { return }
                review = found
            } catch is CancellationError {
                // A superseded preview must not publish either paths or an error.
            } catch {
                guard !Task.isCancelled, let self, self.generation == token else { return }
                self.error = SettingsText.couldNotLookForCompanionFiles(error.localizedDescription)
            }
        }
    }
}
