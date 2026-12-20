import SwiftUI
import UniformTypeIdentifiers
import Accessibility
import BitMatchEngine

/// What the Compare screen can ask its platform adapter to do. The drop
/// actions are nil where drag and drop is not offered.
struct CompareActions {
    var pickLeft: () -> Void
    var pickRight: () -> Void
    var clearLeft: () -> Void
    var clearRight: () -> Void
    var dropLeft: ((URL) -> Void)?
    var dropRight: ((URL) -> Void)?
    var compare: () -> Void
    var cancel: () -> Void
    var listName: String? = nil
    var selectList: ((URL?, URL) -> Void)? = nil
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    var classicSelected = false
    var selectClassic: ((URL) -> Void)?
    #endif

    @MainActor
    func withChecksumControls(_ coordinator: SharedAppCoordinator) -> Self {
        var actions = self
        actions.listName = coordinator.selectedChecksumList?.lastPathComponent
        actions.selectList = { coordinator.selectChecksumList($0, for: $1) }
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        actions.classicSelected = coordinator.checksumSource == .classicMHL
        actions.selectClassic = { coordinator.selectClassicMHL(for: $0) }
        #endif
        return actions
    }
}

/// One Compare screen for Mac, iPad and iPhone (UI plan step 4.2). It shows a
/// `ComparePresentation` and never decides anything itself: readiness, the
/// outcome and its wording all come from the model. Layout follows the
/// screen's own width (`AdaptiveNavigationPolicy`), not the device.
struct CompareScreen: View {
    let presentation: ComparePresentation
    @Binding var checkAgainst: CheckAgainstChoice
    @Binding var verificationMode: VerificationMode
    @Binding var advancedExpanded: Bool
    let actions: CompareActions
    /// False where a bottom bar owns the Check button (the Mac).
    var showsInlineAction = true

    @State private var pickingList = false
    @State private var listRoot: URL?
    @State private var listError: String?
    @State private var width: CGFloat = 0
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    @ObservedObject private var experiments = ExperimentPreferences.shared
    #endif

    private var layout: AdaptiveNavigationPresentation {
        AdaptiveNavigationPolicy.presentation(for: width)
    }

    private var showsAnotherFolder: Bool {
        presentation.choice == .anotherFolder && presentation.savedAvailability != .checking
    }

    @State private var editingCheck = false

    var body: some View {
        VStack(alignment: .leading, spacing: Spacing.container) {
            if presentation.isRunning {
                context
                phaseContent
            } else if presentation.isFinished {
                if layout == .sidebar {
                    HStack(alignment: .top, spacing: Spacing.gutter) {
                        results
                        setup
                            .frame(width: 360)
                    }
                } else {
                    results
                    DisclosureGroup("Folders and check settings", isExpanded: $editingCheck) {
                        setup.padding(.top, Spacing.row)
                    }
                    .font(.headline)
                }
            } else {
                setup
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            width = newWidth
        }
        .fileImporter(isPresented: $pickingList, allowedContentTypes: [.data]) { result in
            guard let root = listRoot else { return }
            do { actions.selectList?(try result.get(), root) }
            catch { listError = error.localizedDescription }
        }
        .onChange(of: presentation.left.url) { listError = nil }
        .onChange(of: presentation.isRunning) { _, running in
            if running { editingCheck = false }
        }
        .onChange(of: presentation.verdict) { _, verdict in
            // Audit C3: a finished, failed or cancelled compare is announced.
            if let verdict {
                AccessibilityNotification.Announcement(verdict.announcement).post()
            }
        }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: Spacing.container) {
            folders
            controls
            Text(ComparePresentation.nonDestructiveMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.body)
    }

    private var results: some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            context
            phaseContent
            if showsInlineAction { inlineAction }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    /// The route stays visible even when the inputs have folded away.
    private var context: some View {
        let target = presentation.choice == .anotherFolder
            ? presentation.rightName : (actions.listName ?? "Saved checksums")
        return Label("\(presentation.leftName)  ·  \(target)",
                     systemImage: presentation.choice == .anotherFolder ? "arrow.left.arrow.right" : "doc.text")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("\(presentation.leftName) compared with \(target)")
    }

    // MARK: Folders

    private var folders: some View {
        let stack = layout == .compact || (presentation.isFinished && layout == .sidebar)
            ? AnyLayout(VStackLayout(spacing: 12))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 12))
        return stack {
            CompareFolderSlotView(
                side: ComparePresentation.folderToCheckLabel,
                role: "The copy you want to confirm",
                detail: "The folder or drive to check",
                chooseTitle: "Choose folder or drive to check…",
                slot: presentation.left,
                isEditable: presentation.allowsEditing,
                isNextStep: presentation.nextStep == .chooseLeft,
                pick: actions.pickLeft,
                clear: actions.clearLeft,
                drop: actions.dropLeft
            )
            if showsAnotherFolder && layout != .compact && !presentation.isFinished {
                Image(systemName: "arrow.left.arrow.right")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 34)
                    .accessibilityHidden(true)
            }
            if showsAnotherFolder {
                CompareFolderSlotView(
                    side: ComparePresentation.anotherFolderLabel,
                    role: "The original, or another copy.",
                    detail: "A folder to compare against",
                    chooseTitle: "Choose another folder…",
                    slot: presentation.right,
                    isEditable: presentation.allowsEditing,
                    isNextStep: presentation.nextStep == .chooseRight,
                    pick: actions.pickRight,
                    clear: actions.clearRight,
                    drop: actions.dropRight
                )
            }
        }
    }

    // MARK: Controls

    @ViewBuilder
    private var controls: some View {
        if !presentation.isRunning {
            VStack(alignment: .leading, spacing: 12) {
                checkAgainstControl
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                if let root = presentation.left.url, let select = actions.selectClassic,
                   let reset = actions.selectList, actions.listName == nil {
                    if actions.classicSelected {
                        Label("Classic MHL · Experimental", systemImage: "doc.text.magnifyingglass")
                        Button("Return to automatic detection") { reset(nil, root) }
                            .disabled(!presentation.allowsEditing)
                    } else if experiments.enabled.contains(.classicMHL),
                              case .unreadable = presentation.savedAvailability {
                        Button("Try classic MHL with XXH64BE (experimental)") { select(root) }
                            .disabled(!presentation.allowsEditing)
                    }
                }
                #endif
                if let root = presentation.left.url, let select = actions.selectList,
                   presentation.savedAvailability != .checking,
                   presentation.savedAvailability == .notFound || actions.listName != nil {
                    if let name = actions.listName {
                        Label(name, systemImage: "doc.text")
                            .font(.callout).lineLimit(2).truncationMode(.middle)
                        Button("Clear checksum list") { select(nil, root) }
                            .disabled(!presentation.allowsEditing)
                    } else {
                        Button("Choose a .md5 or .sha256 list…") {
                            listError = nil
                            listRoot = root
                            pickingList = true
                        }
                        .disabled(!presentation.allowsEditing)
                    }
                    if let listError { Text(listError).font(.footnote) }
                }

                if showsAnotherFolder {
                    TransferOptionsSection(
                        isExpanded: $advancedExpanded,
                        verificationMode: $verificationMode
                    )
                }

                if showsInlineAction && !presentation.isFinished && presentation.nextStep == nil {
                    inlineAction
                }
            }
        }
    }

    private var inlineAction: some View {
        VStack(alignment: .center, spacing: 8) {
            compareButton
            if let message = presentation.blockMessage {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(ResultStatusTone.warning.color)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: 380)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    @ViewBuilder
    private var checkAgainstControl: some View {
        if presentation.left.url != nil {
            switch presentation.savedAvailability {
            case .checking:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Looking for saved checksums…")
                }
                .font(.callout)
                .foregroundStyle(.secondary)
            case .found:
                checkAgainstPicker
            case .unreadable(let message):
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Check against", value: CheckAgainstChoice.anotherFolder.rawValue)
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(ResultStatusTone.warning.color)
                        .fixedSize(horizontal: false, vertical: true)
                }
            case .notFound:
                VStack(alignment: .leading, spacing: 6) {
                    LabeledContent("Check against", value: CheckAgainstChoice.anotherFolder.rawValue)
                    Text(ComparePresentation.noSavedChecksumsMessage)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    @ViewBuilder
    private var checkAgainstPicker: some View {
        if layout == .compact {
            Picker("Check against", selection: $checkAgainst) {
                ForEach(CheckAgainstChoice.allCases) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.menu)
            .disabled(!presentation.allowsEditing)
        } else {
            Picker("Check against", selection: $checkAgainst) {
                ForEach(CheckAgainstChoice.allCases) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .pickerStyle(.segmented)
            .disabled(!presentation.allowsEditing)
        }
    }

    @ViewBuilder
    private var compareButton: some View {
        let button = Button(action: actions.compare) {
            Label(
                presentation.actionTitle,
                systemImage: presentation.nextStep != nil ? "arrow.up" : "arrow.left.arrow.right"
            )
            .frame(maxWidth: .infinity, minHeight: 32)
        }
        .controlSize(.regular)
        .disabled(!presentation.readiness.canStart)
        if presentation.isFinished {
            button.buttonStyle(.bordered)
        } else {
            button.buttonStyle(.borderedProminent)
        }
    }

    // MARK: Phase

    @ViewBuilder
    private var phaseContent: some View {
        switch presentation.phase {
        case .setup:
            EmptyView()
        case .running(let progress):
            CompareProgressSection(progress: progress, cancel: actions.cancel)
        case .finished(let outcome):
            switch outcome {
            case .match, .sizesMatchNotVerified, .differ, .nothingCompared:
                if let stats = presentation.stats {
                    CompareResultsView(
                        stats: stats,
                        leftName: presentation.leftName,
                        rightName: presentation.rightName,
                        verificationMode: presentation.mode
                    )
                }
            case .cancelled, .failed:
                if let verdict = presentation.verdict {
                    CompareVerdictHeader(verdict: verdict)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
                }
            }
        case .savedFinished(let result):
            SavedChecksumResultsView(result: result)
        }
    }
}

private struct SavedChecksumResultsView: View {
    let result: SavedChecksumCheck.Result

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            CompareVerdictHeader(verdict: CompareVerdictPresentation.makeSaved(result))
            CheckPathGroup(title: "Changed", systemImage: "exclamationmark.triangle",
                           paths: result.changedPaths, canExport: false)
            CheckPathGroup(title: "Missing", systemImage: "questionmark.folder",
                           paths: result.missingPaths, canExport: false)
            if !result.possibleMoves.isEmpty {
                DisclosureGroup("Possible moves (\(result.possibleMoves.count))") {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        Text("The content matches, but the original paths are still missing.")
                        ForEach(result.possibleMoves.keys.sorted().prefix(200), id: \.self) { path in
                            Text("\(path) → \(result.possibleMoves[path] ?? "")")
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                }
            }
            CheckPathGroup(title: "New files", systemImage: "plus.circle",
                           paths: result.newPaths, canExport: false)
            DisclosureGroup("Records used (\(result.records.count))") {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(result.records, id: \.url) { record in
                        Text(record.url.lastPathComponent)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowPanel())
    }
}

// MARK: - Folder slot

/// One folder slot using the Copy screen's empty and chosen styles.
private struct CompareFolderSlotView: View {
    let side: String
    let role: String
    let detail: String
    let chooseTitle: String
    let slot: CompareFolderSlot
    let isEditable: Bool
    let isNextStep: Bool
    let pick: () -> Void
    let clear: () -> Void
    let drop: ((URL) -> Void)?

    @State private var isTargeted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(side)
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text(role)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Group {
                if let name = slot.name {
                    chosenBox(name: name)
                } else {
                    emptyBox
                }
            }
            .modifier(FolderDropTarget(drop: isEditable ? drop : nil, isTargeted: $isTargeted))
        }
        .padding(Spacing.container)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(WorkflowPanel(emphasized: isNextStep || isTargeted, dashed: slot.name == nil))
        .accessibilityElement(children: .contain)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isTargeted)
    }

    private var emptyBox: some View {
        SetupLocationPicker(
            symbol: "folder.badge.plus",
            title: chooseTitle,
            detail: drop == nil ? "\(detail), from Files" : "\(detail), or drag it here",
            isEnabled: isEditable,
            action: pick
        )
        .accessibilityLabel(chooseTitle)
    }

    private func chosenBox(name: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            MediaGlyph(symbol: "folder.fill")
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.headline)
                    .lineLimit(2)
                if let path = slot.path {
                    Text(path)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
                details
            }
            Spacer(minLength: 0)
            if isEditable {
                Button(action: clear) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .frame(minWidth: Self.clearTarget, minHeight: Self.clearTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear \(side.lowercased())")
                .help("Clear \(side.lowercased()) folder")
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
    }

    /// Audit M8 (Mac) and M7 (touch): a real hit area for the clear glyph.
    private static var clearTarget: CGFloat {
        #if os(macOS)
        return 24
        #else
        return 44
        #endif
    }

    @ViewBuilder
    private var details: some View {
        if slot.isLoading {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Reading folder…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .accessibilityElement(children: .combine)
        } else if slot.detailsUnavailable {
            Text("Folder details unavailable. Compare will still read it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else if let count = slot.fileCountText, let size = slot.sizeText {
            Text("\(count) · \(size)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Accepts one dropped folder when `drop` is set. The adapter decides whether
/// the item is a folder and explains a rejection; nothing is silently ignored.
private struct FolderDropTarget: ViewModifier {
    let drop: ((URL) -> Void)?
    @Binding var isTargeted: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if let drop {
            content.dropDestination(for: URL.self) { urls, _ in
                guard let url = urls.first else { return false }
                drop(url)
                return true
            } isTargeted: { targeted in
                isTargeted = targeted
            }
        } else {
            content
        }
    }
}

// MARK: - Progress

private struct CompareProgressSection: View {
    let progress: CompareProgressPresentation
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Checking…")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            ProgressView(value: progress.displayFraction) {
                Text(progress.countText)
                    .font(.subheadline)
            } currentValueLabel: {
                Text(progress.percentText)
                    .font(.caption)
            }
            .accessibilityLabel("Check progress")
            .accessibilityValue("\(progress.percentText), \(progress.countText)")
            if let file = progress.currentFile {
                Text(file)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button("Cancel check", role: .cancel, action: cancel)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .frame(minHeight: 44)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

// MARK: - Verdict

extension CompareTone {
    var color: Color {
        switch self {
        case .verified: .green
        case .notVerified: .orange
        case .differ, .failed: .red
        case .cancelled: .secondary
        }
    }
}

/// The outcome headline: a symbol, a title and a sentence, so the verdict
/// never depends on colour alone (audit M6).
struct CompareVerdictHeader: View {
    let verdict: CompareVerdictPresentation

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
                Image(systemName: verdict.symbol)
                    .foregroundStyle(verdict.tone.color)
                    .accessibilityHidden(true)
                Text(verdict.title)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.title2.weight(.semibold))
            if !verdict.detail.isEmpty {
                Text(verdict.detail)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}
