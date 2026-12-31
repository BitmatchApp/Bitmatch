import CryptoKit
import Foundation
import Synchronization
import Testing
#if canImport(Darwin)
import Darwin
#endif
@testable import BitMatchEngine

// Each case exercises concurrent destinations. Starting dozens of unrelated
// transfers together can exhaust the shared drive workers before copying.
@Suite(.serialized)
struct FanOutTests {
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    @Test func relayRequiresKnownLocalPublication() {
        for type in ["smbfs", "nfs", "unknown"] {
            #expect(!PinnedDestinationDirectory.permitsRelay(type: type, direct: true))
            #expect(!PinnedDestinationDirectory.permitsRelay(type: type, direct: false))
        }
        #expect(PinnedDestinationDirectory.permitsRelay(type: "apfs", direct: false))
        #expect(PinnedDestinationDirectory.permitsRelay(type: "exfat", direct: true))
        #if os(iOS)
        #expect(PinnedDestinationDirectory.permitsRelay(type: "lifs", direct: true))
        #else
        #expect(!PinnedDestinationDirectory.permitsRelay(type: "lifs", direct: true))
        #endif
    }

    @Test func cascadeFallsBackWhenPipeliningIsDisabled() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "non-pipelined")
            defer { f.cleanup() }
            try f.write(Data([1, 2, 3]), to: "clip.mov")
            var settings = CameraLabelSettings()
            settings.offloadBuffering = .cascade
            let pipeline = TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                                            pipelinedVerification: false)
            let result = try await pipeline.performFileOperation(sourceURL: f.source, destinationURLs: f.destinations,
                verificationMode: .standard, settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(result.results.count == 2 && result.results.allSatisfy { $0.verificationResult?.isValid == true })
            #expect(f.verdict(for: result, settings: settings).success)
        }
    }

    @Test(arguments: [OffloadBuffering.independent, .cascade])
    func applicationRoutingVerifiesBothBackups(policy: OffloadBuffering) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "app-route")
            defer { f.cleanup() }
            let clip = Data(repeating: 71, count: 9 * 1024 * 1024 + 17)
            try f.write(clip, to: "DCIM/A.mov")
            let donor = Mutex(0)
            var hooks = DestinationWriter.FanOutHooks()
            hooks.sourceDidRead = { url, bytes in
                if url.path.contains("/DEST_A/") { donor.withLock { $0 += bytes.count } }
                return bytes
            }
            var settings = CameraLabelSettings()
            settings.offloadBuffering = policy
            let result = try await f.pipeline(hooks: hooks).performFileOperation(
                sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(result.results.count == 2 && result.liveEvidence != nil)
            #expect(f.verdict(for: result, settings: settings).success)
            #expect(donor.withLock { $0 } == (policy == .cascade ? clip.count : 0))
            for row in result.results {
                #expect(row.verificationResult?.isValid == true)
                #expect(try Data(contentsOf: row.destinationURL) == clip)
            }
        }
    }

    /// Plant: let a full History disk fail, or pause, a healthy backup.
    @Test func aRecoveryPointThatCannotBeSavedNeverFailsTheCopy() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "recovery-point-full")
            defer { f.cleanup() }
            try f.write(Data(repeating: 37, count: 13 * 1024 * 1024 + 17), to: "DCIM/A.mov")
            try f.write(Data(repeating: 38, count: 4097), to: "DCIM/B.mov")
            let attempts = Mutex(0)
            var hooks = DestinationWriter.FanOutHooks()
            hooks.forceDirectFinalPublication = { _ in true }
            hooks.checkpointStride = 4 * 1024 * 1024
            var settings = CameraLabelSettings()
            settings.savePrefix = { _, _, _ in
                attempts.withLock { $0 += 1 }
                throw POSIXError(.ENOSPC)
            }
            let result = try await f.pipeline(hooks: hooks).performFileOperation(
                sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(attempts.withLock { $0 } > 0)
            #expect(result.results.count == 4)
            #expect(result.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
        }
    }

    /// Plant: write a running transfer's recovery points into History, where
    /// they outlive the point being cleared.
    @Test func aClearedRecoveryPointNeverComesBackAfterACrash() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "recovery-point-cleared")
            defer { f.cleanup() }
            try f.write(Data(repeating: 37, count: 9 * 1024 * 1024 + 17), to: "DCIM/A.mov")
            let url = f.root.appendingPathComponent("history.json")
            do {
                let store = TransferJournal(fileURL: url)
                let token = UUID()
                let id = try store.enqueue(sourceURL: f.source, destinationURLs: f.destinations,
                    verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
                try store.markRunning(id: id, operationID: token, reserveOutputFolders: true)
                let bound = store.reviewingSource(try #require(store.records.first).runCameraSettings, id: id,
                                                  operationID: token, savePrefixes: true)
                let save = try #require(bound.savePrefix)
                let point = Mutex<(String, String)?>(nil)
                var settings = bound
                settings.savePrefix = { path, ticket, card in
                    if ticket != nil { point.withLock { $0 = (path, card) } }
                    try save(path, ticket, card)
                }
                var hooks = DestinationWriter.FanOutHooks()
                hooks.forceDirectFinalPublication = { _ in true }
                hooks.checkpointStride = 4 * 1024 * 1024
                hooks.beforeWrite = { index, _, block in if index == 0 && block == 1 { throw POSIXError(.EIO) } }
                _ = try await f.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: settings, progressCallback: { _ in }, onFileResult: nil)
                // Any other change to the running record saves History.
                try store.recordPlan(id: id, fileCounts: [1, 1])
                let (path, card) = try #require(point.withLock { $0 })
                try save(path, nil, card)
            }
            let record = try #require(TransferJournal(fileURL: url).records.first)
            #expect(record.state == .interrupted && !record.offersFreshRecovery)
        }
    }

    /// Plant: remove whatever is at the recovery point's name, folder and all.
    @Test func aFolderAtTheRecoveryPointNameIsLeftAlone() throws {
        let f = try FanOutFixture(name: "recovery-point-folder")
        defer { f.cleanup() }
        let url = f.root.appendingPathComponent("history.json")
        do {
            _ = try TransferJournal(fileURL: url).enqueue(sourceURL: f.source, destinationURLs: f.destinations,
                verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
        }
        let folder = f.root.appendingPathComponent(".history.json.recovery-points")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let kept = folder.appendingPathComponent("someone-elses.txt")
        try Data("keep".utf8).write(to: kept)
        #expect(TransferJournal(fileURL: url).historyAvailable)
        #expect(try Data(contentsOf: kept) == Data("keep".utf8))
    }

    /// Plant: adopt a recovery point without checking which run wrote it.
    @Test(arguments: ["same", "otherRun", "damaged"])
    func onlyThisRunsRecoveryPointsSurviveACrash(_ scenario: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "recovery-point-owner")
            defer { f.cleanup() }
            try f.write(Data(repeating: 37, count: 9 * 1024 * 1024 + 17), to: "DCIM/A.mov")
            let url = f.root.appendingPathComponent("history.json")
            do {
                let store = TransferJournal(fileURL: url)
                let token = UUID()
                let id = try store.enqueue(sourceURL: f.source, destinationURLs: f.destinations,
                    verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
                try store.markRunning(id: id, operationID: token, reserveOutputFolders: true)
                let bound = store.reviewingSource(try #require(store.records.first).runCameraSettings, id: id,
                                                  operationID: token, savePrefixes: true)
                var hooks = DestinationWriter.FanOutHooks()
                hooks.forceDirectFinalPublication = { _ in true }
                hooks.checkpointStride = 4 * 1024 * 1024
                hooks.beforeWrite = { index, _, block in if index == 0 && block == 1 { throw POSIXError(.EIO) } }
                _ = try await f.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: bound, progressCallback: { _ in }, onFileResult: nil)
            }
            let points = f.root.appendingPathComponent(".history.json.recovery-points")
            if scenario == "otherRun" {
                var saved = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: points)) as? [String: Any])
                saved["operation"] = UUID().uuidString
                try JSONSerialization.data(withJSONObject: saved).write(to: points)
            } else if scenario == "damaged" {
                try Data("not a recovery point".utf8).write(to: points)
            }
            let reopened = TransferJournal(fileURL: url)
            #expect(reopened.historyAvailable)
            let record = try #require(reopened.records.first)
            #expect(record.state == .interrupted)
            #expect(record.offersFreshRecovery == (scenario == "same"))
            // Adopted or refused, the points are spent and now live in History.
            #expect(!FileManager.default.fileExists(atPath: points.path))
        }
    }

    /// Plant: save no new name when the half copy is moved aside.
    @Test(arguments: ["recover", "changed", "replaced", "normal", "differentRoll", "corruptReplay", "movedFolder", "cardFolderGone", "backupFolderGone"])
    func journalRecoveryUsesOnlyReviewedFreshFolders(scenario: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "fresh-recovery")
            defer { f.cleanup() }
            let clip = Data(repeating: 37, count: 9 * 1024 * 1024 + 17)
            try f.write(clip, to: "DCIM/A.mov")
            let url = f.root.appendingPathComponent("history.json")
            let stride = 4 * 1024 * 1024
            let prefixBlocks = scenario == "corruptReplay" ? 2 : 1
            let parentID: UUID
            let old: URL
            do {
                let store = TransferJournal(fileURL: url)
                let token = UUID()
                parentID = try store.enqueue(sourceURL: f.source, destinationURLs: f.destinations,
                    verificationMode: .standard, cameraSettings: .init(), reportSettings: .init())
                try store.markRunning(id: parentID, operationID: token, reserveOutputFolders: true)
                let running = try #require(store.records.first)
                let bound = store.reviewingSource(running.runCameraSettings, id: parentID, operationID: token, savePrefixes: true)
                let restored = try JSONDecoder().decode(CameraLabelSettings.self, from: JSONEncoder().encode(bound))
                #expect(restored.savePrefix == nil && restored.readPrefix == nil)
                let clipName = f.destinations[0].appendingPathComponent("SOURCE/DCIM/A.mov")
                var hooks = DestinationWriter.FanOutHooks()
                hooks.forceDirectFinalPublication = { _ in true }
                hooks.checkpointStride = Int64(stride)
                hooks.beforeWrite = { index, _, block in
                    if index == 0 && block == prefixBlocks { throw POSIXError(.EIO) }
                }
                let history = try Data(contentsOf: url)
                let failed = try await f.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: bound, progressCallback: { _ in }, onFileResult: nil)
                #expect(!f.verdict(for: failed, settings: bound).success)
                // Plant: rewrite all of History for every recovery point.
                #expect(try Data(contentsOf: url) == history)
                #expect(!FileManager.default.fileExists(atPath: clipName.path))
                old = try heldCopy(of: clipName)
                #expect(try Data(contentsOf: old) == clip.prefix(stride * prefixBlocks))
                // Leave the row running. The next journal must restore it as interrupted.
            }
            let store = TransferJournal(fileURL: url)
            let parent = try #require(store.records.first)
            #expect(parent.state == .interrupted && parent.offersFreshRecovery)
            // Plant: let a half copy that was moved aside go on hiding Retry.
            #expect(!parent.partialMayHoldClipName && !parent.recoversInNewFolders)
            var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(parent)) as? [String: Any])
            let encoded = try #require(saved["prefixHints"] as? String)
            let decoded = try #require(Data(base64Encoded: encoded))
            var points = try #require(JSONSerialization.jsonObject(with: decoded) as? [[String: Any]])
            var ticket = try #require(points[0]["ticket"] as? [String: Any])
            #expect(ticket.removeValue(forKey: "heldAs") != nil)
            points[0]["ticket"] = ticket
            saved["prefixHints"] = try JSONSerialization.data(withJSONObject: points).base64EncodedString()
            let crashed = try JSONDecoder().decode(LocalTransferRecord.self, from: JSONSerialization.data(withJSONObject: saved))
            #expect(crashed.offersFreshRecovery && crashed.partialMayHoldClipName)
            let revision = parent.revision ?? 0
            #expect(throws: (any Error).self) {
                try store.requeue(id: parent.id, recoverInNewFolders: true, expectedRevision: revision &+ 1)
            }
            // Plant: open either file with the writer's opener, which makes folders.
            if scenario == "cardFolderGone" || scenario == "backupFolderGone" {
                let folder = scenario == "cardFolderGone" ? f.source.appendingPathComponent("DCIM") : old.deletingLastPathComponent()
                try FileManager.default.removeItem(at: folder)
                #expect(throws: (any Error).self) {
                    try store.requeue(id: parent.id, recoverInNewFolders: true, expectedRevision: revision)
                }
                #expect(!FileManager.default.fileExists(atPath: folder.path))
                #expect(store.records.count == 1)
                return
            }
            if scenario == "changed" {
                try f.write(Data([1]), to: "DCIM/A.mov")
                #expect(throws: (any Error).self) {
                    try store.requeue(id: parent.id, recoverInNewFolders: true, expectedRevision: revision)
                }
                #expect(store.records.count == 1)
                return
            }
            let child = try store.requeue(id: parent.id, recoverInNewFolders: scenario != "normal", expectedRevision: revision)
            let retry = try #require(store.records.first)
            #expect(retry.retryOf == parentID && retry.id == child)
            if scenario == "normal" {
                #expect(retry.outputReservation?.components == parent.outputReservation?.components)
                return
            }
            #expect(retry.outputReservation == nil && retry.recoversInNewFolders)
            #expect(throws: (any Error).self) {
                try store.requeue(id: parent.id, recoverInNewFolders: true, expectedRevision: revision)
            }
            let token = UUID()
            if scenario == "replaced" {
                try Data([1]).write(to: old, options: .atomic)
                // Plant: refuse without a reason. The card was never read, yet
                // no later retry of this attempt could clear it.
                let refusal = #expect(throws: (any Error).self) {
                    try store.markRunning(id: child, operationID: token, reserveOutputFolders: true)
                }
                #expect((refusal as NSError?)?.userInfo[ResultFailureReason.userInfoKey] as? String
                    == ResultFailureReason.earlierCopyUnusable.rawValue)
                #expect(store.records.first?.state == .queued)
                return
            }
            try store.markRunning(id: child, operationID: token, reserveOutputFolders: true)
            let running = try #require(store.records.first)
            #expect(running.outputReservation?.components != parent.outputReservation?.components)
            let bound = store.reviewingSource(running.runCameraSettings, id: child, operationID: token)
            if scenario == "movedFolder" {
                let folder = old.deletingLastPathComponent().deletingLastPathComponent()
                try FileManager.default.moveItem(at: folder, to: folder.appendingPathExtension("moved"))
                let failed = try await f.pipeline(hooks: .init()).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: bound, progressCallback: { _ in }, onFileResult: nil)
                #expect(failed.results.count == 2 && !failed.results.contains(where: \.success))
                #expect(failed.results.allSatisfy { $0.failureReason == ResultFailureReason.earlierCopyUnusable.rawValue })
                return
            }
            if scenario == "corruptReplay" {
                // Keep the same inode and length. Only the digest can catch this.
                let file = try FileHandle(forWritingTo: old)
                try file.write(contentsOf: Data([0]))
                try file.close()
                let damaged = try Data(contentsOf: old)
                var hooks = DestinationWriter.FanOutHooks()
                hooks.forceDirectFinalPublication = { _ in true }
                hooks.checkpointStride = Int64(stride)
                let failed = try await f.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: bound, progressCallback: { _ in }, onFileResult: nil)
                #expect(failed.liveEvidence == nil)
                #expect(failed.results.count == 2 && !failed.results.contains(where: \.success))
                #expect(failed.results.allSatisfy { $0.failureReason == ResultFailureReason.earlierCopyUnusable.rawValue })
                #expect(try Data(contentsOf: old) == damaged)
                for destination in f.destinations {
                    let root = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: destination, settings: bound)
                    let partial = try Data(contentsOf: heldCopy(of: root.appendingPathComponent("DCIM/A.mov")))
                    #expect(partial == damaged.prefix(stride))
                    let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    let marker = try #require(files.first { TransferStatusMarker.hasExactName($0.lastPathComponent) })
                    #expect(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent) == .incomplete)
                }

                // Simulate a second exit before recording the failed operation.
                let snapshot = f.root.appendingPathComponent("snapshot.json")
                try FileManager.default.copyItem(at: url, to: snapshot)
                let points = f.root.appendingPathComponent(".history.json.recovery-points")
                if FileManager.default.fileExists(atPath: points.path) {
                    try FileManager.default.copyItem(at: points, to: f.root.appendingPathComponent(".snapshot.json.recovery-points"))
                }
                let reopened = TransferJournal(fileURL: snapshot)
                let interrupted = try #require(reopened.records.first(where: { $0.id == child }))
                #expect(interrupted.state == .interrupted)
                #expect(!interrupted.offersFreshRecovery)
                #expect(throws: (any Error).self) {
                    try reopened.requeue(id: child, recoverInNewFolders: true, expectedRevision: interrupted.revision ?? 0)
                }
                return
            }
            if scenario == "differentRoll" {
                try f.write(Data([2]), to: "DCIM/B.mov")
                await #expect(throws: (any Error).self) {
                    try await f.pipeline(hooks: .init()).performFileOperation(sourceURL: f.source,
                        destinationURLs: f.destinations, verificationMode: .standard,
                        settings: bound, progressCallback: { _ in }, onFileResult: nil)
                }
                return
            }
            let reads = Mutex(0)
            var hooks = DestinationWriter.FanOutHooks()
            hooks.sourceDidRead = { _, block in reads.withLock { $0 += block.count }; return block }
            let result = try await f.pipeline(hooks: hooks).performFileOperation(
                sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                settings: bound, progressCallback: { _ in }, onFileResult: nil)
            #expect(reads.withLock { $0 } == clip.count - stride)
            #expect(result.results.count == 2 && result.liveEvidence != nil)
            for row in result.results {
                #expect(row.verificationResult?.isValid == true && row.destinationURL != old)
                #expect(try Data(contentsOf: row.destinationURL) == clip)
            }
            #expect(try Data(contentsOf: old) == clip.prefix(stride * prefixBlocks))
        }
    }

    @Test(arguments: [OffloadBuffering.adaptive, .readAhead, .independent, .cascade])
    func devicePolicyRequiresStandardFanOutAndBoundsPayload(policy: OffloadBuffering) throws {
        for mode in VerificationMode.allCases {
            #expect(policy.eligible(mode: mode, destinations: 1) == .ordinary)
            #expect(policy.eligible(mode: mode, destinations: 2) == (mode == .standard ? policy : .ordinary))
        }
        #if os(macOS)
        #expect(policy.copyWorkers(16) == 4)
        #else
        #expect(policy.copyWorkers(16) == 2)
        #endif
        #expect(policy.copyWorkers(1) == 1)
        #expect(OffloadBuffering.ordinary.copyWorkers(16) == 16)
        var settings = CameraLabelSettings()
        settings.offloadBuffering = policy
        let encoded = try JSONEncoder().encode(settings)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("offloadBuffering"))
        #expect(try JSONDecoder().decode(CameraLabelSettings.self, from: encoded).offloadBuffering == .ordinary)
    }

    // Plant: cap the workers before finding out which roots opened.
    @Test(arguments: [OffloadBuffering.adaptive, .readAhead, .independent, .cascade])
    func missingBackupRestoresOrdinaryCopyWorkers(policy: OffloadBuffering) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "missing-root")
            defer { f.cleanup() }
            try f.write(Data([1, 2, 3]), to: "roll.mov")
            let missing = f.destinations[1]
            let engine = TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                concurrency: { TransferConcurrencySettings(copyWorkers: 12, verifyWorkers: 2) },
                destinationSetupHook: { if $0 == missing { throw POSIXError(.ENOTCONN) } })
            var settings = CameraLabelSettings()
            settings.offloadBuffering = policy
            let result = try await engine.performFileOperation(
                sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(result.concurrency?.copyWorkers == 12)
            #expect(result.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == 1)
            #expect(result.results.filter { !$0.success }.count == 1)
            #expect(result.liveEvidence == nil)
            #expect(!f.verdict(for: result, settings: settings).success)
        }
    }

    /// Every backup drops out while the next block is being read, and that
    /// read fails too. Plant: leave the loop without looking at the read.
    @Test(arguments: [OffloadBuffering.readAhead, .independent])
    func aCardErrorSurvivesTheLastBackupDroppingOut(_ policy: OffloadBuffering) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "last-backup-card-error")
            defer { f.cleanup() }
            try f.write(Data(repeating: 65, count: 12 * 1024 * 1024), to: "roll.mxf")
            let reads = Mutex(0), secondReadStarted = Mutex(false)
            var settings = CameraLabelSettings()
            settings.offloadBuffering = policy
            let op = try await f.pipeline(hooks: .init(
                sourceDidRead: { _, data in
                    guard reads.withLock({ $0 += 1; return $0 }) == 2 else { return data }
                    secondReadStarted.withLock { $0 = true }
                    // Both backups fail before the card error arrives.
                    try? await Task.sleep(for: .milliseconds(200))
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [
                        ResultFailureReason.userInfoKey: ResultFailureReason.sourceReadFailed.rawValue])
                },
                beforeWrite: { _, _, _ in
                    for _ in 0..<200 where !secondReadStarted.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
                    throw POSIXError(.ENOTCONN)
                })).performFileOperation(
                sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(secondReadStarted.withLock { $0 })
            #expect(op.results.count == 2)
            #expect(op.results.allSatisfy { !$0.success && $0.failureReason == "sourceReadFailed" })
        }
    }

    /// Plant: drop a real card error because the run was stopping anyway.
    @Test(arguments: [OffloadBuffering.readAhead, .independent])
    func aCardErrorSurvivesCancellation(_ policy: OffloadBuffering) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "cancel-card-error")
            defer { f.cleanup() }
            try f.write(Data(repeating: 65, count: 12 * 1024 * 1024), to: "roll.mxf")
            let reads = Mutex(0), secondReadStarted = Mutex(false), stopping = Mutex(false)
            let reasons = Mutex<[String?]>([])
            var settings = CameraLabelSettings()
            settings.offloadBuffering = policy
            do {
                _ = try await f.pipeline(hooks: .init(
                    sourceDidRead: { _, data in
                        guard reads.withLock({ $0 += 1; return $0 }) == 2 else { return data }
                        secondReadStarted.withLock { $0 = true }
                        for _ in 0..<200 where !stopping.withLock({ $0 }) { usleep(10_000) }
                        // The stop is handled before the card error arrives.
                        usleep(200_000)
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [
                            ResultFailureReason.userInfoKey: ResultFailureReason.sourceReadFailed.rawValue])
                    },
                    beforeWrite: { _, _, _ in
                        for _ in 0..<200 where !secondReadStarted.withLock({ $0 }) { try await Task.sleep(for: .milliseconds(10)) }
                        stopping.withLock { $0 = true }
                        throw CancellationError()
                    })).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: settings, progressCallback: { _ in },
                    onFileResult: { row in reasons.withLock { $0.append(row.failureReason) } })
                Issue.record("Cancelled transfer returned a result")
            } catch is CancellationError {}
            #expect(secondReadStarted.withLock { $0 } && stopping.withLock { $0 })
            #expect(reasons.withLock { $0 } == ["sourceReadFailed", "sourceReadFailed"])
        }
    }

    // Exercise the same nonpersistent choice that the app applies at start.
    // No lab-only writer switch or observer activates the optimization here.
    // Cascading deliberately waits for a verified primary. No read-ahead
    // requirement applies to that single writer or to a lone follower.
    @Test(arguments: ["verified", "primaryFailed", "secondaryFailed"])
    func cascadeWaitsForPrimaryProof(scenario: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "primary-proof")
            defer { f.cleanup() }
            try f.write(Data(repeating: 65, count: 4 * 1024 * 1024 + 7), to: "roll.mxf")
            let proof = Mutex(false)
            let secondaryWrites = Mutex(0)
            let hooks = DestinationWriter.FanOutHooks(beforeWrite: { lane, _, _ in
                if lane == 0 {
                    if scenario == "primaryFailed" { throw POSIXError(.ENOSPC) }
                } else {
                    // Without a first backup to wait for, the card feeds it.
                    if scenario != "primaryFailed" { #expect(proof.withLock { $0 }) }
                    secondaryWrites.withLock { $0 += 1 }
                    if scenario == "secondaryFailed" { throw POSIXError(.ENOTCONN) }
                }
            })
            var settings = CameraLabelSettings()
            settings.offloadBuffering = .cascade
            let op = try await f.pipeline(hooks: hooks).performFileOperation(
                sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: { row in
                    if row.destinationURL.path.contains("/DEST_A/"), row.success, row.verificationResult?.isValid == true {
                        proof.withLock { $0 = true }
                    }
                })
            #expect(proof.withLock { $0 } == (scenario != "primaryFailed"))
            #expect(secondaryWrites.withLock { $0 } > 0)
            #expect(f.verdict(for: op, settings: settings).success == (scenario == "verified"))
        }
    }

    // Model a same-name remount after readback, while a follower is
    // consuming the verified primary. The original descriptor may still
    // work and a directory scan by name alone sees identical bytes.
    @Test func cascadeWithdrawsPrimaryProofWhenTheMountIsReplaced() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "relay-remount")
            defer { f.cleanup() }
            let clip = Data(repeating: 0x33, count: 9 * 1024 * 1024 + 17)
            try f.write(clip, to: "roll.mov")
            let primary = f.destinations[0]
            let detached = f.root.appendingPathComponent("OLD")
            let proof = Mutex(false)
            let replaced = Mutex(false)
            let hooks = DestinationWriter.FanOutHooks(beforeWrite: { lane, _, block in
                guard lane == 1, block == 1 else { return }
                #expect(proof.withLock { $0 })
                try FileManager.default.moveItem(at: primary, to: detached)
                try FileManager.default.copyItem(at: detached, to: primary)
                replaced.withLock { $0 = true }
            })
            var settings = CameraLabelSettings()
            settings.offloadBuffering = .cascade
            let op = try await f.pipeline(hooks: hooks).performFileOperation(
                sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: { row in
                    if row.destinationURL.path.contains("/DEST_A/"), row.success, row.verificationResult?.isValid == true {
                        proof.withLock { $0 = true }
                    }
                })
            #expect(replaced.withLock { $0 })
            let original = try #require(op.results.first { $0.destinationURL.path.contains("/DEST_A/") })
            #expect(!original.success)
            #expect(op.liveEvidence == nil)
            #expect(!f.verdict(for: op, settings: settings).success)
            for root in [primary, detached] {
                #expect(try Data(contentsOf: root.appendingPathComponent("SOURCE/roll.mov")) == clip)
            }
        }
    }

    // Both files can be byte-identical even when the card has gone away.
    // A verified relay never substitutes for the final source check.
    @Test func cascadeStillRequiresCardAfterRelayStarts() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "relay-card-loss")
            defer { f.cleanup() }
            let clip = Data(repeating: 0x48, count: 9 * 1024 * 1024 + 17)
            try f.write(clip, to: "roll.mov")
            let removed = Mutex(false)
            let hooks = DestinationWriter.FanOutHooks(beforeWrite: { lane, _, block in
                guard lane == 1, block == 1 else { return }
                try FileManager.default.moveItem(at: f.source, to: f.root.appendingPathComponent("REMOVED"))
                removed.withLock { $0 = true }
            })
            var settings = CameraLabelSettings()
            settings.offloadBuffering = .cascade
            do {
                _ = try await f.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: settings, progressCallback: { _ in }, onFileResult: nil)
                Issue.record("Expected source read failure after the card disappeared")
            } catch {
                let reason = (error as NSError).userInfo[ResultFailureReason.userInfoKey] as? String
                #expect(reason == ResultFailureReason.sourceReadFailed.rawValue)
            }
            #expect(removed.withLock { $0 })
            for root in f.destinations {
                #expect(try Data(contentsOf: root.appendingPathComponent("SOURCE/roll.mov")) == clip)
            }
        }
    }

    @Test(arguments: [OffloadBuffering.adaptive, .readAhead, .independent], ["ok", "lane", "read", "cancel"])
    func bufferedRunReadsOnceAndNeverPromotesFailures(policy: OffloadBuffering, scenario: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "buffered")
            defer { f.cleanup() }
            let block = AdaptiveWriteWindow.chunkLimit
            let payload = Data(repeating: 0x25, count: block) + Data(repeating: 0x71, count: block + 17)
            try f.write(payload, to: "roll.mxf")
            let reads = Mutex(0)
            let writes = Mutex([Int: [Int]]())
            let waiting = Mutex(0)
            let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, data in
                let count = reads.withLock { value in value += data.count; return value }
                if scenario == "read", count > block { throw POSIXError(.EIO) }
                return data
            }, beforeWrite: { lane, _, chunk in
                writes.withLock { $0[lane, default: []].append(chunk) }
                if chunk == 0 && scenario != "read" {
                    // Ordinary copying cannot reach the second read until this
                    // first write returns. Force observable overlap without a
                    // timing-based speed assertion.
                    for _ in 0..<200 where reads.withLock({ $0 }) < 2 * block {
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    #expect(reads.withLock { $0 } >= 2 * block)
                    if scenario == "cancel" {
                        waiting.withLock { $0 += 1 }
                        defer { waiting.withLock { $0 -= 1 } }
                        try await Task.sleep(for: .seconds(8))
                    }
                }
                if scenario == "lane", lane == 1, chunk == 1 { throw POSIXError(.ENOTCONN) }
            }, forceDirectFinalPublication: { _ in true })
            var settings = CameraLabelSettings()
            settings.offloadBuffering = policy
            let engine = f.pipeline(hooks: hooks)
            let source = f.source, backups = f.destinations, request = settings
            let run = Task {
                try await engine.performFileOperation(sourceURL: source, destinationURLs: backups,
                    verificationMode: .standard, settings: request, progressCallback: { _ in }, onFileResult: nil)
            }
            if scenario == "cancel" {
                for _ in 0..<300 where waiting.withLock({ $0 }) < 2 {
                    try await Task.sleep(for: .milliseconds(10))
                }
                #expect(waiting.withLock { $0 } == 2)
                run.cancel()
                do {
                    _ = try await run.value
                    Issue.record("Cancelled transfer returned a result")
                } catch is CancellationError {}
                #expect(waiting.withLock { $0 } == 0)
                for destination in backups {
                    let root = SafetyValidator.resolvedDestinationRoot(source: source, destination: destination, settings: request)
                    let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    let marker = try #require(files.first { TransferStatusMarker.hasExactName($0.lastPathComponent) })
                    #expect(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent) == .incomplete)
                }
                return
            }
            let operation = try await run.value
            #expect(f.verdict(for: operation, settings: request).success == (scenario == "ok"))
            #expect((operation.liveEvidence != nil) == (scenario == "ok"))
            let successful = operation.results.filter { $0.success && $0.verificationResult?.isValid == true }
            #expect(successful.count == (scenario == "ok" ? 2 : scenario == "lane" ? 1 : 0))
            for row in successful { #expect(try Data(contentsOf: row.destinationURL) == payload) }
            if scenario != "read" {
                #expect(reads.withLock { $0 } == payload.count)
                #expect(writes.withLock { $0[0] } == [0, 1, 2])
                #expect(writes.withLock { $0[1] } == (scenario == "lane" ? [0, 1] : [0, 1, 2]))
            }
        }
    }
    #endif

    #if DEBUG && BITMATCH_EXPERIMENTAL_DIT
    @Test func windowTracksMeasuredSkewButNeverExceedsItsMemoryLimit() throws {
        var window = AdaptiveWriteWindow()
        for _ in 0..<20 { window.observe(seconds: [0.1, 0.4, 0.5], lostLane: false) }
        #expect(window.depth == 4)
        let data = Data(repeating: 0x47, count: AdaptiveWriteWindow.chunkLimit)
        #expect(throws: (any Error).self) { try window.take(data + Data([0]), last: false, lanes: 2) }
        #expect(window.isDrained)
        for _ in 0..<3 { #expect(try window.take(data, last: false, lanes: 2) == nil) }
        let full = try window.take(data, last: false, lanes: 2)
        #expect(full?.reduce(0) { $0 + $1.count } == AdaptiveWriteWindow.byteLimit)
        window.observe(seconds: [0.11, 0.12], lostLane: false)
        #expect(window.depth == 3)
        #expect(try window.take(data, last: false, lanes: 1)?.count == 1)
        window.observe(seconds: [0.01, 0.24], lostLane: true)
        #expect(window.depth == 1)
    }

    @Test(arguments: [false, true])
    func adaptiveDrivesPreserveOrderAndDrainFailedLanes(direct: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "window")
            defer { f.cleanup() }
            let third = f.root.appendingPathComponent("THIRD")
            try FileManager.default.createDirectory(at: third, withIntermediateDirectories: false)
            let backups = f.destinations + [third]
            let clip = "DCIM/clip.mxf"
            var bytes = Data()
            for n in 1...5 { bytes.append(Data(repeating: UInt8(n), count: AdaptiveWriteWindow.chunkLimit)) }
            bytes.append(Data([9, 10, 11]))
            try f.write(bytes, to: clip)
            let samples = Mutex<[AdaptiveWriteWindow.Sample]>([])
            let reads = Mutex(0)
            let sequence = Mutex([Int: [Int]]())
            var hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, data in
                reads.withLock { $0 += data.count }
                return data
            }, beforeWrite: { lane, _, chunk in
                sequence.withLock { $0[lane, default: []].append(chunk) }
                if lane == 1 && chunk == 0 {
                    // A fast target must progress before the slow one finishes.
                    // Bound the wait so a regression fails instead of deadlocking.
                    for _ in 0..<250 {
                        if sequence.withLock({ $0[0]?.contains(1) == true }) { return }
                        try await Task.sleep(for: .milliseconds(10))
                    }
                    Issue.record("Fast drive did not write its second chunk independently")
                }
                if lane == 1 && chunk == 1 { throw POSIXError(.ENOTCONN) }
            }, forceDirectFinalPublication: { _ in direct })
            hooks.experimentalWindow = { sample in samples.withLock { $0.append(sample) } }
            let result = try await f.pipeline(hooks: hooks).performFileOperation(
                sourceURL: f.source, destinationURLs: backups, verificationMode: .standard,
                settings: .init(), progressCallback: { _ in }, onFileResult: nil)
            let windows = samples.withLock { $0 }
            #expect(windows.first?.chunks == 2)
            #expect(windows.first?.destinations == 3)
            #expect(windows.dropFirst().first?.chunks == 1)
            #expect(windows.allSatisfy { $0.bytes <= AdaptiveWriteWindow.byteLimit })
            #expect(windows.flatMap { Array($0.firstIndex..<($0.firstIndex + $0.chunks)) } == Array(0..<6))
            #expect(reads.withLock { $0 } == bytes.count)
            #expect(sequence.withLock { $0[1] } == [0, 1])
            let dropped = SafetyValidator.resolvedDestinationRoot(
                source: f.source, destination: backups[1], settings: .init())
            let partial = dropped.appendingPathComponent(clip)
            if direct {
                let files = try FileManager.default.contentsOfDirectory(at: dropped, includingPropertiesForKeys: nil)
                let marker = try #require(files.first { TransferStatusMarker.hasExactName($0.lastPathComponent) })
                #expect(TransferStatusMarker.validatedStatus(at: marker, relativePath: marker.lastPathComponent) == .incomplete)
                #expect(try Data(contentsOf: heldCopy(of: partial)) == bytes.prefix(AdaptiveWriteWindow.chunkLimit))
            }
            #expect(!FileManager.default.fileExists(atPath: partial.path))
            #expect(result.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == 2)
            #expect(result.results.filter { !$0.success }.count == 1)
            for index in [0, 2] {
                #expect(sequence.withLock { $0[index] } == Array(0..<6))
                let root = SafetyValidator.resolvedDestinationRoot(
                    source: f.source, destination: backups[index], settings: .init())
                let output = try Data(contentsOf: root.appendingPathComponent(clip))
                #expect(SHA256.hash(data: output) == SHA256.hash(data: bytes))
            }
            #expect(try Data(contentsOf: f.source.appendingPathComponent(clip)) == bytes)
        }
    }

    @Test func cancellingTheTaskDuringAWindowStopsBothLanesAfterOneWrite() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "window-task-cancel")
            defer { f.cleanup() }
            let block = AdaptiveWriteWindow.chunkLimit
            try f.write(Data(repeating: 0x57, count: block * 2 + 91), to: "clip.mxf")
            let outputs = try f.destinations.enumerated().map { index, url in
                DestinationWriter.FanOutDestination(index: index,
                    root: try PinnedDestinationDirectory.open(destination: url, rootComponents: [],
                        createMissing: false, forceDirectFinalPublication: true))
            }
            let parked = Mutex(Set<Int>())
            let bytes = Mutex([Int: Int]())
            let chunks = Mutex([Int: [Int]]())
            let work = Task {
                var hooks = DestinationWriter.FanOutHooks(beforeWrite: { index, _, chunk in
                    chunks.withLock { $0[index, default: []].append(chunk) }
                    if chunk == 1 {
                        parked.withLock { _ = $0.insert(index) }
                        // Even a hook which swallows cancellation cannot allow
                        // a syscall on the second chunk.
                        try? await Task.sleep(for: .seconds(30))
                    }
                })
                hooks.experimentalWindow = { _ in }
                try await DestinationWriter.copyAllSafelyFanOut(
                    from: f.source, toPinnedRoots: outputs, verificationMode: .standard,
                    workers: 1, checksumService: ChecksumEngine.shared,
                    preEnumeratedFiles: [f.source.appendingPathComponent("clip.mxf")],
                    hooks: hooks, onIOBytes: { lane, _, phase, count, _, _ in
                        if case .writing = phase { bytes.withLock { $0[lane, default: 0] += count } }
                    },
                    onProgress: { _, _, _, _ in Issue.record("Cancelled file was published") },
                    onError: { _, _, _ in Issue.record("Cancellation became a drive error") })
            }
            for _ in 0..<1000 {
                if parked.withLock({ $0.count == 2 }) || Task.isCancelled { break }
                try? await Task.sleep(for: .milliseconds(10))
            }
            work.cancel()
            do {
                try await work.value
                Issue.record("Expected cancellation")
            } catch is CancellationError {}
            #expect(parked.withLock { $0 } == Set([0, 1]))
            for index in [0, 1] {
                #expect(chunks.withLock { $0[index] } == [0, 1])
                #expect(bytes.withLock { $0[index] } == block)
                let url = try heldCopy(of: f.destinations[index].appendingPathComponent("clip.mxf"))
                #expect(try Data(contentsOf: url).count == block)
            }
        }
    }

    @Test func cancellationInsideWindowDrainsWritersAndPreservesIncompleteMarkers() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "window-cancel")
            defer { f.cleanup() }
            try f.write(Data(repeating: 0x3C, count: 2 * AdaptiveWriteWindow.chunkLimit + 1), to: "clip.mxf")
            // This is a lane throwing, distinct from parent Task cancellation.
            // Its sibling can finish this window, but no later one may start.
            var hooks = DestinationWriter.FanOutHooks(beforeWrite: { lane, _, chunk in
                if lane == 0 && chunk == 1 { throw CancellationError() }
            }, forceDirectFinalPublication: { _ in true })
            hooks.experimentalWindow = { _ in }
            do {
                _ = try await f.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: f.source, destinationURLs: f.destinations, verificationMode: .standard,
                    settings: .init(), progressCallback: { _ in }, onFileResult: nil)
                Issue.record("Expected cancellation to propagate")
            } catch is CancellationError {}
            for (lane, backup) in f.destinations.enumerated() {
                let root = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: backup, settings: .init())
                let partial = try Data(contentsOf: heldCopy(of: root.appendingPathComponent("clip.mxf")))
                let expected = (lane == 0 ? 1 : 2) * AdaptiveWriteWindow.chunkLimit
                #expect(partial == Data(repeating: 0x3C, count: expected))
                let statuses = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                    .filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
                #expect(statuses.count == 1)
                for url in statuses {
                    #expect(TransferStatusMarker.validatedStatus(at: url, relativePath: url.lastPathComponent) == .incomplete)
                }
            }
        }
    }
    #endif

    #if canImport(Darwin)
    @Test func negativeDeviceNumberPreservesIdentityWithoutTrapping() {
        var info = stat()
        info.st_dev = -1
        let identity = VerifiedFileIdentity(info)
        #expect(identity.device == UInt64.max)
        info.st_dev = 1
        #expect(VerifiedFileIdentity(info).device != identity.device)
    }
    #endif

    @Test func cancellationDoesNotDiscardAConcurrentDriveErrorOrLeaveTemps() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "cancel-with-drive-error")
            defer { f.cleanup() }
            try f.write(Data([3, 4]), to: "clip.mov")
            let outputs = try f.destinations.enumerated().map { offset, url in
                DestinationWriter.FanOutDestination(index: offset,
                    root: try PinnedDestinationDirectory.open(destination: url, rootComponents: [], createMissing: false))
            }
            let failed = Mutex([Int]())
            do {
                try await DestinationWriter.copyAllSafelyFanOut(
                    from: f.source, toPinnedRoots: outputs, verificationMode: .standard,
                    workers: 1, checksumService: ChecksumEngine.shared,
                    preEnumeratedFiles: [f.source.appendingPathComponent("clip.mov")],
                    hooks: .init(beforeWrite: { index, _, _ in
                        if index == 0 { throw CancellationError() }
                        try await Task.sleep(for: .milliseconds(40))
                        throw POSIXError(.EIO)
                    }),
                    onProgress: { _, _, _, _ in Issue.record("Published after cancellation") },
                    onError: { index, _, _ in failed.withLock { $0.append(index) } })
                Issue.record("Expected cancellation")
            } catch is CancellationError {}
            #expect(failed.withLock { $0 } == [1])
            for url in f.destinations {
                let contents = try FileManager.default.contentsOfDirectory(atPath: url.path)
                #expect(contents.isEmpty)
            }
        }
    }

    @Test func threeBackupsShareOneReadAndOnlyTheFailedDriveNeedsNewWrites() async throws {
        try await FileOperationsTestLock.shared.run {
            let f = try FanOutFixture(name: "mixed-speeds")
            defer { f.cleanup() }
            let third = f.root.appendingPathComponent("DEST_C")
            try FileManager.default.createDirectory(at: third, withIntermediateDirectories: false)
            let backups = f.destinations + [third]
            let clip = "DCIM/100CAM/clip.bin"
            let content = Data(repeating: 0x37, count: 8 * 1024 * 1024) + Data([0x42, 0x11])
            try f.write(content, to: clip)
            let bytesRead = Mutex(0)
            let writes = Mutex([Int: Int]())
            let settings = CameraLabelSettings()
            let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, chunk in
                bytesRead.withLock { $0 += chunk.count }
                return chunk
            }, beforeWrite: { index, _, chunk in
                // No timing assertions. A delayed writer fails during the clip.
                if index == 1 {
                    try await Task.sleep(for: .milliseconds(15))
                    if chunk == 1 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
                }
            })
            let initial = try await f.pipeline(hooks: hooks).performFileOperation(
                sourceURL: f.source, destinationURLs: backups, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(bytesRead.withLock { $0 } == content.count)
            #expect(initial.results.filter(\.success).count == 2)
            #expect(initial.results.filter { !$0.success }.count == 1)
            let retry = try await f.pipeline(hooks: .init(beforeWrite: { index, _, _ in
                writes.withLock { $0[index, default: 0] += 1 }
            })).performFileOperation(sourceURL: f.source, destinationURLs: backups, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(retry.results.count == 3)
            #expect(retry.results.allSatisfy { $0.success })
            #expect(Set(writes.withLock { $0.keys }) == [1])
            for backup in backups {
                let root = SafetyValidator.resolvedDestinationRoot(source: f.source, destination: backup, settings: settings)
                #expect(try Data(contentsOf: root.appendingPathComponent(clip)) == content)
            }
            #expect(try Data(contentsOf: f.source.appendingPathComponent(clip)) == content)
        }
    }

    /// The capability words decide hard-link support only when the volume
    /// marks the bit valid; a local APFS folder answers yes and the reply
    /// struct parses on this machine.
    @Test func hardLinkSupportReadsTheFormatCapabilityWordsAndAPFSAnswersYes() throws {
        let bit = UInt32(VOL_CAP_FMT_HARDLINKS)
        #expect(PinnedDestinationDirectory.hardLinkSupport(validFormatBits: bit, formatCapabilities: bit) == true)
        #expect(PinnedDestinationDirectory.hardLinkSupport(validFormatBits: bit, formatCapabilities: 0) == false)
        #expect(PinnedDestinationDirectory.hardLinkSupport(validFormatBits: 0, formatCapabilities: bit) == nil,
                "a volume that does not mark the bit valid has not answered")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("bitmatch-hardlink-cap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fd = Darwin.open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        #expect(fd >= 0)
        defer { _ = Darwin.close(fd) }
        #expect(PinnedDestinationDirectory.hardLinkSupport(directoryFD: fd) == true)
        #expect(PinnedDestinationDirectory.hardLinkSupport(directoryFD: -1) == nil)
        #expect(try PinnedDestinationDirectory.fileSystemType(directoryFD: fd) == "apfs")
    }

    /// FAT always publishes directly. SMB does only when the volume itself
    /// says it cannot hard link: an unknown answer or a "yes" keeps the link
    /// path. Any other filesystem links, whatever it says, unless forced.
    @Test func directPublicationDecisionTable() {
        let decide = PinnedDestinationDirectory.publishesDirectly
        for answer: Bool? in [true, false, nil] {
            #expect(decide("exfat", answer, false), "exfat \(String(describing: answer))")
            #expect(decide("apfs", answer, true), "forced \(String(describing: answer))")
            #expect(decide("smbfs", answer, true), "forced smbfs \(String(describing: answer))")
        }
        #expect(decide("smbfs", false, false))
        #expect(!decide("smbfs", nil, false))
        #expect(!decide("smbfs", true, false))
        #expect(!decide("apfs", false, false))
        #expect(!decide("apfs", nil, false))
        // iOS reports an external FAT or exFAT drive as "lifs". It is
        // measured like SMB: direct only on an explicit "cannot hard link".
        #expect(decide("lifs", false, false))
        #expect(!decide("lifs", nil, false))
        #expect(!decide("lifs", true, false))
    }

    @Test
    func copyStageStartsBeforeFirstLargeFileFinishes() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "copy-stage-before-result")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x41, count: 4 * 1024 * 1024 + 1), to: "clip.bin")
            let updates = Mutex<[OperationProgress]>([])
            _ = try await fixture.pipeline(hooks: .init()).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: CameraLabelSettings(),
                progressCallback: { update in updates.withLock { $0.append(update) } },
                onFileResult: nil
            )
            let stages = updates.withLock { $0 }
            #expect(stages.first?.currentStage == .preparing)
            #expect(stages.contains {
                $0.currentStage == .copying && $0.filesProcessed == 0
                    && $0.perDestinationCompleted == [0, 0]
            })
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func liveIOCountsRealWritesAndReadbackWithoutChangingTheVerdict() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "live-io")
            defer { fixture.cleanup() }
            let bytes = Data(repeating: 0x42, count: 4 * 1024 * 1024 + 37)
            try fixture.write(bytes, to: "clip.bin")
            let updates = Mutex<[TransferIOProgress]>([])
            let settings = CameraLabelSettings()
            let pipeline = fixture.pipeline(hooks: .init())
            let operation = try await pipeline.performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: settings,
                estimatedTotalBytes: Int64(bytes.count),
                progressCallback: { _ in },
                ioProgressCallback: { update in updates.withLock { $0.append(update) } },
                onFileResult: nil
            )
            let snapshots = updates.withLock { $0 }
            let latest = try #require(snapshots.max(by: { $0.sequence < $1.sequence }))
            #expect(latest.destinations.count == 2)
            #expect(latest.destinations.allSatisfy {
                $0.writtenBytes == Int64(bytes.count) && $0.readbackBytes == Int64(bytes.count)
            })
            #expect(operation.results.count == 2)
            #expect(operation.results.allSatisfy { $0.success })
            #expect(try Data(contentsOf: fixture.source.appendingPathComponent("clip.bin")) == bytes)

            // Reuse independently reads the existing destination, but writes
            // no new media bytes and must not inflate the copy-speed line.
            let reusedUpdates = Mutex<[TransferIOProgress]>([])
            let reused = try await fixture.pipeline(hooks: .init()).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: settings,
                estimatedTotalBytes: Int64(bytes.count),
                progressCallback: { _ in },
                ioProgressCallback: { update in reusedUpdates.withLock { $0.append(update) } },
                onFileResult: nil
            )
            let reusedSnapshots = reusedUpdates.withLock { $0 }
            let reusedLatest = try #require(reusedSnapshots.max(by: { $0.sequence < $1.sequence }))
            #expect(reusedLatest.destinations.allSatisfy {
                $0.writtenBytes == 0 && $0.readbackBytes >= Int64(bytes.count)
            })
            #expect(reused.results.count == 2)
            #expect(reused.results.allSatisfy { $0.success })
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func quickCopyReportsWritesButNoReadback() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "quick-live-io")
            defer { fixture.cleanup() }
            let bytes = Data(repeating: 0x33, count: 4 * 1024 * 1024 + 1)
            try fixture.write(bytes, to: "clip.bin")
            let updates = Mutex<[TransferIOProgress]>([])
            _ = try await fixture.pipeline(hooks: .init()).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .quick, settings: CameraLabelSettings(),
                estimatedTotalBytes: Int64(bytes.count),
                progressCallback: { _ in },
                ioProgressCallback: { update in updates.withLock { $0.append(update) } },
                onFileResult: nil
            )
            let snapshots = updates.withLock { $0 }
            let latest = try #require(snapshots.max(by: { $0.sequence < $1.sequence }))
            #expect(latest.destinations.allSatisfy {
                $0.writtenBytes == Int64(bytes.count) && $0.readbackBytes == 0
            })
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func paranoidReportsBothPhysicalDestinationReadPasses() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "paranoid-live-io")
            defer { fixture.cleanup() }
            let bytes = Data(repeating: 0x54, count: 16_401)
            try fixture.write(bytes, to: "clip.bin")
            let updates = Mutex<[TransferIOProgress]>([])
            let operation = try await fixture.pipeline(hooks: .init()).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .paranoid, settings: CameraLabelSettings(),
                estimatedTotalBytes: Int64(bytes.count),
                progressCallback: { _ in },
                ioProgressCallback: { update in updates.withLock { $0.append(update) } },
                onFileResult: nil
            )
            let snapshots = updates.withLock { $0 }
            let latest = try #require(snapshots.max(by: { $0.sequence < $1.sequence }))
            #expect(latest.destinations.allSatisfy {
                $0.writtenBytes == Int64(bytes.count)
                    && $0.readbackBytes == Int64(bytes.count * 2)
            })
            #expect(operation.results.allSatisfy { $0.success })
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func failedPartialWriteReportsOnlySuccessfulIOAndNoCompletedResult() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "partial-live-io")
            defer { fixture.cleanup() }
            let size = 4 * 1024 * 1024 + 1
            let sourceBytes = Data(repeating: 0x77, count: size)
            try fixture.write(sourceBytes, to: "clip.bin")
            let updates = Mutex<[TransferIOProgress]>([])
            let hooks = DestinationWriter.FanOutHooks(beforeWrite: { destination, _, chunk in
                if destination == 1 && chunk == 1 {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            })
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: CameraLabelSettings(),
                estimatedTotalBytes: Int64(size),
                progressCallback: { _ in },
                ioProgressCallback: { update in updates.withLock { $0.append(update) } },
                onFileResult: nil
            )
            let snapshots = updates.withLock { $0 }
            let latest = try #require(snapshots.max(by: { $0.sequence < $1.sequence }))
            #expect(latest.destinations[0].writtenBytes == Int64(size))
            #expect(latest.destinations[1].writtenBytes == 4 * 1024 * 1024)
            #expect(latest.destinations[1].readbackBytes == 0)
            #expect(operation.results.contains { !$0.success })
            let failedRoot = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[1],
                settings: CameraLabelSettings())
            #expect(!FileManager.default.fileExists(atPath: failedRoot.appendingPathComponent("clip.bin").path))
            #expect(try Data(contentsOf: fixture.source.appendingPathComponent("clip.bin")) == sourceBytes)
            #else
            #expect(true)
            #endif
        }
    }

    #if os(macOS)
    @Test func reusedBackupStaysVerifiedWhenNewBackupFailsMidClip() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "reuse-partial-write")
            defer { fixture.cleanup() }
            let bytes = Data(repeating: 0x77, count: 4 * 1024 * 1024 + 1)
            try fixture.write(bytes, to: "clip.bin")
            let settings = CameraLabelSettings()
            let roots = fixture.destinations.map {
                SafetyValidator.resolvedDestinationRoot(source: fixture.source, destination: $0, settings: settings)
            }
            let existing = roots[0].appendingPathComponent("clip.bin")
            try FileManager.default.createDirectory(at: roots[0], withIntermediateDirectories: true)
            try bytes.write(to: existing)
            let original = try existing.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            let failedMidClip = Mutex(false)
            let hooks = DestinationWriter.FanOutHooks(beforeWrite: { destination, _, chunk in
                if destination == 1 && chunk == 1 {
                    failedMidClip.withLock { $0 = true }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
                }
            })
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: settings,
                progressCallback: { _ in }, onFileResult: nil)
            #expect(failedMidClip.withLock { $0 })
            #expect(operation.results.count == 2)
            let reused = try #require(operation.results.first { $0.wasReused })
            #expect(reused.success && reused.verificationResult?.isValid == true)
            #expect(operation.results.contains { !$0.wasReused && !$0.success })
            #expect(!fixture.verdict(for: operation, settings: settings).success)
            #expect(try Data(contentsOf: existing) == bytes)
            let current = try existing.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
            #expect(try #require(original).isEqual(current))
            #expect(!FileManager.default.fileExists(atPath: roots[1].appendingPathComponent("clip.bin").path))
            #expect(try Data(contentsOf: fixture.source.appendingPathComponent("clip.bin")) == bytes)
        }
    }

    @Test func sourceReplacedByPipeAfterScanFailsWithoutWaitingForAWriter() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "source-fifo")
            defer { fixture.cleanup() }
            try fixture.write(Data([1, 2, 3]), to: "clip.bin")
            let source = fixture.source.appendingPathComponent("clip.bin")
            let readFailures = Mutex(0)
            let rescue = Self.unblockOnRegression(source)
            defer { rescue.cancel() }
            let hooks = DestinationWriter.FanOutHooks(beforeSourceOpen: { url in
                try FileManager.default.moveItem(at: url, to: fixture.root.appendingPathComponent("original"))
                try #require(mkfifo(url.path, 0o600) == 0)
            })
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: CameraLabelSettings(),
                progressCallback: { _ in }, onFileResult: { row in
                    if !row.success && row.failureReason == ResultFailureReason.sourceReadFailed.rawValue {
                        readFailures.withLock { $0 += 1 }
                    }
                })
            // Opening fails for both destinations. The final scan also sees
            // the changed entry type, and must not hide why the clip failed.
            #expect(readFailures.withLock { $0 } == 2)
            #expect(operation.results.count == 2)
            #expect(operation.results.allSatisfy { !$0.success })
            #expect(operation.results.compactMap { $0.failureReason } ==
                    Array(repeating: ResultFailureReason.sourceReadFailed.rawValue, count: 2))
            #expect(!fixture.verdict(for: operation, settings: CameraLabelSettings()).success)
        }
    }

    @Test func readbackAndChecksumRejectAPipeWithoutWaitingForAWriter() async throws {
        let fixture = try FanOutFixture(name: "backup-fifo")
        defer { fixture.cleanup() }
        let root = fixture.destinations[0]
        let directory = try PinnedDestinationDirectory.open(destination: root, rootComponents: [])
        let pipe = root.appendingPathComponent("clip.bin")
        try #require(mkfifo(pipe.path, 0o600) == 0)
        let rescue = Self.unblockOnRegression(pipe)
        defer { rescue.cancel() }
        #expect(throws: (any Error).self) { _ = try directory.openRegularFile(at: ["clip.bin"]) }
        await #expect(throws: (any Error).self) {
            _ = try await ChecksumEngine.shared.generateChecksum(for: pipe, type: .sha256)
        }
    }

    /// A regression should fail the test rather than hang the whole suite.
    private static func unblockOnRegression(_ pipe: URL) -> Task<Void, Never> {
        Task.detached {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                var info = stat()
                guard lstat(pipe.path, &info) == 0, info.st_mode & S_IFMT == S_IFIFO else { continue }
                let writer = Darwin.open(pipe.path, O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
                if writer >= 0 {
                    _ = Darwin.close(writer)
                    Issue.record("A regular-file read waited for a FIFO writer")
                }
            }
        }
    }
    #endif

    @Test
    func destinationFaultsStayIsolatedAndFailCoverage() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            for fault in FanOutFault.allCases {
                let currentFault = fault
                let fixture = try FanOutFixture(name: "fault-\(fault.rawValue)")
                defer { fixture.cleanup() }
                let sourceBytes = Data(repeating: 0x5a, count: 4 * 1024 * 1024 + 1)
                try fixture.write(sourceBytes, to: "clip.bin")
                let settings = CameraLabelSettings()
                let failedOutput = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: fixture.destinations[1],
                    settings: settings
                )
                let injected = FanOutProbe()
                let progress = Mutex<[OperationProgress]>([])
                let hooks = DestinationWriter.FanOutHooks(
                    beforeWrite: { destination, _, chunk in
                        let injectedChunk = currentFault == .vanished ? 1 : 0
                        guard destination == 1, chunk == injectedChunk,
                              currentFault == .write || currentFault == .vanished,
                              injected.takeOnce() else { return }
                        throw currentFault.error
                    },
                    beforeFlush: { destination, _ in
                        guard destination == 1, currentFault == .fullSync,
                              injected.takeOnce() else { return }
                        throw currentFault.error
                    },
                    beforeClose: { destination, _ in
                        guard destination == 1, currentFault == .close,
                              injected.takeOnce() else { return }
                        throw currentFault.error
                    },
                    beforePublish: { destination, root in
                        guard destination == 1, currentFault == .publishExists,
                              injected.takeOnce() else { return }
                        try Data("existing".utf8).write(to: root.appendingPathComponent("clip.bin"))
                    }
                )
                let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: .standard,
                    settings: settings,
                    progressCallback: { update in progress.withLock { $0.append(update) } },
                    onFileResult: nil
                )

                let updates = progress.withLock { $0 }
                #expect(!updates.isEmpty)
                #expect(updates.allSatisfy { $0.overallProgress < 1.0 })
                #expect(updates.allSatisfy { ($0.stageProgress ?? 0) < 1.0 })
                #expect(!updates.contains { $0.currentStage == .completed })

                let goodOutput = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: fixture.destinations[0],
                    settings: settings
                ).appendingPathComponent("clip.bin")
                #expect(try Data(contentsOf: goodOutput) == sourceBytes)
                #expect(operation.results.contains {
                    $0.destinationURL.path.hasPrefix(failedOutput.path + "/") && !$0.success
                })
                let failedFile = failedOutput.appendingPathComponent("clip.bin")
                if currentFault == .publishExists {
                    #expect(try Data(contentsOf: failedFile) == Data("existing".utf8))
                } else {
                    #expect(!FileManager.default.fileExists(atPath: failedFile.path))
                }
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: failedOutput.path)
                #expect(!leftovers.contains { $0.hasPrefix(".bitmatch.tmp.") })

                let verdict = fixture.verdict(for: operation, settings: settings)
                #expect(!verdict.success)
                #expect(verdict.message.contains(fixture.destinations[1].lastPathComponent))
                #expect(verdict.message.contains("1 file not verified"))
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func conflictingExistingFileFailsClosedWithoutOverwriteIncludingQuickMode() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            for mode in [VerificationMode.standard, .quick] {
                let fixture = try FanOutFixture(name: "existing-conflict-\(mode == .quick ? "quick" : "standard")")
                defer { fixture.cleanup() }
                let expected = Data(repeating: 0x5a, count: 4097)
                let stale = Data(repeating: 0x31, count: expected.count)
                try fixture.write(expected, to: "clip.bin")
                let settings = CameraLabelSettings()
                let conflictingRoot = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: fixture.destinations[1],
                    settings: settings
                )
                try FileManager.default.createDirectory(at: conflictingRoot, withIntermediateDirectories: true)
                let conflictingFile = conflictingRoot.appendingPathComponent("clip.bin")
                try stale.write(to: conflictingFile)

                let progress = Mutex<[OperationProgress]>([])
                let operation = try await fixture.pipeline(hooks: .init()).performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: mode,
                    settings: settings,
                    progressCallback: { update in progress.withLock { $0.append(update) } },
                    onFileResult: nil
                )

                let updates = progress.withLock { $0 }
                #expect(!updates.isEmpty)
                #expect(updates.allSatisfy { $0.overallProgress < 1.0 })
                #expect(updates.allSatisfy { ($0.stageProgress ?? 0) < 1.0 })
                #expect(!updates.contains { $0.currentStage == .completed })

                let goodFile = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: fixture.destinations[0],
                    settings: settings
                ).appendingPathComponent("clip.bin")
                #expect(try Data(contentsOf: goodFile) == expected)
                #expect(try Data(contentsOf: conflictingFile) == stale)
                #expect(operation.results.count == 2)
                #expect(operation.results.filter { $0.success }.count == 1)
                #expect(operation.results.contains { result in
                    result.destinationURL.path == conflictingFile.path
                        && !result.success
                        && result.error != nil
                })
                let verdict = fixture.verdict(for: operation, settings: settings)
                #expect(!verdict.success)
                #expect(!verdict.copiedNotVerified)
                #expect(verdict.message.contains(fixture.destinations[1].lastPathComponent))
                #expect(verdict.message.contains(mode == .quick ? ": 1 file failed" : ": 1 file not verified"), "\(verdict.message)")
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func sequentialVerifyCannotTurnAFailedCopyIntoSuccess() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "sequential-failed-copy")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "clip.bin")
            struct AfterPublishFailure: Error {}
            let settings = CameraLabelSettings()
            // The file is published intact, then the copy fails (as when the
            // folder cannot be saved to the drive). The verify pass will find
            // matching bytes; the failure must still stand.
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(),
                checksum: ChecksumEngine.shared,
                pipelinedVerification: false,
                fanOutHooks: .init(afterPublish: { destination, _ in
                    if destination == 1 { throw AfterPublishFailure() }
                })
            ).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .standard,
                settings: settings,
                progressCallback: { _ in },
                onFileResult: nil
            )

            #expect(operation.results.filter { !$0.success }.count == 1)
            let verdict = fixture.verdict(for: operation, settings: settings)
            #expect(!verdict.success)
            #else
            #expect(true)
            #endif
        }
    }

    /// Plant: verify every manifest entry in the sequential pass, including
    /// ones whose copy already failed. The refused file is then renamed
    /// `.bitmatch-failed` and the card's file takes its place.
    @Test(arguments: [VerificationMode.standard, .thorough, .paranoid])
    func sequentialVerifyNeverMovesAnExistingFileItRefusedToOverwrite(mode: VerificationMode) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "sequential-conflict")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "clip.bin")
            let settings = CameraLabelSettings()
            let folder = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[0], settings: settings)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let existing = folder.appendingPathComponent("clip.bin")
            let theirs = Data(repeating: 0x55, count: 4097)
            try theirs.write(to: existing)

            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: false
            ).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: mode,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)

            #expect(try Data(contentsOf: existing) == theirs)
            #expect(!FileManager.default.fileExists(atPath: existing.path + ".bitmatch-failed"))
            let failed = operation.results.filter { !$0.success }
            #expect(failed.count == 1)
            #expect(failed.first?.failureReason == ResultFailureReason.existingDestinationContentDiffers.rawValue)
            #expect(failed.first?.failedOutputMarking == nil)
            #expect(operation.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == 1)
        }
    }

    /// Plant: let the sequential pass replace a failed copy's row. The
    /// missing backup file then hides that the card could not be read.
    @Test func sequentialVerifyKeepsACardReadFailure() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "sequential-card-read")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "bad.bin")
            try fixture.write(Data(repeating: 0x2b, count: 4097), to: "good.bin")
            let verified = Mutex(0), failures = Mutex(0)
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: false,
                fanOutHooks: .init(beforeSourceOpen: { url in
                    if url.lastPathComponent == "bad.bin" { throw POSIXError(.EIO) }
                })
            ).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in },
                onFileResult: { result in 
                    if !result.success { failures.withLock { $0 += 1 } }
                    if result.success && result.verificationResult != nil { verified.withLock { $0 += 1 } }
                })

            let failed = operation.results.filter { !$0.success }
            #expect(failed.count == 2)
            #expect(failed.allSatisfy { $0.failureReason == ResultFailureReason.sourceReadFailed.rawValue })
            #expect(verified.withLock { $0 } == 2)
            // One callback per failed copy: nothing tried to verify it.
            #expect(failures.withLock { $0 } == 2)
        }
    }

    /// Plant: drop the source-fault guard in `RunLedger.store`.
    @Test func ledgerNeverReplacesACardFaultWithABackupFailure() async throws {
        func row(_ reason: ResultFailureReason) -> FileOperationResult {
            FileOperationResult(
                sourceURL: URL(fileURLWithPath: "/card/a.mov"), destinationURL: URL(fileURLWithPath: "/backup/a.mov"),
                success: false, error: NSError(domain: NSPOSIXErrorDomain, code: Int(EIO), userInfo: [
                    ResultFailureReason.userInfoKey: reason.rawValue]),
                fileSize: 1, verificationResult: nil, processingTime: 0)
        }
        let ledger = RunLedger(destinationCount: 1, filesPerDestination: 1, throttle: 0)
        await ledger.recordCopyFailure(row(.sourceReadFailed), relativePath: "a.mov", destination: 0)
        await ledger.record(row(.destinationReadbackFailed), relativePath: "a.mov", destination: 0)
        #expect(await ledger.results().map(\.failureReason) == ["sourceReadFailed"])
        await ledger.record(row(.sourceUnstable), relativePath: "a.mov", destination: 0)
        #expect(await ledger.results().map(\.failureReason) == ["sourceUnstable"])
    }

    /// Plant: pass the raw system error through at any one of these stages.
    /// The row then explains nothing and a verified retry stays unsafe.
    @Test(arguments: ["open", "marker", "write", "flush", "close", "publish", "sync"])
    func aDisconnectedBackupIsNamedAndTheOtherFinishes(stage: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "unplugged-\(stage)")
            defer { fixture.cleanup() }
            for name in ["a.bin", "b.bin"] { try fixture.write(Data(repeating: 0x2a, count: 4097), to: name) }
            @Sendable func unplug(_ index: Int, _ at: String) throws {
                if index == 1, stage == at { throw POSIXError(.ENXIO) }
            }
            let hooks = DestinationWriter.FanOutHooks(
                beforeWrite: { index, _, _ in try unplug(index, "write") },
                beforeFlush: { index, _ in try unplug(index, "flush") },
                beforeClose: { index, _ in try unplug(index, "close") },
                beforePublish: { index, _ in try unplug(index, "publish") },
                forceDirectFinalPublication: { _ in stage == "marker" },
                beforeMarkerFileFlush: { index in try unplug(index, "marker") },
                afterPublish: { index, _ in try unplug(index, "sync") })
            let second = fixture.destinations[1]
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                destinationSetupHook: { if $0 == second, stage == "open" { throw POSIXError(.ENOTCONN) } },
                fanOutHooks: hooks
            ).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)

            let failed = operation.results.filter { !$0.success }
            #expect(failed.count == 2)
            #expect(failed.allSatisfy { $0.failureReason == "destinationUnavailable" })
            #expect(operation.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == 2)
        }
    }

    /// A FAT32 backup refuses a clip of 4 GB or more partway, with EFBIG. The
    /// drive is fine: shorter clips still go there, and nobody should be sent
    /// to check its connection. Plant: tag EFBIG like any other backup error.
    @Test func aClipTooLargeForTheBackupIsNotBlamedOnTheDrive() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "too-large")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4 * 1024 * 1024 + 1), to: "long.mov")
            try fixture.write(Data([1, 2, 3]), to: "short.mov")
            let operation = try await fixture.pipeline(hooks: .init(beforeWrite: { index, _, chunk in
                if index == 1, chunk == 1 { throw POSIXError(.EFBIG) }
            })).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)

            #expect(operation.results.filter { !$0.success }.map(\.failureReason) == ["fileTooLargeForBackup"])
            #expect(operation.results.filter { $0.success && $0.verificationResult?.isValid == true }.count == 3)
            let verdict = fixture.verdict(for: operation, settings: CameraLabelSettings())
            #expect(!verdict.success)
            #expect(verdict.message.contains("4 GB"), "\(verdict.message)")
        }
    }

    /// An unclassified non-I/O error must stay unexplained: it says nothing
    /// about the card. Plant: tag every backup-side error.
    @Test func anUnknownBackupErrorStaysUnexplained() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "unknown-backup-error")
            defer { fixture.cleanup() }
            try fixture.write(Data([1, 2, 3]), to: "a.bin")
            struct Unknown: Error {}
            let operation = try await fixture.pipeline(hooks: .init(beforeFlush: { index, _ in
                if index == 1 { throw Unknown() }
            })).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            #expect(operation.results.filter { !$0.success }.map(\.failureReason) == [nil])
        }
    }

    /// Plant: leave the reuse check's backup read error untagged. A drive
    /// that drops out while Retry checks existing files is a backup fault.
    @Test func aBackupThatCannotBeReadDuringReuseIsNamed() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "reuse-read")
            defer { fixture.cleanup() }
            let bytes = Data(repeating: 0x2a, count: 4097)
            try fixture.write(bytes, to: "a.bin")
            let settings = CameraLabelSettings()
            let folder = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[1], settings: settings)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: folder.appendingPathComponent("a.bin"))
            let operation = try await fixture.pipeline(hooks: .init(beforeDestinationRead: { index, _ in
                if index == 1 { throw POSIXError(.EIO) }
            })).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(operation.results.filter { !$0.success }.map(\.failureReason)
                == [ResultFailureReason.destinationReadbackFailed.rawValue])
        }
    }

    /// Another app swaps its own file in after BitMatch publishes. Plant:
    /// mark whatever sits at the name, without proving BitMatch wrote it.
    @Test(arguments: [true, false])
    func aFileSwappedInAfterPublishingIsNeverMoved(pipelined: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "foreign-swap")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "clip.bin")
            let theirs = Data(repeating: 0x55, count: 4097)
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: pipelined,
                fanOutHooks: .init(afterPublish: { index, root in
                    if index == 0 { try theirs.write(to: root.appendingPathComponent("clip.bin"), options: .atomic) }
                })
            ).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            let failed = try #require(operation.results.first { !$0.success })
            #expect(operation.results.filter { !$0.success }.count == 1)
            #expect(failed.destinationURL.lastPathComponent == "clip.bin")
            #expect(try Data(contentsOf: failed.destinationURL) == theirs)
            #expect(!FileManager.default.fileExists(atPath: failed.destinationURL.path + ".bitmatch-failed"))
        }
    }

    /// Plant: let the publish race accept an existing file during re-copy.
    @Test func recopyNeverAcceptsAFileItDidNotWrite() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "recopy-race")
            defer { fixture.cleanup() }
            let original = Data(repeating: 0x2a, count: 4097)
            try fixture.write(original, to: "clip.bin")
            let reads = Mutex(0), publishes = Mutex(0)
            let operation = try await fixture.pipeline(hooks: .init(
                sourceDidRead: { _, data in
                    reads.withLock { $0 += 1; return $0 } == 1 ? Data(repeating: 0x00, count: data.count) : data
                },
                beforePublish: { _, root in
                    if publishes.withLock({ $0 += 1; return $0 }) == 2 {
                        try original.write(to: root.appendingPathComponent("clip.bin"))
                    }
                }
            )).performFileOperation(
                sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .thorough,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            #expect(publishes.withLock { $0 } == 2)
            #expect(operation.results.map(\.success) == [false])
            #expect(operation.results.first?.recopyOutcome == "stillFailed")
        }
    }

    private struct FailingCardChecksum: ChecksumService {
        func generateChecksum(for fileURL: URL, type: ChecksumAlgorithm, progressCallback: ProgressCallback?) async throws -> String {
            throw POSIXError(.ENOSPC)
        }
        func verifyFileIntegrity(sourceURL: URL, destinationURL: URL, type: ChecksumAlgorithm,
                                 progressCallback: ProgressCallback?) async throws -> VerificationResult {
            throw POSIXError(.ENOSPC)
        }
        func performByteComparison(sourceURL: URL, destinationURL: URL, progressCallback: ProgressCallback?) async throws -> Bool {
            throw POSIXError(.ENOSPC)
        }
    }

    /// Plant: classify by error code alone. A card error is then reported as
    /// a full backup, and that backup is paused.
    @Test func aCardErrorDuringReuseIsNeverCalledAFullBackup() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "reuse-card-error")
            defer { fixture.cleanup() }
            let bytes = Data(repeating: 0x2a, count: 4097)
            try fixture.write(bytes, to: "a.bin")
            let settings = CameraLabelSettings()
            let folder = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[0], settings: settings)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try bytes.write(to: folder.appendingPathComponent("a.bin"))
            let operation = try await fixture.pipeline(checksum: FailingCardChecksum(), hooks: .init()).performFileOperation(
                sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .standard,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(operation.results.map(\.failureReason) == [ResultFailureReason.sourceReadFailed.rawValue])
        }
    }

    /// Plant: let a later read error replace a byte difference already seen.
    @Test func paranoidKeepsAByteMismatchWhenTheNextReadFails() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "paranoid-mismatch")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "a.bin")
            let reads = Mutex(0)
            let operation = try await fixture.pipeline(hooks: .init(
                sourceDidRead: { _, data in Data(repeating: 0x00, count: data.count) },
                beforeDestinationRead: { _, _ in
                    if reads.withLock({ $0 += 1; return $0 }) > 1 { throw POSIXError(.EIO) }
                }
            )).performFileOperation(
                sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .paranoid,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            let row = try #require(operation.results.first)
            #expect(!row.success)
            #expect(row.recopyOutcome == "stillFailed")
        }
    }

    /// Plant: finish the row in the background worker without looking for a stop.
    @Test(arguments: [true, false])
    func aStopDuringTheSecondCheckOfARecopyEndsTheRun(pipelined: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "recopy-cancel")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "a.bin")
            // Reads 1 and 2 check the first copy, 3 and 4 the re-copy.
            let reads = Mutex(0)
            let engine = TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: pipelined,
                fanOutHooks: .init(
                    sourceDidRead: { _, data in Data(repeating: 0x00, count: data.count) },
                    beforeDestinationRead: { _, _ in
                        if reads.withLock({ $0 += 1; return $0 }) == 4 { throw CancellationError() }
                    }))
            await #expect(throws: CancellationError.self) {
                _ = try await engine.performFileOperation(
                    sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .paranoid,
                    settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            }
            #expect(reads.withLock { $0 } == 4)
        }
    }

    /// Plant: rethrow the cancellation without the difference already seen,
    /// or keep the difference and carry on when only the reader was stopped.
    @Test(arguments: [true, false], [true, false])
    func paranoidKeepsAByteMismatchWhenCancelled(pipelined: Bool, taskIsCancelled: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "paranoid-cancel")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "a.bin")
            let reads = Mutex(0), mismatches = Mutex(0)
            let engine = TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: pipelined,
                fanOutHooks: .init(
                    sourceDidRead: { _, data in Data(repeating: 0x00, count: data.count) },
                    beforeDestinationRead: { _, _ in
                        if reads.withLock({ $0 += 1; return $0 }) == 2 {
                            if taskIsCancelled { withUnsafeCurrentTask { $0?.cancel() } }
                            throw CancellationError()
                        }
                    }))
            await #expect(throws: CancellationError.self) {
                _ = try await engine.performFileOperation(
                    sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .paranoid,
                    settings: CameraLabelSettings(), progressCallback: { _ in },
                    onFileResult: { row in if row.verificationResult?.matches == false { mismatches.withLock { $0 += 1 } } })
            }
            #expect(mismatches.withLock { $0 } == 1)
        }
    }

    /// Plant: compare only the file number, which FAT and exFAT can reuse, or
    /// compare the size or date, which damage to our own file changes.
    @Test func ownershipSurvivesDamageButNotAReusedFileNumber() {
        var info = stat()
        info.st_dev = 7; info.st_ino = 42; info.st_size = 100
        info.st_birthtimespec.tv_sec = 1_000; info.st_mtimespec.tv_sec = 1_000
        let ours = DestinationWriter.PublishedFile(info)
        #expect(ours.isStill(info))
        var damaged = info
        damaged.st_size = 3; damaged.st_mtimespec.tv_sec = 9_000
        #expect(ours.isStill(damaged))
        var replacement = info
        replacement.st_birthtimespec.tv_nsec = 30_000_000
        #expect(!ours.isStill(replacement))
        var other = info
        other.st_ino = 43
        #expect(!ours.isStill(other))
    }

    /// One backup fails to open, then the card stops answering. Plant: walk
    /// the card without tagging the error; the backup's rows then explain
    /// the stop and the card's fault is lost.
    @Test func aCardThatFailsAfterABackupFailedIsStillACardFault() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "backup-then-card")
            let source = fixture.source
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
                fixture.cleanup()
            }
            try fixture.write(Data([1, 2, 3]), to: "a.bin")
            let first = fixture.destinations[0]
            let engine = TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                destinationSetupHook: { url in
                    if url == first { throw POSIXError(.ENOTCONN) }
                    try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: source.path)
                })
            var thrown: NSError?
            do {
                _ = try await engine.performFileOperation(
                    sourceURL: source, destinationURLs: fixture.destinations, verificationMode: .standard,
                    settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            } catch { thrown = error as NSError }
            #expect(thrown?.userInfo[ResultFailureReason.userInfoKey] as? String == ResultFailureReason.sourceReadFailed.rawValue)
        }
    }

    /// Plant: one destination reports ENOSPC on every write. It must be
    /// paused after the first failure — later files fail fast for that
    /// destination with no further write attempts — while the healthy
    /// destination finishes every file.
    @Test
    func outOfSpaceDestinationIsPausedWhileOthersFinish() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "space-pause")
            defer { fixture.cleanup() }
            let fileNames = (0..<24).map { "f\($0).bin" }
            for name in fileNames {
                try fixture.write(Data(repeating: 0x51, count: 2048), to: name)
            }
            let badWriteAttempts = Mutex(0)
            let hooks = DestinationWriter.FanOutHooks(beforeWrite: { index, _, _ in
                if index == 1 {
                    badWriteAttempts.withLock { $0 += 1 }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
                }
            })
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: CameraLabelSettings(),
                progressCallback: { _ in }, onFileResult: nil
            )
            #expect(operation.results.count == 48)
            #expect(operation.results.filter { $0.success }.count == 24)
            let failed = operation.results.filter { !$0.success }
            #expect(failed.count == 24)
            #expect(failed.allSatisfy { ($0.error as? NSError)?.code == Int(ENOSPC) })
            #expect(failed.allSatisfy { $0.failureReason == ResultFailureReason.outOfSpace.rawValue })
            #expect(failed.contains { ($0.error as? NSError)?.localizedDescription.contains("paused for the rest of this attempt") == true })
            // Attempts on the full destination are bounded by the worker
            // count (each worker can be mid-file when the pause lands),
            // never by the file count.
            let attempts = badWriteAttempts.withLock { $0 }
            #expect(attempts >= 1 && attempts <= 4)
            let goodRoot = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[0], settings: CameraLabelSettings())
            for name in fileNames {
                #expect(try Data(contentsOf: goodRoot.appendingPathComponent(name)) == Data(repeating: 0x51, count: 2048))
            }
            #expect(!fixture.verdict(for: operation, settings: CameraLabelSettings()).success)
        }
    }

    @Test(arguments: [false, true])
    func cancelledRecopyReportsOriginalMismatch(pipelined: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "cancelled-recopy")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x33, count: 4096), to: "clip.bin")
            let reads = Mutex(0)
            let mismatches = Mutex(0)
            let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, bytes in
                let first = reads.withLock { count in count += 1; return count == 1 }
                guard first else { throw CancellationError() }
                var altered = bytes
                altered[altered.startIndex] ^= 0xff
                return altered
            })
            do {
                _ = try await TransferPipeline(
                    fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                    pipelinedVerification: pipelined, fanOutHooks: hooks
                ).performFileOperation(
                    sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]],
                    verificationMode: .thorough, settings: CameraLabelSettings(),
                    progressCallback: { _ in }, onFileResult: { result in
                        if !result.success && result.verificationResult?.matches == false
                            && result.failedOutputMarking == "marked" {
                            mismatches.withLock { $0 += 1 }
                        }
                    })
                Issue.record("The cancelled re-copy must not finish")
            } catch is CancellationError {}
            #expect(reads.withLock { $0 } == 2)
            #expect(mismatches.withLock { $0 } == 1)
        }
    }

    /// Plant: the copy stream is corrupted once. First readback fails, the
    /// bad file is marked, exactly one re-copy runs clean and verifies.
    @Test(arguments: ["clip.bin", "DCIM/100CAM/clip.bin"], [false, true])
    func recopyRecoversAfterOneTimeCorruption(path: String, pipelined: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "recopy-recover")
            defer { fixture.cleanup() }
            let original = Data(repeating: 0x33, count: 4096)
            try fixture.write(original, to: path)
            let probe = FanOutProbe()
            let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, data in
                guard probe.takeOnce() else { return data }
                var corrupted = data
                if !corrupted.isEmpty { corrupted[corrupted.startIndex] ^= 0xff }
                return corrupted
            }, forceDirectFinalPublication: { $0 == 1 })
            let settings = CameraLabelSettings()
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                pipelinedVerification: pipelined, fanOutHooks: hooks
            ).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .thorough, settings: settings,
                progressCallback: { _ in }, onFileResult: nil
            )
            #expect(operation.results.count == fixture.destinations.count)
            for destination in fixture.destinations {
                let root = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source, destination: destination, settings: settings)
                let output = root.appendingPathComponent(path)
                if destination == fixture.destinations[1] {
                    let statuses = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
                        .filter { TransferStatusMarker.hasExactName($0.lastPathComponent) }
                    #expect(statuses.count == 1)
                    let marker = try #require(statuses.first)
                    #expect(TransferStatusMarker.validatedStatus(
                        at: marker, relativePath: marker.lastPathComponent) == .filesVerified)
                }
                if path.contains("/") {
                    #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("clip.bin").path))
                }
                let recovered = try #require(operation.results.first { $0.destinationURL.path == output.path })
                #expect(recovered.success)
                #expect(recovered.recopyOutcome == "recovered")
                #expect(recovered.failedOutputMarking == "marked")
                #expect(try Data(contentsOf: output) == original)
                let marked = try Data(contentsOf: root.appendingPathComponent(path + ".bitmatch-failed"))
                #expect(marked != original)
            }
            #expect(try Data(contentsOf: fixture.source.appendingPathComponent(path)) == original)
            #expect(fixture.verdict(for: operation, settings: settings).success)
        }
    }

    /// Plant: judge every backup by the second card read alone. A bad card
    /// read is then reported as a repaired backup.
    @Test(arguments: [false, true])
    func twoCardReadsThatDifferInThoroughAreACardFault(pipelined: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "thorough-card-disagrees")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x33, count: 4096), to: "clip.bin")
            let probe = FanOutProbe()
            let settings = CameraLabelSettings()
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: pipelined,
                fanOutHooks: .init(transformVerificationSourceRead: { _, data in
                    guard probe.takeOnce(), !data.isEmpty else { return data }
                    var other = data
                    other[other.startIndex] ^= 0xff
                    return other
                })).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .thorough,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            #expect(operation.results.count == fixture.destinations.count)
            #expect(operation.results.allSatisfy { !$0.success && $0.failureReason == "sourceUnstable" })
            #expect(!fixture.verdict(for: operation, settings: settings).success)
        }
    }

    /// The backup was damaged, and then the card read differently for the
    /// re-copy. Plant: throw away what the re-copy read from the card.
    @Test func aCardThatChangesItsAnswerDuringARecopyIsNamed() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "recopy-card-disagrees")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x33, count: 4096), to: "clip.bin")
            let reads = Mutex(0), damaged = Mutex(false)
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: false,
                fanOutHooks: .init(sourceDidRead: { _, data in
                    reads.withLock { $0 += 1; return $0 } == 1 ? data : Data(repeating: 0x44, count: data.count)
                })).performFileOperation(
                sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in },
                onFileResult: { row in
                    guard row.verificationResult == nil, damaged.withLock({ let first = !$0; $0 = true; return first }),
                          let file = try? FileHandle(forWritingTo: row.destinationURL) else { return }
                    try? file.write(contentsOf: Data([0]))
                    try? file.close()
                })
            #expect(reads.withLock { $0 } == 2)
            let row = try #require(operation.results.first)
            #expect(!row.success && row.recopyOutcome == "stillFailed")
            #expect(row.failureReason == "sourceUnstable")
        }
    }

    /// Plant: skip the sample, or compare it with itself.
    @Test(arguments: [VerificationMode.quick, .standard, .thorough], [false, true])
    func standardReadsSmallSamplesOfTheCardAgain(mode: VerificationMode, cardMisreads: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "card-sample")
            defer { fixture.cleanup() }
            try fixture.write(Data((0..<(12 * 1024 * 1024 + 7)).map { UInt8(truncatingIfNeeded: $0 / 4096) }), to: "clip.bin")
            try fixture.write(Data(repeating: 0x33, count: 65_536), to: "small.bin")
            let sampled = Mutex<[String: Int]>([:])
            let operation = try await fixture.pipeline(hooks: .init(
                transformVerificationSourceRead: { path, data in
                    sampled.withLock { $0[path, default: 0] += data.count }
                    return cardMisreads ? Data(data.map { $0 ^ 0xff }) : data
                })).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: mode,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            let clips = operation.results.filter { $0.sourceURL.lastPathComponent == "clip.bin" }
            #expect(clips.count == fixture.destinations.count)
            if mode == .standard {
                #expect(clips.allSatisfy { $0.success == !cardMisreads })
                if cardMisreads { #expect(clips.allSatisfy { $0.failureReason == "sourceUnstable" }) }
                let read = sampled.withLock { $0 }
                #expect((1...(3 * 256 * 1024)).contains(read["clip.bin"] ?? 0))
                // Small files would mostly be read twice, so they are left out.
                #expect(read["small.bin"] == nil)
            } else if mode == .quick {
                #expect(clips.allSatisfy(\.success) && sampled.withLock { $0.isEmpty })
            }
        }
    }

    /// Plant: hash whatever one read returns.
    @Test func aSampleReadInPartsIsStillTheSameData() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "card-sample-short")
            defer { fixture.cleanup() }
            try fixture.write(Data((0..<(9 * 1024 * 1024)).map { UInt8(truncatingIfNeeded: $0 / 4096) }), to: "clip.bin")
            let operation = try await fixture.pipeline(hooks: .init(
                transformVerificationSourceRead: { _, data in data.prefix(max(1, min(data.count, 100_000))) }
            )).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: .standard,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            #expect(operation.results.allSatisfy { $0.success })
        }
    }

    /// The card reads right, then wrong for the comparison, then right again.
    /// Plant: blame the good backup, re-copy it and report it repaired.
    @Test(arguments: [false, true], [0, 5 * 1024 * 1024])
    func aCardThatMisreadsOnlyForParanoidsComparisonIsNamed(pipelined: Bool, badByte: Int) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "paranoid-card-disagrees")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x33, count: 9 * 1024 * 1024 + 7), to: "clip.bin")
            let seen = Mutex(0), probe = FanOutProbe()
            let settings = CameraLabelSettings()
            let operation = try await TransferPipeline(
                fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: pipelined,
                fanOutHooks: .init(transformVerificationSourceRead: { _, data in
                    let start = seen.withLock { total in defer { total += data.count }; return total }
                    guard badByte >= start, badByte < start + data.count, probe.takeOnce() else { return data }
                    var other = data
                    other[other.startIndex + badByte - start] ^= 0xff
                    return other
                })).performFileOperation(
                sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .paranoid,
                settings: settings, progressCallback: { _ in }, onFileResult: nil)
            let row = try #require(operation.results.first)
            #expect(!row.success && row.failureReason == "sourceUnstable")
            // The backup is good. It must not be marked as the failed file.
            #expect(row.failedOutputMarking == nil && row.recopyOutcome == nil)
            #expect(!fixture.verdict(for: operation, settings: settings).success)
        }
    }

    /// Plant: keep only the backup's error when both the card and the backup
    /// failed the re-copy.
    @Test(arguments: ["publish", "readback", "stop"])
    func aCardDisagreementInARecopySurvivesABackupFailure(_ scenario: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "recopy-card-and-backup")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x33, count: 4096), to: "clip.bin")
            let reads = Mutex(0), publishes = Mutex(0), readbacks = Mutex(0), damaged = Mutex(false)
            let reasons = Mutex<[String?]>([])
            let hooks = DestinationWriter.FanOutHooks(
                sourceDidRead: { _, data in
                    reads.withLock { $0 += 1; return $0 } == 1 ? data : Data(repeating: 0x44, count: data.count)
                },
                beforePublish: { _, _ in
                    guard publishes.withLock({ $0 += 1; return $0 }) == 2 else { return }
                    if scenario == "publish" { throw POSIXError(.EIO) }
                    if scenario == "stop" { throw CancellationError() }
                },
                beforeDestinationRead: { _, _ in
                    if readbacks.withLock({ $0 += 1; return $0 }) == 2, scenario == "readback" { throw POSIXError(.EIO) }
                })
            do {
                _ = try await TransferPipeline(
                    fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, pipelinedVerification: false,
                    fanOutHooks: hooks).performFileOperation(
                    sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]], verificationMode: .standard,
                    settings: CameraLabelSettings(), progressCallback: { _ in },
                    onFileResult: { row in
                        reasons.withLock { $0.append(row.failureReason) }
                        guard row.verificationResult == nil, damaged.withLock({ let first = !$0; $0 = true; return first }),
                              let file = try? FileHandle(forWritingTo: row.destinationURL) else { return }
                        try? file.write(contentsOf: Data([0]))
                        try? file.close()
                    })
            } catch is CancellationError { #expect(scenario == "stop") }
            #expect(reads.withLock { $0 } == 2 && publishes.withLock { $0 } == 2)
            #expect(reasons.withLock { $0.last } == "sourceUnstable")
        }
    }

    @Test func recopyRetainsSourceInstabilityReason() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "recopy-source-unstable")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x33, count: 4096), to: "clip.bin")
            let reads = Mutex(0)
            let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, data in
                let first = reads.withLock { count in
                    count += 1
                    return count == 1
                }
                if first {
                    var corrupted = data
                    if !corrupted.isEmpty { corrupted[corrupted.startIndex] ^= 0xff }
                    return corrupted
                }
                throw NSError(domain: "fixture", code: 1,
                    userInfo: [ResultFailureReason.userInfoKey: ResultFailureReason.sourceUnstable.rawValue])
            })
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .thorough, settings: CameraLabelSettings(),
                progressCallback: { _ in }, onFileResult: nil)
            let failed = try #require(operation.results.first { $0.recopyOutcome == "stillFailed" })
            #expect(!failed.success)
            #expect(failed.failureReason == ResultFailureReason.sourceUnstable.rawValue)
            #expect(failed.outcome == .checksumMismatch)
            #expect(failed.destinationURL.lastPathComponent == "clip.bin.bitmatch-failed")
            #expect(FileManager.default.fileExists(atPath: failed.destinationURL.path))
            #expect(failed.verificationResult == nil)
        }
    }

    @Test func sourceOpenFailureIsSeparateFromBackupFailure() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "source-open-failure")
            defer { fixture.cleanup() }
            try fixture.write(Data("original".utf8), to: "clip.bin")
            let hooks = DestinationWriter.FanOutHooks(beforeSourceOpen: { _ in
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO))
            })
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .standard, settings: CameraLabelSettings(),
                progressCallback: { _ in }, onFileResult: nil)
            #expect(!operation.results.isEmpty)
            #expect(operation.results.allSatisfy { !$0.success && $0.failureReason == ResultFailureReason.sourceReadFailed.rawValue })
            #expect(!fixture.verdict(for: operation, settings: CameraLabelSettings()).success)
        }
    }

    /// One clip could not be read, and then a file was added to the card.
    /// Plant: let the final scan replace rows that already failed.
    @Test(arguments: [VerificationMode.quick, .standard])
    func aCardThatChangedDoesNotHideAReadFault(mode: VerificationMode) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "read-fault-then-change")
            defer { fixture.cleanup() }
            for name in ["bad.bin", "good.bin"] { try fixture.write(Data(repeating: 0x2a, count: 4097), to: name) }
            let added = fixture.source.appendingPathComponent("new.bin")
            let hooks = DestinationWriter.FanOutHooks(beforeSourceOpen: { url in
                guard url.lastPathComponent == "bad.bin" else { return }
                try Data([1]).write(to: added)
                throw POSIXError(.EIO)
            })
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations, verificationMode: mode,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            let bad = operation.results.filter { $0.sourceURL.lastPathComponent == "bad.bin" }
            let good = operation.results.filter { $0.sourceURL.lastPathComponent == "good.bin" }
            #expect(bad.map(\.failureReason) == ["sourceReadFailed", "sourceReadFailed"])
            #expect(good.map(\.failureReason) == ["sourceUnstable", "sourceUnstable"])
            #expect(good.allSatisfy { $0.failureDetail == SourceFaultLineage.cardChangedDetail })
        }
    }

    /// The reader's cable slipped. Every read fails, a moment before the system
    /// lists the card as gone. Plant: look only once, or drop `explaining` at
    /// one of these stages.
    @Test(arguments: ["copy", "verify", "verify after copy", "final scan"])
    func aCardThatWentAwayIsNotCalledUnreadable(stage: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "card-went-away")
            let source = fixture.source
            defer {
                try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: source.path)
                fixture.cleanup()
            }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "clip.bin")
            let looks = Mutex(0)
            var hooks = DestinationWriter.FanOutHooks(
                beforeSourceOpen: { _ in if stage == "copy" { throw POSIXError(.ENXIO) } },
                transformVerificationSourceRead: { _, data in
                    guard stage.hasPrefix("verify") else { return data }
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENXIO), userInfo: [
                        ResultFailureReason.userInfoKey: ResultFailureReason.sourceReadFailed.rawValue])
                })
            hooks.sourceIsGone = { looks.withLock { $0 += 1; return $0 } > 1 }
            var thrown: NSError?
            do {
                let pipeline = TransferPipeline(
                    fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared,
                    pipelinedVerification: stage != "verify after copy", fanOutHooks: hooks)
                let operation = try await pipeline.performFileOperation(
                    sourceURL: source, destinationURLs: [fixture.destinations[0]], verificationMode: .thorough,
                    settings: CameraLabelSettings(), progressCallback: { _ in },
                    onFileResult: { row in
                        guard stage == "final scan", row.verificationResult?.isValid == true else { return }
                        try? FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: source.path)
                    })
                #expect(stage != "final scan")
                #expect(operation.results.map(\.failureReason) == [ResultFailureReason.sourceNotConnected.rawValue])
                #expect(!fixture.verdict(for: operation, settings: CameraLabelSettings()).success)
            } catch { thrown = error as NSError }
            if stage == "final scan" {
                #expect(thrown?.userInfo[ResultFailureReason.userInfoKey] as? String == ResultFailureReason.sourceNotConnected.rawValue)
            }
            #expect(looks.withLock { $0 } == 2)
        }
    }

    /// A card was pulled out mid-copy on Dec 26, 2026, and BitMatch only said
    /// "BitMatchError error 1". Plant: copy the error from its code alone.
    @Test(arguments: [true, false])
    func aCardThatVanishesIsExplainedInWords(disconnected: Bool) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "card-vanished")
            let source = fixture.source
            let away = source.deletingLastPathComponent().appendingPathComponent("away-\(UUID())")
            defer {
                try? FileManager.default.moveItem(at: away, to: source)
                fixture.cleanup()
            }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "clip.bin")
            var hooks = DestinationWriter.FanOutHooks()
            hooks.sourceIsGone = { disconnected }
            var message: String?
            do {
                _ = try await TransferPipeline(
                    fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks
                ).performFileOperation(
                    sourceURL: source, destinationURLs: [fixture.destinations[0]], verificationMode: .standard,
                    settings: CameraLabelSettings(), progressCallback: { _ in },
                    onFileResult: { _ in try? FileManager.default.moveItem(at: source, to: away) })
            } catch { message = error.localizedDescription }
            #expect(message == (disconnected
                ? "The card was disconnected before the copy finished. Reconnect it and try again."
                : "File not found: \(source.lastPathComponent)"))
        }
    }

    /// The cable slipped after a clip's last read, so only the look at the
    /// file fails. A clip that read differently stays a fault of the card.
    /// Plant: in `sourceIdentity(at:)`, leave out `sourceLookupFailure`, or in
    /// `explaining`, ask `isGone` for every `sourceUnstable`.
    @Test(arguments: ["lookup, gone", "lookup, still there", "other bytes, gone"])
    func aFailedLookAtTheCardAsksWhetherItIsStillThere(scenario: String) async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "card-lookup")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 4097), to: "clip.bin")
            let clip = fixture.source.appendingPathComponent("clip.bin")
            let isLookup = scenario.hasPrefix("lookup"), isGone = scenario.hasSuffix("gone")
            var hooks = DestinationWriter.FanOutHooks(transformVerificationSourceRead: { _, data in
                isLookup ? data : Data(repeating: 0x2b, count: data.count)
            })
            hooks.recordedCardIdentityBeforeVerify = { _, copied in
                if isLookup { try? FileManager.default.removeItem(at: clip) }
                return copied
            }
            hooks.sourceIsGone = { isGone }
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: [fixture.destinations[0]],
                verificationMode: isLookup ? .standard : .thorough,
                settings: CameraLabelSettings(), progressCallback: { _ in }, onFileResult: nil)
            let row = try #require(operation.results.first)
            #expect(operation.results.count == 1 && !row.success)
            let expected = isLookup && isGone ? ResultFailureReason.sourceNotConnected : .sourceUnstable
            #expect(row.failureReason == expected.rawValue)
        }
    }

    @Test func cancellationAtSourceOpenIsNotAReadFailure() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "source-open-cancel")
            defer { fixture.cleanup() }
            try fixture.write(Data("original".utf8), to: "clip.bin")
            let hooks = DestinationWriter.FanOutHooks(beforeSourceOpen: { _ in throw CancellationError() })
            await #expect(throws: CancellationError.self) {
                _ = try await fixture.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: fixture.source, destinationURLs: fixture.destinations,
                    verificationMode: .standard, settings: CameraLabelSettings(),
                    progressCallback: { _ in }, onFileResult: nil)
            }
        }
    }

    /// Plant: corruption repeats. The re-copy also fails, is marked under
    /// the occupied-name rule, and nothing is claimed verified.
    @Test
    func recopyStillFailsWhenCorruptionRepeats() async throws {
        try await FileOperationsTestLock.shared.run {
            let fixture = try FanOutFixture(name: "recopy-still-fails")
            defer { fixture.cleanup() }
            let original = Data(repeating: 0x44, count: 4096)
            try fixture.write(original, to: "clip.bin")
            let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, data in
                var corrupted = data
                if !corrupted.isEmpty { corrupted[corrupted.startIndex] ^= 0xff }
                return corrupted
            })
            let settings = CameraLabelSettings()
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source, destinationURLs: fixture.destinations,
                verificationMode: .thorough, settings: settings,
                progressCallback: { _ in }, onFileResult: nil
            )
            let failed = try #require(operation.results.first {
                $0.destinationURL.path.hasSuffix("clip.bin") || $0.destinationURL.path.hasSuffix("clip.bin.bitmatch-failed")
            })
            #expect(!failed.success)
            #expect(failed.recopyOutcome == "stillFailed")
            // First bad file took the marked name; the retry's mark was
            // refused because that name is occupied, so it stays in place.
            #expect(failed.failedOutputMarking == "nameOccupied")
            let root = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source, destination: fixture.destinations[1], settings: settings)
            #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("clip.bin.bitmatch-failed").path))
            #expect(try Data(contentsOf: root.appendingPathComponent("clip.bin")) != original)
            #expect(!fixture.verdict(for: operation, settings: settings).success)
        }
    }

    @Test
    func copiedFilesWithFailedReadbackDoNotCountAsCoverage() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "verify-failure")
            defer { fixture.cleanup() }
            let expected = Data(repeating: 0x7c, count: 8193)
            try fixture.write(expected, to: "clip.bin")
            let settings = CameraLabelSettings()
            let progress = Mutex<[OperationProgress]>([])
            let operation = try await fixture.pipeline(hooks: .init(
                afterPublish: { destination, root in
                    guard destination == 1 else { return }
                    let published = root.appendingPathComponent("clip.bin")
                    let handle = try FileHandle(forWritingTo: published)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: Data([0x55]))
                }
            )).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .standard,
                settings: settings,
                progressCallback: { update in progress.withLock { $0.append(update) } },
                onFileResult: nil
            )

            let updates = progress.withLock { $0 }
            #expect(!updates.isEmpty)
            #expect(updates.allSatisfy { $0.overallProgress < 1.0 })
            #expect(updates.allSatisfy { ($0.stageProgress ?? 0) < 1.0 })
            #expect(!updates.contains { $0.currentStage == .completed })

            #expect(operation.results.count == fixture.destinations.count)
            #expect(operation.results.filter { $0.success }.count == 1)
            // The first failed file was made unmistakable on disk at the
            // marked name; the one-time re-copy also failed (corruption
            // repeats), could not take the occupied marked name, and its
            // result reports the retry file at the normal name.
            let corruptedFile = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source,
                destination: fixture.destinations[1],
                settings: settings
            ).appendingPathComponent("clip.bin.bitmatch-failed")
            let corruptedData = try Data(contentsOf: corruptedFile)
            #expect(corruptedData.count == expected.count)
            #expect(corruptedData != expected)
            let corruptedResult = operation.results.first {
                $0.destinationURL.path == corruptedFile.deletingPathExtension().path
            }
            #expect(corruptedResult?.success == false)
            #expect(corruptedResult?.verificationResult?.isValid == false)
            let corruptedRow = corruptedResult.map {
                TransferCompletion.row(from: $0, destinationRoots: fixture.destinations)
            }
            #expect(corruptedResult?.failedOutputMarking == "nameOccupied")
            #expect(corruptedResult?.recopyOutcome == "stillFailed")
            #expect(corruptedRow?.failedOutputMarking == "nameOccupied")
            #expect(corruptedRow?.recopyOutcome == "stillFailed")
            #expect(corruptedRow?.isVerifiedStatus == false)
            let verdict = fixture.verdict(for: operation, settings: settings)
            #expect(!verdict.success)
            #expect(!verdict.copiedNotVerified)
            #expect(verdict.message.contains(fixture.destinations[1].lastPathComponent))
            #expect(verdict.message.contains("1 file not verified"))
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func directFinalPublicationCompletesThroughFanOut() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "direct-final")
            defer { fixture.cleanup() }
            let expected = Data(repeating: 0x6c, count: 4099)
            try fixture.write(expected, to: "clip.bin")
            let probe = FanOutProbe()
            let hooks = DestinationWriter.FanOutHooks(
                forceDirectFinalPublication: { probe.shouldForceDirectFinal(for: $0) }
            )
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .standard,
                settings: CameraLabelSettings(),
                progressCallback: { _ in },
                onFileResult: nil
            )

            #expect(operation.results.count == fixture.destinations.count)
            #expect(operation.results.allSatisfy { $0.success && $0.verificationResult?.isValid == true })
            #expect(probe.directFinalDecisions == Set(fixture.destinations.indices))
            let directFile = SafetyValidator.resolvedDestinationRoot(
                source: fixture.source,
                destination: fixture.destinations[1],
                settings: CameraLabelSettings()
            ).appendingPathComponent("clip.bin")
            #expect(try Data(contentsOf: directFile) == expected)
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func fanOutTemporaryDescriptorsPassNoCacheGuardForEveryDestination() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "no-cache")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x2a, count: 1025), to: "clip.bin")
            let probe = FanOutProbe()
            let hooks = DestinationWriter.FanOutHooks(
                temporaryFileDidDisableCache: { destination, fd in
                    probe.recordNoCache(destination: destination, descriptorIsOpen: fcntl(fd, F_GETFD) != -1)
                }
            )
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .standard,
                settings: CameraLabelSettings(),
                progressCallback: { _ in },
                onFileResult: nil
            )

            #expect(operation.results.allSatisfy { $0.success })
            #expect(probe.noCacheDestinations == Set(fixture.destinations.indices))
            #expect(probe.allNoCacheDescriptorsWereOpen)
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func sourceOpenFailureProducesFailureForEveryDestinationAndPublishesNothing() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "source-open")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0x18, count: 2048), to: "clip.bin")
            let hooks = DestinationWriter.FanOutHooks(
                beforeSourceOpen: { _ in
                    throw NSError(
                        domain: NSPOSIXErrorDomain,
                        code: Int(EACCES),
                        userInfo: [NSLocalizedDescriptionKey: "Injected source-open failure"]
                    )
                }
            )
            let settings = CameraLabelSettings()
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .standard,
                settings: settings,
                progressCallback: { _ in },
                onFileResult: nil
            )

            #expect(operation.results.count == fixture.destinations.count)
            #expect(operation.results.allSatisfy {
                !$0.success
                    && $0.error?.localizedDescription.contains("source-open failure") == true
            })
            for destination in fixture.destinations {
                let outputRoot = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: destination,
                    settings: settings
                )
                #expect(!FileManager.default.fileExists(
                    atPath: outputRoot.appendingPathComponent("clip.bin").path
                ))
                let leftovers = try FileManager.default.contentsOfDirectory(atPath: outputRoot.path)
                #expect(!leftovers.contains { $0.hasPrefix(".bitmatch.tmp.") })
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func slowDestinationAppliesOneBufferBackpressureAndSourceOpensOnce() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "slow")
            defer { fixture.cleanup() }
            try fixture.write(Data(repeating: 0xa7, count: 8 * 1024 * 1024 + 19), to: "clip.bin")
            let probe = FanOutProbe()
            let hooks = DestinationWriter.FanOutHooks(
                sourceDidOpen: { probe.didOpen($0) },
                sourceDidRead: { source, data in
                    probe.didRead(source, count: data.count)
                    return data
                },
                beforeWrite: { destination, _, _ in
                    guard destination == 1 else { return }
                    try await Task.sleep(for: .milliseconds(20))
                    probe.slowWriteFinished()
                }
            )
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .standard,
                settings: CameraLabelSettings(),
                progressCallback: { _ in },
                onFileResult: nil
            )

            #expect(operation.results.count == 2)
            #expect(operation.results.allSatisfy { $0.success })
            #expect(probe.openCount(for: fixture.source.appendingPathComponent("clip.bin")) == 1)
            #expect(
                probe.bytesRead(for: fixture.source.appendingPathComponent("clip.bin"))
                    == 8 * 1024 * 1024 + 19
            )
            #expect(probe.maximumReadLead <= 1)
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func sourceMutationFailsEveryDestinationWithoutPublishing() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "mutation")
            defer { fixture.cleanup() }
            let sourceFile = fixture.source.appendingPathComponent("clip.bin")
            try fixture.write(Data(repeating: 0x41, count: 2 * 1024 * 1024), to: "clip.bin")
            let probe = FanOutProbe()
            let hooks = DestinationWriter.FanOutHooks(sourceDidRead: { _, data in
                guard probe.takeOnce() else { return data }
                let handle = try FileHandle(forWritingTo: sourceFile)
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: Data([0x42]))
                return data
            })
            let settings = CameraLabelSettings()
            let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .standard,
                settings: settings,
                progressCallback: { _ in },
                onFileResult: nil
            )

            #expect(operation.results.count == 2)
            #expect(operation.results.allSatisfy { !$0.success })
            for destination in fixture.destinations {
                let output = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: destination,
                    settings: settings
                ).appendingPathComponent("clip.bin")
                #expect(!FileManager.default.fileExists(atPath: output.path))
            }
            #else
            #expect(true)
            #endif
        }
    }

    /// Plant: remove activeOperations.requestCancellation() from
    /// TransferPipeline.cancelOperation(); the blocked write must hit the
    /// caller's watchdog instead of settling as an explicit cancellation.
    @Test
    func cancellationMidBroadcastPublishesNothingAndReportsNoSuccess() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "cancel")
            defer { fixture.cleanup() }
            let sourceBytes = Data(repeating: 0x33, count: 4 * 1024 * 1024)
            try fixture.write(sourceBytes, to: "clip.bin")
            let (entered, entrySignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
            defer { entrySignal.finish() }
            let successes = FanOutProbe()
            let hooks = DestinationWriter.FanOutHooks(beforeWrite: { destination, _, chunk in
                guard destination == 1, chunk == 0 else { return }
                entrySignal.yield(())
                // This sleep is the blocked-write cancellation point, not a
                // readiness estimate. The structured caller always joins it.
                try await Task.sleep(for: .seconds(30))
            })
            let pipeline = fixture.pipeline(hooks: hooks)
            try await withThrowingTaskGroup(of: FanOutCancellationEvent.self) { children in
                // On an early operation error, failed requirement, watchdog or
                // parent cancellation, cancel AND join every child before the
                // fixture can be removed. No unowned 30-second task survives.
                defer { children.cancelAll() }
                children.addTask {
                    do {
                        _ = try await pipeline.performFileOperation(
                            sourceURL: fixture.source,
                            destinationURLs: fixture.destinations,
                            verificationMode: .standard,
                            settings: CameraLabelSettings(),
                            progressCallback: { _ in },
                            onFileResult: { result in
                                if result.success { successes.recordSuccess() }
                            }
                        )
                        return .completed
                    } catch is CancellationError {
                        return .cancelled
                    }
                }
                children.addTask {
                    var iterator = entered.makeAsyncIterator()
                    guard await iterator.next() != nil else { throw CancellationError() }
                    return .entered
                }
                children.addTask {
                    // A liveness failure bounds this test; elapsed time never
                    // substitutes for proof that the write actually started.
                    try await Task.sleep(for: .seconds(10))
                    return .watchdogExpired
                }
                let firstEvent = try await children.next()
                try #require(firstEvent == .entered,
                    "The second destination must enter its blocked first write before cancellation")
                try Task.checkCancellation()
                pipeline.cancelOperation()
                let terminalEvent = try await children.next()
                try #require(terminalEvent == .cancelled,
                    "The blocked fan-out operation must settle through CancellationError")
            }
            try Task.checkCancellation()

            #expect(successes.successCount == 0)
            #expect(try Data(contentsOf: fixture.source.appendingPathComponent("clip.bin")) == sourceBytes)
            for destination in fixture.destinations {
                let output = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: destination,
                    settings: CameraLabelSettings()
                ).appendingPathComponent("clip.bin")
                #expect(!FileManager.default.fileExists(atPath: output.path))
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func corpusMatchesStraightCopyByteForByteAndByDigest() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "golden")
            defer { fixture.cleanup() }
            let corpus: [(String, Data)] = [
                ("empty", Data()),
                ("one-byte", Data([0xff])),
                ("boundary", Data(repeating: 0x11, count: 1024 * 1024)),
                ("two-boundaries", Data(repeating: 0x12, count: 2 * 1024 * 1024)),
                ("boundary-plus-one", Data(repeating: 0x22, count: 1024 * 1024 + 1)),
                ("deep/a/b/c/multi-buffer", Data(repeating: 0x44, count: 2 * 1024 * 1024 + 37))
            ]
            for (path, data) in corpus { try fixture.write(data, to: path) }
            let reference = fixture.root.appendingPathComponent("REFERENCE")
            try FileManager.default.copyItem(at: fixture.source, to: reference)
            let probe = FanOutProbe()
            let expectedCopiedBytes = Int64(corpus.reduce(0) { $0 + $1.1.count } * fixture.destinations.count)
            let operation = try await fixture.pipeline(
                hooks: DestinationWriter.FanOutHooks(sourceDidOpen: { probe.didOpen($0) })
            ).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: .thorough,
                settings: CameraLabelSettings(),
                progressCallback: { probe.recordProgress($0) },
                onFileResult: nil
            )

            #expect(operation.results.count == corpus.count * fixture.destinations.count)
            #expect(operation.results.allSatisfy { $0.success })
            #expect(probe.maximumProgressBytes == expectedCopiedBytes)
            #expect(probe.completedPerDestination == Array(repeating: corpus.count, count: fixture.destinations.count))
            #expect(probe.lastProgress?.currentStage == .completed)
            #expect(probe.lastProgress?.overallProgress == 1.0)
            for (path, _) in corpus {
                #expect(probe.openCount(for: fixture.source.appendingPathComponent(path)) == 1)
                let referenceFile = reference.appendingPathComponent(path)
                let referenceData = try Data(contentsOf: referenceFile)
                let referenceDigest = SHA256.hash(data: referenceData)
                let expectedSHA256 = referenceDigest.map { String(format: "%02x", $0) }.joined()
                let expectedMD5 = Insecure.MD5.hash(data: referenceData).map { String(format: "%02x", $0) }.joined()
                for destination in fixture.destinations {
                    let output = SafetyValidator.resolvedDestinationRoot(
                        source: fixture.source,
                        destination: destination,
                        settings: CameraLabelSettings()
                    ).appendingPathComponent(path)
                    let outputData = try Data(contentsOf: output)
                    #expect(outputData == referenceData)
                    #expect(SHA256.hash(data: outputData) == referenceDigest)
                    var row: FileOperationResult?
                    for result in operation.results where result.destinationURL.path == output.path {
                        row = result
                        break
                    }
                    #expect(row?.verificationResult?.sourceChecksum == expectedSHA256)
                    #expect(row?.verificationResult?.destinationChecksum == expectedSHA256)
                    #expect(row?.verificationResult?.sourceDigests?.md5 == expectedMD5)
                    #expect(row?.verificationResult?.destinationDigests?.md5 == expectedMD5)
                }
            }
            #expect(fixture.verdict(for: operation, settings: CameraLabelSettings()).success)
            #else
            #expect(true)
            #endif
        }
    }

    /// Settings shows people these reads in words (`VerificationPicture` in the
    /// app). Whoever changes a number here must change the words there.
    @Test
    func readPassCountsMatchEachVerificationMode() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let expectations: [(VerificationMode, Int, Int)] = [
                (.quick, 0, 0),
                (.standard, 0, 1),
                (.thorough, 1, 1),
                (.paranoid, 2, 2)
            ]
            for (mode, expectedVerificationSourceOpens, expectedDestinationOpens) in expectations {
                let fixture = try FanOutFixture(name: "read-count-\(mode.rawValue)")
                defer { fixture.cleanup() }
                try fixture.write(Data(repeating: 0x6d, count: 1024 * 1024 + 17), to: "clip.bin")
                let probe = FanOutProbe()
                let checksum = CountingChecksumService()
                let hooks = DestinationWriter.FanOutHooks(
                    sourceDidOpen: { probe.didOpen($0) },
                    destinationDidOpenForRead: { destination, path in
                        probe.destinationDidOpen(destination: destination, path: path)
                    },
                    destinationDidRead: { destination, path, count in
                        probe.destinationDidRead(destination: destination, path: path, count: count)
                    },
                    verificationSourceDidOpen: { path in probe.verificationSourceDidOpen(path: path) }
                )
                let operation = try await fixture.pipeline(checksum: checksum, hooks: hooks).performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: mode,
                    settings: CameraLabelSettings(),
                    progressCallback: { _ in },
                    onFileResult: nil
                )

                let copySourceOpens = probe.openCount(for: fixture.source.appendingPathComponent("clip.bin"))
                #expect(copySourceOpens == 1)
                #expect(probe.verificationSourceOpenCount(path: "clip.bin") == expectedVerificationSourceOpens)
                if mode == .thorough {
                    #expect(copySourceOpens + expectedVerificationSourceOpens == 2)
                }
                #expect(checksum.calls == 0, "fan-out verification reread the source through ChecksumService")
                for destination in fixture.destinations.indices {
                    #expect(probe.destinationOpenCount(destination: destination, path: "clip.bin") == expectedDestinationOpens)
                    if expectedDestinationOpens > 0 {
                        #expect(probe.destinationBytesRead(destination: destination, path: "clip.bin") > 0)
                    }
                }
                if mode == .quick {
                    #expect(operation.results.allSatisfy { $0.verificationResult == nil })
                } else {
                    #expect(operation.results.allSatisfy { $0.verificationResult?.matches == true })
                    #expect(operation.results.allSatisfy { $0.verificationResult?.destinationDigests?.md5 != nil })
                    #expect(operation.results.allSatisfy { $0.verificationResult?.destinationReadIdentity != nil })
                }
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func thoroughCopyStreamCorruptionIsCaughtByIndependentCardReread() async throws {
        try await assertCopyStreamCorruption(mode: .thorough, expectsSafeVerdict: false)
    }

    @Test
    func paranoidCopyStreamCorruptionIsCaughtByByteComparison() async throws {
        try await assertCopyStreamCorruption(mode: .paranoid, expectsSafeVerdict: false)
    }

    @Test
    func standardCopyStreamCorruptionIsNotCaughtKnownStandardTradeOff() async throws {
        try await assertCopyStreamCorruption(mode: .standard, expectsSafeVerdict: true)
    }

    @Test
    func repeatablyWrongSourceReadsDuringNewCopyCannotEstablishOriginalCameraBytes() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let original = Data(repeating: 0x35, count: 8193)
            for mode in VerificationMode.allCases {
                let fixture = try FanOutFixture(name: "repeatable-source-read-\(mode.rawValue)")
                defer { fixture.cleanup() }
                try fixture.write(original, to: "clip.bin")
                let corrupt: @Sendable (Data) -> Data = { data in
                    guard !data.isEmpty else { return data }
                    var wrong = data
                    wrong[wrong.startIndex] ^= 0xff
                    return wrong
                }
                var hooks = DestinationWriter.FanOutHooks(
                    transformVerificationSourceRead: { _, data in corrupt(data) })
                hooks.transformCopySourceRead = corrupt
                let operation = try await fixture.pipeline(hooks: hooks).performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: mode,
                    settings: CameraLabelSettings(),
                    progressCallback: { _ in },
                    onFileResult: nil
                )

                // The real source stays untouched. Every simulated card read
                // returned the same wrong byte, so independent rereads cannot
                // recover the original byte without outside evidence.
                #expect(try Data(contentsOf: fixture.source.appendingPathComponent("clip.bin")) == original)
                for destination in fixture.destinations {
                    let output = SafetyValidator.resolvedDestinationRoot(
                        source: fixture.source, destination: destination,
                        settings: CameraLabelSettings()
                    ).appendingPathComponent("clip.bin")
                    #expect(try Data(contentsOf: output) == corrupt(original))
                }
                let verdict = fixture.verdict(for: operation, settings: CameraLabelSettings())
                if mode == .quick {
                    #expect(!verdict.success && verdict.copiedNotVerified)
                } else {
                    #expect(verdict.success)
                    #expect(operation.results.allSatisfy { $0.verificationResult?.matches == true })
                }
            }
            #else
            #expect(true)
            #endif
        }
    }

    private func assertCopyStreamCorruption(
        mode: VerificationMode,
        expectsSafeVerdict: Bool
    ) async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "copy-stream-corruption-\(mode.rawValue)")
            defer { fixture.cleanup() }
            let original = Data(repeating: 0x35, count: 4 * 1024 * 1024 + 17)
            try fixture.write(original, to: "clip.bin")
            let operation = try await fixture.pipeline(hooks: .init(sourceDidRead: { _, data in
                var corrupted = data
                corrupted[corrupted.startIndex] ^= 0xff
                return corrupted
            })).performFileOperation(
                sourceURL: fixture.source,
                destinationURLs: fixture.destinations,
                verificationMode: mode,
                settings: CameraLabelSettings(),
                progressCallback: { _ in },
                onFileResult: nil
            )

            let verdict = fixture.verdict(for: operation, settings: CameraLabelSettings())
            #expect(verdict.success == expectsSafeVerdict)
            #expect(operation.results.allSatisfy {
                $0.verificationResult?.matches == expectsSafeVerdict
            })
            for destination in fixture.destinations {
                let root = SafetyValidator.resolvedDestinationRoot(
                    source: fixture.source,
                    destination: destination,
                    settings: CameraLabelSettings()
                )
                if expectsSafeVerdict {
                    let output = root.appendingPathComponent("clip.bin")
                    #expect(try Data(contentsOf: output) != original)
                } else {
                    // First failure is preserved at the marked name; the
                    // failed re-copy's file stays at the normal name because
                    // the marked name is occupied. Neither is original.
                    let marked = root.appendingPathComponent("clip.bin.bitmatch-failed")
                    #expect(try Data(contentsOf: marked) != original)
                    #expect(try Data(contentsOf: root.appendingPathComponent("clip.bin")) != original)
                }
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func missingSourceEvidenceDigestFallsBackToChecksumService() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            let fixture = try FanOutFixture(name: "missing-source-digest")
            defer { fixture.cleanup() }
            let data = Data(repeating: 0x3c, count: 8193)
            try fixture.write(data, to: "clip.bin")
            let source = fixture.source.appendingPathComponent("clip.bin")
            let destination = fixture.destinations[0].appendingPathComponent("clip.bin")
            try data.write(to: destination)

            var sourceStat = stat()
            #expect(lstat(source.path, &sourceStat) == 0)
            let evidence = DestinationWriter.SourceReadEvidence(
                digests: VerifiedDigests(md5: Insecure.MD5.hash(data: data).hexString),
                identity: VerifiedFileIdentity(
                    device: UInt64(sourceStat.st_dev),
                    inode: UInt64(sourceStat.st_ino),
                    size: Int64(sourceStat.st_size),
                    modificationSeconds: Int64(sourceStat.st_mtimespec.tv_sec),
                    modificationNanoseconds: Int64(sourceStat.st_mtimespec.tv_nsec),
                    changeSeconds: Int64(sourceStat.st_ctimespec.tv_sec),
                    changeNanoseconds: Int64(sourceStat.st_ctimespec.tv_nsec)
                )
            )
            let checksum = CountingChecksumService()
            let pinned = try PinnedDestinationDirectory.open(
                destination: fixture.destinations[0],
                rootComponents: []
            )
            let result = try await DestinationWriter.verifyPinnedDestinationFileAndInspectClip(
                source: source,
                pinnedRoot: pinned,
                relativePath: "clip.bin",
                verificationMode: .standard,
                checksumService: checksum,
                clipURL: source,
                sourceReadEvidence: evidence
            ).verification

            #expect(result.matches)
            #expect(checksum.calls == 1)
            #expect(checksum.calls(for: .sha256) == 1)
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func corruptedPublishedByteNeverProducesASafeVerdictInAnyMode() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            for mode in VerificationMode.allCases {
                let fixture = try FanOutFixture(name: "corrupt-\(mode.rawValue)")
                defer { fixture.cleanup() }
                try fixture.write(Data(repeating: 0x4a, count: 8193), to: "clip.bin")
                let operation = try await fixture.pipeline(hooks: .init(afterPublish: { _, root in
                    let file = root.appendingPathComponent("clip.bin")
                    let handle = try FileHandle(forWritingTo: file)
                    defer { try? handle.close() }
                    try handle.write(contentsOf: Data([0xb5]))
                })).performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: mode,
                    settings: CameraLabelSettings(),
                    progressCallback: { _ in },
                    onFileResult: nil
                )
                let verdict = fixture.verdict(for: operation, settings: CameraLabelSettings())
                #expect(!verdict.success)
                if mode == .quick {
                    #expect(verdict.copiedNotVerified)
                } else {
                    #expect(operation.results.allSatisfy { $0.verificationResult?.matches == false })
                }
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func sourceMutationDuringFanOutFailsEveryMode() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            for mode in VerificationMode.allCases {
                let fixture = try FanOutFixture(name: "source-change-\(mode.rawValue)")
                defer { fixture.cleanup() }
                let sourceFile = fixture.source.appendingPathComponent("clip.bin")
                try fixture.write(Data(repeating: 0x21, count: 2 * 1024 * 1024), to: "clip.bin")
                let once = FanOutProbe()
                let operation = try await fixture.pipeline(hooks: .init(sourceDidRead: { _, data in
                    guard once.takeOnce() else { return data }
                    let handle = try FileHandle(forWritingTo: sourceFile)
                    defer { try? handle.close() }
                    try handle.seekToEnd()
                    try handle.write(contentsOf: Data([0xff]))
                    return data
                })).performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: mode,
                    settings: CameraLabelSettings(),
                    progressCallback: { _ in },
                    onFileResult: nil
                )
                #expect(operation.results.allSatisfy { !$0.success })
                #expect(!fixture.verdict(for: operation, settings: CameraLabelSettings()).success)
            }
            #else
            #expect(true)
            #endif
        }
    }

    @Test
    func sourceMutationAfterPublishWithRestoredMtimeFailsVerifiedModes() async throws {
        try await FileOperationsTestLock.shared.run {
            #if os(macOS)
            for mode in [VerificationMode.standard, .thorough, .paranoid] {
                let fixture = try FanOutFixture(name: "source-change-after-publish-\(mode.rawValue)")
                defer { fixture.cleanup() }
                let sourceFile = fixture.source.appendingPathComponent("clip.bin")
                try fixture.write(Data(repeating: 0x21, count: 8193), to: "clip.bin")
                var sourceInfo = stat()
                guard lstat(sourceFile.path, &sourceInfo) == 0 else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                }
                let originalAccessSeconds = sourceInfo.st_atimespec.tv_sec
                let originalAccessNanoseconds = sourceInfo.st_atimespec.tv_nsec
                let originalModificationSeconds = sourceInfo.st_mtimespec.tv_sec
                let originalModificationNanoseconds = sourceInfo.st_mtimespec.tv_nsec
                let once = FanOutProbe()
                let operation = try await fixture.pipeline(hooks: .init(afterPublish: { _, _ in
                    guard once.takeOnce() else { return }
                    let handle = try FileHandle(forWritingTo: sourceFile)
                    defer { try? handle.close() }
                    try handle.seek(toOffset: 0)
                    try handle.write(contentsOf: Data([0xff]))
                    var times = [
                        timespec(tv_sec: originalAccessSeconds, tv_nsec: originalAccessNanoseconds),
                        timespec(tv_sec: originalModificationSeconds, tv_nsec: originalModificationNanoseconds)
                    ]
                    guard utimensat(AT_FDCWD, sourceFile.path, &times, 0) == 0 else {
                        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
                    }
                })).performFileOperation(
                    sourceURL: fixture.source,
                    destinationURLs: fixture.destinations,
                    verificationMode: mode,
                    settings: CameraLabelSettings(),
                    progressCallback: { _ in },
                    onFileResult: nil
                )

                #expect(!fixture.verdict(for: operation, settings: CameraLabelSettings()).success)
                #expect(operation.results.allSatisfy { !$0.success })
            }
            #else
            #expect(true)
            #endif
        }
    }
}

private enum FanOutFault: String, CaseIterable, Sendable {
    case write
    case fullSync
    case close
    case publishExists
    case vanished

    var error: NSError {
        let code = self == .vanished ? Int(ENODEV) : Int(EIO)
        return NSError(
            domain: NSPOSIXErrorDomain,
            code: code,
            userInfo: [NSLocalizedDescriptionKey: "Injected \(rawValue) failure"]
        )
    }
}

private enum FanOutCancellationEvent: Equatable, Sendable {
    case entered, completed, cancelled, watchdogExpired
}

private final class FanOutProbe: Sendable {
    private struct State: Sendable {
        var opened: [String: Int] = [:]
        var bytesRead: [String: Int] = [:]
        var reads = 0
        var slowWrites = 0
        var maximumReadLead = 0
        var once = false
        var successes = 0
        var maximumProgressBytes: Int64 = 0
        var completedPerDestination: [Int] = []
        var noCacheDestinations: Set<Int> = []
        var allNoCacheDescriptorsWereOpen = true
        var directFinalDecisions: Set<Int> = []
        var destinationOpens: [String: Int] = [:]
        var destinationBytes: [String: Int] = [:]
        var verificationSourceOpens: [String: Int] = [:]
        var lastProgress: OperationProgress?
    }

    private let state = Mutex(State())

    /// The engine hands hooks symlink-resolved source URLs while fixtures
    /// are built from `temporaryDirectory` (`/var/...` vs `/private/var/...`),
    /// so key every counter by the resolved path on both record and query.
    private func key(_ source: URL) -> String { source.resolvingSymlinksInPath().path }

    func didOpen(_ source: URL) {
        state.withLock { $0.opened[key(source), default: 0] += 1 }
    }

    func openCount(for source: URL) -> Int {
        state.withLock { $0.opened[key(source), default: 0] }
    }

    func didRead(_ source: URL, count: Int) {
        state.withLock {
            $0.bytesRead[key(source), default: 0] += count
            $0.reads += 1
            $0.maximumReadLead = max($0.maximumReadLead, $0.reads - $0.slowWrites)
        }
    }

    func bytesRead(for source: URL) -> Int {
        state.withLock { $0.bytesRead[key(source), default: 0] }
    }

    func slowWriteFinished() { state.withLock { $0.slowWrites += 1 } }
    var maximumReadLead: Int { state.withLock { $0.maximumReadLead } }

    func takeOnce() -> Bool {
        state.withLock {
            guard !$0.once else { return false }
            $0.once = true
            return true
        }
    }

    func recordSuccess() { state.withLock { $0.successes += 1 } }
    var successCount: Int { state.withLock { $0.successes } }

    func recordProgress(_ progress: OperationProgress) {
        state.withLock {
            $0.lastProgress = progress
            $0.maximumProgressBytes = max($0.maximumProgressBytes, progress.bytesProcessed ?? 0)
            if let completed = progress.perDestinationCompleted {
                $0.completedPerDestination = completed
            }
        }
    }

    var maximumProgressBytes: Int64 { state.withLock { $0.maximumProgressBytes } }
    var completedPerDestination: [Int] { state.withLock { $0.completedPerDestination } }
    var lastProgress: OperationProgress? { state.withLock { $0.lastProgress } }

    func recordNoCache(destination: Int, descriptorIsOpen: Bool) {
        state.withLock {
            $0.noCacheDestinations.insert(destination)
            $0.allNoCacheDescriptorsWereOpen = $0.allNoCacheDescriptorsWereOpen && descriptorIsOpen
        }
    }

    var noCacheDestinations: Set<Int> { state.withLock { $0.noCacheDestinations } }
    var allNoCacheDescriptorsWereOpen: Bool { state.withLock { $0.allNoCacheDescriptorsWereOpen } }

    func shouldForceDirectFinal(for destination: Int) -> Bool {
        _ = state.withLock { $0.directFinalDecisions.insert(destination) }
        return destination == 1
    }

    var directFinalDecisions: Set<Int> { state.withLock { $0.directFinalDecisions } }

    private func destinationKey(destination: Int, path: String) -> String { "\(destination):\(path)" }

    func destinationDidOpen(destination: Int, path: String) {
        state.withLock { $0.destinationOpens[destinationKey(destination: destination, path: path), default: 0] += 1 }
    }

    func destinationDidRead(destination: Int, path: String, count: Int) {
        state.withLock { $0.destinationBytes[destinationKey(destination: destination, path: path), default: 0] += count }
    }

    func destinationOpenCount(destination: Int, path: String) -> Int {
        state.withLock { $0.destinationOpens[destinationKey(destination: destination, path: path), default: 0] }
    }

    func destinationBytesRead(destination: Int, path: String) -> Int {
        state.withLock { $0.destinationBytes[destinationKey(destination: destination, path: path), default: 0] }
    }

    func verificationSourceDidOpen(path: String) {
        state.withLock { $0.verificationSourceOpens[path, default: 0] += 1 }
    }

    func verificationSourceOpenCount(path: String) -> Int {
        state.withLock { $0.verificationSourceOpens[path, default: 0] }
    }
}

private final class CountingChecksumService: ChecksumService, @unchecked Sendable {
    private let lock = NSLock()
    private var callCounts: [ChecksumAlgorithm: Int] = [:]

    var calls: Int { lock.withLock { callCounts.values.reduce(0, +) } }

    func calls(for algorithm: ChecksumAlgorithm) -> Int {
        lock.withLock { callCounts[algorithm, default: 0] }
    }

    func generateChecksum(
        for fileURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> String {
        lock.withLock { callCounts[type, default: 0] += 1 }
        return try await ChecksumEngine.shared.generateChecksum(
            for: fileURL,
            type: type,
            progressCallback: progressCallback
        )
    }

    func verifyFileIntegrity(
        sourceURL: URL,
        destinationURL: URL,
        type: ChecksumAlgorithm,
        progressCallback: ProgressCallback?
    ) async throws -> VerificationResult {
        try await ChecksumEngine.shared.verifyFileIntegrity(
            sourceURL: sourceURL,
            destinationURL: destinationURL,
            type: type,
            progressCallback: progressCallback
        )
    }

    func performByteComparison(
        sourceURL: URL,
        destinationURL: URL,
        progressCallback: ProgressCallback?
    ) async throws -> Bool {
        try await ChecksumEngine.shared.performByteComparison(
            sourceURL: sourceURL,
            destinationURL: destinationURL,
            progressCallback: progressCallback
        )
    }
}

private extension Sequence where Element == UInt8 {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}

private final class FanOutFixture: Sendable {
    let root: URL
    let source: URL
    let destinations: [URL]

    init(name: String) throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("bitmatch-fanout-\(name)-\(UUID().uuidString)")
        self.root = root
        self.source = root.appendingPathComponent("SOURCE")
        self.destinations = ["DEST_A", "DEST_B"].map { root.appendingPathComponent($0) }
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        for destination in destinations {
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        }
    }

    func write(_ data: Data, to relativePath: String) throws {
        let file = source.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: file)
    }

    func pipeline(
        checksum: any ChecksumService = ChecksumEngine.shared,
        hooks: DestinationWriter.FanOutHooks
    ) -> TransferPipeline {
        TransferPipeline(
            fileSystem: LocalFileAccess(),
            checksum: checksum,
            fanOutHooks: hooks
        )
    }

    func verdict(
        for operation: FileOperation,
        settings: CameraLabelSettings
    ) -> TransferCompletion.Verdict {
        TransferCompletion.verdict(
            rows: TransferCompletion.rows(from: operation),
            sourceFiles: operation.sourceManifest,
            destinations: destinations,
            source: source,
            settings: settings,
            mode: operation.verificationMode,
            generateASCMHL: false,
            handoffIssues: [],
            reportIssue: nil,
            project: .init(didPersist: true, locallySafe: nil)
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }
}
