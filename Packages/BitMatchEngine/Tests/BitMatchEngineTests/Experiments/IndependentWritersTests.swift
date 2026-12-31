#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

extension SchedulerTests {
    @Test(arguments: [false, true])
    func fastLaneAdvancesToBoundWhileOneWriterIsStalled(cascade: Bool) async throws {
        let block = AdaptiveWriteWindow.chunkLimit
        let lab = try Lab(length: 6 * block + 23)
        defer { lab.close() }
        let observed = Mutex((reads: 0, fast: [Int](), atStall: 0, fastAtStall: 0))
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useIndependentWriters = true
        hooks.useVerifiedRelay = cascade
        hooks.sourceDidRead = { url, data in
            if url.path.contains("/P/CARD/") == cascade { observed.withLock { $0.reads += 1 } }
            return data
        }
        hooks.beforeWrite = { lane, _, index in
            if lane == 1 { observed.withLock { $0.fast.append(index) } }
            guard lane == 2, index == 0 else { return }
            for _ in 0..<500 {
                if observed.withLock({ $0.fast.count >= IndependentWriters.depth }) { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            observed.withLock { v in
                v.atStall = v.reads
                v.fastAtStall = v.fast.count
            }
        }
        let op = try await lab.execute(hooks)
        let seen = observed.withLock { $0 }
        #expect(seen.atStall == IndependentWriters.depth)
        #expect(seen.fastAtStall == IndependentWriters.depth)
        #expect(seen.fast == Array(0..<7))
        #expect(seen.reads == 7)
        #expect(op.results.count == 3 && op.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
    }

    @Test
    func relayKeepsCompanionsOnCardAndVerifiesEveryCopy() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let companion = lab.source.appendingPathComponent("._1.mov")
        let payload = Data("opaque sidecar".utf8)
        try payload.write(to: companion, options: .withoutOverwriting)
        let reads = Mutex([URL]())
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        hooks.useIndependentWriters = true
        hooks.sourceDidRead = { url, data in
            if url.lastPathComponent == companion.lastPathComponent {
                reads.withLock { $0.append(url.standardizedFileURL) }
            }
            return data
        }
        let op = try await lab.execute(hooks)
        #expect(reads.withLock { $0 } == [companion.standardizedFileURL])
        #expect(op.results.count == 6 && op.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        for destination in lab.output {
            #expect(try Data(contentsOf: destination.appendingPathComponent("CARD/._1.mov")) == payload)
        }
    }

    @Test(arguments: [2, 4, 8])
    func verifiedPrimaryFeedsEveryOtherBackup(count: Int) async throws {
        let lab = try Lab(length: 4_194_327, extra: max(0, count - 3))
        defer { lab.close() }
        let reads = Mutex([String: Int]())
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        hooks.useIndependentWriters = true
        hooks.sourceDidRead = { url, data in
            reads.withLock { $0[url.standardizedFileURL.path, default: 0] += data.count }
            return data
        }
        let op = try await lab.execute(hooks, count: count)
        #expect(op.results.count == count)
        #expect(op.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        let payload = reads.withLock { $0 }
        #expect(payload.count == 2 && payload.values.allSatisfy { $0 == lab.data.count })
        for target in lab.output.prefix(count) {
            #expect(try Data(contentsOf: target.appendingPathComponent("CARD/1.mov")) == lab.data)
        }
    }

    @Test(arguments: [false, true])
    func fullWriterIsRetiredAndSiblingsFinish(cascade: Bool) async throws {
        let lab = try Lab(length: 9_000_009)
        defer { lab.close() }
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = cascade
        hooks.useIndependentWriters = true
        hooks.beforeWrite = { lane, _, index in
            if lane == 1 && index == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC)) }
        }
        let op = try await lab.execute(hooks)
        #expect(op.results.count == 3)
        #expect(op.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == 2)
        #expect(!FileManager.default.fileExists(atPath: lab.output[1].appendingPathComponent("CARD/1.mov").path))
    }

    @Test(arguments: [false, true])
    func everyQueuedWriterFailsWithoutPublication(cascade: Bool) async throws {
        let lab = try Lab(length: 5_000_000)
        defer { lab.close() }
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useIndependentWriters = true
        hooks.useVerifiedRelay = cascade
        hooks.beforeWrite = { lane, _, _ in
            if !cascade || lane != 0 { throw POSIXError(.ENOTCONN) }
        }
        let op = try await lab.execute(hooks)
        #expect(op.results.count == 3 && op.results.filter(\.success).count == (cascade ? 1 : 0))
        for target in lab.output.dropFirst(cascade ? 1 : 0) {
            #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("CARD/1.mov").path))
        }
    }

    @Test(arguments: [OffloadBuffering.adaptive, .readAhead])
    func independentQueuesRejectCompetingPolicies(policy: OffloadBuffering) async throws {
        let lab = try Lab()
        defer { lab.close() }
        let calls = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useIndependentWriters = true
        hooks.buffering = policy
        hooks.beforeWrite = { _, _, _ in calls.withLock { $0 += 1 } }
        do {
            let op = try await lab.execute(hooks)
            #expect(!op.results.isEmpty && !op.results.contains(where: \.success))
        } catch FileOperationError.unsafeOperation { }
        #expect(calls.withLock { $0 } == 0)
    }

    @Test
    func cancellationDrainsInflightWriterAndRetainsDriveFailure() async throws {
        let state = Mutex((started: false, exited: false, failed: [Int]()))
        let task = Task {
            try await IndependentWriters.run(lanes: 2, size: 800, read: { _ in Data([1]) }, accept: { _ in },
                write: { lane, _, _ in
                    guard lane == 1 else { return }
                    state.withLock { $0.started = true }
                    defer { state.withLock { $0.exited = true } }
                    try? await Task.sleep(for: .seconds(5))
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                },
                failed: { lane, _ in state.withLock { $0.failed.append(lane) } })
        }
        for _ in 0..<500 {
            if state.withLock({ $0.started }) { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let end = state.withLock { $0 }
        #expect(end.exited && end.failed == [1])
    }
}
#endif
