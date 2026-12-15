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

    @MainActor
    init(record: LocalTransferRecord, changed: @escaping @MainActor @Sendable (Bool) -> Void) {
        #if os(macOS)
        let components = record.outputReservation?.components ?? []
        let backups = (record.runDestinationURLs ?? record.destinations.map(\.url)).map { parent in
            components.reduce(parent) { $0.appendingPathComponent($1, isDirectory: true) }
        }
        let paths = ([record.runSourceURL ?? record.source.url] + backups).map(\.path)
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
            if FSEventStreamStart(events) {
                stream = events
                return
            }
            FSEventStreamInvalidate(events)
            FSEventStreamRelease(events)
        }
        #endif
        // iOS has no FSEvents. Also cover volumes where a stream cannot start.
        fallback = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                changed(false)
            }
        }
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
