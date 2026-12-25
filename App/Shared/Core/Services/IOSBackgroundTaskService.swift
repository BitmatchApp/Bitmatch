// IOSBackgroundTaskService.swift - iOS background task and Live Activity management
import Foundation
import BitMatchEngine

/// How a transfer ended, as far as the system's background banner is told.
enum BackgroundCopyEnd: Sendable {
    case verified
    case selectedFilesVerified
    /// The copy completed in a mode that does not verify (Quick).
    case copiedNotVerified
    /// Failed, cancelled, interrupted, or ended early for any reason.
    case notFinished
    /// The system ended the background time, so the copy was paused.
    case copyPaused
    /// The last card ended, but others wait until BitMatch is open again.
    case queuePaused

    static func savedResult(_ record: LocalTransferRecord, history: [LocalTransferRecord]) -> Self {
        if TransferOutcomePresentation.hasVerifiedSelectedFiles(record, in: history) {
            return .selectedFilesVerified
        }
        switch TransferLibraryPresentation.safetyState(for: record, in: history) {
        case .safeToErase: return .verified
        case .copiedNotVerified: return .copiedNotVerified
        default: return .notFinished
        }
    }
}

#if os(iOS)
import UIKit
import UserNotifications
#if canImport(ActivityKit)
@preconcurrency import ActivityKit  // Activity is not yet annotated Sendable
#endif
#if canImport(BackgroundTasks)
import BackgroundTasks
#endif

/// Several windows and a local copy can request the same global setting.
/// Only the last owner restores the value observed by the first owner. While
/// the person's switch is off the requests wait, so turning it on during a
/// copy keeps the screen awake at once.
@MainActor
final class DisplayWakeRequests {
    static let shared = DisplayWakeRequests(
        read: { UIApplication.shared.isIdleTimerDisabled },
        write: { UIApplication.shared.isIdleTimerDisabled = $0 },
        isAllowed: { IOSBackgroundTaskService.isKeepAwakeEnabled() }
    )
    private let read: () -> Bool
    private let write: (Bool) -> Void
    private let isAllowed: () -> Bool
    private var original = false
    private var isAwake = false
    private var owners = Set<UUID>()

    init(read: @escaping () -> Bool, write: @escaping (Bool) -> Void, isAllowed: @escaping () -> Bool) {
        self.read = read
        self.write = write
        self.isAllowed = isAllowed
    }

    func set(_ awake: Bool, for owner: UUID) {
        if awake { owners.insert(owner) } else { owners.remove(owner) }
        refresh()
    }

    /// Also called when the person changes the switch.
    func refresh() {
        let keepsAwake = !owners.isEmpty && isAllowed()
        guard keepsAwake != isAwake else { return }
        isAwake = keepsAwake
        if keepsAwake {
            original = read()
            write(true)
        } else {
            write(original)
        }
    }
}

/// UIKit's short allowance for finishing work after the app leaves the screen.
@MainActor
struct BackgroundTimeSystem {
    var center = NotificationCenter.default
    var state: @MainActor () -> UIApplication.State = { UIApplication.shared.applicationState }
    var remaining: @MainActor () -> TimeInterval = { UIApplication.shared.backgroundTimeRemaining }
    var begin: @MainActor (@escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier = {
        UIApplication.shared.beginBackgroundTask(withName: "BitMatchFileTransfer", expirationHandler: $0)
    }
    var end: @MainActor (UIBackgroundTaskIdentifier) -> Void = { UIApplication.shared.endBackgroundTask($0) }
}

/// Service that manages iOS background execution, screen dimming, and Live Activities
@MainActor
final class IOSBackgroundTaskService: ObservableObject {
    static let shared = IOSBackgroundTaskService()

    /// Time left for the Live Activity: the same measured estimate the
    /// progress screen shows (set by `SharedAppCoordinator`).
    var secondsRemainingProvider: (@MainActor () -> TimeInterval?)?

    /// Whether the person wants to hear when a card needs attention (set by
    /// `SharedAppCoordinator`). Running out of background time is one case.
    var attentionNoticesEnabled: (@MainActor () -> Bool)?

    /// Whether the copy is paused (set by `SharedAppCoordinator`). A paused
    /// copy gets no warning that its time is running out.
    var isCopyPaused: (@MainActor () -> Bool)?

    /// Pauses the copy, if it can, when iOS ends its extended background time.
    /// Returns what the banner should say, or nil when no copy is open (set
    /// by `SharedAppCoordinator`).
    var pauseCopy: (@MainActor () async -> BackgroundCopyEnd?)?

    /// Tests replace this to play the system's part.
    var system = BackgroundTimeSystem()

    // MARK: - Published State
    @Published private(set) var backgroundTimeRemainingSeconds: Double?
    @Published private(set) var isInBackground: Bool = false

    // MARK: - Private State
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private let displayOwner = UUID()
    private var isCopying = false
    private var previousBrightness: CGFloat?
    private(set) var warnedLowBackgroundTime = false
    private var backgroundTimer: Timer?
    private var backgroundMonitorID: UUID?
    private var foregroundObserver: NSObjectProtocol?
    private var requestedInForeground = false

    /// Where the request for extended background time stands (iOS 26 and later).
    enum ContinuedProcessingState: Equatable {
        case notRequested
        /// Before iOS 26 there is only the short grace period.
        case unavailable
        case submitted
        case running
        case refused(String)
        /// The system or the person ended it. The copy is paused unless
        /// BitMatch was in front or the copy was past the point of pausing.
        case expired
    }
    @Published var continuedProcessingState: ContinuedProcessingState = .notRequested
    var continuedTaskIdentifier: String?
    private var continuedTaskBox: Any?
    private var continuedTaskLinger: Task<Void, Never>?
    private var lastOperationEnd: BackgroundCopyEnd = .notFinished
    private var lastContinuedFiles = -1
    private static let continuedTaskTitle = "Copy & Verify"
    private static let continuedProgressUnits: Int64 = 1000

    #if canImport(ActivityKit)
    private var liveActivityBox: Any?
    private var lastLiveActivityProgress: Double = -1
    private var lastLiveActivityFiles: Int = -1
    private var lastLiveActivityCurrentFile: String?
    private var lastLiveActivityUpdateTime: CFAbsoluteTime = 0
    #endif

    // MARK: - Configuration

    @inline(__always)
    static func isKeepAwakeEnabled() -> Bool {
        if let obj = UserDefaults.standard.object(forKey: "PreventAutoLockDuringTransfer") {
            return (obj as? Bool) ?? true
        }
        return true
    }

    @inline(__always)
    private static func isDimScreenEnabled() -> Bool {
        // Off unless chosen: a screen that goes dark when a copy starts
        // reads as something having gone wrong.
        if let obj = UserDefaults.standard.object(forKey: "DimScreenWhileAwake") {
            return (obj as? Bool) ?? false
        }
        return false
    }

    // MARK: - Public API

    /// Call when starting a long-running operation
    func beginOperation(estimatedFiles: Int) {
        isCopying = true
        DisplayWakeRequests.shared.set(true, for: displayOwner)
        updateDimming()
        beginBackgroundTask()
        beginContinuedProcessing(estimatedFiles: estimatedFiles)

        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            startLiveActivity(totalFiles: estimatedFiles)
        }
        #endif
    }

    /// Call when operation completes or is cancelled. `verified` is true only
    /// when the transfer ended with a verified result; the system's
    /// background banner must not show a finished copy otherwise.
    func endOperation(_ end: BackgroundCopyEnd = .notFinished) {
        lastOperationEnd = end
        endBackgroundTask()
        isCopying = false
        updateDimming()
        DisplayWakeRequests.shared.set(false, for: displayOwner)

        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            endLiveActivity()
        }
        #endif

        endContinuedProcessingSoon()
    }

    /// Call when the person changes a screen switch, so it works at once.
    func screenChoicesChanged() {
        DisplayWakeRequests.shared.refresh()
        updateDimming()
    }

    /// Update Live Activity with current progress
    func updateProgress(_ progress: OperationProgress) {
        // Neither the system progress counter nor a Live Activity can
        // represent an invalid fraction. Keep the last valid sample.
        guard let units = Self.continuedUnits(progress.overallProgress) else { return }
        updateContinuedProcessing(progress, units: units)
        #if canImport(ActivityKit)
        if #available(iOS 16.1, *) {
            updateLiveActivity(from: progress)
        }
        #endif
    }

    // MARK: - Background Task Management

    func beginBackgroundTask() {
        stopBackgroundTimeMonitor()
        warnedLowBackgroundTime = false
        requestBackgroundTime()
        let id = UUID()
        backgroundMonitorID = id
        // Kept until the operation ends: iOS grants a new short allowance
        // each time the person leaves, but only to a task that is still open.
        foregroundObserver = system.center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.backgroundMonitorID == id else { return }
                self.returnedToFront()
            }
        }
        backgroundTimer = Timer.scheduledTimer(withTimeInterval: 5.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.backgroundMonitorID == id else { return }
                self.checkBackgroundTime()
            }
        }
    }

    private func requestBackgroundTime() {
        guard backgroundTaskId == .invalid else { return }
        requestedInForeground = system.state() != .background
        backgroundTaskId = system.begin { [weak self] in
            // The allowance ran out. Keep watching for the person's return.
            self?.releaseBackgroundTime()
        }
    }

    private func returnedToFront() {
        clearBackgroundEstimate()
        warnedLowBackgroundTime = false
        requestBackgroundTime()
        requestedInForeground = true
    }

    func checkBackgroundTime() {
        guard let monitorID = backgroundMonitorID else { return }
        let remaining = gracePeriodRemaining()
        isInBackground = system.state() == .background
        backgroundTimeRemainingSeconds = remaining
        // Returning does not continue a copy that is paused.
        if let remaining, remaining < 60, !warnedLowBackgroundTime, !(isCopyPaused?() ?? false) {
            warnedLowBackgroundTime = true
            notifyLowBackgroundTime(monitorID: monitorID)
        }
    }

    private func releaseBackgroundTime() {
        clearBackgroundEstimate()
        guard backgroundTaskId != .invalid else { return }
        system.end(backgroundTaskId)
        backgroundTaskId = .invalid
    }

    func endBackgroundTask() {
        stopBackgroundTimeMonitor()
        releaseBackgroundTime()
    }

    /// The short background allowance is meaningful only for a task
    /// requested in front, after entering the background. A running
    /// continued-processing task has its own expiration callback.
    static func gracePeriodRemaining(
        state: UIApplication.State, hasForegroundRequest: Bool, continuedRunning: Bool,
        read: () -> TimeInterval
    ) -> TimeInterval? {
        guard state == .background, hasForegroundRequest, !continuedRunning else { return nil }
        let seconds = read()
        guard seconds > 0, Int(exactly: seconds.rounded(.up)) != nil else { return nil }
        return seconds
    }

    private func gracePeriodRemaining() -> TimeInterval? {
        Self.gracePeriodRemaining(state: system.state(),
            hasForegroundRequest: requestedInForeground && backgroundTaskId != .invalid,
            continuedRunning: continuedProcessingState == .running) {
                system.remaining()
            }
    }

    private func clearBackgroundEstimate() {
        backgroundTimeRemainingSeconds = nil
        isInBackground = false
    }

    private func stopBackgroundTimeMonitor() {
        backgroundMonitorID = nil
        backgroundTimer?.invalidate()
        backgroundTimer = nil
        if let foregroundObserver { system.center.removeObserver(foregroundObserver) }
        foregroundObserver = nil
        clearBackgroundEstimate()
    }

    /// Follows "A card or the queue needs attention". Unset counts as on, like the setting.
    var warnsAboutLowBackgroundTime: Bool { attentionNoticesEnabled?() ?? true }

    private func notifyLowBackgroundTime(monitorID: UUID) {
        guard warnsAboutLowBackgroundTime else { return }
        Task { [weak self] in
            guard let self, self.backgroundMonitorID == monitorID else { return }
            let allowed = await self.ensureNotificationPermission()
            guard allowed, self.backgroundMonitorID == monitorID, self.isInBackground,
                  let remaining = self.gracePeriodRemaining(), remaining < 60 else { return }
            let content = UNMutableNotificationContent()
            content.title = "Background time is running out"
            content.body = "Return to BitMatch to continue transfer."
            content.sound = .default
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                SharedLogger.warning("Failed to schedule background warning notification: \(error)", category: .transfer)
            }
        }
    }

    private func ensureNotificationPermission() async -> Bool {
        let center = UNUserNotificationCenter.current()
        let status = await withCheckedContinuation { continuation in
            center.getNotificationSettings { settings in
                continuation.resume(returning: settings.authorizationStatus)
            }
        }
        return NotificationPermissionPolicy.canPostWithoutRequest(status: status)
    }

    // MARK: - Continued processing (iOS 26 and later)

    /// The system matches this against the wildcard entry in
    /// `BGTaskSchedulerPermittedIdentifiers` (Config/BitMatch-iPad-Info.plist).
    static var continuedTaskIdentifierPrefix: String {
        (Bundle.main.bundleIdentifier ?? "BitMatch") + ".transfer"
    }

    /// Resuming is a new request by the person, so extended time may be
    /// asked for again after the system or the person ended it.
    func copyDidResume(totalFiles: Int) {
        guard continuedProcessingState == .expired else { return }
        beginContinuedProcessing(estimatedFiles: totalFiles)
    }

    /// Asks the system to keep the copy running after the app leaves the
    /// screen. The system shows its own progress with a stop button, and may
    /// still end the task; the short grace period above remains the fallback.
    /// A request can only be made while the app is in front, so one task is
    /// kept across the cards of a queue instead of asking again per card.
    private func beginContinuedProcessing(estimatedFiles: Int) {
        #if canImport(BackgroundTasks)
        guard #available(iOS 26.0, *) else {
            continuedProcessingState = .unavailable
            return
        }
        continuedTaskLinger?.cancel()
        continuedTaskLinger = nil
        lastContinuedFiles = -1
        if continuedTaskIdentifier != nil, continuedProcessingState == .submitted || continuedProcessingState == .running {
            if let task = continuedTaskBox as? BGContinuedProcessingTask {
                task.progress.completedUnitCount = 0
                task.updateTitle(Self.continuedTaskTitle, subtitle: Self.continuedSubtitle(done: 0, total: estimatedFiles))
            }
            return
        }
        let identifier = Self.continuedTaskIdentifierPrefix + "." + UUID().uuidString
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { task in
            MainActor.assumeIsolated {
                IOSBackgroundTaskService.shared.continuedTaskDidStart(task, identifier: identifier)
            }
        }
        guard registered else {
            continuedProcessingState = .refused("identifier not permitted")
            SharedLogger.warning("Background copy: the system refused the task identifier", category: .transfer)
            return
        }
        let request = BGContinuedProcessingTaskRequest(
            identifier: identifier,
            title: Self.continuedTaskTitle,
            subtitle: Self.continuedSubtitle(done: 0, total: estimatedFiles)
        )
        request.strategy = .queue
        do {
            try BGTaskScheduler.shared.submit(request)
            continuedTaskIdentifier = identifier
            continuedProcessingState = .submitted
        } catch {
            continuedProcessingState = .refused(error.localizedDescription)
            SharedLogger.warning("Background copy: request refused: \(error)", category: .transfer)
        }
        #else
        continuedProcessingState = .unavailable
        #endif
    }

    #if canImport(BackgroundTasks)
    private func continuedTaskDidStart(_ task: BGTask, identifier: String) {
        guard #available(iOS 26.0, *), let task = task as? BGContinuedProcessingTask,
              identifier == continuedTaskIdentifier else {
            // The copy this was requested for has already ended.
            task.setTaskCompleted(success: false)
            return
        }
        task.progress.totalUnitCount = Self.continuedProgressUnits
        task.expirationHandler = expirationHandler(for: identifier)
        continuedTaskBox = task
        continuedProcessingState = .running
    }

    /// iOS does not promise to call this on the main thread. `@Sendable`
    /// keeps Swift from stopping the app if it does not.
    func expirationHandler(for identifier: String) -> @Sendable () -> Void {
        return {
            Task { @MainActor in
                await self.continuedTaskDidExpire(identifier: identifier)
            }
        }
    }

    /// iOS does not say whether it ran out of time or the person pressed
    /// Stop, so both pause the copy. In front it goes on: the app needs no
    /// background time there, and its own Pause and Cancel are on screen.
    func continuedTaskDidExpire(identifier: String) async {
        guard identifier == continuedTaskIdentifier else { return }
        let ended = continuedTaskBox
        continuedTaskBox = nil
        continuedTaskIdentifier = nil
        continuedProcessingState = .expired
        SharedLogger.warning("Background copy: the system ended the background task", category: .transfer)
        // Pause first: iOS may suspend the app once the task is completed.
        var end: BackgroundCopyEnd?
        if system.state() != .active, let pauseCopy { end = await pauseCopy() }
        if #available(iOS 26.0, *), let task = ended as? BGContinuedProcessingTask {
            if let end {
                task.updateTitle(Self.continuedTaskTitle, subtitle: Self.continuedCompletion(end).subtitle)
            }
            task.setTaskCompleted(success: false)
        }
    }
    #endif

    static func continuedUnits(_ fraction: Double) -> Int64? {
        guard fraction.isFinite, (0...1).contains(fraction) else { return nil }
        // Leave the last unit for the terminal outcome.
        return min(Int64(fraction * Double(continuedProgressUnits)), continuedProgressUnits - 1)
    }

    private func updateContinuedProcessing(_ progress: OperationProgress, units: Int64) {
        #if canImport(BackgroundTasks)
        guard #available(iOS 26.0, *), let task = continuedTaskBox as? BGContinuedProcessingTask else { return }
        task.progress.completedUnitCount = max(task.progress.completedUnitCount, units)
        if progress.filesProcessed != lastContinuedFiles {
            lastContinuedFiles = progress.filesProcessed
            task.updateTitle(Self.continuedTaskTitle,
                             subtitle: Self.continuedSubtitle(done: progress.filesProcessed, total: progress.totalFiles))
        }
        #endif
    }

    /// What the system banner says when the task ends. Anything but a
    /// verified copy is reported as not finished.
    nonisolated static func continuedCompletion(_ end: BackgroundCopyEnd) -> (subtitle: String, success: Bool) {
        switch end {
        case .verified: ("Verified. Open BitMatch for the result.", true)
        case .selectedFilesVerified: ("Selected files verified. Keep the card.", true)
        case .copiedNotVerified: ("Copied, not verified. Open BitMatch for the result.", true)
        case .copyPaused: ("Copy paused. Open BitMatch to resume.", false)
        case .queuePaused: ("Queue paused. Open BitMatch to continue.", false)
        case .notFinished: ("Not finished. Open BitMatch to see what happened.", false)
        }
    }

    /// Holds the task briefly so the next card in a queue can take it over.
    private func endContinuedProcessingSoon() {
        #if canImport(BackgroundTasks)
        guard continuedTaskIdentifier != nil else {
            if continuedProcessingState != .unavailable { continuedProcessingState = .notRequested }
            return
        }
        continuedTaskLinger?.cancel()
        continuedTaskLinger = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            self?.endContinuedProcessing()
        }
        #endif
    }

    /// A brief inactive moment, such as Control Center, does not stop a queue.
    static func queueCanStartNextCard(in state: UIApplication.State) -> Bool {
        state != .background
    }

    /// Ends the system banner now, so it does not report the last card's
    /// result while other cards are still waiting.
    func endForPausedQueue() {
        lastOperationEnd = .queuePaused
        continuedTaskLinger?.cancel()
        endContinuedProcessing()
    }

    private func endContinuedProcessing() {
        #if canImport(BackgroundTasks)
        continuedTaskLinger = nil
        guard let identifier = continuedTaskIdentifier else { return }
        if #available(iOS 26.0, *), let task = continuedTaskBox as? BGContinuedProcessingTask {
            let completion = Self.continuedCompletion(lastOperationEnd)
            task.updateTitle(Self.continuedTaskTitle, subtitle: completion.subtitle)
            // A full bar reads as done, so only a verified copy fills it.
            if completion.success { task.progress.completedUnitCount = Self.continuedProgressUnits }
            task.setTaskCompleted(success: completion.success)
        } else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        }
        continuedTaskBox = nil
        continuedTaskIdentifier = nil
        continuedProcessingState = .notRequested
        #endif
    }

    static func continuedSubtitle(done: Int, total: Int) -> String {
        guard total > 0 else { return "Copying" }
        return "\(min(done, total)) of \(total) file\(total == 1 ? "" : "s")"
    }

    // MARK: - Screen Management

    /// Only a copy dims the screen, and only one that is kept awake.
    static func dimsScreen(isCopying: Bool, keepsAwake: Bool, dims: Bool) -> Bool {
        isCopying && keepsAwake && dims
    }

    private func updateDimming() {
        if Self.dimsScreen(isCopying: isCopying, keepsAwake: Self.isKeepAwakeEnabled(), dims: Self.isDimScreenEnabled()) {
            guard previousBrightness == nil else { return }
            previousBrightness = UIScreen.main.brightness
            UIScreen.main.brightness = max(0.05, min(0.2, UIScreen.main.brightness))
        } else if let prev = previousBrightness {
            UIScreen.main.brightness = prev
            previousBrightness = nil
        }
    }

    // MARK: - Live Activity Support

    #if canImport(ActivityKit)
    @available(iOS 16.1, *)
    struct TransferActivityAttributes: ActivityAttributes {
        public struct ContentState: Codable, Hashable {
            var progress: Double
            var currentFile: String?
            var filesProcessed: Int
            var totalFiles: Int
            var etaSeconds: Double?
        }
        var title: String
    }

    @available(iOS 16.1, *)
    private func startLiveActivity(totalFiles: Int) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        let attrs = TransferActivityAttributes(title: "Copy & Verify")
        let state = TransferActivityAttributes.ContentState(
            progress: 0,
            currentFile: nil,
            filesProcessed: 0,
            totalFiles: totalFiles,
            etaSeconds: nil
        )
        let content = ActivityContent(state: state, staleDate: nil)
        do {
            let activity = try Activity.request(attributes: attrs, content: content, pushType: nil)
            liveActivityBox = activity
            lastLiveActivityProgress = 0
            lastLiveActivityFiles = 0
            lastLiveActivityCurrentFile = nil
            lastLiveActivityUpdateTime = CFAbsoluteTimeGetCurrent()
        } catch {
            SharedLogger.debug("Live Activity request failed: \(error)", category: .transfer)
        }
    }

    @available(iOS 16.1, *)
    private func updateLiveActivity(from progress: OperationProgress) {
        guard let act = liveActivityBox as? Activity<TransferActivityAttributes> else { return }

        // Throttle to ~1 Hz or meaningful change
        let now = CFAbsoluteTimeGetCurrent()
        let elapsed = now - lastLiveActivityUpdateTime
        let progressDelta = abs(progress.overallProgress - lastLiveActivityProgress)
        let filesChanged = progress.filesProcessed != lastLiveActivityFiles
        let fileNameChanged = progress.currentFile != lastLiveActivityCurrentFile

        guard elapsed >= 1.0 || progressDelta >= 0.01 || filesChanged || fileNameChanged else { return }

        let state = TransferActivityAttributes.ContentState(
            progress: progress.overallProgress,
            currentFile: progress.currentFile,
            filesProcessed: progress.filesProcessed,
            totalFiles: progress.totalFiles,
            etaSeconds: secondsRemainingProvider?()
        )
        lastLiveActivityUpdateTime = now
        lastLiveActivityProgress = progress.overallProgress
        lastLiveActivityFiles = progress.filesProcessed
        lastLiveActivityCurrentFile = progress.currentFile
        let content = ActivityContent(state: state, staleDate: nil)
        Task { await act.update(content) }
    }

    @available(iOS 16.1, *)
    private func endLiveActivity() {
        guard let act = liveActivityBox as? Activity<TransferActivityAttributes> else { return }
        Task { await act.end(nil, dismissalPolicy: .immediate) }
        liveActivityBox = nil
        lastLiveActivityProgress = -1
        lastLiveActivityFiles = -1
        lastLiveActivityCurrentFile = nil
        lastLiveActivityUpdateTime = 0
    }
    #endif
}

#else
// macOS stub - no-op implementation
@MainActor
final class IOSBackgroundTaskService: ObservableObject {
    static let shared = IOSBackgroundTaskService()

    @Published private(set) var backgroundTimeRemainingSeconds: Double?
    @Published private(set) var isInBackground: Bool = false

    var secondsRemainingProvider: (@MainActor () -> TimeInterval?)?

    /// Whether the person wants to hear when a card needs attention (set by
    /// `SharedAppCoordinator`). Running out of background time is one case.
    var attentionNoticesEnabled: (@MainActor () -> Bool)?
    var isCopyPaused: (@MainActor () -> Bool)?
    var pauseCopy: (@MainActor () async -> BackgroundCopyEnd?)?

    func copyDidResume(totalFiles: Int) {}
    func beginOperation(estimatedFiles: Int) {}
    func endOperation(_ end: BackgroundCopyEnd = .notFinished) {}
    func updateProgress(_ progress: OperationProgress) {}
}
#endif
