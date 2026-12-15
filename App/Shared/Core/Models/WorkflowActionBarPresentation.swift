import Foundation

/// What the bottom action bar shows on Copy, Compare and Master Report: one
/// sentence, one button title, one symbol and whether the button can be
/// pressed. Each tab keeps its own readiness model; this only maps them.
struct WorkflowActionBarPresentation: Equatable, Sendable {
    /// What is missing, or the ready line. Nil when there is nothing to say.
    let sentence: String?
    let buttonTitle: String
    let symbol: String
    let isEnabled: Bool
    /// The accessibility hint of the underlying Start button, when it has one.
    var hint: String?
    var warning: String?

    /// A short warning travels with Start even in a shallow window. Keep
    /// long or multiple explanations in the scrollable preflight section.
    struct StartWarning: Equatable {
        let text: String
        let includesFullDetail: Bool

        static func make(start: StartButtonPresentation, status: TransferPlanPresentation.Status) -> Self? {
            guard start.canStart, case .warning(let messages) = status else { return nil }
            if messages.count == 1, let message = messages.first, !message.isEmpty,
               message.count <= 110, !message.contains(where: \.isNewline) {
                return Self(text: message, includesFullDetail: true)
            }
            return Self(text: "Review the transfer warnings before continuing.", includesFullDetail: false)
        }
    }

    static func make(setup: SetupPresentation) -> Self {
        var bar = make(start: setup.start)
        bar.warning = StartWarning.make(start: setup.start, status: setup.plan.status)?.text
        return bar
    }

    static func make(start: StartButtonPresentation) -> Self {
        // A step that is not done yet carries its instruction in the title
        // ("Choose a card to start"); the bar says it as a sentence and
        // keeps a steady "Start" ("Add to queue" while a transfer runs) button.
        if !start.canStart {
            return Self(
                sentence: start.blocker ?? stepSentence(start.nextStep)
                    ?? (start.title == "Start" ? nil : sentence(from: start.title)),
                buttonTitle: start.action == .addToQueue ? "Add to queue" : "Start",
                symbol: start.symbol,
                isEnabled: false,
                hint: start.accessibilityHint.isEmpty ? nil : start.accessibilityHint
            )
        }
        return Self(
            sentence: start.readyLine,
            buttonTitle: readyButtonTitle(start),
            symbol: start.symbol,
            isEnabled: true,
            hint: start.accessibilityHint.isEmpty ? nil : start.accessibilityHint
        )
    }

    static func make(compare: ComparePresentation) -> Self {
        if compare.readiness.canStart {
            return Self(
                sentence: compare.blockMessage,
                buttonTitle: compare.actionTitle,
                symbol: "arrow.left.arrow.right",
                isEnabled: true
            )
        }
        return Self(
            sentence: compare.blockMessage ?? sentence(from: compare.actionTitle),
            buttonTitle: "Check",
            symbol: compare.nextStep == nil ? "arrow.left.arrow.right" : "arrow.up",
            isEnabled: false
        )
    }

    static func make(master: MasterReportPresentation) -> Self {
        if master.canGenerate {
            return Self(
                sentence: nil,
                buttonTitle: master.actionTitle,
                symbol: "doc.richtext",
                isEnabled: true
            )
        }
        return Self(
            sentence: sentence(from: master.actionTitle),
            buttonTitle: "Scan",
            symbol: master.nextStep == .chooseLocation ? "arrow.up" : "doc.richtext",
            isEnabled: false
        )
    }

    /// Once ready the button states the plan: "Start · 2 backups". A quick
    /// (unverified) start and a multi-card start keep their own titles, which
    /// carry safety or count information the short label would hide.
    private static func readyButtonTitle(_ start: StartButtonPresentation) -> String {
        guard start.backupCount > 0,
              start.title == "Start verified copy" || start.title == "Start project transfer"
        else { return start.title }
        if start.countsFolders && start.backupCount > 1 { return "Start · \(start.backupCount) folders" }
        return start.backupCount == 1 ? "Start · 1 backup" : "Start · \(start.backupCount) backups"
    }

    private static func stepSentence(_ step: StartButtonPresentation.NextStep?) -> String? {
        switch step {
        case .chooseSource: return "Choose a card to start."
        case .addBackup: return "Add a backup to start."
        // The button title already says it ("Set up the media to start").
        case .prepareCard, nil: return nil
        }
    }

    /// A button title read as a sentence: no period after "…" or another stop.
    private static func sentence(from title: String) -> String {
        guard let last = title.last, !"….!?".contains(last) else { return title }
        return title + "."
    }
}
