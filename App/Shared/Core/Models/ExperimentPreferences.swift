#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import Combine
import Foundation

/// Device-local conveniences only. Never serialize into a transfer, settings
/// export, Remote command, receipt or card-clearance decision.
enum OffloadExperiment: String, CaseIterable, Identifiable, Sendable {
    case returningCards, classicMHL
    #if os(macOS)
    case productionFolders, projectRetry
    #endif
    var id: String { rawValue }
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
    static let invitationKey = namespace + ".seen.1"
    typealias Choices = Set<OffloadExperiment>

    @Published private(set) var enabled: Choices
    private let defaults: UserDefaults
    private var consideredLaunch = false
    private var interrupted: (draft: Choices, initial: Choices)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let keys = defaults.stringArray(forKey: Self.choicesKey) ?? []
        enabled = Choices(keys.compactMap(OffloadExperiment.init(rawValue:)))
    }

    /// Only the first window may offer it. A busy launch defers the invitation
    /// to a later launch rather than interrupting someone when work finishes.
    func offerAtLaunch(returning: Bool, idle: Bool) -> Bool {
        guard !consideredLaunch else { return false }
        consideredLaunch = true
        guard !defaults.bool(forKey: Self.invitationKey) else { return false }
        guard idle else { return false }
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
        interrupted = (draft, initial)
    }

    var suspendedChoices: Choices? {
        guard let interrupted else { return nil }
        let next = Self.merging(interrupted.draft, startingFrom: interrupted.initial, onto: enabled)
        return next == enabled ? nil : next
    }

    func discardSuspendedChoices() { interrupted = nil }

    /// Merge only edited switches so a second window cannot undo an unrelated choice.
    static func merging(_ draft: Choices, startingFrom initial: Choices, onto current: Choices) -> Choices {
        let changed = initial.symmetricDifference(draft)
        return current.subtracting(changed).union(draft.intersection(changed))
    }

    func save(_ draft: Choices, startingFrom initial: Choices) {
        let next = Self.merging(draft, startingFrom: initial, onto: enabled)
        guard next != enabled else { return }
        defaults.set(next.map(\.rawValue).sorted(), forKey: Self.choicesKey)
        enabled = next
    }
}
#endif
