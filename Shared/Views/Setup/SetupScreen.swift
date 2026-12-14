import SwiftUI
import BitMatchEngine

/// What the Setup screen can ask its adapter to do. Choosing the source and
/// backups belongs to the locations slot, because picking, drag and drop and
/// drive discovery differ by platform.
struct SetupActions {
    var chooseWorkflow: (TransferWorkflowPresentation) -> Void
    var start: () -> Void
}

/// What the locations slot needs from the screen: how wide it is, and which
/// empty box should glow.
struct SetupLocationsContext: Equatable {
    let layout: AdaptiveNavigationPresentation
    let nextStep: TransferPlanPresentation.NextStep?
}

/// The Advanced options' state, as bindings, so each platform keeps its own
/// state owner (always `SharedAppCoordinator` today).
struct SetupOptionsBindings {
    var isExpanded: Binding<Bool>
    var verificationMode: Binding<VerificationMode>
    var generateASCMHL: Binding<Bool>
    var makeReport: Binding<Bool>
    var cameraLabel: String
    /// Operator and notes. iOS shows them near the top of Setup; the Mac
    /// keeps them in Advanced.
    var reportPrefs: Binding<ReportPrefs>
}

/// One Setup screen for Mac, iPad and iPhone (UI plan step 4.8): choose a
/// source, choose backups, pick One-time or Project, then Start. It shows a
/// `SetupPresentation` and decides nothing itself.
///
/// Platform slots:
/// - `locations`: the shared source and backup boxes
///   (`CoordinatorSetupLocations`) with the platform's pickers (Mac: the
///   open panel and drag and drop; iOS: the Files picker).
/// - `problems`: real problems only (the Mac's unreadable-card banner).
/// - `projectSetup`: the project card form (the Mac adds presets and SFTP).
/// - `labelContent`: the camera label editor inside Advanced.
/// - `projectEvidence`: this job's cards so far.
///
/// Layout follows the screen's own width (`AdaptiveNavigationPolicy`): one
/// column when compact or at toolbar width, and at sidebar width the
/// locations across the top with project setup in a trailing column. It has
/// no scroll view of its own: every shell already scrolls.
struct SetupScreen<Locations: View, Problems: View, ProjectSetup: View, LabelContent: View, ProjectEvidence: View>: View {
    let presentation: SetupPresentation
    let showsInlineStart: Bool
    let options: SetupOptionsBindings
    let actions: SetupActions
    private let locations: (SetupLocationsContext, AnyView) -> Locations
    private let problems: Problems
    private let projectSetup: ProjectSetup
    private let labelContent: LabelContent
    private let projectEvidence: ProjectEvidence

    @State private var width: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var accessibilityContrast

    init(
        presentation: SetupPresentation,
        showsInlineStart: Bool = true,
        options: SetupOptionsBindings,
        actions: SetupActions,
        @ViewBuilder locations: @escaping (SetupLocationsContext, AnyView) -> Locations,
        @ViewBuilder problems: () -> Problems,
        @ViewBuilder projectSetup: () -> ProjectSetup,
        @ViewBuilder labelContent: () -> LabelContent,
        @ViewBuilder projectEvidence: () -> ProjectEvidence
    ) {
        self.presentation = presentation
        self.showsInlineStart = showsInlineStart
        self.options = options
        self.actions = actions
        self.locations = locations
        self.problems = problems()
        self.projectSetup = projectSetup()
        self.labelContent = labelContent()
        self.projectEvidence = projectEvidence()
    }

    private var layout: AdaptiveNavigationPresentation {
        AdaptiveNavigationPolicy.presentation(for: width)
    }

    private var hasTrailingColumn: Bool {
        presentation.showsProjectSetup || presentation.showsProjectEvidence
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.container) {
            if !(layout == .sidebar && hasTrailingColumn) { workflowPicker }
#if os(iOS)
            transferSettings
#endif
            VStack(alignment: .leading, spacing: 0) {
                locationsCard
                // The problems slot adds its own top spacing when it shows
                // something, so an empty slot leaves no gap.
                problems
            }
            if layout == .sidebar && hasTrailingColumn {
                HStack(alignment: .top, spacing: 24) {
                    VStack(alignment: .leading, spacing: 24) {
                        workflowPicker
                        preflight
                        controls
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                    VStack(alignment: .leading, spacing: 24) {
                        projectSection
                        evidenceSection
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                projectSection
                preflight
                controls
                evidenceSection
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            width = newWidth
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: presentation.workflow)
    }

    // MARK: Header and locations

#if os(iOS)
    /// How the copy is checked, and who is making it: the two things an
    /// operator sets before choosing a card, so they sit above the boxes
    /// and not in Advanced or between the boxes.
    private var transferSettings: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                // The whole row opens the menu, and its value ends on the
                // same edge as the chevron of the row below.
                Menu {
                    Picker("Verification", selection: options.verificationMode) {
                        ForEach(VerificationMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                } label: {
                    let title = Text("Verification")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    let selection = HStack(spacing: 8) {
                        Text(options.verificationMode.wrappedValue.rawValue)
                            .font(.subheadline)
                            .foregroundStyle(.tint)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) {
                            title.fixedSize()
                            Spacer(minLength: 8)
                            selection.fixedSize()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            title
                            selection
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Verification")
                .accessibilityValue(options.verificationMode.wrappedValue.rawValue)
                .accessibilityHint(options.verificationMode.wrappedValue.shortDescription)
                Text(options.verificationMode.wrappedValue.shortDescription)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityHidden(true)
            }
            .padding(.bottom, 10)
            Divider()
            TransferDetailsSection(prefs: options.reportPrefs)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(SetupLocationsPanelBackground())
    }
#endif

    private var locationsCard: some View {
        locations(
            SetupLocationsContext(layout: layout, nextStep: presentation.plan.nextStep),
            AnyView(advanced)
        )
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Workflow

    private var workflowPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
#if os(macOS)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.row) {
                    workflowSegments.fixedSize()
                    workflowDescription.fixedSize()
                }
                VStack(alignment: .leading, spacing: 6) {
                    workflowSegments
                    workflowDescription
                }
            }
#else
            workflowSegments
            workflowDescription
#endif
            if let hint = presentation.workflowLockHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Self.workflowPickerLabel)
    }

    private var workflowSegments: some View {
        Picker(Self.workflowPickerLabel, selection: Binding(
            get: { presentation.workflow },
            set: { actions.chooseWorkflow($0) }
        )) {
            ForEach(TransferWorkflowPresentation.allCases, id: \.self) { workflow in
                Text(workflow.shortTitle).tag(workflow)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .disabled(presentation.isWorkflowLocked)
        .accessibilityLabel(Self.workflowPickerLabel)
        .accessibilityValue(presentation.workflow.title)
    }

    private var workflowDescription: some View {
        Text(presentation.modeDescription)
#if os(macOS)
            .font(.callout)
#else
            .font(.footnote)
#endif
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// iOS already has a task menu above Setup, and two controls called
    /// "Mode" read as one. There the segments speak for themselves and only
    /// assistive technology hears a name.
    private static var workflowPickerLabel: String {
#if os(macOS)
        "Mode"
#else
        "Workflow"
#endif
    }

    // MARK: Project

    @ViewBuilder
    private var projectSection: some View {
        if presentation.showsProjectSetup {
            projectSetup
                .nextStepHighlight(presentation.start.nextStep == .prepareCard, cornerRadius: 10)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private var evidenceSection: some View {
        if presentation.showsProjectEvidence {
            projectEvidence
        }
    }

    // MARK: Preflight

    /// Only analysis, warnings and real blockers. A choice not made yet is
    /// the glow and the button title, never a banner.
    private var showsPreflightBanner: Bool {
        guard presentation.plan.showsStatusBanner, presentation.start.blocker == nil else { return false }
#if os(macOS)
        if !showsInlineStart, WorkflowActionBarPresentation.StartWarning.make(
            start: presentation.start, status: presentation.plan.status
        )?.includesFullDetail == true { return false }
#endif
        return true
    }

    @ViewBuilder
    private var preflight: some View {
        if showsPreflightBanner {
            let display = TransferPlanStatusDisplay.make(presentation.plan.status)
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: display.symbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(display.tone.color(scheme: colorScheme, increasedContrast: accessibilityContrast == .increased))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(display.title)
                        .font(.subheadline.weight(.semibold))
                    Text(display.detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(display.tone.color(scheme: colorScheme, increasedContrast: accessibilityContrast == .increased).opacity(0.10), in: RoundedRectangle(cornerRadius: Radius.container))
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Preflight: \(display.title). \(display.detail)")
        }
        ForEach(presentation.informationalLines, id: \.self) { line in
            Label(line, systemImage: "clock.arrow.circlepath")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityLabel(line)
        }
    }

    // MARK: Advanced

    private var advanced: some View {
        TransferOptionsSection(
            isExpanded: options.isExpanded,
            verificationMode: options.verificationMode,
            generateASCMHL: options.generateASCMHL,
            makeReport: options.makeReport,
            cameraLabel: options.cameraLabel
        ) {
            labelContent
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if presentation.showsStartArea && showsInlineStart { startArea }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Start

    private var startArea: some View {
        SetupStartControl(start: presentation.start, action: actions.start)
    }

}

extension TransferPlanStatusTone {
    var color: Color {
        switch self {
        case .success: .green
        case .info: .blue
        case .warning: .orange
        case .error: .red
        }
    }
}


/// The soft pulse behind a ready Start button. It animates only its own
/// opacity and blur, never the layout around it.
private struct StartGlow: View {
    let isActive: Bool
    let reduceMotion: Bool
    @State private var bright = false

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color.accentColor)
            .blur(radius: bright ? 14 : 8)
            .opacity(isActive ? (reduceMotion ? 0.30 : (bright ? 0.38 : 0.18)) : 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear(perform: update)
            .onChange(of: isActive) { _, _ in update() }
            .onChange(of: reduceMotion) { _, _ in update() }
    }

    private func update() {
        guard isActive, !reduceMotion else {
            bright = false
            return
        }
        bright = false
        withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { bright = true }
    }
}

/// The disabled mobile control also explains what to do next. Keep that
/// instruction legible without using the ready button's accent or glow.
private struct SetupInstructionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary.opacity(0.8))
            .padding(8)
            .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 12))
    }
}

/// The same readiness and action label in either the inline Mac placement or
/// the mobile viewport bar. Real blockers remain visible in both placements.
struct SetupStartControl: View {
    let start: StartButtonPresentation
    let action: () -> Void
    var usesBottomBar = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var button: some View {
        Button(action: action) {
            Label(start.title, systemImage: start.symbol)
                .font(.body)
                .frame(maxWidth: .infinity, minHeight: usesBottomBar ? 52 : 32)
        }
    }

    private func caption(_ note: String) -> some View {
        Text(note)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        VStack(alignment: .center, spacing: 8) {
            // Keep the button anchored above the home indicator even when
            // the qualification wraps to several lines at large text sizes.
            if usesBottomBar, let note = start.blocker ?? start.storageNote {
                caption(note)
            }
            Group {
                if usesBottomBar && !start.canStart {
                    button.buttonStyle(SetupInstructionStyle())
                } else {
                    button.buttonStyle(.borderedProminent)
                }
            }
            .controlSize(.regular)
            .buttonBorderShape(.roundedRectangle(radius: usesBottomBar ? 12 : 8))
            .disabled(!start.canStart)
            // The glow lives in its own layer with its own state: a
            // repeating animation on the button itself swept every layout
            // change (the queue appearing) into it, and the button bobbed.
            .background { StartGlow(isActive: start.canStart, reduceMotion: reduceMotion) }
            .accessibilityLabel(start.title)
            .accessibilityHint(start.accessibilityHint)
            .workflowActionBounds(.primary, enabled: usesBottomBar)
            if !usesBottomBar, let note = start.blocker ?? start.readyLine {
                caption(note)
            }
        }
        .frame(maxWidth: usesBottomBar ? 640 : 380)
        .frame(maxWidth: .infinity, alignment: .center)
    }
}
