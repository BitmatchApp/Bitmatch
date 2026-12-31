#if os(macOS) && DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Darwin
import Foundation
import Testing
@testable import BitMatchEngine

/// One attempt for Scripts/test-pull-the-plug.py, which cuts it off, brings the
/// disks back and checks every byte itself. Skipped without its environment.
@Suite struct PullThePlugTests {
    private static let env = ProcessInfo.processInfo.environment

    private static func say(_ text: String) {
        // A file, because swift test holds output back and the parent acts on
        // each line at once. One write per line keeps them whole.
        guard let path = env["PLUG_SAID"] else { return }
        let line = Array((text.replacingOccurrences(of: "\n", with: " ") + "\n").utf8)
        let file = open(path, O_WRONLY | O_APPEND)
        guard file >= 0 else { return }
        defer { close(file) }
        _ = line.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
    }

    @Test(.enabled(if: env["PLUG_WORK"] != nil)) func attempt() async throws {
        let env = Self.env
        let work = URL(fileURLWithPath: try #require(env["PLUG_WORK"]), isDirectory: true)
        try #require(work.path.hasPrefix("/private/tmp/bitmatch-plug-"))
        let card = work.appendingPathComponent("CARD", isDirectory: true)
        let backups = ["one", "two"].map { work.appendingPathComponent($0, isDirectory: true) }
        let mode = env["PLUG_MODE"] ?? "ordinary"
        let delay = UInt32(env["PLUG_WRITE_DELAY"] ?? "0") ?? 0

        let journal = TransferJournal(fileURL: work.appendingPathComponent("history/history.json"))
        try #require(journal.persistenceError == nil)
        let id: UUID
        switch env["PLUG_START"] ?? "new" {
        case "retry", "recover":
            let last = try #require(journal.records.first)
            let fresh = env["PLUG_START"] == "recover"
            Self.say("state \(last.state) offers=\(last.offersFreshRecovery) hold=\(last.partialMayHoldClipName)")
            if fresh && !last.offersFreshRecovery { Self.say("nooffer"); return }
            do {
                id = last.state == .queued ? last.id
                    : try journal.requeue(id: last.id, recoverInNewFolders: fresh, expectedRevision: last.revision ?? 0)
            } catch { Self.say("refused requeue \(error)"); return }
        default:
            id = try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                     cameraSettings: .init(), reportSettings: .init())
        }
        let token = UUID()
        do { try journal.markRunning(id: id, operationID: token, reserveOutputFolders: true) } catch {
            Self.say("refused start \(error)"); return
        }
        let record = try #require(journal.records.first { $0.id == id })
        var settings = journal.reviewingSource(record.runCameraSettings, id: id, operationID: token,
                                               savePrefixes: mode == "partial")
        // As in the app: a retry or recovery copies the ordinary way.
        if (env["PLUG_START"] ?? "new") == "new" {
            switch mode {
            case "independent": settings.offloadBuffering = .independent
            case "cascade": settings.offloadBuffering = .cascade
            default: break
            }
        }
        if let read = settings.readPrefix {
            settings.readPrefix = { path in
                let found = try read(path)
                if found != nil { Self.say("reuses \(path)") }
                return found
            }
        }
        if let save = settings.savePrefix {
            settings.savePrefix = { path, ticket, fingerprint in
                do { try save(path, ticket, fingerprint) } catch { Self.say("unsaved \(path) \(error)"); throw error }
                if ticket != nil { Self.say("saved \(path)") }
            }
        }
        var hooks = DestinationWriter.FanOutHooks()
        hooks.checkpointStride = 4 * 1024 * 1024
        hooks.beforeWrite = { _, _, _ in if delay > 0 { usleep(delay) } }

        Self.say("pid \(getpid())")
        Self.say("start")
        do {
            let run = try await TransferPipeline(fileSystem: LocalFileAccess(), checksum: ChecksumEngine.shared, fanOutHooks: hooks)
                .performFileOperation(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                      settings: settings, progressCallback: { _ in }, onFileResult: nil)
            let verdict = TransferCompletion.verdict(rows: TransferCompletion.rows(from: run), sourceFiles: run.sourceManifest,
                destinations: backups, source: card, settings: settings, mode: .standard, generateASCMHL: false,
                handoffIssues: [], reportIssue: nil, project: .init(didPersist: true, locallySafe: nil),
                skippedFinderMetadataPaths: run.skippedFinderMetadataPaths)
            let roots = backups.map { SafetyValidator.resolvedDestinationRoot(source: card, destination: $0, settings: settings).path }
            for path in roots { Self.say("root \(path)") }
            for row in run.results where !row.success {
                Self.say("bad \(row.destinationURL.path) \(row.failureReason ?? "-") \(row.error?.localizedDescription ?? "-")")
            }
            Self.say("verdict \(verdict.success ? "safe" : "keep")")
        } catch { Self.say("threw \(error)") }
        // The parent decides when this process goes: the drives may be cut now.
        if env["PLUG_LINGER"] == "1" { sleep(30) }
    }
}
#endif
