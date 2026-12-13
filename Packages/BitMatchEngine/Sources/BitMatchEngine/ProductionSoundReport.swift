import Foundation

/// Separate, optional report. Each source recording is listed once, including
/// files whose metadata or verified backup is unavailable.
public enum ProductionSoundReport {
    private static func isRecording(_ row: ResultRow) -> Bool {
        // History may build a menu for a large transfer. Check just the
        // suffix before inspecting result state or allocating a file URL.
        let suffix = row.path.suffix(5).lowercased()
        return (suffix.hasSuffix(".wav") || suffix.hasSuffix(".bwf") || suffix == ".rf64" || suffix == ".bw64")
            && row.isInSelectedPlan
    }

    public static func canOfferReport(_ record: LocalTransferRecord) -> Bool {
        !record.state.showsInQueue && record.verificationMode != .quick &&
            record.results.contains { isRecording($0) && $0.hasVerifiedCopyEvidence }
    }

    public static func csv(record: LocalTransferRecord,
                           progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> Data {
        let source = record.runSourceURL ?? record.source.url
        let rows = Dictionary(grouping: TransferJournal.plannedRows(record).filter(isRecording), by: \.path)
        guard !record.state.showsInQueue, !rows.isEmpty, record.destinations.count == record.resultDestinationURLs.count
        else { throw FileOperationError.unsafeOperation("No recorded WAVE files were found for this transfer.") }
        var csv = EvidenceWriter.csvRow(["File", "Status", "Backup", "Project", "Sound roll", "Scene", "Take",
                                         "Circled", "Track names", "Channels", "Sample rate (Hz)", "Bits",
                                         "Start samples", "Frame rate", "TC flag", "Start timecode", "Notes"])
        var opened: [Int: (LocalTransferReadAccess, PinnedDestinationDirectory)] = [:]
        defer { for (access, _) in opened.values { access.release() } }
        var offline = Set<Int>()
        progress(0, rows.count)
        for (number, key) in rows.keys.sorted().enumerated() {
            try Task.checkCancellation()
            let path = RecordedBackupFile.relative(key, under: source) ?? (key as NSString).lastPathComponent
            var status = "No verified SHA-256 record"
            var backup = ""
            var metadata: ProductionSoundMetadata?
            let copies = rows[key] ?? []
            let checksums = Set(copies.flatMap { [$0.checksum, $0.recordedChecksumBeforeFailure].compactMap { $0?.lowercased() } })
            if checksums.count > 1 || Set(copies.map(\.size)).count > 1 {
                status = "Conflicting records"
            } else if record.verificationMode != .quick {
                for row in copies {
                    try Task.checkCancellation()
                    guard let destination = row.destinationPath,
                          let index = record.resultDestinationURLs.firstIndex(where: { PathContainment.isWithin(destination, root: $0.path) }),
                          let file = RecordedBackupFile(row: row, source: source, root: record.resultDestinationURLs[index]) else { continue }
                    status = "Backup unavailable or checksum changed"
                    guard !offline.contains(index) else { continue }
                    if opened[index] == nil {
                        do {
                            let access = try record.destinations[index].beginReadAccess()
                            do {
                                let root = try PinnedDestinationDirectory.open(destination: access.url, rootComponents: [], createMissing: false)
                                opened[index] = (access, root)
                            } catch { access.release(); throw error }
                        } catch { offline.insert(index); continue }
                    }
                    guard let (access, root) = opened[index] else { continue }
                    do {
                        var parsed: ProductionSoundMetadata?
                        _ = try file.read(from: root, at: file.backupPath, inspect: { handle in
                            do { parsed = try ProductionSoundMetadata.read(handle, size: file.size) }
                            catch is ProductionSoundMetadata.Invalid { parsed = nil }
                        })
                        try record.destinations[index].validateIdentity(at: access.url)
                        backup = "Backup \(index + 1)"
                        metadata = parsed
                        if parsed?.conflictingTimestamps == true {
                            status = "SHA-256 checked, conflicting timestamps"
                        } else if let parsed {
                            status = parsed.timecode == nil ? "SHA-256 checked, timecode unavailable" : "SHA-256 checked"
                        } else { status = "SHA-256 checked, unreadable WAVE metadata" }
                        break
                    } catch is CancellationError { throw CancellationError() }
                    catch { continue }
                }
            }
            let info = metadata?.fields ?? [:]
            let columns: [String] = [path, status, backup, info["PROJECT"] ?? "", info["TAPE"] ?? "",
                info["SCENE"] ?? "", info["TAKE"] ?? "", info["CIRCLED"] ?? "",
                metadata?.tracks.joined(separator: " | ") ?? "", metadata.map { String($0.channels) } ?? "",
                metadata.map { String($0.sampleRate) } ?? "", metadata.map { String($0.bits) } ?? "",
                metadata?.samples.map(String.init) ?? "", info["TIMECODE_RATE"] ?? "", info["TIMECODE_FLAG"] ?? "",
                metadata?.timecode ?? "", info["NOTE"] ?? ""]
            csv += EvidenceWriter.csvRow(columns)
            progress(number + 1, rows.count)
        }
        try Task.checkCancellation()
        return Data(csv.utf8)
    }
}
