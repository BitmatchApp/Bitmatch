import SwiftUI
import Combine
import Accessibility
import BitMatchEngine

/// What only the platform can do for the Master Report: choose a folder,
/// and save or share the finished report.
struct MasterReportPlatform {
    /// The picker button's title, e.g. "Choose drive or folder…".
    var chooseLocationTitle: String
    /// One line under the location box on how choosing works here.
    var locationHint: String
    /// Shown while scanning, e.g. that iOS pauses a scan in the background.
    var scanningHint: String?
    /// "Save" on the Mac, "Share" on iPad and iPhone.
    var deliverVerb: String
    /// Returns nil when the person cancelled.
    var chooseLocation: @MainActor () async -> URL?
    var deliver: MasterReportModel.Deliver
    /// Shows a saved report in the file browser, where the platform has one.
    var reveal: ((URL) -> Void)?
    /// Asks this device's History whether a transfer was found changed.
    var hasChanged: @MainActor (UUID) -> Bool = { _ in false }
    /// Fires when that answer may have changed.
    var historyChanges: ObservableObjectPublisher? = nil
}

/// What a Master Report screen hands up to a bottom bar that owns its
/// button: the presentation, and the action that generates the report.
struct MasterReportBarRequest: Equatable {
    let presentation: WorkflowActionBarPresentation
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.presentation == rhs.presentation }
}

struct MasterReportBarKey: PreferenceKey {
    nonisolated(unsafe) static var defaultValue: MasterReportBarRequest? = nil
    static func reduce(value: inout MasterReportBarRequest?, nextValue: () -> MasterReportBarRequest?) {
        value = nextValue() ?? value
    }
}

extension EnvironmentValues {
    /// The window's Master Report, where the window outlives the screen: on
    /// iPad and iPhone, History and a resize replace the screen.
    @Entry var masterReportModel: MasterReportModel? = nil
}

/// One Master Report screen for Mac, iPad and iPhone (UI plan step 4.10):
/// choose a backup drive or folder and a day (today unless changed), pick
/// which of that day's transfers to include, then save or share one PDF
/// with a JSON file beside it. Layout follows the screen's own width.
struct MasterReportScreen: View {
    /// The saved report settings: production, client and company print on
    /// the report, and edits here are the same settings as Preferences.
    @Binding var reportSettings: ReportPrefs
    let platform: MasterReportPlatform
    /// False where a bottom bar owns the generate button (the Mac); the bar
    /// gets its presentation and action through `MasterReportBarKey`.
    var showsInlineAction = true

    @Environment(\.masterReportModel) private var windowModel
    /// Used where the window provides no model.
    @StateObject private var ownModel = MasterReportModel()

    init(reportSettings: Binding<ReportPrefs>, platform: MasterReportPlatform, showsInlineAction: Bool = true) {
        _reportSettings = reportSettings
        self.platform = platform
        self.showsInlineAction = showsInlineAction
    }

    var body: some View {
        MasterReportContent(
            model: windowModel ?? ownModel,
            reportSettings: $reportSettings,
            platform: platform,
            showsInlineAction: showsInlineAction
        )
    }
}

private struct MasterReportContent: View {
    @ObservedObject var model: MasterReportModel
    @Binding var reportSettings: ReportPrefs
    let platform: MasterReportPlatform
    let showsInlineAction: Bool

    @State private var width: CGFloat = 0

    private var layout: AdaptiveNavigationPresentation {
        AdaptiveNavigationPolicy.presentation(for: width)
    }

    private var presentation: MasterReportPresentation {
        model.presentation(deliverVerb: platform.deliverVerb)
    }

    var body: some View {
        Group {
            if layout == .sidebar && model.phase != .idle {
                HStack(alignment: .top, spacing: 20) {
                    VStack(alignment: .leading, spacing: 24) {
                        locationAndDay
                        if showsReportControls {
                            totals
                            reportDetails
                        }
                        actionArea
                    }
                    .frame(maxWidth: 420, alignment: .topLeading)
                    VStack(alignment: .leading, spacing: 24) {
                        found
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                VStack(alignment: .leading, spacing: 24) {
                    locationAndDay
                    found
                    if showsReportControls {
                        reportDetails
                    }
                    actionArea
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .preference(
            key: MasterReportBarKey.self,
            value: showsInlineAction || !showsReportControls ? nil : MasterReportBarRequest(
                presentation: .make(master: presentation),
                action: generate
            )
        )
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            width = newWidth
        }
        .onChange(of: model.phase) { _, phase in
            if phase == .scanned {
                AccessibilityNotification.Announcement(scanAnnouncement).post()
            }
        }
        .onChange(of: model.generation) { _, generation in
            switch generation {
            case .delivered: AccessibilityNotification.Announcement("Master Report ready").post()
            case .failed(let message): AccessibilityNotification.Announcement("Master Report failed. \(message)").post()
            case .idle, .generating: break
            }
        }
    }

    private var showsReportControls: Bool {
        model.phase == .scanned && !model.cards.isEmpty
    }

    private var scanAnnouncement: String {
        switch model.cards.count {
        case _ where model.couldNotReadEverything: return MasterReportPresentation.unreadableTitle
        case 0: return "No reports found"
        case 1: return "Found 1 transfer"
        default: return "Found \(model.cards.count) transfers"
        }
    }

    private var dayText: String {
        model.isToday ? "today" : model.day.formatted(date: .abbreviated, time: .omitted)
    }

    // MARK: Where and when

    private var locationAndDay: some View {
        VStack(alignment: .leading, spacing: Spacing.container) {
            if model.location == nil {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Daily transfer report")
                        .font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text("Choose which transfers to include in a single report. You’ll get a PDF and a JSON copy.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.row) {
                    dayPicker.fixedSize()
                    todayButton.fixedSize()
                }
                VStack(alignment: .leading, spacing: Spacing.small) {
                    dayPicker
                    todayButton
                }
            }
            .reportTouchTarget()
            Divider()
            if let location = model.location {
                chosenLocation(location)
            } else {
                emptyLocation
            }
        }
        .padding(Spacing.container)
        .background(WorkflowPanel())
    }

    private var dayPicker: some View {
        DatePicker("Report date", selection: $model.day, in: ...Date(), displayedComponents: .date)
            .datePickerStyle(.compact)
            .disabled(model.isScanning || model.isGenerating)
    }

    @ViewBuilder private var todayButton: some View {
        if !model.isToday {
            Button("Today") { model.day = Date() }
                .buttonStyle(.bordered)
                .disabled(model.isScanning || model.isGenerating)
        }
    }

    private var emptyLocation: some View {
        SetupLocationPicker(
            symbol: "externaldrive.badge.plus",
            title: platform.chooseLocationTitle,
            detail: "Find BitMatch reports written \(model.isToday ? "today" : "on " + dayText) on a drive or in a folder.",
            isEnabled: true,
            action: chooseLocation
        )
        .accessibilityLabel(platform.chooseLocationTitle)
        .accessibilityHint(platform.locationHint)
    }

    private func chosenLocation(_ url: URL) -> some View {
        HStack(alignment: .top, spacing: 8) {
            MediaGlyph(symbol: "externaldrive.fill")
            VStack(alignment: .leading, spacing: 2) {
                Text(url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent)
                    .font(.headline)
                    .lineLimit(2)
                Text(url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 8)
            Button("Change…", action: chooseLocation)
                .buttonStyle(.bordered)
                .disabled(model.isGenerating)
                .accessibilityLabel("Choose a different drive or folder")
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func chooseLocation() {
        Task { @MainActor in
            if let url = await platform.chooseLocation() {
                model.follow(platform)
                model.choose(url)
            }
        }
    }

    // MARK: What was found

    @ViewBuilder
    private var found: some View {
        switch model.phase {
        case .idle:
            EmptyView()
        case .scanning:
            scanning
        case .scanned:
            if model.couldNotReadEverything { unreadableNotice }
            skippedNotice
            if model.cards.isEmpty {
                noReports
            } else {
                if layout != .sidebar {
                    totals
                }
                cameraGroups
            }
        }
    }

    private var scanning: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProgressView()
                    .controlSize(.small)
                Text("Looking for reports from \(dayText)…")
                    .font(.headline)
            }
            .accessibilityElement(children: .combine)
            if let hint = platform.scanningHint {
                Text(hint)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Cancel scan", role: .cancel) { model.cancelScan() }
                .buttonStyle(.bordered)
                .reportTouchTarget()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowPanel())
    }

    /// The shared skipped-reports notice. A long list scrolls on every
    /// platform (`SkippedReportsPresentation.scrolls`), so it cannot push
    /// the transfers off screen on a Mac window, an iPad or an iPhone.
    @ViewBuilder
    private var skippedNotice: some View {
        if SkippedReportsPresentation.scrolls(count: model.skippedReports.count) {
            ScrollView {
                SkippedReportsNotice(reports: model.skippedReports)
            }
            .frame(maxHeight: 220)
        } else {
            SkippedReportsNotice(reports: model.skippedReports)
        }
    }

    private var unreadableNotice: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label {
                Text(MasterReportPresentation.unreadableTitle)
            } icon: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(ResultStatusTone.warning.color)
            }
            .font(.headline)
            Text(MasterReportPresentation.unreadableDetail)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowPanel())
        .accessibilityElement(children: .combine)
    }

    private var noReports: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No BitMatch reports found from \(dayText)")
                .font(.headline)
            Text(MasterReportPresentation.noReportsDetail)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowPanel())
        .accessibilityElement(children: .combine)
    }

    // MARK: Totals

    private var totals: some View {
        let totals = model.selectedTotals
        let tiles = [
            MasterReportStat(title: "Transfers", value: "\(totals.transfers)", symbol: nil, tint: .primary),
            MasterReportStat(title: "Files", value: totals.files.formatted(), symbol: nil, tint: .primary),
            MasterReportStat(title: "Size", value: totals.sizeText, symbol: nil, tint: .primary),
            MasterReportStat(
                title: "Verified",
                value: totals.verifiedText,
                symbol: totals.allVerified ? "checkmark.shield.fill" : "exclamationmark.triangle.fill",
                tint: totals.allVerified ? ResultStatusTone.verified.color : ResultStatusTone.warning.color
            )
        ]
        return VStack(alignment: .leading, spacing: 8) {
            Text("In this report")
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            if layout == .toolbar {
                HStack(alignment: .top, spacing: 24) {
                    ForEach(tiles) { MasterReportStatView(stat: $0) }
                    Spacer(minLength: 0)
                }
            } else {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)],
                    alignment: .leading,
                    spacing: 10
                ) {
                    ForEach(tiles) { MasterReportStatView(stat: $0) }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowPanel())
    }

    // MARK: Camera groups

    private var cameraGroups: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let note = MasterReportPresentation.rollNote(model.selectedCards) {
                Label(note, systemImage: "questionmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(model.groups) { group in
                MasterReportCameraGroupView(
                    group: group,
                    isExpanded: Binding(
                        get: { !model.collapsedCameras.contains(group.name) },
                        set: { expanded in
                            if expanded { model.collapsedCameras.remove(group.name) } else { model.collapsedCameras.insert(group.name) }
                        }
                    ),
                    isFullySelected: model.isFullySelected(group),
                    isSelected: { model.isSelected($0) },
                    setGroup: { model.setGroup(group, included: $0) },
                    toggle: { model.toggle($0) },
                    isEditable: !model.isGenerating
                )
            }
        }
        .nextStepHighlight(presentation.nextStep == .selectTransfers, cornerRadius: 10)
    }

    // MARK: Report details

    private var reportDetails: some View {
        DisclosureGroup(isExpanded: $model.detailsExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                TextField("Production", text: $reportSettings.production)
                TextField("Client", text: $reportSettings.clientName)
                TextField("Company", text: $reportSettings.company)
                TextField("Notes for this report", text: $model.productionNotes, axis: .vertical)
                    .lineLimit(2...5)
                Text("Production, client and company are saved for later reports. Notes are for this report only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .textFieldStyle(.roundedBorder)
            .padding(.top, 10)
        } label: {
            HStack(spacing: 8) {
                Label("Report details", systemImage: "doc.text")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 8)
                if !reportSettings.production.isEmpty {
                    Text(reportSettings.production)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .reportTouchTarget()
        }
        .accessibilityHint("Shows the production, client, company and notes printed on the report")
        .disabled(model.isGenerating)
        .padding(14)
        .background(WorkflowPanel())
    }

    // MARK: Action

    private var actionArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            generationStatus
            if showsInlineAction && showsReportControls {
                Button(action: generate) {
                    Label(presentation.actionTitle, systemImage: "doc.richtext")
                    .frame(minWidth: 220, minHeight: 32)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(!presentation.canGenerate)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    /// Success appears only after the platform wrote or shared the report;
    /// only a failure gets warning colours.
    @ViewBuilder
    private var generationStatus: some View {
        switch model.generation {
        case .idle, .generating:
            EmptyView()
        case .delivered(let delivery):
            HStack(spacing: 10) {
                switch delivery {
                case .saved(let url):
                    Label("Saved \(url.lastPathComponent)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(NonVerificationSuccessPresentation.tone.color)
                    if let reveal = platform.reveal {
                        Button("Show in Finder") { reveal(url) }
                            .buttonStyle(.bordered)
                    }
                case .shared:
                    Label("Master Report shared", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(NonVerificationSuccessPresentation.tone.color)
                }
            }
            .font(.callout)
        case .failed(let message):
            Label("The Master Report wasn't saved. \(message)", systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(ResultStatusTone.warning.color)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func generate() {
        let configuration = SharedReportGenerationService.ReportConfiguration.make(
            from: reportSettings,
            productionNotes: model.productionNotes
        )
        Task { @MainActor in
            await model.generate(configuration: configuration, deliver: platform.deliver)
        }
    }
}

// MARK: - Camera group

/// One camera's transfers: a header that collapses the group, a separate
/// "include all" control (not nested inside the header button, audit H10),
/// and one row per transfer.
private struct MasterReportCameraGroupView: View {
    let group: MasterReportCameraGroup
    @Binding var isExpanded: Bool
    let isFullySelected: Bool
    let isSelected: (TransferCard) -> Bool
    let setGroup: (Bool) -> Void
    let toggle: (TransferCard) -> Void
    let isEditable: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                Button {
                    isExpanded.toggle()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(group.name)
                                .font(.headline)
                            Text(summary)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                    .reportTouchTarget()
                }
                .buttonStyle(.plain)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityHint("Shows or hides this camera's transfers")

                Spacer(minLength: 8)

                Toggle(isOn: Binding(get: { isFullySelected }, set: { setGroup($0) })) {
                    Text("Include all")
                        .font(.caption)
                }
                .modifier(IncludeAllToggleStyle())
                .disabled(!isEditable)
                .accessibilityLabel("Include every \(group.name) transfer")
            }

            if isExpanded {
                VStack(spacing: 6) {
                    ForEach(group.cards) { card in
                        MasterReportTransferRow(
                            card: card,
                            isSelected: isSelected(card),
                            toggle: { toggle(card) }
                        )
                        .disabled(!isEditable)
                    }
                }
            }
        }
        .padding(12)
        .background(WorkflowPanel())
    }

    private var summary: String {
        let count = group.cards.count == 1 ? "1 transfer" : "\(group.cards.count) transfers"
        let size = ByteCountPresentation.fileSize(group.totalSize)
        return "\(count) · \(group.totalFiles.formatted()) files · \(size) · \(group.verifiedCount) verified"
    }
}

/// A checkbox on the Mac; the platform's switch elsewhere.
private struct IncludeAllToggleStyle: ViewModifier {
    func body(content: Content) -> some View {
        #if os(macOS)
        content.toggleStyle(.checkbox)
        #else
        content.toggleStyle(.switch).fixedSize()
        #endif
    }
}

/// One transfer: the whole row is a button that includes or leaves it out.
/// Verified or not is written out, never shown by icon or colour alone.
private struct MasterReportTransferRow: View {
    let card: TransferCard
    let isSelected: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(card.source.name)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(card.timestamp, style: .time)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Label(status, systemImage: card.verified ? "checkmark.shield.fill" : "exclamationmark.triangle.fill")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(card.verified ? ResultStatusTone.verified.color : ResultStatusTone.warning.color)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .reportTouchTarget()
            .background(
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.primary.opacity(isSelected ? 0.08 : 0.03))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(isSelected ? Color.accentColor.opacity(0.4) : Color.primary.opacity(0.1), lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(card.source.name), \(card.timestamp.formatted(date: .omitted, time: .shortened)), \(status)")
        .accessibilityValue(isSelected ? "Included" : "Not included")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint("Includes or leaves out this transfer")
    }

    private var status: String { MasterReportPresentation.statusText(for: card) }

    private var detail: String {
        var parts = ["\(card.fileCount.formatted()) files", card.formattedSize]
        let backups = card.destinations.map(\.name).filter { !$0.isEmpty }
        if !backups.isEmpty {
            parts.append("to " + backups.joined(separator: ", "))
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Totals tile

private struct MasterReportStat: Identifiable {
    let title: String
    let value: String
    let symbol: String?
    let tint: Color
    var id: String { title }
}

private struct MasterReportStatView: View {
    let stat: MasterReportStat

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(stat.title)
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 4) {
                if let symbol = stat.symbol {
                    Image(systemName: symbol)
                        .accessibilityHidden(true)
                }
                Text(stat.value)
            }
            .font(.headline)
            .foregroundStyle(stat.tint)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private extension View {
    /// A 44 pt row on touch platforms; the Mac keeps its native control height.
    @ViewBuilder
    func reportTouchTarget() -> some View {
        #if os(macOS)
        self
        #else
        self.frame(minHeight: 44).contentShape(Rectangle())
        #endif
    }
}
