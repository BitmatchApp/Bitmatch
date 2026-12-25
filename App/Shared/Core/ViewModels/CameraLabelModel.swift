// Core/ViewModels/CameraLabelModel.swift
import Foundation
import Combine
import BitMatchEngine

/// The camera label for the next transfer, on every platform (thesis
/// decision, step 3). It suggests a label from the card, remembers the
/// label per camera by fingerprint, and saves the settings across launches
/// with the Mac's `destLabelSettings` key. `SharedAppCoordinator` owns it.
@MainActor
final class CameraLabelModel: ObservableObject {
    static let settingsKey = "destLabelSettings"
    static let automaticLabelKey = "destLabelIsAutomatic"
    static let typedLabelKey = "destLabelTypedFor"
    static let guessedCamerasKey = "destLabelGuessedCameras"
    /// Every name that versions up to 0.3.3 could take from a card's camera
    /// model. They saved it without `automaticLabelKey`. This list is history:
    /// a new camera name does not belong here.
    private static let automaticLabelsSavedWithoutKey: Set<String> = [
        "A7S", "A7SII", "A7SIII", "FX3", "FX30", "FX6", "C70", "BMPCC",
        "ALEXA", "ALXLF", "ALXMINI", "ALXMINILF", "AMIRA", "DRAGON", "EPIC",
        "DJI", "AIR2S", "AIR3", "INSPIRE", "MAVIC", "MINI2", "MINI3", "MINI3PRO", "MINI4PRO",
        "GP", "GP8", "GP9", "GP10", "GP11", "GP12", "GPMAX"
    ]

    /// Saved on every change, and remembered for the current camera.
    @Published var settings = CameraLabelSettings() {
        didSet {
            if settings.label != oldValue.label {
                labelIsAutomatic = !settings.label.isEmpty
                    && (isApplyingAutomaticLabel || settings.label == setAsideAutomaticLabel)
            }
            settingsDidChange()
        }
    }
    /// True while the label is one BitMatch filled in from a card. The next
    /// card replaces it; a typed label stays. Saved with the settings.
    private(set) var labelIsAutomatic = false
    private var isApplyingAutomaticLabel = false
    /// The automatic label showing when the source was last set aside.
    /// Cancelling a queued card's edit puts it back, still automatic. The
    /// next card's detection forgets it.
    private var setAsideAutomaticLabel: String?
    /// The label last typed with an identified camera's card chosen. It stays
    /// for the next card, but not for another camera that BitMatch named.
    private struct TypedLabel: Codable, Equatable {
        let label: String
        let camera: String
    }
    private var typedLabel: TypedLabel?
    @Published private(set) var detectedCamera: CameraType = .generic
    @Published private(set) var currentFingerprint: CameraMemoryService.CameraFingerprint?
    /// The detected camera's clean display name ("Sony FX6"), for showing
    /// next to the source. Nil until detection finishes or when unknown.
    @Published private(set) var detectedCameraName: String?

    /// While true, changes are neither saved nor remembered: Setup shows the
    /// settings of a queued card or an old record.
    var suspendsSaving = false

    private let defaults: UserDefaults
    private let cameraMemory: CameraMemoryService
    /// Owned detection task and its generation: reselecting or clearing the
    /// source cancels the in-flight detection and only the latest may publish.
    private var detectionTask: Task<Void, Never>?
    private var detectionGeneration = 0

    /// A card whose camera is still being read.
    struct UnfinishedRead: Equatable {
        let card: URL
        /// The label when the read began. Any other label was typed since.
        let labelAtStart: String
    }
    private(set) var unfinishedRead: UnfinishedRead?

    init(defaults: UserDefaults = .standard, cameraMemory: CameraMemoryService = .shared) {
        self.defaults = defaults
        self.cameraMemory = cameraMemory
        typedLabel = defaults.data(forKey: Self.typedLabelKey)
            .flatMap { try? JSONDecoder().decode(TypedLabel.self, from: $0) }
        if let data = defaults.data(forKey: Self.settingsKey),
           var saved = try? JSONDecoder().decode(CameraLabelSettings.self, from: data) {
            // Retrying a project card could save that project's folders here,
            // and then every later card was filed in them.
            saved.destinationPathComponents = nil
            // Set the storage directly: loading is not an edit.
            _settings = Published(initialValue: saved)
            labelIsAutomatic = defaults.object(forKey: Self.automaticLabelKey) as? Bool
                ?? Self.automaticLabelsSavedWithoutKey.contains(saved.label)
        }
    }

    // MARK: - Detection with memory

    /// Detection does filesystem enumeration and metadata reads that can
    /// block on a stalled card, so it runs on a bounded blocking worker
    /// rather than a detached task on the cooperative executor. The
    /// worker's explicit check replaces task cancellation inside the
    /// synchronous stages; a superseded detection's late result is still
    /// discarded by generation below.
    private static let detectionWorker = DriveAccessWorker(maxConcurrent: 2, maxQueued: 8, useBlockingThreads: true)
    /// Keys are per model: the worker is shared, and two models' equal
    /// generation numbers must never cancel each other.
    private let jobNamespace = UUID().uuidString

    private struct DetectionOutcome: Sendable {
        let detectedName: String?
        let fingerprint: CameraMemoryService.CameraFingerprint?
        let suggestion: CameraNamingService.CameraNamingResult?
    }

    /// Pass `labelAtStart` only to start a stopped read again, so that a
    /// name typed since it first began still counts as the newest choice.
    func detectCameraWithMemory(at url: URL, labelAtStart: String? = nil) {
        // Supersede any in-flight detection: only the latest source may
        // publish.
        let generation = supersedeDetection()
        // The previous camera's automatic name must not label this card,
        // and an edit made while detection runs is not about that camera.
        currentFingerprint = nil
        setAsideAutomaticLabel = nil
        if labelIsAutomatic { settings.label = "" }
        let labelAtStart = labelAtStart ?? settings.label
        unfinishedRead = UnfinishedRead(card: url, labelAtStart: labelAtStart)
        let jobKey = "camera-detection.\(jobNamespace).\(generation)"
        let cameraMemory = cameraMemory
        detectionTask = Task { [weak self] in
            let outcome: DetectionOutcome
            do {
                outcome = try await Self.readCamera(at: url, cameraMemory: cameraMemory, jobKey: jobKey)
            } catch {
                return
            }
            let detectedName = outcome.detectedName
            let fingerprint = outcome.fingerprint
            let cameraType = Self.mapCameraNameToType(detectedName)
            let cleanName = detectedName.map { CleanCameraNameService.shared.getCleanCameraName(from: $0) }

            await MainActor.run { [weak self] in
                guard let self, generation == self.detectionGeneration else { return }
                self.unfinishedRead = nil
                self.detectedCamera = cameraType
                self.currentFingerprint = fingerprint
                self.detectedCameraName = cleanName

                // A name typed while the card was being read is the newest choice.
                if self.settings.label != labelAtStart, !self.settings.label.isEmpty {
                    self.settingsDidChange()
                    return
                }
                guard let name = self.cameraName(for: outcome, replacing: self.settings.label) else { return }
                self.applyAutomaticLabel(name.label)
                if name.isGuess, let fingerprint, self.labelIsAutomatic { self.noteGuess(for: fingerprint) }
                SharedLogger.info("Camera: \(cameraType.rawValue), label from \(name.isGuess ? "the card" : "memory"): \"\(name.label)\"", category: .transfer)
            }
        }
    }

    private static func readCamera(
        at url: URL, cameraMemory: CameraMemoryService, jobKey: String
    ) async throws -> DetectionOutcome {
        try await detectionWorker.performCancellable(
            mountKeys: [DriveAccessWorker.mountKey(for: url)], jobKey: jobKey
        ) { check in
            // The job keeps its own access until it returns; the
            // caller may have moved on by then.
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let isCancelled: @Sendable () -> Bool = {
                do { try check(); return false } catch { return true }
            }
            let detectedName = CameraDetectionOrchestrator.shared.detectCamera(at: url, isCancelled: isCancelled)
            try check()
            // Then try to get the camera's fingerprint
            let fingerprint = cameraMemory.getCameraFingerprint(at: url)
            try check()
            // Folder-analysis naming suggestion.
            let suggestion = CameraNamingService.getBestCameraSuggestion(for: url)
            try check()
            return DetectionOutcome(detectedName: detectedName, fingerprint: fingerprint, suggestion: suggestion)
        }
    }

    private struct CameraName {
        let label: String
        /// False for a name the person once typed for this camera.
        let isGuess: Bool
    }

    /// The one rule for naming a card, in Setup and for a card added during a
    /// copy. Nil keeps the label that is there.
    private func cameraName(for outcome: DetectionOutcome, replacing label: String) -> CameraName? {
        let cameraType = Self.mapCameraNameToType(outcome.detectedName)
        let modelLabel = Self.cameraModelLabel(for: cameraType)
        let cleanName = outcome.detectedName.map { CleanCameraNameService.shared.getCleanCameraName(from: $0) }
        // Earlier versions also remembered names BitMatch guessed, so a
        // remembered name equal to a guess never replaces a typed one,
        // unless that was typed for another camera.
        let guesses = [outcome.suggestion?.suggestedName, cleanName, modelLabel]
        let remembered = outcome.fingerprint.flatMap { cameraMemory.getRememberedLabel(for: $0) }
        let remembersGuess = remembered != nil && guesses.contains(remembered)
        let needsLabel = label.isEmpty
            || isLabel(label, typedForAnotherCameraThan: outcome.fingerprint, remembersGuess: remembersGuess)
        if let remembered, needsLabel || !remembersGuess { return CameraName(label: remembered, isGuess: false) }
        guard needsLabel else { return nil }
        // The clips' own names say more than the camera model.
        if let suggestion = outcome.suggestion { return CameraName(label: suggestion.suggestedName, isGuess: true) }
        guard cameraType != .generic else { return nil }
        return CameraName(label: cleanName ?? modelLabel, isGuess: true)
    }

    /// The running transfer's settings, named for a card added beside it.
    /// Leaves Setup alone. An automatic name was about the other card, so it
    /// goes even when this camera is unknown or the card cannot be read.
    func settingsForAddedCard(at url: URL, like template: CameraLabelSettings) async -> CameraLabelSettings {
        var settings = template
        if settings.labelIsAutomatic == true { settings.label = "" }
        settings.labelIsAutomatic = nil
        let jobKey = "camera-label.\(jobNamespace).\(UUID().uuidString)"
        guard let outcome = try? await Self.readCamera(at: url, cameraMemory: cameraMemory, jobKey: jobKey),
              let name = cameraName(for: outcome, replacing: settings.label),
              name.label != settings.label else { return settings }
        settings.label = name.label
        settings.labelIsAutomatic = true
        if name.isGuess, let fingerprint = outcome.fingerprint { noteGuess(for: fingerprint) }
        return settings
    }

    /// True when the label was typed for one camera and this card is from
    /// another one whose earlier card BitMatch named.
    private func isLabel(
        _ label: String, typedForAnotherCameraThan fingerprint: CameraMemoryService.CameraFingerprint?,
        remembersGuess: Bool
    ) -> Bool {
        guard let fingerprint, let typedLabel, typedLabel.label == label,
              typedLabel.camera != fingerprint.uniqueID else { return false }
        return remembersGuess
            || defaults.stringArray(forKey: Self.guessedCamerasKey)?.contains(fingerprint.uniqueID) == true
    }

    private func noteGuess(for fingerprint: CameraMemoryService.CameraFingerprint) {
        var cameras = defaults.stringArray(forKey: Self.guessedCamerasKey) ?? []
        guard !cameras.contains(fingerprint.uniqueID) else { return }
        cameras.append(fingerprint.uniqueID)
        defaults.set(cameras, forKey: Self.guessedCamerasKey)
    }

    private func applyAutomaticLabel(_ label: String) {
        isApplyingAutomaticLabel = true
        defer { isApplyingAutomaticLabel = false }
        settings.label = label
    }

    /// No source: no label, no detected camera, and any detection still
    /// running for the previous source is dropped.
    func clearCameraLabel() {
        supersedeDetection()
        setAsideAutomaticLabel = nil
        typedLabel = nil
        defaults.removeObject(forKey: Self.typedLabelKey)
        settings.label = ""
        detectedCamera = .generic
        currentFingerprint = nil
        detectedCameraName = nil
        SharedLogger.debug("Cleared camera label - no source selected", category: .transfer)
    }

    /// A setup snapshot clears only its source. Stop the old card's detection
    /// without clearing the camera label and folder settings being reused for
    /// the next composer card.
    func clearDetectionPreservingSettings() {
        supersedeDetection()
        if labelIsAutomatic { setAsideAutomaticLabel = settings.label }
        detectedCamera = .generic
        currentFingerprint = nil
        detectedCameraName = nil
    }

    /// Cancels the in-flight detection and returns the generation a new one
    /// must match to publish.
    @discardableResult
    private func supersedeDetection() -> Int {
        detectionTask?.cancel()
        detectionTask = nil
        unfinishedRead = nil
        detectionGeneration += 1
        return detectionGeneration
    }

    /// Puts back whether the restored label was BitMatch's own, after an edit
    /// to another card borrowed Setup.
    func restoreAutomaticLabel(_ automatic: Bool) {
        labelIsAutomatic = automatic && !settings.label.isEmpty
        settingsDidChange()
    }

    // MARK: - Saving and memory

    private func settingsDidChange() {
        guard !suspendsSaving else { return }
        saveChoice()
    }

    func saveChoice() {
        // Remember a typed label for this exact camera for next time. A name
        // BitMatch filled in is not the person's choice.
        if let fingerprint = currentFingerprint, !settings.label.isEmpty, !labelIsAutomatic {
            cameraMemory.updateLabel(settings.label, for: fingerprint)
            let typed = TypedLabel(label: settings.label, camera: fingerprint.uniqueID)
            if typed != typedLabel {
                typedLabel = typed
                defaults.set(try? JSONEncoder().encode(typed), forKey: Self.typedLabelKey)
            }
        }
        defaults.set(labelIsAutomatic, forKey: Self.automaticLabelKey)
        do {
            defaults.set(try JSONEncoder().encode(settings), forKey: Self.settingsKey)
        } catch {
            SharedLogger.error("Failed to save camera label settings: \(error)", category: .transfer)
        }
    }

    // MARK: - Camera Label Generation (Model-based, not position)
    private static func cameraModelLabel(for camera: CameraType) -> String {
        switch camera {
        case .sony: return "SONY"
        case .sonyFX6: return "FX6"
        case .sonyFX3: return "FX3"
        case .sonyA7S: return "A7S"
        case .canon: return "CANON"
        case .canonC70: return "C70"
        case .arri: return "ARRI"
        case .arriAlexa: return "ALEXA"
        case .arriAmira: return "AMIRA"
        case .red: return "RED"
        case .redCamera: return "RED"
        case .redDragon: return "RED"
        case .blackmagic: return "BMPCC"
        case .blackmagicPocket: return "BMPCC"
        case .panasonic: return "PANASONIC"
        case .fujifilm: return "FUJIFILM"
        case .nikon: return "NIKON"
        case .gopro: return "GOPRO"
        case .dji: return "DJI"
        case .insta360: return "INSTA360"
        case .genericDCIM: return "DCIM"
        case .genericMedia: return "MEDIA"
        case .generic: return ""
        }
    }

    // MARK: - Camera Type Mapping
    private nonisolated static func mapCameraNameToType(_ name: String?) -> CameraType {
        guard let name = name else { return .generic }

        let lowercased = name.lowercased()

        if lowercased.contains("arri") {
            if lowercased.contains("alexa") { return .arriAlexa }
            if lowercased.contains("amira") { return .arriAmira }
        }
        if lowercased.contains("red") && lowercased.contains("dragon") { return .redDragon }
        if lowercased.contains("sony") {
            if lowercased.contains("fx6") { return .sonyFX6 }
            if lowercased.contains("fx3") { return .sonyFX3 }
            if lowercased.contains("a7s") { return .sonyA7S }
        }
        if lowercased.contains("canon") && lowercased.contains("c70") { return .canonC70 }
        if lowercased.contains("blackmagic") && lowercased.contains("pocket") { return .blackmagicPocket }
        if lowercased.contains("dji") { return .dji }
        if lowercased.contains("gopro") { return .gopro }

        return .generic
    }
}

extension CameraLabelSettings {
    /// These settings, with every choice that differs between `loaded` and
    /// `shown` taken from `shown`.
    func keepingChanges(from loaded: CameraLabelSettings, to shown: CameraLabelSettings) -> CameraLabelSettings {
        var kept = self
        func keep<Value: Equatable>(_ field: WritableKeyPath<CameraLabelSettings, Value>) {
            if shown[keyPath: field] != loaded[keyPath: field] { kept[keyPath: field] = shown[keyPath: field] }
        }
        keep(\.label)
        keep(\.position)
        keep(\.separator)
        keep(\.autoNumber)
        keep(\.groupByCamera)
        keep(\.generateUniqueName)
        // The paths belong to a card. Only whether there are any is a choice.
        if (shown.excludedAppleDoublePaths == nil) != (loaded.excludedAppleDoublePaths == nil) {
            kept.excludedAppleDoublePaths = shown.excludedAppleDoublePaths
        }
        return kept
    }
}
