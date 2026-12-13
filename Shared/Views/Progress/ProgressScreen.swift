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
        if scheme == .dark { return self == .active ? .accentColor : .orange }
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
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            progressBar
            stats
            currentFile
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

    private var heading: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(presentation.displayHeading)
                .font(.title2.weight(.semibold))
                .lineLimit(2)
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
        return "\(names.count) backups"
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

    // MARK: Bar and numbers

    private var progressBar: some View {
        ProgressView(value: presentation.fraction)
            .progressViewStyle(.linear)
            .tint(presentation.tone.color(in: colorScheme))
            .animation(Motion.data(reduceMotion: reduceMotion), value: presentation.fraction)
            .accessibilityLabel("Transfer progress")
            .accessibilityValue(presentation.accessibilityValue)
    }

    private struct Stat: Identifiable {
        let id: String
        let value: String
    }

    private var statItems: [Stat] {
        var items: [Stat] = []
        if let percent = presentation.percentText { items.append(Stat(id: "Done", value: percent)) }
        if let count = presentation.countText { items.append(Stat(id: "Files", value: count)) }
        if let speed = presentation.speed { items.append(Stat(id: "Speed", value: speed)) }
        if let remaining = presentation.timeRemaining { items.append(Stat(id: "Copy time left", value: remaining)) }
        return items
    }

    @ViewBuilder
    private var stats: some View {
        let items = statItems
        if !items.isEmpty {
            ViewThatFits(in: .horizontal) {
                statGrid(items, columns: items.count)
                if items.count > 2 { statGrid(items, columns: 2) }
                if items.count > 1 { statGrid(items, columns: 1) }
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(items.map { "\($0.id), \($0.value)" }.joined(separator: ", "))
        }
    }

    /// Measure complete values before choosing columns. Large file counts
    /// and long estimates must remain legible even inside a narrow inspector.
    private func statGrid(_ items: [Stat], columns: Int) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 10) {
            ForEach(0..<((items.count + columns - 1) / columns), id: \.self) { row in
                GridRow {
                    ForEach(items.dropFirst(row * columns).prefix(columns)) { item in
                        if item.id != items[row * columns].id {
                            Spacer(minLength: 0).gridCellUnsizedAxes(.vertical)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.id)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(item.value)
                                .font(.body.monospacedDigit().weight(.medium))
                        }
                        .fixedSize(horizontal: columns > 1, vertical: true)
                        .frame(minHeight: 38, alignment: .topLeading)
                    }
                }
            }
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
            Label(line, systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(ResultStatusTone.warning.color)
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
                Text("Destinations")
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
            }
        }
    }

    // MARK: Device

    @ViewBuilder
    private var deviceNotes: some View {
        if !presentation.deviceNotes.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(presentation.deviceNotes, id: \.self) { note in
                    Label(note.text, systemImage: note.symbol)
                        .font(note.isWarning ? .footnote : .caption)
                        .foregroundStyle(note.isWarning ? ResultStatusTone.warning.color : Color.secondary)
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
            let name = Text(row.name).font(.subheadline.weight(.semibold))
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
                ProgressView(value: fraction)
                    .progressViewStyle(.linear)
                    .tint(tint)
                    .frame(minHeight: 8)
            }
            if row.io != nil {
                VStack(alignment: .leading, spacing: 2) {
                    if let detail = row.writeDetail(nowUptime: nowUptime) {
                        Text(detail)
                    }
                    if let detail = row.readbackDetail(nowUptime: nowUptime) {
                        Text(detail)
                    }
                }
                .font(.caption)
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

    private var status: some View {
        Label(row.stateLabel, systemImage: row.symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(statusColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(statusColor.opacity(0.12), in: Capsule())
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
        case .copying, .verifying, .paused: tint
        }
    }
}
