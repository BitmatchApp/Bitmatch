import SwiftUI
import Accessibility

/// What the progress screen can ask its adapter to do.
struct ProgressActions {
    var pause: () -> Void
    var resume: () -> Void
    /// Called only after the user confirms (thesis decision: Cancel asks
    /// for one confirmation).
    var cancel: () -> Void
}

extension ProgressTone {
    /// Never green: green means verified.
    func color(in scheme: ColorScheme) -> Color {
        if scheme == .dark { return self == .active ? .cyan : .orange }
        return (self == .active ? CardSafetyTint.blue : .amber).lightComponents.color
    }
}

/// One progress screen for Mac, iPad and iPhone (UI plan step 4.9). It shows
/// a `TransferProgressPresentation` and decides nothing itself. Layout follows
/// the space available inside the queue row and the actual size of the text.
///
/// It has no scroll view of its own: every shell already scrolls.
///
/// Redraws: the shared transfer queue observes the live feed and rebuilds this
/// expanded row on engine ticks. The shells around it do not observe progress.
struct ProgressScreen: View {
    let presentation: TransferProgressPresentation
    let actions: ProgressActions
    /// Owned by the adapter so a keyboard command (Mac ⌘.) asks the same
    /// question as the Cancel button.
    @Binding var confirmingCancel: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize

    init(
        presentation: TransferProgressPresentation,
        actions: ProgressActions,
        confirmingCancel: Binding<Bool>
    ) {
        self.presentation = presentation
        self.actions = actions
        _confirmingCancel = confirmingCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let detail = presentation.phaseDetail {
                Label(detail, systemImage: presentation.waitingForProgress ? "clock.badge.exclamationmark" : "doc.text.magnifyingglass")
                    .font(.subheadline)
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(11)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(tint.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
            }
            if !statItems.isEmpty || presentation.currentFile != nil {
                VStack(alignment: .leading, spacing: 10) {
                    stats
                    if !statItems.isEmpty && presentation.currentFile != nil { Divider() }
                    currentFile
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkflowPanel())
            }
            issue
            destinationList
            deviceNotes
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onChange(of: presentation.title) { _, title in
            // Speak the visible stage, including MHL → report transitions
            // that share the same writingReports phase.
            AccessibilityNotification.Announcement(title).post()
        }
        .onChange(of: presentation.controls.canCancel) { _, canCancel in
            if !canCancel { confirmingCancel = false }
        }
        .onChange(of: presentation.waitingForProgress) { _, waiting in
            if waiting, let note = presentation.phaseDetail { AccessibilityNotification.Announcement(note).post() }
        }
        .confirmationDialog(
            TransferProgressPresentation.cancelConfirmationTitle,
            isPresented: Binding(
                get: { confirmingCancel && presentation.controls.canCancel },
                set: { confirmingCancel = $0 }
            ),
            titleVisibility: .visible
        ) {
            Button(TransferProgressPresentation.cancelConfirmationAction, role: .destructive) {
                confirmingCancel = false
                actions.cancel()
            }
            Button(TransferProgressPresentation.cancelKeepAction, role: .cancel) {
                confirmingCancel = false
            }
        } message: {
            Text(TransferProgressPresentation.cancelConfirmationMessage)
        }
    }

    @ViewBuilder
    private var currentFile: some View {
        if let file = presentation.currentFile {
            let name = (file as NSString).lastPathComponent
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    Text("Current file").foregroundStyle(.secondary)
                    Text(name)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("Current file").foregroundStyle(.secondary)
                    Text(name).lineLimit(2).truncationMode(.middle)
                }
            }
            .font(.caption)
            .help(file)
            .accessibilityElement(children: .combine)
        }
    }

    // MARK: Header

    @ViewBuilder
    private var header: some View {
        #if os(macOS)
        ViewThatFits(in: .horizontal) {
            headerRow
            VStack(alignment: .leading, spacing: 8) {
                heading
                controls
            }
        }
        #else
        heading
            .frame(maxWidth: .infinity, alignment: .leading)
        #endif
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 16) {
            heading
            Spacer(minLength: 16)
            controls
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var tint: Color { presentation.tone.color(in: colorScheme) }

    @ViewBuilder
    private var heading: some View {
        if typeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 10) {
                completionDial
                sourceHeading
            }
        } else {
            HStack(alignment: .center, spacing: 14) {
                completionDial
                sourceHeading
            }
        }
    }

    private var sourceHeading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(presentation.displayHeading)
                .font(.title2.weight(.semibold))
                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                .truncationMode(.middle)
                .help(presentation.fullHeading)
            if let subtitle = progressSubtitle {
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(fullProgressSubtitle)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(presentation.fullHeading). \(fullProgressSubtitle)")
        .accessibilityAddTraits(.isHeader)
    }

    private var destinationSummary: String {
        let names = presentation.destinationNames
        guard !names.isEmpty else { return "Preparing backups" }
        if names.count == 1 { return "To \(names[0])" }
        return "\(names.count) destinations"
    }

    private var fullProgressSubtitle: String {
        if presentation.phase == .paused, let detail = presentation.detail { return detail }
        let names = presentation.destinationNames
        let destinations = names.isEmpty ? "destinations" : names.joined(separator: ", ")
        return ["to \(destinations)", presentation.elapsed.map { "\($0) elapsed" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    private var progressSubtitle: String? {
        if presentation.phase == .paused, let detail = presentation.detail { return detail }
        return [destinationSummary, presentation.elapsed.map { "\($0) elapsed" }]
            .compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: Progress and measurements

    @ScaledMetric(relativeTo: .title3) private var dialSize: CGFloat = 62

    private var completionDial: some View {
        let size = min(dialSize, 82)
        let stroke = StrokeStyle(lineWidth: size * 0.08, lineCap: .round)
        return ZStack {
            Circle().stroke(tint.opacity(0.16), style: stroke)
            if let fraction = presentation.fraction, let percent = presentation.percentText {
                Circle().trim(from: 0, to: fraction)
                    .stroke(tint.gradient, style: stroke)
                    .rotationEffect(.degrees(-90))
                    .animation(Motion.data(reduceMotion: reduceMotion), value: fraction)
                Text(percent)
                    .font(.system(size: size * 0.275, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(5)
            } else {
                ProgressView().controlSize(.small).tint(tint)
            }
        }
        .frame(width: size, height: size)
        .padding(3)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Transfer progress")
        .accessibilityValue(presentation.accessibilityValue)
    }

    private struct Stat: Identifiable {
        let id: String
        let value: String
    }

    private var statItems: [Stat] {
        var items: [Stat] = []
        if let remaining = presentation.timeRemaining { items.append(Stat(id: "Copy time left", value: remaining)) }
        if let speed = presentation.speed { items.append(Stat(id: "Copy speed", value: speed)) }
        if let count = presentation.countText { items.append(Stat(id: "Files", value: count)) }
        return items
    }

    @ViewBuilder
    private var stats: some View {
        let items = statItems
        if !items.isEmpty {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 16) {
                    ForEach(items) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.id).font(.caption).foregroundStyle(.secondary)
                            Text(item.value).font(.title3.weight(.semibold).monospacedDigit())
                        }
                        .fixedSize()
                        if item.id != items.last?.id { Spacer(minLength: 0) }
                    }
                }
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(items) { item in
                        let name = Text(item.id).font(.subheadline).foregroundStyle(.secondary)
                        let value = Text(item.value).font(.headline.monospacedDigit())
                        ViewThatFits(in: .horizontal) {
                            HStack(alignment: .firstTextBaseline) {
                                name.fixedSize()
                                Spacer(minLength: 4)
                                value.fixedSize()
                            }
                            VStack(alignment: .leading, spacing: 2) { name; value }
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(items.map { "\($0.id), \($0.value)" }.joined(separator: ", "))
        }
    }

    // MARK: Controls

    /// Touch targets are 44 pt on iOS (AGENTS.md); the Mac uses its own
    /// regular control height.
    private static var minTarget: CGFloat {
        #if os(macOS)
        return 28
        #else
        return 44
        #endif
    }

    @ViewBuilder
    private var controls: some View {
        HStack(spacing: 10) {
            switch presentation.controls.primary {
            case .resume:
                // Paused: Resume is the next step, so it is the prominent one.
                Button(action: actions.resume) {
                    Label("Resume", systemImage: "play.fill").frame(minHeight: Self.minTarget)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityHint("Continues copying and verifying.")
            case .pause:
                Button(action: actions.pause) {
                    Label("Pause", systemImage: "pause.fill").frame(minHeight: Self.minTarget)
                }
                .buttonStyle(.bordered)
                .accessibilityHint("Pauses copying. Resume continues where it stopped.")
            case nil:
                EmptyView()
            }
            if presentation.controls.canCancel {
                Button {
                    confirmingCancel = true
                } label: {
                    Text("Cancel…").frame(minHeight: Self.minTarget)
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Cancel transfer")
                .accessibilityHint("Asks before stopping.")
                .help("Cancel transfer (⌘.)")
            }
        }
    }

    // MARK: Problems

    @ViewBuilder
    private var issue: some View {
        if let line = presentation.issueLine {
            WarningLabel(text: line, symbol: "exclamationmark.triangle.fill")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ResultStatusTone.warning.color.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: Backups

    @ViewBuilder
    private var destinationList: some View {
        if !presentation.destinations.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text("Backups")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                // Not lazy: a transfer has a handful of destinations. As a
                // LazyVStack inside the expanded queue row, SwiftUI could get
                // stuck updating which of these rows were live while the page
                // scrolled and progress published, holding the main thread in
                // layout for minutes (GitHub issue #98).
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(presentation.destinations) { row in
                        DestinationProgressRowView(
                            row: row,
                            tint: presentation.tone.color(in: colorScheme),
                            showsProgress: presentation.destinations.count > 1
                        )
                        if row.id != presentation.destinations.last?.id { Divider() }
                    }
                }
                .padding(.horizontal, Spacing.row)
                .padding(.vertical, Spacing.xs)
                .background(WorkflowPanel())
            }
        }
    }

    // MARK: Device

    @ViewBuilder
    private var deviceNotes: some View {
        if !presentation.deviceNotes.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(presentation.deviceNotes, id: \.self) { note in
                    Group {
                        if note.isWarning {
                            WarningLabel(text: note.text, symbol: note.symbol).font(.footnote)
                        } else {
                            Label(note.text, systemImage: note.symbol)
                                .font(.caption)
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

private struct DestinationProgressRowView: View {
    let row: DestinationProgressRow
    let tint: Color
    let showsProgress: Bool

    var body: some View {
        Group {
            if row.io != nil {
                // Refresh both the visible rate and its VoiceOver value when
                // I/O stops, so a stale sample never sounds current.
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    content(nowUptime: ProcessInfo.processInfo.systemUptime)
                }
            } else {
                content(nowUptime: ProcessInfo.processInfo.systemUptime)
            }
        }
    }

    private func content(nowUptime: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            let name = Label(row.name, systemImage: "externaldrive")
                .font(.body.weight(.semibold))
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    name
                    Spacer(minLength: 0)
                    status
                    count
                }
                VStack(alignment: .leading, spacing: 6) {
                    name.fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        HStack { status; Spacer(minLength: 8); count }
                        VStack(alignment: .leading, spacing: 4) { status; count }
                    }
                }
            }
            if showsProgress, let fraction = row.fraction {
                // Keep the fill legible even when the Mac window is inactive.
                Capsule()
                    .fill(tint.opacity(0.14))
                    .overlay(alignment: .leading) {
                        GeometryReader { bounds in
                            Capsule().fill(tint.gradient)
                                .frame(width: bounds.size.width * fraction)
                        }
                    }
                    .frame(height: 6)
            }
            if row.io != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Spacing.container) { rates(nowUptime) }.fixedSize()
                    VStack(alignment: .leading, spacing: Spacing.xs) { rates(nowUptime) }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
        }
        .padding(.vertical, 9)
        .padding(.horizontal, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(row.io == nil ? row.helpPath :
              "\(row.helpPath)\nRates measure active file reads and writes, not full-transfer or durable-storage speed.")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Destination \(row.name), \(row.stateLabel)")
        .accessibilityValue([
            row.countText,
            row.writeDetail(nowUptime: nowUptime),
            row.readbackDetail(nowUptime: nowUptime)
        ].compactMap { $0 }.joined(separator: ", "))
    }

    @ViewBuilder
    private func rates(_ nowUptime: TimeInterval) -> some View {
        if let detail = row.writeDetail(nowUptime: nowUptime) {
            Label(detail, systemImage: "arrow.down.to.line")
                .foregroundStyle(.primary)
                .fontWeight(.medium)
        }
        if let detail = row.readbackDetail(nowUptime: nowUptime) {
            Label(detail, systemImage: "arrow.up.to.line")
        }
    }

    private var status: some View {
        Label(row.stateLabel, systemImage: row.symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(statusColor)
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var count: some View {
        if let count = row.countText {
            Text(count)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusColor: Color {
        switch row.state {
        case .waiting, .copied, .resultPending: .secondary
        case .copying, .verifying, .paused, .problem: tint
        }
    }
}
