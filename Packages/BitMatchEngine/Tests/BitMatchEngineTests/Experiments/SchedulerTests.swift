#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Testing
import Foundation
import Synchronization
@testable import BitMatchEngine

// These tests each start their own engine. Keep full transfers sequential
// across cases so a saturated global preflight worker cannot satisfy a negative case.
// Inside each test the real concurrent workers, pause and cancellation still run.
@Suite(.serialized)
struct SchedulerTests {
    struct Lab {
        let root: URL
        let source: URL
        let output: [URL]
        let data: Data
        init(length: Int = 1024, extra: Int = 0) throws {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appendingPathComponent("bmlab-" + UUID().uuidString)
            root = dir
            source = dir.appendingPathComponent("CARD")
            output = (["P", "M", "S"] + (0..<extra).map { "Extra-\($0)" }).map { dir.appendingPathComponent($0) }
            data = Data(repeating: 51, count: length)
            for folder in [source] + output {
                try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            }
            try data.write(to: source.appendingPathComponent("1.mov"), options: .withoutOverwriting)
        }
        func execute(
            _ hooks: DestinationWriter.FanOutHooks,
            pipeline: Bool = true, mode: VerificationMode = .standard,
            count: Int = 3
        ) async throws -> FileOperation {
            let engine = TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                pipelinedVerification: pipeline, concurrency: { .init(copyWorkers: 1, verifyWorkers: 1) },
                fanOutHooks: hooks)
            return try await engine.performFileOperation(
                sourceURL: source, destinationURLs: Array(output.prefix(count)),
                verificationMode: mode, settings: .init(), progressCallback: { _ in }, onFileResult: nil)
        }
        func close() { try? FileManager.default.removeItem(at: root) }
    }
    @Test(arguments: ["quick", "thorough", "paranoid", "sequential", "one", "directPrimary", "buffers"])
    func unsupported(_ name: String) async throws {
        let lab = try Lab()
        defer { lab.close() }
        let writes = Mutex(0)
        var h = DestinationWriter.FanOutHooks(
            beforeWrite: { _, _, _ in writes.withLock { $0 += 1 } },
            forceDirectFinalPublication: { i in i == 0 && name == "directPrimary" })
        h.useVerifiedRelay = true
        let choices: [String: VerificationMode] = ["quick": .quick, "thorough": .thorough, "paranoid": .paranoid]
        if name == "buffers" {
            h.readAheadLab = true
            h.experimentalWindow = { _ in }
        }
        do {
            let op = try await lab.execute(
                h, pipeline: name != "sequential", mode: choices[name] ?? .standard, count: name == "one" ? 1 : 3)
            #expect(!op.results.isEmpty && !op.results.contains(where: { $0.success }))
        } catch is CancellationError { Issue.record("Unexpected cancellation") } catch BoundedBlockingExecutor
            .ExecutorError.busy
        { Issue.record("Preflight busy is not a layout rejection") } catch
        { /* an incompatible request can fail before creating a ledger */  }
        #expect(writes.withLock { $0 } == 0)
        #expect(try Data(contentsOf: lab.source.appendingPathComponent("1.mov")) == lab.data)
    }

    @Test(arguments: [false, true])
    func collisionAtLink(_ primary: Bool) async throws {
        let lab = try Lab()
        defer { lab.close() }
        let index = primary ? 0 : 1
        let collision = lab.output[index].appendingPathComponent("CARD/1.mov")
        let other = Data(repeating: 91, count: 1024)
        var h = DestinationWriter.FanOutHooks(beforePublish: { i, _ in
            if i == index { try other.write(to: collision, options: .withoutOverwriting) }
        })
        h.useVerifiedRelay = true
        let op = try await lab.execute(h)
        #expect(try Data(contentsOf: collision) == other)
        #expect(op.results.count == 3)
        #expect(op.results.filter(\.success).count == (primary ? 0 : 2))
        #expect(try Data(contentsOf: lab.source.appendingPathComponent("1.mov")) == lab.data)
    }

    @Test(arguments: [false, true])
    func cancellationInPrefetch(_ viaRelay: Bool) async throws {
        let lab = try Lab(length: 9 * 1024 * 1024 + 5)
        defer { lab.close() }
        let begun = Mutex(false)
        let exited = Mutex(false)
        let count = Mutex(0)
        let target = lab.output[0].lastPathComponent
        var h = DestinationWriter.FanOutHooks(
            sourceDidRead: { url, bytes in
                let donor = url.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent == target
                if donor == viaRelay
                    && count.withLock({ n in
                        n += 1
                        return n == 2
                    })
                {
                    begun.withLock { $0 = true }
                    defer { exited.withLock { $0 = true } }
                    try await Task.sleep(for: .seconds(5))
                }
                return bytes
            },
            beforeWrite: { i, _, chunk in
                if i == 2 && chunk == 0 {
                    for _ in 0..<1000 {
                        if begun.withLock({ $0 }) { throw CancellationError() }
                        try await Task.sleep(for: .milliseconds(2))
                    }
                    Issue.record("The next read never overlapped the write")
                }
            })
        h.useVerifiedRelay = viaRelay
        h.readAheadLab = true
        do {
            _ = try await lab.execute(h)
            Issue.record("Expected cancellation")
        } catch is CancellationError {}
        #expect(begun.withLock { $0 } && exited.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: lab.output[2].appendingPathComponent("CARD/1.mov").path))
    }

    @Test func identicalBasenamesAndShortReadbackDoNotCrossPaths() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let extra = lab.source.appendingPathComponent("nested")
        try FileManager.default.createDirectory(at: extra, withIntermediateDirectories: false)
        try Data(repeating: 52, count: 1024).write(to: extra.appendingPathComponent("1.mov"))
        var h = DestinationWriter.FanOutHooks(beforeDestinationRead: { i, path in
            if i == 0 && path == "nested/1.mov" { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        })
        h.useVerifiedRelay = true
        h.readAheadLab = true
        let op = try await lab.execute(h)
        #expect(op.results.count == 6)
        #expect(op.results.filter(\.success).count == 3)
        for dir in lab.output.dropFirst() {
            #expect(try Data(contentsOf: dir.appendingPathComponent("CARD/1.mov")) == lab.data)
            #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("CARD/nested/1.mov").path))
        }
    }

    struct Slots: Sendable {
        var live = 0, donor = 0, peak = 0, exited = 0, blocked = 0, opened = 0, after = false
        var finished = false
    }

    // Actively cancel with a full pool and pending work. No timeout path can
    // be mistaken for cancellation success, even on an overloaded test host.
    @Test func cancelWithEveryCopyPermitOccupied() async throws {
        let lab = try Lab(length: 16384)
        defer { lab.close() }
        for i in 2...20 {
            try lab.data.write(to: lab.source.appendingPathComponent("\(i).mov"), options: .withoutOverwriting)
        }
        let slots = Mutex(Slots())
        var hooks = DestinationWriter.FanOutHooks(beforeWrite: { i, _, _ in
            if i == 2 {
                slots.withLock { $0.blocked += 1 }
                defer { slots.withLock { $0.exited += 1 } }
                try await Task.sleep(for: .seconds(12))
            }
        })
        hooks.useVerifiedRelay = true
        hooks.readAheadLab = true
        hooks.slotLab = { stage, delta in
            slots.withLock { s in
                if s.finished { s.after = true }
                s.live += delta
                if stage == "donor" { s.donor += delta }
                if delta > 0 { s.opened += 1 }
                s.peak = max(s.peak, s.live)
            }
        }
        let engine = TransferPipeline(
            fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
            concurrency: { .init(copyWorkers: 4, verifyWorkers: 2) }, fanOutHooks: hooks)
        let task = Task {
            try await engine.performFileOperation(
                sourceURL: lab.source, destinationURLs: lab.output,
                verificationMode: .standard, settings: .init(), progressCallback: { _ in }, onFileResult: nil)
        }
        for _ in 0..<1000 {
            if slots.withLock({ $0.blocked == 4 }) { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(slots.withLock { $0.blocked } == 4)
        await engine.pauseOperation()
        let t = ContinuousClock.now
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled batch returned an operation")
        } catch is CancellationError {}
        let duration = t.duration(to: .now)
        slots.withLock { $0.finished = true }
        await engine.resumeOperation()
        try await Task.sleep(for: .milliseconds(35))
        let v = slots.withLock { $0 }
        #expect(duration < .seconds(5))
        #expect(v.peak == 4)
        #expect(v.blocked == 4 && v.exited == 4)
        #expect(v.live == 0 && v.donor == 0 && !v.after)
        #expect(v.opened < 40)
    }

    @Test func missingPrimaryProofStopsEveryLaneForOnlyThatFile() async throws {
        let lab = try Lab()
        defer { lab.close() }
        try lab.data.write(to: lab.source.appendingPathComponent("2.mov"), options: .withoutOverwriting)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        hooks.omitRelayEvidence = { $0 == "1.mov" }
        let op = try await lab.execute(hooks)
        let denied = op.results.filter { $0.sourceURL.lastPathComponent == "1.mov" }
        let verified = op.results.filter { $0.sourceURL.lastPathComponent == "2.mov" }
        #expect(denied.count == 3)
        #expect(denied.allSatisfy { !$0.success && $0.verificationResult == nil })
        #expect(verified.count == 3)
        #expect(verified.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        for destination in lab.output.dropFirst() {
            #expect(!FileManager.default.fileExists(atPath: destination.appendingPathComponent("CARD/1.mov").path))
        }
    }

    @Test(arguments: [false, true])
    func corruptOrReplacedDonorNeverPublishesDownstream(replace: Bool) async throws {
        let lab = try Lab(length: 5 * 1024 * 1024 + 37)
        defer { lab.close() }
        let path = "CARD/1.mov"
        let primary = lab.output[0].appendingPathComponent(path)
        let attempted = Mutex(false)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { url, bytes in
            guard url.standardizedFileURL == primary.standardizedFileURL else { return bytes }
            let first = attempted.withLock { seen in
                defer { seen = true }
                return !seen
            }
            guard first else { return bytes }
            if replace {
                // Same bytes and length, new inode while the original is pinned.
                try lab.data.write(to: primary, options: .atomic)
                return bytes
            }
            var corrupt = bytes
            corrupt[corrupt.startIndex] ^= 1
            return corrupt
        })
        hooks.useVerifiedRelay = true
        hooks.readAheadLab = true
        let result = try await lab.execute(hooks)
        #expect(attempted.withLock { $0 })
        #expect(result.results.count == 3)
        for target in lab.output.dropFirst() {
            let url = target.appendingPathComponent(path)
            let row = try #require(
                result.results.first { $0.destinationURL.standardizedFileURL == url.standardizedFileURL })
            #expect(!row.success)
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        #expect(try Data(contentsOf: lab.source.appendingPathComponent("1.mov")) == lab.data)
    }

    // A direct writer must claim the final filename before writing any bytes.
    // Even when the bad byte is the very last one, a known-bad donor must
    // never leave an apparently full-length clip under that name.
    @Test(arguments: [37, 4_194_304, 5_242_917], 0..<4)
    func invalidDonorCannotFillDirectFinalFiles(length: Int, variant: Int) async throws {
        let replace = variant.isMultiple(of: 2)
        let independent = variant >= 2
        let lab = try Lab(length: length)
        defer { lab.close() }
        let path = "CARD/1.mov"
        let donor = lab.output[0].appendingPathComponent(path)
        let bytesRead = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        hooks.readAheadLab = !independent
        hooks.useIndependentWriters = independent
        hooks.forceDirectFinalPublication = { $0 != 0 }
        hooks.sourceDidRead = { url, block in
            guard url.standardizedFileURL == donor.standardizedFileURL else { return block }
            let last = bytesRead.withLock { count in
                count += block.count
                return count == length
            }
            guard last else { return block }
            if replace {
                // Identical bytes at the same path are not the pinned primary.
                try lab.data.write(to: donor, options: .atomic)
                return block
            }
            var corrupt = block
            corrupt[corrupt.endIndex - 1] ^= 1
            return corrupt
        }

        let operation = try await lab.execute(hooks)
        #expect(bytesRead.withLock { $0 } == length)
        #expect(operation.results.count == 3)
        #expect(try Data(contentsOf: donor) == lab.data)
        for destination in lab.output.dropFirst() {
            let url = destination.appendingPathComponent(path)
            let row = try #require(operation.results.first { $0.destinationURL.standardizedFileURL == url.standardizedFileURL })
            #expect(!row.success)
            #expect(row.verificationResult?.isValid != true)
            let bytes = try Data(contentsOf: url)
            let expectedPrefix = length > 4_194_304 ? 4_194_304 : 0
            if independent {
                #expect(bytes.count <= expectedPrefix)
            } else {
                #expect(bytes.count == expectedPrefix)
            }
            let prefixMatches = bytes == lab.data.prefix(bytes.count)
            #expect(prefixMatches)
            let markers = try FileManager.default.contentsOfDirectory(
                at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil
            ).filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
            #expect(markers.count == 1)
            let marker = try #require(markers.first)
            #expect(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent) == .incomplete)
        }
    }

    @Test func lateCollisionOnLastLaneCannotRewriteSiblingResult() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let first = Mutex<Int?>(nil)
        let observed = Mutex<[String: [Bool]]>([:])
        let unrelated = Data(repeating: 33, count: 1024)
        var hooks = DestinationWriter.FanOutHooks(
            beforePublish: { i, url in
                if i != 0, let prior = first.withLock({ $0 }), prior != i {
                    try unrelated.write(to: url.appendingPathComponent("1.mov"), options: .withoutOverwriting)
                }
            },
            afterPublish: { i, _ in
                if i != 0 { first.withLock { if $0 == nil { $0 = i } } }
            })
        hooks.useVerifiedRelay = true
        let engine = TransferPipeline(
            fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
            concurrency: { .init(copyWorkers: 4, verifyWorkers: 2) }, fanOutHooks: hooks)
        let op = try await engine.performFileOperation(
            sourceURL: lab.source, destinationURLs: lab.output,
            verificationMode: .standard, settings: .init(), progressCallback: { _ in },
            onFileResult: { r in
                guard !r.success || r.verificationResult != nil else { return }
                let lane = r.destinationURL.deletingLastPathComponent().deletingLastPathComponent()
                    .lastPathComponent
                observed.withLock { $0[lane, default: []].append(r.success) }
            })
        let firstLane = try #require(first.withLock { $0 })
        let last = 3 - firstLane
        #expect(op.results.count == 3 && op.results.filter(\.success).count == 2)
        for (i, d) in lab.output.enumerated() {
            let terminal = observed.withLock { $0[d.lastPathComponent] }
            #expect(terminal == [i != last])
            let saved = try Data(contentsOf: d.appendingPathComponent("CARD/1.mov"))
            #expect(saved == (i == last ? unrelated : lab.data))
        }
    }
}
#endif
