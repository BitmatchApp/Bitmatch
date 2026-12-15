#if DEBUG && BITMATCH_EXPERIMENTAL_DIT
import Foundation
import Testing
@testable import BitMatchEngine

struct TransferSimulationTests {
    typealias Model = TransferSimulation
    typealias Run = Model.Run
    typealias Storage = Model.Storage
    typealias Inventory = Model.Inventory
    typealias File = Inventory.File
    typealias Scenario = Model.RelayScenario

    // Unique mount tokens, including for two partitions of the same disk.
    private let a = UUID(), b = UUID(), c = UUID(), d = UUID(), e = UUID()
    private let attempt = UUID(), second = UUID()
    private let tick: UInt64 = 10_000

    private func storage(devices: Set<UUID> = [UUID()], pool: UUID = UUID(), controllers: Set<UUID> = [UUID()],
                         medium: StorageMediumKind = .solidState, free: Int64? = .max) -> Storage {
        Storage(devices: devices, pool: pool, controllers: controllers, medium: medium, uncommittedBytes: free)
    }
    private var local: [UUID: Storage] { [a: storage(), b: storage(), c: storage(), d: storage(), e: storage()] }
    private var active: Run { Run(attempt: attempt, state: .ordinaryActive, source: a, destinations: [b], bytes: 100) }
    private func next(_ state: Run.State = .ordinaryQueued, source: UUID? = nil, targets: [UUID]? = nil,
                      bytes: Int64 = 100) -> Run {
        Run(attempt: second, state: state, source: source ?? c, destinations: targets ?? [d], bytes: bytes)
    }

    private func overlap(_ waiting: [Run], _ storage: [UUID: Storage]? = nil, running: [Run]? = nil,
                         now: UInt64? = nil, reviewed: [UUID: Storage]? = nil,
                         reviewTick: UInt64? = nil) -> Model.Overlap {
        let current = storage ?? local
        return Model.overlap(active: running ?? [active], waiting: waiting,
                             reviewed: .init(tick: reviewTick ?? tick - 1, local: reviewed ?? current),
                             observation: .init(tick: tick, local: current), now: now ?? tick)
    }

    /// Plant: skip a blocked FIFO head to try a later job instead.
    @Test func onlyTheNextIndependentCardCanOverlap() {
        #expect(overlap([next(targets: [d, e])]) == .candidate(second))
        #expect(overlap([next()], running: []) == .hold(.needsOneActiveRun))
        #expect(overlap([]) == .hold(.noWaitingRun))
        #expect(overlap([next()], now: tick + 1_999) == .candidate(second))
        #expect(overlap([next()], now: tick + 2_000) == .hold(.staleObservation))
        #expect(overlap([next()], now: tick - 1) == .hold(.staleObservation))
        #expect(overlap([next()], reviewTick: tick) == .hold(.staleObservation))
        #expect(overlap([next()], reviewTick: .max) == .hold(.staleObservation))
        #expect(overlap([next(targets: [])]) == .hold(.missingDestination))
        let third = Run(attempt: UUID(), state: .ordinaryQueued, source: e, destinations: [UUID()], bytes: 1)
        #expect(overlap([third], running: [active, next(.ordinaryActive)]) == .hold(.needsOneActiveRun))
        for state: Run.State in [.held, .project, .recovery, .draining] {
            #expect(overlap([next(state), third]) == .hold(.unavailableRun))
            #expect(overlap([third], running: [next(state)]) == .hold(.unavailableRun))
        }
        let same = Run(attempt: attempt, state: .ordinaryQueued, source: c, destinations: [d], bytes: 1)
        #expect(overlap([same]) == .hold(.repeatedAttempt))
        #expect(overlap([next(), same]) == .hold(.repeatedAttempt))
        #expect(overlap([next(), third, third]) == .hold(.repeatedAttempt))
        #expect(overlap([next(source: a)]) == .hold(.sameMount))
        let blocked = Run(attempt: UUID(), state: .ordinaryQueued, source: b, destinations: [e], bytes: 1)
        #expect(overlap([blocked, next()]) == .hold(.sameMount))
        #expect(overlap([next(targets: [a])]) == .hold(.sameMount))
        #expect(overlap([next(targets: [c])]) == .hold(.sameMount))
        #expect(overlap([next(targets: [b])]) == .hold(.sameMount))
    }

    @Test func recheckBindsOnlyParticipatingMountsAndTheirBudgets() throws {
        let reviewed = local
        var changed = reviewed
        changed[e] = storage()
        #expect(overlap([next()], changed, reviewed: reviewed) == .candidate(second))
        #expect(overlap([next(targets: [d, e])], changed, reviewed: reviewed) == .hold(.changedStorage))
        let dVolume = try #require(reviewed[d])
        changed[d] = storage(devices: dVolume.devices, pool: dVolume.pool, controllers: dVolume.controllers,
                             free: Int64.max - 1)
        #expect(overlap([next()], changed, reviewed: reviewed) == .candidate(second))
        changed[d] = storage(devices: dVolume.devices, pool: dVolume.pool, controllers: dVolume.controllers,
                             free: TransferReadiness.requiredHeadroomBytes + 100)
        #expect(overlap([next()], changed, reviewed: reviewed) == .hold(.capacity))
        #expect(overlap([next()], reviewed, reviewed: changed) == .hold(.capacity))
        let secondary = try #require(reviewed[c])
        changed[c] = storage(devices: secondary.devices, pool: secondary.pool, controllers: secondary.controllers,
                             free: nil)
        #expect(relay(storage: changed, reviewed: reviewed) == .storage(.capacity))
        #expect(relay(storage: reviewed, reviewed: changed) == .storage(.capacity))
        let primary = try #require(reviewed[b])
        for budget: Int64? in [nil, -1] {
            changed = reviewed
            changed[b] = storage(devices: primary.devices, pool: primary.pool, controllers: primary.controllers, free: budget)
            #expect(overlap([next()], changed, reviewed: reviewed) == .hold(.capacity))
            #expect(relay(storage: changed, reviewed: reviewed) == .storage(.capacity))
        }
        changed = reviewed
        changed[b] = storage()
        #expect(relay(storage: changed, reviewed: reviewed) == .storage(.changedStorage))
        changed[b] = nil
        #expect(relay(storage: changed, reviewed: reviewed) == .storage(.unknownStorage))
        #expect(relay(storage: reviewed, reviewed: changed) == .storage(.changedStorage))
    }

    @Test func unresolvedAndSharedStorageHoldsTheHead() throws {
        var disks = local
        disks[e] = storage(devices: try #require(disks[d]).devices)
        #expect(overlap([next(targets: [d, e])], disks) == .hold(.sharedDevice))
        let primary = try #require(disks[b])
        disks[d] = storage(devices: primary.devices.union([UUID()]))
        #expect(overlap([next()], disks) == .hold(.sharedDevice))
        disks[d] = storage(pool: primary.pool)
        #expect(overlap([next()], disks) == .hold(.sharedCapacity))
        disks[d] = storage(controllers: primary.controllers)
        #expect(overlap([next()], disks) == .hold(.sharedController))
        for unresolved in [storage(devices: []), storage(controllers: []), storage(medium: .network),
                           storage(medium: .unknown), nil] {
            disks[d] = unresolved
            #expect(overlap([next()], disks) == .hold(.unknownStorage))
        }
        disks[d] = storage()
        disks[c] = storage(controllers: try #require(disks[a]).controllers)
        #expect(overlap([next()], disks) == .hold(.sharedController))
    }

    @Test func readOnlySourcesNeedIdentityButNoWriteBudget() {
        var disks = local
        disks[a] = storage(free: nil)
        #expect(relay(storage: disks) == .candidateForBenchmark)
        disks[c] = storage(free: nil)
        #expect(overlap([next()], disks) == .candidate(second))
        #expect(overlap([next(targets: [a])], disks) == .hold(.sameMount))
        #expect(relay(storage: disks) == .storage(.capacity))
        disks[a] = nil
        #expect(overlap([next()], disks) == .hold(.unknownStorage))
    }

    @Test func everyBackupNeedsDeclaredCapacityBeyondHeadroom() {
        var disks = local
        let minimum = TransferReadiness.requiredHeadroomBytes + 100
        for free in [nil, -1, minimum - 1, minimum] {
            disks[e] = storage(free: free)
            #expect(overlap([next(targets: [d, e])], disks) == .hold(.capacity))
        }
        disks[e] = storage(free: minimum + 1)
        #expect(overlap([next(targets: [d, e])], disks) == .candidate(second))
        #expect(overlap([next(bytes: .max)]) == .hold(.capacity))
        #expect(overlap([next(bytes: 0)]) == .hold(.capacity))
        #expect(overlap([next(bytes: -1)]) == .hold(.capacity))
    }

    private var clip: File { File(path: "A/Café.mov", size: 42, digest: String(repeating: "a", count: 64)) }
    private var audio: File { File(path: "A/S001.wav", size: 21, digest: String(repeating: "b", count: 64)) }

    private func relay(mode: VerificationMode = .standard, whole: Bool = true,
                       state: Scenario.State = .unchangedAndIdle, storage: [UUID: Storage]? = nil,
                       primary: UUID? = nil, readAttempt: UUID? = nil, readOrigin: Inventory.Origin = .reopenedPrimary,
                       algorithm: SavedChecksumCheck.Algorithm = .sha256, lastWrite: UInt64 = 100,
                       original: [File]? = nil, read: [File]? = nil, stateTick: UInt64? = nil,
                       now: UInt64? = nil, reviewed: [UUID: Storage]? = nil) -> Model.Relay {
        let card = Inventory(attempt: attempt, mount: a, origin: .card, started: 10, finished: 99,
                             algorithm: .sha256, files: original ?? [clip, audio])
        let copy = Inventory(attempt: readAttempt ?? attempt, mount: b, origin: readOrigin,
                             started: 101, finished: 200, algorithm: algorithm, files: read ?? [audio, clip])
        let scenario = Scenario(attempt: attempt, mode: mode, wholeCard: whole, state: state,
                                stateObservedAt: stateTick ?? tick, card: a,
                                primary: primary ?? b, secondary: c, lastPrimaryWrite: lastWrite,
                                original: card, readback: copy)
        let current = storage ?? local
        return Model.relay(scenario, reviewed: .init(tick: tick - 1, local: reviewed ?? current),
                           observation: .init(tick: tick, local: current), now: now ?? tick)
    }

    @Test func eligibilityCannotOutliveItsAttemptOrStorage() throws {
        #expect(relay() == .candidateForBenchmark)
        for mode: VerificationMode in [.quick, .thorough, .paranoid] {
            #expect(relay(mode: mode) == .unsupportedRun)
        }
        for state: Scenario.State in [.writing, .changed, .unknown, .unresolvedConcern] {
            #expect(relay(state: state) == .unsupportedRun)
        }
        #expect(relay(whole: false) == .unsupportedRun)
        #expect(relay(readAttempt: second) == .wrongOrigin)
        #expect(relay(readOrigin: .cached) == .wrongOrigin)
        #expect(relay(algorithm: .xxh64) == .wrongOrigin)
        #expect(relay(primary: d) == .wrongOrigin)
        #expect(relay(lastWrite: 101) == .staleReadback)
        #expect(relay(lastWrite: 102) == .staleReadback)
        #expect(relay(lastWrite: 98) == .staleReadback)
        #expect(relay(stateTick: tick - 2_001) == .staleReadback)
        #expect(relay(stateTick: tick + 1) == .staleReadback)
        #expect(relay(stateTick: tick - 1) == .staleReadback)
        #expect(relay(now: tick + 2_001) == .storage(.staleObservation))
        var disks = local
        disks[b] = storage(medium: .rotational)
        #expect(relay(storage: disks) == .unsuitablePrimary)
        disks[b] = storage(devices: try #require(disks[a]).devices)
        #expect(relay(storage: disks) == .storage(.sharedDevice))
        disks[b] = storage(devices: try #require(disks[c]).devices)
        #expect(relay(storage: disks) == .storage(.sharedDevice))
        disks[b] = storage()
        disks[c] = storage(free: TransferReadiness.requiredHeadroomBytes + 63)
        #expect(relay(storage: disks) == .storage(.capacity))
        disks[a] = nil
        #expect(relay(storage: disks) == .storage(.unknownStorage))
    }

    @Test func exactCopyOfAnEmptyRecordingIsASeparateConcern() {
        let empty = File(path: "A/empty.MOV", size: 0, digest: audio.digest)
        #expect(relay(original: [empty], read: [empty]) == .sourceConcern)
        #expect(relay(original: [clip, empty], read: [clip, empty]) == .sourceConcern)
        let marker = File(path: "A/support.txt", size: 0, digest: audio.digest)
        #expect(relay(original: [marker], read: [marker]) == .unsupportedRun)
        #expect(relay(original: [clip, marker], read: [marker, clip]) == .candidateForBenchmark)
    }

    /// Plant: compare normalized Swift strings instead of the path's actual bytes.
    @Test func requireExactOriginalInventoryAtEveryPath() {
        let decomposed = File(path: "A/Cafe\u{301}.mov", size: clip.size, digest: clip.digest)
        let extra = File(path: "A/extra", size: 7, digest: clip.digest)
        let renamed = File(path: "A/other.mov", size: clip.size, digest: clip.digest)
        let resized = File(path: clip.path, size: 41, digest: clip.digest)
        let swappedClip = File(path: clip.path, size: clip.size, digest: audio.digest)
        let swappedAudio = File(path: audio.path, size: audio.size, digest: clip.digest)
        let bad: [[File]] = [[audio], [audio, clip, extra], [clip, clip], [audio, decomposed],
                             [renamed, audio], [resized, audio], [swappedClip, swappedAudio]]
        for read in bad { #expect(relay(read: read) == .differentInventory) }
        let malformed: [[File]] = [
            [], [clip, clip], [clip, decomposed], [clip, File(path: "A", size: 1, digest: clip.digest)],
            [File(path: "../clip", size: 1, digest: clip.digest)],
            [File(path: "bad", size: 10, digest: String(repeating: "z", count: 64))],
            [File(path: "bad", size: -1, digest: clip.digest)],
            [clip, File(path: "huge", size: .max, digest: clip.digest)]
        ]
        for inventory in malformed { #expect(relay(original: inventory, read: inventory) == .differentInventory) }
    }
}
#endif
