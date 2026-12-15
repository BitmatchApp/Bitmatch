#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation

extension TransferSimulation {
    /// Two independently collected synthetic inventories, never a receipt
    /// imported from a backup or a substitute for the original manifest.
    struct Inventory: Sendable {
        struct File: Sendable {
            let path: String
            let size: Int64
            let digest: String
        }

        enum Origin: Sendable { case card, reopenedPrimary, cached }
        let attempt: UUID
        let mount: Mount
        let origin: Origin
        let started: UInt64
        let finished: UInt64
        let algorithm: SavedChecksumCheck.Algorithm
        let files: [File]

        /// Compare byte-exact names. A filesystem that rewrites Unicode may
        /// conservatively disqualify a relay. Record order need not match.
        fileprivate func matchingBytes(with other: Inventory) -> Int64? {
            guard !files.isEmpty, files.count == other.files.count,
                  (try? SafetyValidator.validatePortableRelativePaths(files.map(\.path))) != nil else { return nil }
            var remaining: [String: File] = [:]
            var bytes: Int64 = 0
            var leafKeys = Set<String>()
            let locale = Locale(identifier: "en_US_POSIX")
            for file in files {
                guard file.size >= 0, !file.path.contains("\0"), !file.path.contains("\\"),
                      file.digest.utf8.count == 64, file.digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
                let (sum, overflow) = bytes.addingReportingOverflow(file.size)
                guard !overflow else { return nil }
                bytes = sum
                let key = file.path.folding(options: .caseInsensitive, locale: locale)
                guard leafKeys.insert(key).inserted else { return nil }
                remaining[file.path] = file
            }
            for file in other.files {
                guard let original = remaining.removeValue(forKey: file.path),
                      original.path.utf8.elementsEqual(file.path.utf8),
                      original.size == file.size, file.digest.utf8.count == 64,
                      file.digest.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                      original.digest.lowercased() == file.digest.lowercased() else { return nil }
                // A regular file cannot also be another file's ancestor.
                let key = file.path.folding(options: .caseInsensitive, locale: locale)
                for slash in key.indices where key[slash] == "/" {
                    if leafKeys.contains(String(key[..<slash])) { return nil }
                }
            }
            return remaining.isEmpty ? bytes : nil
        }
    }

    struct RelayScenario: Sendable {
        enum State: Sendable { case unchangedAndIdle, writing, changed, unknown, unresolvedConcern }
        let attempt: UUID
        let mode: VerificationMode
        let wholeCard: Bool
        let state: State
        let stateObservedAt: UInt64
        let card: Mount
        let primary: Mount
        let secondary: Mount
        let lastPrimaryWrite: UInt64
        let original: Inventory
        let readback: Inventory
    }

    enum Relay: Equatable, Sendable {
        case unsupportedRun, storage(Hold), unsuitablePrimary, wrongOrigin, staleReadback, differentInventory
        case sourceConcern, candidateForBenchmark
    }

    /// Starting a real relay would still need leases, fresh handles and a new
    /// independent read of the secondary against the frozen card digests.
    static func relay(_ run: RelayScenario, reviewed: Observation, observation: Observation, now: UInt64) -> Relay {
        guard run.mode == .standard, run.wholeCard, run.state == .unchangedAndIdle else { return .unsupportedRun }
        if let hold = observation.conflict(sources: [run.card], destinations: [run.primary, run.secondary],
                                           reviewed: reviewed, now: now) {
            return .storage(hold)
        }
        guard observation.local[run.primary]?.medium == .solidState else { return .unsuitablePrimary }
        let card = run.original
        let copy = run.readback
        guard card.attempt == run.attempt, copy.attempt == run.attempt,
              card.mount == run.card, copy.mount == run.primary,
              card.origin == .card, copy.origin == .reopenedPrimary,
              card.algorithm == .sha256, copy.algorithm == .sha256 else { return .wrongOrigin }
        guard card.started <= card.finished, card.finished <= run.lastPrimaryWrite,
              run.lastPrimaryWrite < copy.started, copy.started <= copy.finished,
              copy.finished <= run.stateObservedAt, run.stateObservedAt == observation.tick
        else { return .staleReadback }
        guard let bytes = card.matchingBytes(with: copy) else { return .differentInventory }
        // An empty recording may have been copied exactly. Report a source
        // concern separately, never an invented checksum mismatch.
        guard !card.files.contains(where: {
            SourceMediaInspection.inspect(relativePath: $0.path, kind: .regularFile,
                                          size: .logicalBytes($0.size)) == .emptyMedia
        }) else { return .sourceConcern }
        guard bytes > 0 else { return .unsupportedRun }
        guard reviewed.hasHeadroom(for: bytes, at: run.secondary),
              observation.hasHeadroom(for: bytes, at: run.secondary) else { return .storage(.capacity) }
        return .candidateForBenchmark
    }
}
#endif
