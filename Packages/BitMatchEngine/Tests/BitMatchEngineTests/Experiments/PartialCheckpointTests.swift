#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation
import Synchronization
import Testing
@testable import BitMatchEngine

extension SchedulerTests {
    private func copy(_ lab: Lab, to target: Int, hooks: DestinationWriter.FanOutHooks) async throws -> FileOperation {
        let engine = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
            pipelinedVerification: true, concurrency: { .init(copyWorkers: 1, verifyWorkers: 1) },
            fanOutHooks: hooks)
        return try await engine.performFileOperation(sourceURL: lab.source, destinationURLs: [lab.output[target]],
            verificationMode: .standard, settings: .init(), progressCallback: { _ in }, onFileResult: nil)
    }

    private func interrupt(_ lab: Lab, target: Int, after blocks: Int,
                           resuming: PartialCheckpoint? = nil) async throws -> PartialCheckpoint {
        let receipt = lab.root.appendingPathComponent("private-\(target).json")
        var hooks = DestinationWriter.FanOutHooks()
        hooks.forceDirectFinalPublication = { _ in true }
        hooks.checkpointStride = Int64(AdaptiveWriteWindow.chunkLimit)
        hooks.saveCheckpoint = { _, ticket in
            if ticket.partial.size == Int64(blocks * AdaptiveWriteWindow.chunkLimit) {
                try JSONEncoder().encode(ticket).write(to: receipt, options: .withoutOverwriting)
            }
        }
        if let resuming {
            hooks.readCheckpoint = { _ in
                (resuming, try .open(destination: lab.output[target - 1], rootComponents: ["CARD"], createMissing: false))
            }
        }
        hooks.beforeWrite = { _, _, index in
            if index == blocks { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
        }
        let result = try await copy(lab, to: target, hooks: hooks)
        #expect(result.results.count == 1 && !result.results[0].success)
        return try JSONDecoder().decode(PartialCheckpoint.self, from: Data(contentsOf: receipt))
    }

    @Test(arguments: ["zero", "cascade", "prefetch", "window", "queues"])
    func invalidRecoveryConfigurationNeverWrites(variant: String) async throws {
        let lab = try Lab()
        defer { lab.close() }
        var hooks = DestinationWriter.FanOutHooks()
        hooks.readCheckpoint = { _ in nil }
        switch variant {
        case "zero": hooks.checkpointStride = 0
        case "cascade": hooks.useVerifiedRelay = true
        case "prefetch": hooks.readAheadLab = true
        case "window": hooks.experimentalWindow = { _ in }
        default: hooks.useIndependentWriters = true
        }
        let calls = Mutex(0)
        hooks.beforeWrite = { _, _, _ in calls.withLock { $0 += 1 } }
        do {
            let op = try await lab.execute(hooks)
            #expect(!op.results.isEmpty && !op.results.contains(where: \.success))
        } catch FileOperationError.unsafeOperation { }
        #expect(calls.withLock { $0 } == 0)
    }

    // A second interruption may happen while replaying a previous attempt.
    // No part of that prefix is trusted until its entire digest checks out.
    @Test(arguments: ["corrupt", "corruptTail", "stopDuringReplay", "stopAfterReplay", "valid"])
    func recoveryOnlySavesProvenPrefixes(scenario: String) async throws {
        let block = AdaptiveWriteWindow.chunkLimit
        let lab = try Lab(length: 3 * block + 47)
        defer { lab.close() }
        let ticket = try await interrupt(lab, target: 0, after: 2)
        let old = lab.output[0].appendingPathComponent("CARD")
        let clip = old.appendingPathComponent("1.mov")
        if scenario == "corrupt" || scenario == "corruptTail" {
            let file = try FileHandle(forWritingTo: clip)
            let offset = scenario == "corrupt" ? 0 : 2 * block - 1
            try file.seek(toOffset: UInt64(offset))
            try file.write(contentsOf: Data([lab.data[offset] ^ 1]))
            try file.close()
        }
        let before = try Data(contentsOf: clip)
        let saved = Mutex<[Int64]>([])
        let attempted = Mutex<[Int]>([])
        var hooks = DestinationWriter.FanOutHooks()
        hooks.forceDirectFinalPublication = { _ in true }
        hooks.checkpointStride = Int64(block)
        hooks.readCheckpoint = { _ in (ticket, try .open(destination: old, rootComponents: [], createMissing: false)) }
        hooks.beforeWrite = { _, _, index in
            attempted.withLock { $0.append(index) }
            if index == 1 && scenario == "stopDuringReplay" { throw POSIXError(.EIO) }
            if index == 2 && scenario == "stopAfterReplay" { throw POSIXError(.EIO) }
        }
        hooks.saveCheckpoint = { _, next in
            if next.partial.size == ticket.partial.size {
                #expect(next.prefixSHA256 == ticket.prefixSHA256)
            }
            saved.withLock { $0.append(next.partial.size) }
        }
        let op = try await copy(lab, to: 1, hooks: hooks)
        #expect(try Data(contentsOf: clip) == before)
        #expect(attempted.withLock { $0.first } == 0)
        if scenario == "valid" {
            #expect(saved.withLock { $0 } == [Int64(2 * block), Int64(3 * block)])
            #expect(op.liveEvidence != nil)
            #expect(try Data(contentsOf: lab.output[1].appendingPathComponent("CARD/1.mov")) == lab.data)
        } else {
            let expected: [Int64] = scenario == "stopAfterReplay" ? [ticket.partial.size] : []
            #expect(saved.withLock { $0 } == expected)
            #expect(op.results.count == 1 && !op.results[0].success)
            #expect(op.liveEvidence == nil)
        }
    }

    @Test
    func resumeAfterTwoInterruptionsPreservesBothPrefixes() async throws {
        let block = AdaptiveWriteWindow.chunkLimit
        let lab = try Lab(length: 3 * block + 47)
        defer { lab.close() }
        let first = try await interrupt(lab, target: 0, after: 1)
        let second = try await interrupt(lab, target: 1, after: 2, resuming: first)
        let payload = Mutex(0)
        let validation = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.readCheckpoint = { _ in
            (second, try .open(destination: lab.output[1], rootComponents: ["CARD"], createMissing: false))
        }
        hooks.sourceDidRead = { _, data in payload.withLock { $0 += data.count }; return data }
        hooks.transformVerificationSourceRead = { _, data in validation.withLock { $0 += data.count }; return data }
        let op = try await copy(lab, to: 2, hooks: hooks)
        #expect(op.results.count == 1 && op.results[0].success && op.results[0].verificationResult?.isValid == true)
        #expect(payload.withLock { $0 } == block + 47)
        #expect(validation.withLock { $0 } == lab.data.count)
        for (index, target) in lab.output.enumerated() {
            let bytes = try Data(contentsOf: target.appendingPathComponent("CARD/1.mov"))
            #expect(bytes == lab.data.prefix(index == 2 ? lab.data.count : (index + 1) * block))
        }
    }

    @Test(arguments: ["prefix", "marker", "swap", "wrongPath", "source", "readback", "alias", "lateAlias", "rotateMarker", "newRoot", "tornTail"])
    func interruptedPrefixRequiresLiveProof(fault: String) async throws {
        let lab = try Lab(length: 9_100_013)
        defer { lab.close() }
        let ticket = try await interrupt(lab, target: 0, after: 1)
        let old = lab.output[0].appendingPathComponent("CARD")
        let partial = old.appendingPathComponent("1.mov")
        let fm = FileManager.default
        switch fault {
        case "newRoot":
            let moved = old.appendingPathExtension("original")
            try fm.moveItem(at: old, to: moved)
            try fm.copyItem(at: moved, to: old)
        case "rotateMarker":
            let original = old.appendingPathComponent(ticket.marker)
            try Data(contentsOf: original).write(to: original, options: .atomic)
        case "marker": try fm.removeItem(at: old.appendingPathComponent(ticket.marker))
        case "swap": try Data(contentsOf: partial).write(to: partial, options: .atomic)
        case "alias": try fm.linkItem(at: partial, to: old.appendingPathComponent("alias"))
        case "wrongPath":
            try fm.moveItem(at: lab.source.appendingPathComponent("1.mov"), to: lab.source.appendingPathComponent("other.mov"))
        case "prefix", "source", "tornTail":
            let handle = try FileHandle(forWritingTo: fault == "source" ? lab.source.appendingPathComponent("1.mov") : partial)
            if fault == "tornTail" { try handle.seekToEnd() }
            try handle.write(contentsOf: Data([0xFA]))
            try handle.close()
        default: break
        }
        let before = try Data(contentsOf: partial)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.forceDirectFinalPublication = { _ in true }
        hooks.readCheckpoint = { _ in (ticket, try .open(destination: old, rootComponents: [], createMissing: false)) }
        if fault == "lateAlias" {
            let linked = Mutex(false)
            hooks.sourceDidRead = { _, data in
                if linked.withLock({ first in
                    defer { first = true }
                    return !first
                }) {
                    try FileManager.default.linkItem(at: partial, to: old.appendingPathComponent("late-link"))
                }
                return data
            }
        }
        if fault == "readback" {
            hooks.transformVerificationSourceRead = { _, data in
                var bad = data
                if !bad.isEmpty { bad[0] ^= 1 }
                return bad
            }
        }
        let op = try await copy(lab, to: 1, hooks: hooks)
        let final = lab.output[1].appendingPathComponent(fault == "wrongPath" ? "CARD/other.mov" : "CARD/1.mov")
        let data = try Data(contentsOf: final)
        #expect(try Data(contentsOf: partial) == before)
        if fault == "tornTail" {
            #expect(op.results.count == 1 && op.results[0].verificationResult?.isValid == true)
            #expect(data == lab.data)
        } else {
            #expect(op.results.count == 1 && !op.results[0].success)
            #expect(data.count < lab.data.count)
        }
    }
}
#endif
