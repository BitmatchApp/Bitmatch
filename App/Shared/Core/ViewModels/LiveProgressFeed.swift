// LiveProgressFeed.swift - the engine's latest progress, observed on its own
import Foundation
import Combine
import BitMatchEngine

/// Observations for this attempt only. A slow write can be caused by a
/// cable, concurrent reads or a busy host. It never changes the verdict.
struct TransferActivityTracker {
    static let quietInterval: TimeInterval = 30
    private(set) var lastMovement: TimeInterval?
    private var writes: [Int: WriteHistory] = [:]
    private(set) var slowerWrites: Set<Int> = []

    private struct WriteHistory {
        var sample: TimeInterval?
        var baseline: Double = 0
        var baselineStart: TimeInterval?
        var slowSince: TimeInterval?

        mutating func observe(_ io: DestinationIOProgress, floor: TimeInterval) -> Bool {
            guard let time = io.lastWriteUptime, time.isFinite, time >= floor,
                  let start = io.writeRateWindowStartUptime, start >= floor, start <= time,
                  let rate = io.writeBytesPerSecond, rate.isFinite, rate > 0 else {
                self = Self()
                return false
            }
            // Other destinations also publish this sample. Never weight
            // the same observation again when a faster drive reports.
            if time == sample { return slowSince.map { time - $0 >= 10 } ?? false }
            if let sample, time - sample > 3 || time < sample { self = Self() }
            sample = time
            if baselineStart == nil { baselineStart = time }
            if time - (baselineStart ?? time) >= 10, rate < baseline / 3 {
                if slowSince == nil { slowSince = time }
                return time - (slowSince ?? time) >= 10
            }
            slowSince = nil
            baseline = baseline == 0 ? rate : 0.8 * baseline + 0.2 * rate
            return false
        }
    }

    mutating func observe(_ progress: OperationProgress?, after old: OperationProgress?, now: TimeInterval) {
        guard let progress, progress.isASCMHL != true,
              progress.currentStage == .copying || progress.currentStage == .verifying else {
            self = Self()
            return
        }
        // Speed, elapsed time and a changing filename alone are not forward motion.
        if lastMovement == nil || progress.currentStage != old?.currentStage ||
            progress.filesProcessed > (old?.filesProcessed ?? 0) ||
            (progress.bytesProcessed ?? 0) > (old?.bytesProcessed ?? 0) ||
            (progress.workBytesProcessed ?? 0) > (old?.workBytesProcessed ?? 0) ||
            progress.overallProgress > (old?.overallProgress ?? 0) {
            lastMovement = now
        }
    }

    mutating func observe(_ update: TransferIOProgress, floor: TimeInterval, now: TimeInterval) {
        guard lastMovement != nil else { return }
        slowerWrites.removeAll(keepingCapacity: true)
        for (index, io) in update.destinations.enumerated() {
            for time in [io.lastWriteUptime, io.lastReadbackUptime].compactMap({ $0 })
                where time >= floor && time <= now && time > (lastMovement ?? 0) {
                lastMovement = time
            }
            if writes[index, default: WriteHistory()].observe(io, floor: floor) {
                slowerWrites.insert(index)
            }
        }
    }

    func delay(at now: TimeInterval, interval: TimeInterval = Self.quietInterval) -> TimeInterval? {
        lastMovement.map { max(0, interval - max(0, now - $0)) }
    }
}

/// Holds the engine's latest `OperationProgress`, which arrives about every
/// half second during a run. It lives outside `SharedAppCoordinator`'s
/// `objectWillChange` on purpose: the Mac, iPad and iPhone shells observe the
/// coordinator, and a progress tick must not redraw them. Only the views that
/// draw live progress (the shared progress screen and Compare's inline
/// progress) observe this object.
@MainActor
final class LiveProgressFeed: ObservableObject {
    @Published var progress: OperationProgress? {
        didSet {
            guard !suspended else { return }
            activity.observe(progress, after: oldValue, now: ProcessInfo.processInfo.systemUptime)
            scheduleQuietCheck()
        }
    }
    @Published var ioProgress: TransferIOProgress? {
        didSet {
            guard !suspended, let ioProgress else { return }
            activity.observe(ioProgress, floor: rateFloorUptime, now: ProcessInfo.processInfo.systemUptime)
            scheduleQuietCheck()
        }
    }
    /// A pause/resume or new run cannot reuse a pre-pause speed sample.
    @Published private(set) var rateFloorUptime: TimeInterval = 0
    private(set) var activity = TransferActivityTracker()
    @Published private(set) var waitingForProgress = false
    private var suspended = false
    private let quietInterval: TimeInterval
    private var quietCheck: Task<Void, Never>?

    enum ActivityEvent { case begin, suspend, resume, reset }

    func updateActivity(_ event: ActivityEvent) {
        let now = ProcessInfo.processInfo.systemUptime
        suspended = event == .suspend
        rateFloorUptime = event == .reset ? 0 : now
        activity = TransferActivityTracker()
        // A blocked read may be the very first thing after Resume. Start
        // a fresh deadline even if the engine never sends another callback.
        if event == .resume { activity.observe(progress, after: nil, now: now) }
        scheduleQuietCheck()
    }

    /// One sleeper per feed, even for busy disks. Move the deadline on
    /// progress without creating a task or redrawing the shell on each tick.
    private func scheduleQuietCheck() {
        guard let delay = activity.delay(at: ProcessInfo.processInfo.systemUptime, interval: quietInterval) else {
            quietCheck?.cancel()
            quietCheck = nil
            if waitingForProgress { waitingForProgress = false }
            return
        }
        if delay <= 0 {
            if !waitingForProgress { waitingForProgress = true }
            return
        }
        if waitingForProgress { waitingForProgress = false }
        guard quietCheck == nil else { return }
        quietCheck = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.quietCheck = nil
            self.scheduleQuietCheck()
        }
    }

    init(progress: OperationProgress? = nil, quietInterval: TimeInterval = TransferActivityTracker.quietInterval) {
        self.quietInterval = quietInterval
        self.progress = progress
        activity.observe(progress, after: nil, now: ProcessInfo.processInfo.systemUptime)
        scheduleQuietCheck()
    }
}
