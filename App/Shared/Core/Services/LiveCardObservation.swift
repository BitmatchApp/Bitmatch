import Foundation
import BitMatchEngine
#if os(macOS)
import CoreServices
#endif

/// Watch only this card and its actual backup folders. An event asks for a
/// check, never grants permission. No descriptor is held against a volume.
/// The callback and all journal mutations run on the main actor.
final class LiveCardObservation {
    #if os(macOS)
    private final class Handler {
        let changed: @MainActor @Sendable (Bool) -> Void
        init(_ changed: @escaping @MainActor @Sendable (Bool) -> Void) { self.changed = changed }
    }
    private var stream: FSEventStreamRef?
    #endif
    private var fallback: Task<Void, Never>?

    /// Asks for a quiet check now and then, less often as nothing happens.
    @MainActor
    private final class Poll {
        private let changed: @MainActor @Sendable (Bool) -> Void
        private var last = ContinuousClock.now

        init(_ changed: @escaping @MainActor @Sendable (Bool) -> Void) { self.changed = changed }

        func look() {
            last = .now
            changed(false)
        }

        func lookAgain(after pause: Duration) {
            if last.duration(to: .now) >= pause { look() }
        }

        func run(first: Duration, longest: Duration) async {
            var delay = first
            while !Task.isCancelled {
                do { try await Task.sleep(for: delay) } catch { return }
                look()
                delay = min(delay * 2, longest)
            }
        }
    }
    private var sharePoll: Poll?
    @MainActor var watchesShare: Bool { sharePoll != nil }

    /// A look wakes a sleeping server, so they start five minutes apart and
    /// end an hour apart. Returning to BitMatch looks again.
    static let sharePause: Duration = .seconds(300)
    static let longestSharePause: Duration = .seconds(3600)

    @MainActor
    init(record: LocalTransferRecord, sharePause: Duration = LiveCardObservation.sharePause,
         isOnShare: (URL) -> Bool = { VolumePresence.isOnShare($0) },
         usesEvents: Bool = true, eventlessPause: Duration = .seconds(30),
         changed: @escaping @MainActor @Sendable (Bool) -> Void) {
        let poll = Poll(changed)
        #if os(macOS)
        let components = record.outputReservation?.components ?? []
        let backups = (record.runDestinationURLs ?? record.destinations.map(\.url)).map { parent in
            components.reduce(parent) { $0.appendingPathComponent($1, isDirectory: true) }
        }
        let watched = [record.runSourceURL ?? record.source.url] + backups
        // File events tell only what this Mac did. Another computer can
        // change a file on a share without one.
        if watched.contains(where: isOnShare) {
            sharePoll = poll
            fallback = Task { await poll.run(first: sharePause, longest: Self.longestSharePause) }
        }
        let paths = watched.map(\.path)
        let handler = Handler(changed)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(handler).toOpaque(),
            retain: { pointer in
                guard let pointer else { return nil }
                return UnsafeRawPointer(Unmanaged<Handler>.fromOpaque(pointer).retain().toOpaque())
            }, release: { pointer in
                if let pointer { Unmanaged<Handler>.fromOpaque(pointer).release() }
            }, copyDescription: nil)
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagNoDefer)
        let events = withExtendedLifetime(handler) {
            FSEventStreamCreate(nil, { _, info, _, _, _, _ in
                guard let info else { return }
                let notify = Unmanaged<Handler>.fromOpaque(info).takeUnretainedValue().changed
                Task { @MainActor in notify(true) }
            }, &context, paths as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.3, flags)
        }
        if let events {
            FSEventStreamSetDispatchQueue(events, .main)
            if usesEvents, FSEventStreamStart(events) {
                stream = events
                return
            }
            FSEventStreamInvalidate(events)
            FSEventStreamRelease(events)
        }
        #endif
        // iOS has no FSEvents. Also cover volumes where a stream cannot start.
        // Then the card and the local backups need the short pause too.
        fallback?.cancel()
        fallback = Task { await poll.run(first: eventlessPause, longest: eventlessPause) }
    }

    /// Someone is looking at BitMatch again. Switching between apps must not
    /// read the share every time.
    @MainActor
    func appBecameActive(after pause: Duration = .seconds(60)) {
        sharePoll?.lookAgain(after: pause)
    }

    deinit {
        fallback?.cancel()
        #if os(macOS)
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
        #endif
    }
}
