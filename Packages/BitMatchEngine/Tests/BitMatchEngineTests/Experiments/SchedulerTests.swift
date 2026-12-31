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
        // Whichever backup collides, the other two still get their copies.
        #expect(op.results.filter(\.success).count == 2)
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
        #expect(op.results.filter(\.success).count == 5)
        for dir in lab.output.dropFirst() {
            #expect(try Data(contentsOf: dir.appendingPathComponent("CARD/1.mov")) == lab.data)
            #expect(try Data(contentsOf: dir.appendingPathComponent("CARD/nested/1.mov")) == Data(repeating: 52, count: 1024))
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

    private func rows(_ op: FileOperation, _ lab: Lab, _ index: Int) -> [FileOperationResult] {
        op.results.filter { $0.destinationURL.path.hasPrefix(lab.output[index].path + "/") }
    }

    /// Plant: fail every follower when the first backup cannot be written.
    @Test func aLostFirstBackupLeavesTheOthersCopyingFromTheCard() async throws {
        let lab = try Lab()
        defer { lab.close() }
        try lab.data.write(to: lab.source.appendingPathComponent("2.mov"), options: .withoutOverwriting)
        var hooks = DestinationWriter.FanOutHooks(beforeWrite: { index, _, _ in
            if index == 0 { throw POSIXError(.EIO) }
        })
        hooks.useVerifiedRelay = true
        let op = try await lab.execute(hooks)
        #expect(rows(op, lab, 0).count == 2)
        #expect(rows(op, lab, 0).allSatisfy { !$0.success && $0.failureReason == "destinationUnavailable" })
        for index in 1...2 {
            #expect(rows(op, lab, index).count == 2)
            #expect(rows(op, lab, index).allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        }
    }

    /// Plant: feed an empty file from the first backup. exFAT can give it
    /// another file number, which looks like a first backup that changed.
    @Test func emptyFilesComeFromTheCardAndAreStillVerified() async throws {
        let lab = try Lab()
        defer { lab.close() }
        try Data().write(to: lab.source.appendingPathComponent("empty.xml"), options: .withoutOverwriting)
        let relayed = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        hooks.slotLab = { stage, delta in if stage == "donor" && delta > 0 { relayed.withLock { $0 += 1 } } }
        let op = try await lab.execute(hooks)
        #expect(relayed.withLock { $0 } == 1)
        #expect(op.liveEvidence != nil)
        for index in 0...2 {
            #expect(rows(op, lab, index).count == 2)
            #expect(rows(op, lab, index).allSatisfy { $0.success && $0.verificationResult?.isValid == true })
            #expect(try Data(contentsOf: lab.output[index].appendingPathComponent("CARD/empty.xml")).isEmpty)
        }
    }

    /// Plant: keep the first backup's date, which FAT32 rounds.
    @Test func laterBackupsKeepTheCardsDateNotTheFirstBackups() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let taken = Date(timeIntervalSince1970: 1_700_000_001)
        let path = "CARD/1.mov"
        try FileManager.default.setAttributes([.modificationDate: taken], ofItemAtPath: lab.root.appendingPathComponent(path).path)
        let first = lab.output[0].appendingPathComponent(path)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        let relayed = Mutex(0)
        hooks.slotLab = { stage, delta in if stage == "donor" && delta > 0 { relayed.withLock { $0 += 1 } } }
        // Before the first backup is checked, as its format would do.
        hooks.afterPublish = { index, _ in
            guard index == 0 else { return }
            try FileManager.default.setAttributes([.modificationDate: taken.addingTimeInterval(-1)], ofItemAtPath: first.path)
        }
        let op = try await lab.execute(hooks)
        func date(_ index: Int) throws -> Date? {
            try FileManager.default.attributesOfItem(atPath: lab.output[index].appendingPathComponent(path).path)[.modificationDate] as? Date
        }
        #expect(relayed.withLock { $0 } == 1)
        #expect(op.results.count == 3 && op.results.allSatisfy(\.success))
        #expect(try date(0) == taken.addingTimeInterval(-1))
        #expect(try date(1) == taken && date(2) == taken)
    }

    /// Plant: stop the whole run when one backup cannot save its warning file.
    @Test(arguments: [0, 1])
    func aBackupThatCannotBePreparedOnlyFailsItself(_ broken: Int) async throws {
        let lab = try Lab()
        defer { lab.close() }
        // Only a direct-final backup has a warning file to save.
        var hooks = DestinationWriter.FanOutHooks(
            forceDirectFinalPublication: { $0 == broken },
            beforeMarkerFileFlush: { if $0 == broken { throw POSIXError(.EIO) } })
        hooks.useVerifiedRelay = true
        let op = try await lab.execute(hooks)
        #expect(rows(op, lab, broken).allSatisfy { !$0.success })
        #expect(rows(op, lab, broken).count == 1)
        for index in 0...2 where index != broken {
            #expect(rows(op, lab, index).count == 1)
            #expect(rows(op, lab, index).allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        }
    }

    /// Plant: tag a read error on the first backup as a card fault.
    @Test func anUnreadableFirstBackupIsNeverBlamedOnTheCard() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let primary = lab.output[0].path + "/"
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { url, bytes in
            // As a real read of the donor reports it.
            if url.path.hasPrefix(primary) {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [
                    ResultFailureReason.userInfoKey: ResultFailureReason.sourceReadFailed.rawValue])
            }
            return bytes
        })
        hooks.useVerifiedRelay = true
        let op = try await lab.execute(hooks)
        #expect(op.results.count == 3)
        // It could not give its own copy back, so it loses its green check.
        #expect(rows(op, lab, 0).allSatisfy { !$0.success && $0.failureReason == "destinationReadbackFailed" })
        for index in 1...2 {
            #expect(rows(op, lab, index).allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        }
    }

    /// The first backup failed, so the card is read again for the others.
    /// Plant: accept a second read that differs from the first.
    @Test func aCardThatReadsDifferentlyTheSecondTimeIsACardFault() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let reads = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, bytes in
            guard reads.withLock({ $0 += 1; return $0 }) == 2 else { return bytes }
            return Data(repeating: 9, count: bytes.count)
        })
        hooks.useVerifiedRelay = true
        hooks.omitRelayEvidence = { _ in true }
        let op = try await lab.execute(hooks)
        #expect(op.results.count == 3)
        #expect(!op.results.contains { $0.success })
        for index in 1...2 {
            #expect(rows(op, lab, index).allSatisfy { $0.failureReason == "sourceUnstable" })
        }
    }

    private func reasons(_ lab: Lab, _ hooks: DestinationWriter.FanOutHooks) async throws -> [String: String?] {
        let seen = Mutex<[String: String?]>([:])
        let engine = TransferPipeline(
            fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
            concurrency: { .init(copyWorkers: 1, verifyWorkers: 1) }, fanOutHooks: hooks)
        do {
            _ = try await engine.performFileOperation(
                sourceURL: lab.source, destinationURLs: lab.output, verificationMode: .standard,
                settings: .init(), progressCallback: { _ in },
                onFileResult: { row in
                    let backup = row.destinationURL.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent
                    seen.withLock { $0[backup] = .some(row.success ? "ok" : row.failureReason) }
                })
        } catch is CancellationError {}
        return seen.withLock { $0 }
    }

    /// The last block of the second card read differs, but arrives only after
    /// the writers have stopped. Plant: throw that block away unread.
    @Test(arguments: [false, true], [false, true])
    func aLateCardDisagreementIsStillReported(independent: Bool, cancelled: Bool) async throws {
        let lab = try Lab(length: 4 * 1024 * 1024 + 37)
        defer { lab.close() }
        let reads = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, bytes in
            guard reads.withLock({ $0 += 1; return $0 }) == 4 else { return bytes }
            for _ in 0..<20 { usleep(10_000) }
            return Data(repeating: 9, count: bytes.count)
        }, beforeWrite: { index, _, _ in
            guard index != 0 else { return }
            for _ in 0..<200 where reads.withLock({ $0 }) < 4 { try await Task.sleep(for: .milliseconds(10)) }
            if cancelled { throw CancellationError() }
            throw POSIXError(.ENOTCONN)
        })
        hooks.useVerifiedRelay = true
        hooks.useIndependentWriters = independent
        hooks.readAheadLab = !independent
        hooks.omitRelayEvidence = { _ in true }
        let seen = try await reasons(lab, hooks)
        #expect(reads.withLock { $0 } == 4)
        #expect(seen["M"] == "sourceUnstable" && seen["S"] == "sourceUnstable")
    }

    /// Every write finished and the differing block was read, then the run
    /// stopped. Plant: check for the stop before judging that block.
    @Test func aReadAheadDisagreementSurvivesAStopBeforeItsWrite() async throws {
        let lab = try Lab(length: 4 * 1024 * 1024 + 37)
        defer { lab.close() }
        let reads = Mutex(0), run = Mutex<Task<[String: String?], any Error>?>(nil)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, bytes in
            guard reads.withLock({ $0 += 1; return $0 }) == 4 else { return bytes }
            // The followers' first block is on disk long before this ends.
            for _ in 0..<50 { usleep(10_000) }
            run.withLock { $0?.cancel() }
            return Data(repeating: 9, count: bytes.count)
        })
        hooks.useVerifiedRelay = true
        hooks.readAheadLab = true
        hooks.omitRelayEvidence = { _ in true }
        let ready = hooks
        let task = Task { try await reasons(lab, ready) }
        run.withLock { $0 = task }
        let seen = try await task.value
        #expect(reads.withLock { $0 } == 4)
        #expect(seen["M"] == "sourceUnstable" && seen["S"] == "sourceUnstable")
    }

    /// Plant: leave the first backup green because the run was stopping.
    @Test func aBadFirstBackupCountsEvenWhileStopping() async throws {
        let lab = try Lab(length: 9 * 1024 * 1024)
        defer { lab.close() }
        let primary = lab.output[0].path + "/"
        let reads = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { url, bytes in
            guard url.path.hasPrefix(primary), reads.withLock({ $0 += 1; return $0 }) == 2 else { return bytes }
            for _ in 0..<20 { usleep(10_000) }
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [
                ResultFailureReason.userInfoKey: ResultFailureReason.sourceReadFailed.rawValue])
        }, beforeWrite: { index, _, _ in
            guard index != 0 else { return }
            for _ in 0..<200 where reads.withLock({ $0 }) < 2 { try await Task.sleep(for: .milliseconds(10)) }
            throw CancellationError()
        })
        hooks.useVerifiedRelay = true
        hooks.readAheadLab = true
        let seen = try await reasons(lab, hooks)
        #expect(reads.withLock { $0 } == 2)
        #expect(seen["P"] == "destinationReadbackFailed")
    }

    /// Plant: forget a bad first backup because no other backup was left.
    @Test func aBadFirstBackupCountsEvenAfterTheOthersDropOut() async throws {
        let lab = try Lab(length: 9 * 1024 * 1024)
        defer { lab.close() }
        let primary = lab.output[0].path + "/"
        let reads = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { url, bytes in
            guard url.path.hasPrefix(primary), reads.withLock({ $0 += 1; return $0 }) == 2 else { return bytes }
            // Both followers fail before this read does.
            try? await Task.sleep(for: .milliseconds(200))
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [
                ResultFailureReason.userInfoKey: ResultFailureReason.sourceReadFailed.rawValue])
        }, beforeWrite: { index, _, _ in if index != 0 { throw POSIXError(.ENOTCONN) } })
        hooks.useVerifiedRelay = true
        hooks.readAheadLab = true
        let op = try await lab.execute(hooks)
        #expect(reads.withLock { $0 } == 2)
        #expect(op.results.count == 3 && !op.results.contains { $0.success })
        #expect(rows(op, lab, 0).allSatisfy { $0.failureReason == "destinationReadbackFailed" })
        for index in 1...2 {
            #expect(rows(op, lab, index).allSatisfy { $0.failureReason == "destinationUnavailable" })
        }
    }

    /// The first backup fails on the only block, after the card was read whole.
    /// Plant: forget a complete card read because no backup took it.
    /// Standard reads small pieces of the card again. When they differ, a third
    /// read for the other backups proves nothing. Plant: drop `cardChanged`.
    @Test func aCardThatFailsItsSampleVerifiesNoBackup() async throws {
        let lab = try Lab(length: 9_000_001)
        defer { lab.close() }
        let once = Mutex(false)
        var hooks = DestinationWriter.FanOutHooks()
        hooks.useVerifiedRelay = true
        hooks.transformVerificationSourceRead = { _, data in
            guard !once.withLock({ let was = $0; $0 = true; return was }) else { return data }
            var bad = data
            bad[bad.startIndex] ^= 1
            return bad
        }
        let op = try await lab.execute(hooks)
        #expect(once.withLock { $0 })
        #expect(op.results.count == 3 && !op.results.contains(where: \.success))
        #expect(op.results.allSatisfy { ResultFailureReason.saysCardChanged($0.error ?? CancellationError()) })
        #expect(op.liveEvidence == nil)
    }

    @Test func aCompleteCardReadIsComparedEvenWhenItsBackupFailed() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let reads = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, bytes in
            guard reads.withLock({ $0 += 1; return $0 }) == 2 else { return bytes }
            return Data(repeating: 9, count: bytes.count)
        }, beforeWrite: { index, _, _ in if index == 0 { throw POSIXError(.EIO) } })
        hooks.useVerifiedRelay = true
        let op = try await lab.execute(hooks)
        #expect(op.results.count == 3 && !op.results.contains { $0.success })
        for index in 1...2 {
            #expect(rows(op, lab, index).allSatisfy { $0.failureReason == "sourceUnstable" })
        }
    }

    /// Plant: report two differing card reads only after publishing the copy.
    @Test(arguments: [false, true])
    func aCardDisagreementSurvivesABackupFailureAndPublishesNothing(directFinal: Bool) async throws {
        let lab = try Lab(length: 4 * 1024 * 1024 + 37)
        defer { lab.close() }
        let reads = Mutex(0)
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, bytes in
            // Each read of the clip takes two blocks.
            guard reads.withLock({ $0 += 1; return $0 }) == 3 else { return bytes }
            return Data(repeating: 9, count: bytes.count)
        }, beforeFlush: { index, _ in if index != 0 { throw POSIXError(.EIO) } },
           forceDirectFinalPublication: { $0 != 0 && directFinal })
        hooks.useVerifiedRelay = true
        hooks.omitRelayEvidence = { _ in true }
        let op = try await lab.execute(hooks)
        #expect(op.results.count == 3 && !op.results.contains { $0.success })
        for index in 1...2 {
            #expect(rows(op, lab, index).allSatisfy { $0.failureReason == "sourceUnstable" })
            let bytes = try? Data(contentsOf: lab.output[index].appendingPathComponent("CARD/1.mov"))
            #expect((bytes?.count ?? 0) < lab.data.count)
        }
    }

    private func nest(_ lab: Lab) throws -> URL {
        let folder = lab.source.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: lab.source.appendingPathComponent("1.mov"), to: folder.appendingPathComponent("1.mov"))
        return folder
    }

    /// Plant: let a thrown donor lookup reach the followers as their failure.
    @Test func aDonorLookupErrorSendsTheOthersToTheCard() async throws {
        let lab = try Lab()
        defer { lab.close() }
        _ = try nest(lab)
        let primary = lab.output[0].appendingPathComponent("CARD/sub")
        let moved = lab.root.appendingPathComponent("moved")
        var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { url, bytes in
            if url.path.hasPrefix(primary.path + "/"), !FileManager.default.fileExists(atPath: moved.path) {
                try FileManager.default.moveItem(at: primary, to: moved)
                try Data([1]).write(to: primary)
            }
            return bytes
        })
        hooks.useVerifiedRelay = true
        let op = try await lab.execute(hooks)
        #expect(FileManager.default.fileExists(atPath: moved.path))
        #expect(op.results.count == 3)
        #expect(rows(op, lab, 0).allSatisfy { !$0.success })
        for index in 1...2 {
            #expect(rows(op, lab, index).count == 1)
            #expect(rows(op, lab, index).allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        }
    }

    /// Plant: reuse the card path for the second read without checking it again.
    @Test func aCardFolderSwappedForALinkIsNeverCopiedFrom() async throws {
        let lab = try Lab(length: 5 * 1024 * 1024)
        defer { lab.close() }
        let folder = try nest(lab)
        let outside = lab.root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: false)
        let foreign = Data(repeating: 99, count: lab.data.count)
        try foreign.write(to: outside.appendingPathComponent("1.mov"))
        let kept = lab.root.appendingPathComponent("kept")
        var hooks = DestinationWriter.FanOutHooks(beforeWrite: { index, _, _ in
            guard index == 0 else { return }
            try FileManager.default.moveItem(at: folder, to: kept)
            try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: outside)
            throw POSIXError(.EIO)
        })
        hooks.useVerifiedRelay = true
        do {
            let op = try await lab.execute(hooks)
            #expect(!op.results.contains { $0.success })
        } catch is CancellationError { Issue.record("Unexpected cancellation") } catch {}
        #expect(FileManager.default.fileExists(atPath: kept.path))
        for index in 1...2 {
            #expect(!FileManager.default.fileExists(atPath: lab.output[index].appendingPathComponent("CARD/sub/1.mov").path))
        }
    }

    /// Plant: let one unreadable card file throw out of the relay.
    @Test func oneUnreadableCardFileNeverAbortsTheRun() async throws {
        let lab = try Lab()
        defer { lab.close() }
        let gone = lab.source.appendingPathComponent("2.mov")
        try lab.data.write(to: gone, options: .withoutOverwriting)
        var hooks = DestinationWriter.FanOutHooks(beforeSourceOpen: { url in
            // The card stops answering for the second file only.
            if url.lastPathComponent == "1.mov" { try? FileManager.default.removeItem(at: gone) }
        })
        hooks.useVerifiedRelay = true
        // The run must finish and report. Its last look at the card then
        // refuses every copy, because a file really did disappear.
        let op = try await lab.execute(hooks)
        for target in lab.output {
            #expect(FileManager.default.fileExists(atPath: target.appendingPathComponent("CARD/1.mov").path))
            #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("CARD/2.mov").path))
        }
        #expect(op.results.count == 6)
        #expect(op.results.allSatisfy { !$0.success
            && $0.failureReason.flatMap(ResultFailureReason.init(rawValue:))?.isSourceFault == true })
    }

    @Test func missingPrimaryProofSendsOnlyThatFileBackToTheCard() async throws {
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
        #expect(denied.filter { !$0.success }.map(\.destinationURL.path) == [lab.output[0].appendingPathComponent("CARD/1.mov").path])
        #expect(denied.filter(\.success).allSatisfy { $0.verificationResult?.isValid == true })
        #expect(verified.count == 3)
        #expect(verified.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        for destination in lab.output.dropFirst() {
            #expect(try Data(contentsOf: destination.appendingPathComponent("CARD/1.mov")) == lab.data)
        }
    }

    @Test(arguments: [false, true])
    func corruptOrReplacedDonorIsReplacedByTheCard(replace: Bool) async throws {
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
        // Plant: keep the first backup green after it returned other bytes.
        #expect(rows(result, lab, 0).count == 1)
        #expect(rows(result, lab, 0).allSatisfy { !$0.success && $0.failureReason == "destinationReadbackFailed" })
        for target in lab.output.dropFirst() {
            let url = target.appendingPathComponent(path)
            let row = try #require(
                result.results.first { $0.destinationURL.standardizedFileURL == url.standardizedFileURL })
            #expect(row.success && row.verificationResult?.isValid == true)
            #expect(try Data(contentsOf: url) == lab.data)
        }
        #expect(try Data(contentsOf: lab.source.appendingPathComponent("1.mov")) == lab.data)
    }

    // A direct writer must claim the final filename before writing any bytes.
    // Even when the bad byte is the very last one, a known-bad donor must
    // never leave an apparently full-length clip. What it did give is moved
    // aside, and the backup gets a whole copy from the card instead.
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
        // The first backup gave other bytes, so the card must be kept.
        #expect(operation.liveEvidence == nil && operation.results.filter { !$0.success }.count == 1)
        for destination in lab.output.dropFirst() {
            let url = destination.appendingPathComponent(path)
            let row = try #require(operation.results.first { $0.destinationURL.standardizedFileURL == url.standardizedFileURL })
            #expect(row.success && row.verificationResult?.isValid == true)
            #expect(try Data(contentsOf: url) == lab.data)
            let bytes = try Data(contentsOf: heldCopy(of: url))
            #expect(bytes.count < length)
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
            #expect(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent) == .filesVerified)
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
