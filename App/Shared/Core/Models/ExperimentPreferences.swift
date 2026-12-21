#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Combine
import Foundation

/// Device-local options only. Never serialize into a transfer, settings
/// export, Remote command, receipt or card-clearance decision.
enum OffloadExperiment: String, CaseIterable, Identifiable, Sendable {
    case adaptiveWrites, readAhead, independent, cascade
    case returningCards, partialRecovery
    #if os(macOS)
    case productionFolders, projectRetry
    #endif
    var id: String { rawValue }
    static let speedChoices: Set<Self> = [.adaptiveWrites, .readAhead, .independent, .cascade]
    static let transferChoices = speedChoices.union([.partialRecovery])
}

@MainActor
final class ExperimentPreferences: ObservableObject {
    static let shared = ExperimentPreferences()
    // Development opt-ins must not carry into another distribution.
    #if DEBUG
    private static let namespace = "BitMatch.Development.OffloadExperiments"
    #else
    private static let namespace = "BitMatch.Preview.OffloadExperiments"
    #endif
    static let choicesKey = namespace + ".choices.v1"
    static let invitationKey = namespace + ".seen.3"
    typealias Choices = Set<OffloadExperiment>

    @Published private(set) var enabled: Choices
    private let defaults: UserDefaults
    private var consideredLaunch = false
    @Published private var interrupted: (draft: Choices, initial: Choices)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let keys = defaults.stringArray(forKey: Self.choicesKey) ?? []
        enabled = Self.validated(Choices(keys.compactMap(OffloadExperiment.init(rawValue:))))
    }

    /// A busy window does not consume the invitation. Only the first eligible
    /// window may present it, even if several become idle at once.
    func offerAtLaunch(returning: Bool, idle: Bool) -> Bool {
        guard idle, !consideredLaunch, !defaults.bool(forKey: Self.invitationKey) else { return false }
        consideredLaunch = true
        guard returning else {
            // The welcome already introduces BitMatch. Settings is always available.
            markSeen()
            return false
        }
        return true
    }

    func markSeen() {
        defaults.set(true, forKey: Self.invitationKey)
    }

    /// If an alert or transfer displaces the invitation, preserve the edits
    /// only in memory. Restoring them and applying them are separate actions.
    func suspend(_ draft: Choices, startingFrom initial: Choices) {
        guard initial != draft else { return }
        let next = Self.merging(draft, startingFrom: initial, onto: enabled)
        if next != enabled { interrupted = (next, enabled) }
    }

    var suspendedChoices: Choices? {
        guard let interrupted else { return nil }
        let next = Self.merging(interrupted.draft, startingFrom: interrupted.initial, onto: enabled)
        return next == enabled ? nil : next
    }

    func discardSuspendedChoices() { interrupted = nil }

    private static func validated(_ choices: Choices) -> Choices {
        let speed = OffloadExperiment.transferChoices
        // Corrupt or ambiguous saved strategies must restore ordinary transfers.
        return choices.intersection(speed).count > 1 ? choices.subtracting(speed) : choices
    }

    static func setting(_ feature: OffloadExperiment, to on: Bool, in choices: Choices) -> Choices {
        var next = choices
        if on {
            if OffloadExperiment.transferChoices.contains(feature) {
                next.subtract(OffloadExperiment.transferChoices)
            }
            next.insert(feature)
        } else {
            next.remove(feature)
        }
        return next
    }

    /// Switching on one strategy replaces the other. Switching off a stale
    /// choice must not turn off a different strategy chosen in another window.
    static func merging(_ draft: Choices, startingFrom initial: Choices, onto current: Choices) -> Choices {
        let added = draft.subtracting(initial)
        var next = current.subtracting(initial.subtracting(draft))
        if !added.isDisjoint(with: OffloadExperiment.transferChoices) {
            next.subtract(OffloadExperiment.transferChoices)
        }
        return validated(next.union(added))
    }

    func save(_ draft: Choices, startingFrom initial: Choices) {
        let next = Self.merging(draft, startingFrom: initial, onto: enabled)
        guard next != enabled else { return }
        if let interrupted {
            // Retire each pending edit as soon as it is satisfied. Turning the
            // feature off later must never revive a previously accepted draft.
            let pending = Self.merging(interrupted.draft, startingFrom: interrupted.initial, onto: next)
            self.interrupted = pending == next ? nil : (pending, next)
        }
        defaults.set(next.map(\.rawValue).sorted(), forKey: Self.choicesKey)
        enabled = next
    }
}
#endif
