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
    var activeTransfer: SharedAppCoordinator?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: Spacing.row) {
            if let activeTransfer {
                MacTransferStatus(coordinator: activeTransfer)
                Divider()
            }
            actions
        }
        .padding(.horizontal, Spacing.gutter)
        .padding(.vertical, Spacing.row)
        .frame(maxWidth: Self.contentWidth, minHeight: Spacing.bar)
        .frame(maxWidth: .infinity)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
        .background {
            GeometryReader { proxy in
                Color.clear.preference(key: MacActionBarHeightKey.self, value: proxy.size.height)
            }
        }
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
    @ObservedObject private var progress: LiveProgressFeed
    @ObservedObject private var state: OperationStateService
    @Environment(\.colorScheme) private var scheme

    init(coordinator: SharedAppCoordinator) {
        self.coordinator = coordinator
        _progress = ObservedObject(wrappedValue: coordinator.liveProgress)
        _state = ObservedObject(wrappedValue: coordinator.stateService)
    }

    var body: some View {
        let live = TransferProgressPresentation.make(coordinator: coordinator)
        let ink = live.tone == .active ? WorkflowColor.accent(scheme)
            : CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false)
        HStack(spacing: Spacing.row) {
            Text(live.displayHeading)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(live.fullHeading)
            if let fraction = live.fraction, let percent = live.percentText {
                MacTransferProgressTrack(fraction: fraction, ink: ink)
                Text(percent).font(.headline).foregroundStyle(ink).fixedSize()
            } else {
                Spacer(minLength: 0)
            }
            if let remaining = live.phaseDetail ?? live.timeRemaining {
                Text(remaining).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .monospacedDigit()
        .accessibilityElement(children: .combine)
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
