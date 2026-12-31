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
                try JSONEncoder().encode(ticket).write(to: receipt, options: .atomic)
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
        let clip = old.appendingPathComponent(try ticket.heldPath())
        #expect(ticket.heldAs != nil && !FileManager.default.fileExists(atPath: old.appendingPathComponent("1.mov").path))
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
            // The same point again, once its half copy was moved aside.
            if next.heldAs == nil { saved.withLock { $0.append(next.partial.size) } }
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

    /// Plant: let the earlier copy's fault hide that the card changed too, or
    /// call it a plain change, which a later retry may clear.
    @Test(arguments: [false, true])
    func anEarlierCopyThatFailsDuringReplayNeverHidesAChangedCard(cardChanges: Bool) async throws {
        let block = AdaptiveWriteWindow.chunkLimit
        let lab = try Lab(length: 3 * block + 47)
        defer { lab.close() }
        let ticket = try await interrupt(lab, target: 0, after: 2)
        let old = lab.output[0].appendingPathComponent("CARD")
        let partial = old.appendingPathComponent(try ticket.heldPath())
        let clip = lab.source.appendingPathComponent("1.mov")
        var hooks = DestinationWriter.FanOutHooks()
        hooks.forceDirectFinalPublication = { _ in true }
        hooks.readCheckpoint = { _ in (ticket, try .open(destination: old, rootComponents: [], createMissing: false)) }
        hooks.beforeWrite = { _, _, index in
            guard index == 0 else { return }
            // The earlier copy ends before its saved portion was replayed.
            let cut = try FileHandle(forWritingTo: partial)
            try cut.truncate(atOffset: UInt64(block))
            try cut.close()
            guard cardChanges else { return }
            // Another recording with the same name and size.
            let card = try FileHandle(forWritingTo: clip)
            try card.write(contentsOf: Data([0xFA]))
            try card.close()
        }
        let op = try await copy(lab, to: 1, hooks: hooks)
        #expect(op.results.count == 1 && !op.results[0].success && op.liveEvidence == nil)
        let reason: ResultFailureReason = cardChanges ? .sourceUnstable : .earlierCopyUnusable
        #expect(op.results[0].failureReason == reason.rawValue)
        #expect((op.results[0].failureDetail == SourceFaultLineage.cardChangedInRecoveryDetail) == cardChanges)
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
            let name = try [first.heldPath(), second.heldPath(), "1.mov"][index]
            let bytes = try Data(contentsOf: target.appendingPathComponent("CARD/" + name))
            #expect(bytes == lab.data.prefix(index == 2 ? lab.data.count : (index + 1) * block))
        }
    }

    /// Plant: refuse a half copy that has every byte but was never finished,
    /// or save no reason when the earlier copy is at fault.
    @Test(arguments: ["prefix", "marker", "swap", "wrongPath", "source", "readback", "alias", "lateAlias", "rotateMarker", "newRoot", "tornTail", "fullTail"])
    func interruptedPrefixRequiresLiveProof(fault: String) async throws {
        let lab = try Lab(length: 9_100_013)
        defer { lab.close() }
        let ticket = try await interrupt(lab, target: 0, after: 1)
        let old = lab.output[0].appendingPathComponent("CARD")
        let partial = old.appendingPathComponent(try ticket.heldPath())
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
        case "fullTail":
            let handle = try FileHandle(forWritingTo: partial)
            try handle.seekToEnd()
            // Wrong bytes: nothing past the saved portion may be used.
            try handle.write(contentsOf: Data(repeating: 0xFA, count: lab.data.count - Int(ticket.partial.size)))
            try handle.close()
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
        let name = fault == "wrongPath" ? "other.mov" : "1.mov"
        let made = try fm.contentsOfDirectory(at: lab.output[1].appendingPathComponent("CARD"), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent == name || $0.lastPathComponent.hasPrefix(name + ".") }
        try #require(made.count == 1)
        // A copy that failed never keeps the clip's name.
        let recovers = fault == "tornTail" || fault == "fullTail"
        #expect((made[0].lastPathComponent == name) == recovers)
        let data = try Data(contentsOf: made[0])
        #expect(try Data(contentsOf: partial) == before)
        if recovers {
            #expect(op.results.count == 1 && op.results[0].verificationResult?.isValid == true)
            #expect(data == lab.data)
        } else {
            #expect(op.results.count == 1 && !op.results[0].success)
            #expect(data.count < lab.data.count)
            // Only the earlier copy may be blamed for its own faults.
            let atFault = !["source", "readback", "wrongPath"].contains(fault)
            #expect((op.results[0].failureReason == ResultFailureReason.earlierCopyUnusable.rawValue) == atFault)
        }
    }
}
#endif
