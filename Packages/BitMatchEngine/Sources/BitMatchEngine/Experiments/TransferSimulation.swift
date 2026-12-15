#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation

/// A synthetic, point-in-time model. These inputs cannot prove real topology,
/// acquire leases, start a worker or produce a transfer verdict.
enum TransferSimulation {
    /// Identifiers are opaque fixture tokens. A mount token changes on every
    /// remount. Paths, volume names and guessed identities are never tokens.
    typealias Mount = UUID

    struct Storage: Sendable {
        let devices: Set<UUID>
        let pool: UUID
        let controllers: Set<UUID>
        let medium: StorageMediumKind
        /// Already net of declarations for other work. No bytes are reserved.
        let uncommittedBytes: Int64?

        func hasSameBacking(as other: Storage) -> Bool {
            devices == other.devices && pool == other.pool && controllers == other.controllers && medium == other.medium
        }
    }

    struct Observation: Sendable {
        /// Synthetic admission window in milliseconds, not an operational lease.
        static let freshness: UInt64 = 2_000
        let tick: UInt64
        /// Only resolved local mounts appear here. Missing facts, Files
        /// providers and guesses must be omitted from this synthetic map.
        let local: [Mount: Storage]

        /// Capacity varies as the active job writes. Check the budgets
        /// separately and require stable backing for every involved mount.
        func conflict(sources: [Mount], destinations: [Mount], reviewed: Observation, now: UInt64) -> Hold? {
            guard reviewed.tick < tick, tick <= now, now - reviewed.tick <= Self.freshness
            else { return .staleObservation }
            var seen = Set<Mount>()
            var devices = Set<UUID>()
            var pools = Set<UUID>()
            var controllers = Set<UUID>()
            for mount in sources + destinations {
                guard let storage = local[mount], storage.medium == .solidState || storage.medium == .rotational,
                      !storage.devices.isEmpty, !storage.controllers.isEmpty else { return .unknownStorage }
                guard let earlier = reviewed.local[mount], earlier.hasSameBacking(as: storage) else { return .changedStorage }
                guard seen.insert(mount).inserted else { return .sameMount }
                guard devices.isDisjoint(with: storage.devices) else { return .sharedDevice }
                guard pools.insert(storage.pool).inserted else { return .sharedCapacity }
                guard controllers.isDisjoint(with: storage.controllers) else { return .sharedController }
                devices.formUnion(storage.devices)
                controllers.formUnion(storage.controllers)
            }
            // A read-only card can have no writable-space figure. Require
            // known budgets on backups only, after checking for aliases.
            for mount in destinations {
                guard let prior = reviewed.local[mount]?.uncommittedBytes, prior >= 0,
                      let current = local[mount]?.uncommittedBytes, current >= 0 else { return .capacity }
            }
            return nil
        }

        func hasHeadroom(for bytes: Int64, at mount: Mount) -> Bool {
            guard let free = local[mount]?.uncommittedBytes,
                  let required = try? SafetyValidator.checkedRequiredSpace(
                    sourceBytes: bytes, headroomBytes: TransferReadiness.requiredHeadroomBytes
                  ) else { return false }
            return free > required
        }
    }

    enum Hold: Equatable, Sendable {
        case needsOneActiveRun, noWaitingRun, unavailableRun, repeatedAttempt, missingDestination
        case staleObservation, unknownStorage, changedStorage, sameMount, sharedDevice, sharedCapacity, sharedController, capacity
    }

    struct Run: Sendable {
        enum State: Sendable {
            case ordinaryActive, ordinaryQueued, draining, held, project, recovery
        }
        let attempt: UUID
        let state: State
        let source: Mount
        let destinations: [Mount]
        let bytes: Int64
    }

    enum Overlap: Equatable, Sendable {
        case hold(Hold)
        case candidate(UUID)
    }

    /// Evaluate a second lane only. Never scan past a blocked FIFO head.
    /// Time is monotonic milliseconds within one simulated session.
    static func overlap(active: [Run], waiting: [Run], reviewed: Observation,
                        observation: Observation, now: UInt64) -> Overlap {
        guard active.count == 1, let first = active.first else { return .hold(.needsOneActiveRun) }
        guard let next = waiting.first else { return .hold(.noWaitingRun) }
        guard first.state == .ordinaryActive, next.state == .ordinaryQueued else { return .hold(.unavailableRun) }
        var attempts: Set<UUID> = [first.attempt]
        guard waiting.allSatisfy({ attempts.insert($0.attempt).inserted }) else { return .hold(.repeatedAttempt) }
        guard !first.destinations.isEmpty, !next.destinations.isEmpty else { return .hold(.missingDestination) }
        if let reason = observation.conflict(sources: [first.source, next.source],
                                             destinations: first.destinations + next.destinations,
                                             reviewed: reviewed, now: now) { return .hold(reason) }
        // The first job already holds its space. Even an apparently independent
        // request must declare its size and fit on every proposed backup.
        guard first.bytes > 0, next.bytes > 0,
              next.destinations.allSatisfy({
                  reviewed.hasHeadroom(for: next.bytes, at: $0) && observation.hasHeadroom(for: next.bytes, at: $0)
              })
        else { return .hold(.capacity) }
        return .candidate(next.attempt)
    }
}
#endif
