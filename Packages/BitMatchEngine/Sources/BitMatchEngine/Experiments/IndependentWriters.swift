#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Foundation

/// A rolling, shared window. Each lane owns a cursor into the same immutable
/// blocks and can have just one write outstanding. Only the parent moves
/// cursors, admits reads, hashes data and retires failed lanes.
enum IndependentWriters {
    static let depth = 4
    private enum Event: Sendable {
        case read(Result<Data, Error>)
        case written(Int, Error?)
    }

    static func run(
        lanes: Int, size: Int64,
        read: @escaping @Sendable (Int) async throws -> Data,
        accept: (Data) throws -> Void,
        write: @escaping @Sendable (Int, Data, Int) async throws -> Void,
        failed: (Int, Error) async -> Void
    ) async throws {
        guard lanes > 0, size >= 0 else { throw FileOperationError.unsafeOperation("Invalid queue layout.") }
        let failure = await withTaskGroup(of: Event.self, returning: (any Error)?.self) { group in
            var cursor = Dictionary(uniqueKeysWithValues: (0..<lanes).map { ($0, 0) })
            var busy = Set<Int>()
            var blocks = [Int: Data]()
            var first = 0, next = 0, requested = 0
            var remaining = size
            var stop: (any Error)?
            while true {
                if Task.isCancelled && stop == nil { stop = CancellationError() }
                if stop != nil || cursor.isEmpty {
                    group.cancelAll()
                } else {
                    let floor = cursor.values.min() ?? next
                    while first < floor {
                        blocks.removeValue(forKey: first)
                        first += 1
                    }
                    for (lane, index) in cursor where !busy.contains(lane) {
                        guard let bytes = blocks[index] else { continue }
                        busy.insert(lane)
                        group.addTask {
                            do {
                                try Task.checkCancellation()
                                try await write(lane, bytes, index)
                                return .written(lane, nil)
                            } catch { return .written(lane, error) }
                        }
                    }
                    // The outstanding read reserves the last free slot.
                    if requested == 0, remaining > 0, blocks.count < depth {
                        let count = Int(min(remaining, Int64(AdaptiveWriteWindow.chunkLimit)))
                        requested = count
                        group.addTask {
                            do {
                                try Task.checkCancellation()
                                return .read(.success(try await read(count)))
                            } catch { return .read(.failure(error)) }
                        }
                    }
                }
                // Drain even on cancellation. A real sibling write error must
                // survive cancellation and no child can outlive its descriptor.
                guard let event = await group.next() else { break }
                switch event {
                case .read(let result):
                    guard stop == nil, !cursor.isEmpty else {
                        // Nothing will be written, but the block may be the
                        // only sign that the card misread. It is the next one
                        // in order, so let the caller hash and judge it.
                        if stop == nil || stop is CancellationError {
                            do { try accept(try result.get()) }
                            catch { if stop == nil, !(error is CancellationError) { stop = error } }
                        }
                        continue
                    }
                    do {
                        let data = try result.get()
                        guard !data.isEmpty, data.count <= requested else {
                            throw FileOperationError.unsafeOperation("Invalid queued read length.")
                        }
                        try accept(data)
                        blocks[next] = data
                        next += 1
                        remaining -= Int64(data.count)
                        requested = 0
                    } catch { stop = error }
                case .written(let lane, let error):
                    busy.remove(lane)
                    if let error {
                        if error is CancellationError {
                            if stop == nil { stop = error }
                        } else {
                            cursor.removeValue(forKey: lane)
                            await failed(lane, error)
                        }
                    } else {
                        cursor[lane]? += 1
                    }
                }
            }
            if stop == nil, !cursor.isEmpty, remaining != 0 || cursor.values.contains(where: { $0 != next }) {
                return FileOperationError.unsafeOperation("Incomplete transfer queue.")
            }
            return stop
        }
        if let failure { throw failure }
        try Task.checkCancellation()
    }
}
#endif
