// Views/MacWorkflowActionBar.swift - the Mac's bottom bar for Copy, Check and Master Report
import SwiftUI

/// Reports the bar's height so the launch fit counts it.
struct MacActionBarHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Keep the decision and its consequences in view when the setup scrolls.
/// Return belongs to the enabled action unless a text field is being edited.
struct MacWorkflowActionBar: View {
    // Match the working edges of the window even on a large external display.
    static let contentWidth: CGFloat = 1160
    let presentation: WorkflowActionBarPresentation
    let action: () -> Void
    /// A text field is being edited: Return belongs to the field.
    var isEditingText = false
    var transferSession: SharedAppCoordinator?
    enum JumpTarget { case setup, transfers }
    var jumpTarget: JumpTarget?
    var jump: () -> Void = {}
    @Environment(\.colorScheme) private var scheme
    @State private var retryTask: Task<Void, Never>?
    @State private var retryRefusal: String?

    var body: some View {
        VStack(spacing: Spacing.row) {
            if let session = transferSession, session.isOperationInProgress || !session.queueSessionRecordIDs.isEmpty {
                let queue = session.queuePresentation
                if session.isOperationInProgress || !queue.rows.isEmpty {
                    HStack(spacing: Spacing.container) {
                        if session.isOperationInProgress {
                            MacTransferStatus(coordinator: session, runningCard: queue.rows.first(where: \.isRunning)?.cardName)
                            if let problem = queue.rows.first(where: { $0.action == .review }) {
                                Label("Keep \(problem.cardName)", systemImage: "exclamationmark.triangle.fill")
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .foregroundStyle(CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false))
                                    .help(problem.cardName)
                                    .accessibilityLabel("Keep the card, \(problem.cardName)")
                            }
                        } else {
                            sessionSummary(queue)
                            // The row carries Retry too, but it may be below the fold.
                            if jumpTarget == .transfers, let row = queue.rows.first(where: \.offersRetry) {
                                Button("Retry") { retry(row.id, in: session) }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(retryTask != nil)
                                    .modifier(AttentionGlow())
                                    .fixedSize()
                                    .accessibilityLabel("Retry \(row.cardName)")
                            }
                        }
                        if let jumpTarget {
                            let count = queue.tally.notStarted
                            let isSetup = jumpTarget == .setup
                            let title = isSetup ? "Setup" : (count > 0 ? "\(count) queued" : "Transfers")
                            Button(title, action: jump)
                                .accessibilityIdentifier(isSetup ? "jumpToSetup" : "jumpToTransfers")
                                .accessibilityHint(isSetup ? "Return to transfer setup" : "Show the transfer queue")
                                .keyboardShortcut(KeyboardShortcut("j", modifiers: .command))
                                .fixedSize()
                                .help(isSetup ? "Return to transfer setup (⌘J)" : "Show the transfer queue (⌘J)")
                        }
                    }
                    .controlSize(.regular)
                    Divider()
                }
            }
            actions
        }
        .padding(.horizontal, Spacing.gutter)
        .padding(.vertical, Spacing.row)
        .frame(maxWidth: Self.contentWidth, minHeight: Spacing.bar)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .alert("Couldn't do that",
               isPresented: Binding(get: { retryRefusal != nil }, set: { if !$0 { retryRefusal = nil } }),
               presenting: retryRefusal) { _ in Button("OK") {} } message: { Text($0) }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: MacActionBarHeightKey.self, value: proxy.size.height)
            }
        }
    }

    private func retry(_ id: UUID, in session: SharedAppCoordinator) {
        guard retryTask == nil else { return }
        retryTask = Task { @MainActor in
            defer { retryTask = nil }
            if await session.retryTransferPrepared(id) == nil { retryRefusal = session.takeRetryRefusal() }
        }
    }

    @ViewBuilder
    private func sessionSummary(_ queue: QueueSessionPresentation) -> some View {
        let latest = queue.rows.filter(\.isFinished).max { ($0.endedAt ?? .distantPast) < ($1.endedAt ?? .distantPast) }
        if let row = queue.rows.first(where: { $0.id == queue.pausedCardID })
            ?? queue.rows.first(where: { $0.action == .review })
            ?? queue.rows.first(where: \.isEditable) ?? latest {
            Text(row.cardName).font(.headline).lineLimit(1).truncationMode(.middle)
            Label(row.pinnedStatus, systemImage: row.queueSymbol)
                .font(.callout.weight(.semibold))
                .foregroundStyle(row.action == .review
                    ? CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false)
                    : Color.primary)
                .fixedSize()
        }
        Spacer(minLength: 0)
    }

    private var actions: some View {
        HStack(spacing: Spacing.container) {
            VStack(alignment: .leading, spacing: Spacing.xs) {
                if let warning = presentation.warning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false))
                }
                if let sentence = presentation.sentence {
                    Text(sentence)
                        .font(.callout)
                        .foregroundStyle(presentation.warning == nil ? .primary : .secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: action) {
                Label(presentation.buttonTitle, systemImage: presentation.symbol)
                    .font(.body)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .fixedSize()
            .keyboardShortcut(presentation.isEnabled && !isEditingText ? KeyboardShortcut.defaultAction : nil)
            .disabled(!presentation.isEnabled)
            .accessibilityHint(presentation.hint ?? "")
        }
    }
}

/// The running card can sit below the fold while the operator sets up
/// another. Keep live observations local to this strip during a copy.
private struct MacTransferStatus: View {
    let coordinator: SharedAppCoordinator
    let runningCard: String?
    @ObservedObject private var progress: LiveProgressFeed
    @ObservedObject private var state: OperationStateService
    @Environment(\.colorScheme) private var scheme

    init(coordinator: SharedAppCoordinator, runningCard: String?) {
        self.coordinator = coordinator
        self.runningCard = runningCard
        _progress = ObservedObject(wrappedValue: coordinator.liveProgress)
        _state = ObservedObject(wrappedValue: coordinator.stateService)
    }

    var body: some View {
        let live = TransferProgressPresentation.make(coordinator: coordinator)
        let ink = live.tone == .active ? WorkflowColor.accent(scheme)
            : CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false)
        HStack(spacing: Spacing.row) {
            let name = runningCard ?? live.sourceName
            Text(live.heading(for: TransferProgressPresentation.compactSourceName(name)))
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(1)
                .help(live.heading(for: name))
            if let fraction = live.fraction, let percent = live.percentText {
                MacTransferProgressTrack(fraction: fraction, ink: ink)
                Text(percent).font(.headline).foregroundStyle(ink).fixedSize()
            } else {
                Spacer(minLength: 0)
            }
            if let remaining = live.phaseDetail ?? live.timeRemaining,
               remaining != TransferProgressPresentation.estimatingTimeLeft {
                Text(remaining).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
        if let primary = live.controls.primary {
            Button(primary == .pause ? "Pause" : "Resume") {
                Task {
                    if primary == .pause { await coordinator.pauseOperation() }
                    else { await coordinator.resumeOperation() }
                }
            }
            .fixedSize()
        }
    }
}

/// The live percent is read by the enclosing status. The track adds no
/// second VoiceOver stop and stays legible in an inactive menu-bar window.
struct MacTransferProgressTrack: View {
    let fraction: Double
    let ink: Color

    var body: some View {
        Capsule().fill(ink.opacity(0.16))
            .overlay(alignment: .leading) {
                GeometryReader { track in
                    Capsule().fill(ink).frame(width: track.size.width * fraction)
                }
            }
            .frame(minWidth: 72, maxWidth: .infinity)
            .frame(height: 7)
            .accessibilityHidden(true)
    }
}
