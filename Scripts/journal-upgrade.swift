// Run with test-journal-upgrade.sh. The writer and reader link different engines.
import BitMatchEngine
import Foundation

struct ProbeFailure: Error { let reason: String }
func check(_ ok: Bool, _ reason: String) throws {
    if !ok { throw ProbeFailure(reason: reason) }
}

struct Snapshot: Codable {
    let ids: [UUID]
    let bookmarks: [[Data]]
    init(_ records: [LocalTransferRecord]) {
        ids = records.map(\.id)
        bookmarks = records.map { [$0.source.bookmark] + $0.destinations.map(\.bookmark) }
    }
}

func run() throws {
    try check(CommandLine.arguments.count == 3 && ["write", "read", "reopen"].contains(CommandLine.arguments[1]),
              "Use test-journal-upgrade.sh")
    let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    let file = root.appendingPathComponent("journal.json")
    let journal = TransferJournal(fileURL: file)
    let card = root.appendingPathComponent("Roll01", isDirectory: true)
    let backups = ["A", "B"].map { root.appendingPathComponent($0, isDirectory: true) }

    if CommandLine.arguments[1] == "write" {
        for folder in [card] + backups {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let clip = card.appendingPathComponent("A001.mov")
        try Data("clip".utf8).write(to: clip)
        let settings = CameraLabelSettings()
        func enqueue() throws -> UUID {
            try journal.enqueue(sourceURL: card, destinationURLs: backups, verificationMode: .standard,
                                cameraSettings: settings, reportSettings: ReportPrefs(makeReport: false),
                                generateASCMHL: false)
        }

        let completed = try enqueue()
        try journal.markRunning(id: completed)
        try journal.recordPlan(id: completed, fileCounts: [1, 1], selectedSourceBytes: 4)
        let rows = backups.map { target in
            let copy = SafetyValidator.resolvedDestinationRoot(source: card, destination: target, settings: settings)
            return ResultRow(path: clip.path, status: ResultOutcome.verified.statusText, size: 4, checksum: "fixture",
                             destination: target.lastPathComponent, destinationPath: copy.appendingPathComponent("A001.mov").path)
        }
        try journal.finish(id: completed, results: rows, summary: "Verified", hadIssues: false,
                           sourceFingerprint: "fixture-031")
        let failed = try enqueue()
        try journal.markRunning(id: failed)
        let mismatch = ResultRow(path: clip.path, status: ResultOutcome.checksumMismatch.statusText,
                                 size: 4, checksum: nil, destination: "A", destinationPath: rows[0].destinationPath)
        try journal.interrupt(id: failed, summary: "Read failed on re-copy", results: [mismatch], reason: .sourceReadFailed)
        _ = try journal.requeue(id: failed)
        // The old process exits with a distinct attempt still running.
        let running = try enqueue()
        try journal.markRunning(id: running)
        try journal.recordPlan(id: running, fileCounts: [1, 1])
        try check(journal.records.filter { $0.state == .running }.count == 1, "Missing running attempt")
        try JSONEncoder().encode(Snapshot(journal.records)).write(to: root.appendingPathComponent("snapshot.json"))
    } else {
        let previous = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: root.appendingPathComponent("snapshot.json")))
        try check(journal.historyAvailable && journal.persistenceError == nil, journal.persistenceError ?? "History unavailable")
        let records = journal.records
        try check(previous.ids.count == 4 && records.map(\.id) == previous.ids, "Changed History")
        try check(Snapshot(records).bookmarks == previous.bookmarks, "Changed folder bookmarks")
        let (recovered, retry, failed, completed) = (records[0], records[1], records[2], records[3])
        try check(recovered.state == .interrupted && recovered.plannedFileCounts == [1, 1], "Lost interrupted run")
        try check(retry.state == .queued && retry.retryOf == failed.id, "Lost retry relationship")
        try check(failed.state == .interrupted && failed.failureReason == ResultFailureReason.sourceReadFailed.rawValue
                  && failed.results.first?.status == ResultOutcome.checksumMismatch.statusText, "Lost failure evidence")
        try check(SourceFaultLineage.assess(for: retry, in: records).preventsSafeToEraseClaim, "Retry lost warning")
        try check(completed.state == .completed && completed.results.count == 2
                  && completed.results.allSatisfy { $0.isVerifiedStatus }
                  && journal.matchingVerifiedRecord(sourceFingerprint: "fixture-031")?.id == completed.id,
                  "Lost completed evidence")
        print("Probe \(CommandLine.arguments[1]) preserved all attempts, retry, folder bookmarks and failure evidence.")
        if !(ProcessInfo.processInfo.environment["JOURNAL_PROBE_IDENTITY"] ?? "").isEmpty {
            let access = try journal.prepareToRun(id: retry.id)
            access.release()
            print("Restored retry folder access.")
        } else {
            print("Folder access untested. Set JOURNAL_PROBE_IDENTITY to a local development identity to test it.")
        }
    }
}

do {
    try run()
} catch {
    print("Journal probe failed: \(error)")
    exit(1)
}
