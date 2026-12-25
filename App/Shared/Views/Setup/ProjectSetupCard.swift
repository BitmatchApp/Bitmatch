import SwiftUI
#if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
import BitMatchEngine
#endif

/// The project (photographer job) setup card, shared by Mac, iPad and
/// iPhone (UI plan step 4.8, wave 2): identity fields, the folder-layer
/// preset picker, "Save as preset", the package-route preview and the
/// action to prepare a card. Presets are creatable, chosen and applied the
/// same way on every platform.
///
/// SFTP off-site backup is the documented Mac-only exception
/// (`AGENTS.md`), so it stays a platform slot: the Mac passes
/// `RemoteBackupDestinationView`, iOS passes a read-only summary of any
/// destination already saved on the Mac.
struct ProjectSetupCard<RemoteBackup: View>: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ViewBuilder private var remoteBackup: () -> RemoteBackup
    /// False while another button in the window owns Return (the Mac's
    /// enabled action bar), so two buttons never share the default action.
    private let claimsDefaultAction: Bool

    @State private var clientName = ""
    @State private var jobName = ""
    @State private var eventDate = ProjectDay.chosen(Date())
    @State private var contributorName = ""
    @State private var cameraName = ""
    @State private var isExpanded = true
    @State private var customizeLayers = false
    @State private var presetName = ""
    @State private var didHydrate = false
    #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
    @State private var useProductionRoll = false
    @ObservedObject private var experiments = ExperimentPreferences.shared
    @State private var roll = ProductionRollDraft()
    private var editingRoll: Bool {
        useProductionRoll && viewModel.selectedWorkflow == .videoDIT && viewModel.pendingProjectRetry == nil
    }

    private var rollPreview: ProductionFolderPreview? {
        guard editingRoll else { return nil }
        let signature = setupSignature
        return try? roll.preview(job: signature.jobName, camera: signature.cameraName)
    }

    @ViewBuilder private var reviewedFolders: some View {
        let retry = viewModel.pendingProjectRetry
        let original = retry.flatMap { claim in coordinator.transferJournal.records.first { $0.id == claim.id } }
        let roots = original?.destinations.map(\.url) ?? coordinator.destinationURLs
        if retry != nil && original == nil {
            Label("The original transfer is missing. Review History before retrying.", systemImage: "exclamationmark.triangle")
        } else if editingRoll && rollPreview == nil {
            Label(roll.roll.isEmpty ? "Enter the roll exactly as labeled." :
                "Choose valid production, camera and roll names. Avoid separators and trailing spaces.",
                systemImage: "info.circle").font(.callout)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                Text(viewModel.pendingProjectRetry == nil ? "Planned folders" : "Original folders")
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: pathPreview).font(.callout.monospaced())
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                if retry != nil && coordinator.destinationURLs != roots {
                    Label("Select the original backup folders in the order below.", systemImage: "exclamationmark.triangle")
                }
                if !roots.isEmpty {
                    DisclosureGroup("Full paths on each backup") {
                        ForEach(roots.indices, id: \.self) { i in
                            let folder = roots[i].appendingPathComponent(pathPreview)
                            Text(verbatim: "\(i + 1) · \(folder.path)")
                                .font(.caption.monospaced()).textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var rollFields: some View {
        // Keep an in-progress layout editable, even if new layouts are turned off.
        if viewModel.selectedWorkflow == .videoDIT && (experiments.enabled.contains(.productionFolders) || editingRoll) {
            Toggle("Production folders (experimental)", isOn: $useProductionRoll)
            if editingRoll {
                Picker("Department", selection: $roll.sound) {
                    Text("Camera").tag(false)
                    Text("Sound").tag(true)
                }.pickerStyle(.segmented)
                Picker("Folder order", selection: $roll.layout) {
                    Text("Day first").tag(ProductionFolderPreview.Layout.dayFirst)
                    Text("Unit first").tag(ProductionFolderPreview.Layout.unitFirst)
                }
                Stepper("Shoot day \(roll.day)", value: $roll.day, in: 1...9999)
                setupField("Roll", text: $roll.roll, prompt: roll.sound ? "S003" : "A017")
            }
        }
        if !editingRoll { layerDisclosure }
    }
    #endif

    init(
        coordinator: SharedAppCoordinator,
        claimsDefaultAction: Bool = true,
        @ViewBuilder remoteBackup: @escaping () -> RemoteBackup
    ) {
        self.coordinator = coordinator
        self.claimsDefaultAction = claimsDefaultAction
        self.remoteBackup = remoteBackup
    }

    private var viewModel: PhotographerJobViewModel { coordinator.photographerJobViewModel }
    private var cardNumber: Int { viewModel.proposedCardNumber(cameraName: cameraName) }

    private var setupSignature: PhotographerSetupSignature {
        var signature = PhotographerSetupSignature(
            clientName: clientName.trimmingCharacters(in: .whitespacesAndNewlines),
            jobName: jobName.trimmingCharacters(in: .whitespacesAndNewlines),
            eventDate: eventDate,
            photographerName: contributorName.trimmingCharacters(in: .whitespacesAndNewlines),
            cameraName: cameraName.trimmingCharacters(in: .whitespacesAndNewlines),
            cardNumber: cardNumber,
            recipe: viewModel.draftRecipe
        )
        #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
        if editingRoll { signature.productionRoll = roll }
        #endif
        return signature
    }

    private var presentation: PhotographerJobSetupPresentation {
        PhotographerJobSetupPresentation.make(
            clientName: clientName,
            jobName: jobName,
            eventDate: eventDate,
            photographerName: contributorName,
            cameraName: cameraName,
            cardNumber: cardNumber,
            recipe: viewModel.draftRecipe,
            workflow: viewModel.selectedWorkflow,
            duplicateWarningText: viewModel.setupDuplicateWarning?.message,
            hasSource: coordinator.sourceURL != nil,
            isPreparing: viewModel.isPreparing
        )
    }

    private var presetPicker: FolderPresetPickerPresentation {
        FolderPresetPickerPresentation.make(
            defaultRecipe: viewModel.selectedWorkflow.defaultRecipe,
            presets: viewModel.presets,
            selectedRecipeID: viewModel.draftRecipe.id
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            #if os(iOS)
            Label("Run projects on your Mac", systemImage: "desktopcomputer")
                .font(.headline)
            Text("Projects require separate backup drives. Files can’t confirm that here. Open Remote to control your Mac, or choose One-time to copy and verify on this device.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            remoteBackup()
            if viewModel.hasPreparedIngestAwaitingStart {
                cancelSetup
            }
            #else
            if viewModel.hasPreparedIngestAwaitingStart,
               viewModel.pendingProjectRetry != nil || viewModel.projectStorageBlocker(coordinator.destinationIndependence) != nil {
                cancelSetup
            }
            disclosureHeader
            if !isExpanded { duplicateWarning }
            if isExpanded {
                workflowPicker
                setupFields
                    .disabled(viewModel.isPreparing || viewModel.pendingProjectRetry != nil)
                if viewModel.pendingProjectRetry == nil {
                    #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
                    rollFields.disabled(viewModel.isPreparing)
                    #else
                    layerDisclosure.disabled(viewModel.isPreparing)
                    #endif
                } else {
                    Text("Retry uses the original card and backup folders.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
                if editingRoll || viewModel.pendingProjectRetry != nil {
                    reviewedFolders
                } else {
                    packageRoute
                }
                #else
                packageRoute
                #endif
                remoteBackup()
                feedback
                setupAction
            }
            #endif
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color.primary.opacity(0.04))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(Color.primary.opacity(0.08))
                )
        )
        .onAppear(perform: hydrateOnce)
        .onChange(of: viewModel.pendingProjectRetry?.id) { _, id in
            guard id != nil else { return }
            didHydrate = false
            hydrateOnce()
        }
        .onChange(of: setupSignature) { _, signature in
            viewModel.updateSetupSignature(signature)
        }
        .onChange(of: viewModel.isPreparing) { wasPreparing, isPreparing in
            if wasPreparing, !isPreparing, viewModel.activeCardDraft != nil, viewModel.preparationError == nil {
                customizeLayers = false
                isExpanded = false
            }
        }
        .onChange(of: coordinator.cameraLabels.detectedCameraName) { _, label in
            // A retry keeps the original card's camera.
            guard viewModel.pendingProjectRetry == nil else { return }
            cameraName = viewModel.setupCameraName(current: cameraName, detected: label)
        }
        .animation(.easeInOut(duration: 0.2), value: isExpanded)
        .animation(.easeInOut(duration: 0.2), value: customizeLayers)
    }

    private var cancelSetup: some View {
        Button("Cancel card setup") {
            guard viewModel.hasPreparedIngestAwaitingStart, !coordinator.isOperationInProgress else { return }
            viewModel.cancelIngest()
        }
        .disabled(coordinator.isOperationInProgress || coordinator.isPreparingTransferStart)
        .accessibilityHint("Cancels the prepared card so you can change workflows. No files are removed.")
    }

    // MARK: Header

    private var disclosureHeader: some View {
        Button {
            isExpanded.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                Image(systemName: "camera.fill")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Project setup")
                        .font(.subheadline.weight(.semibold))
                    if !isExpanded {
                        Text(presentation.collapsedSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                // The workflow picker shows it when expanded.
                if !isExpanded {
                    Text(presetNameForHeader)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(RoundedRectangle(cornerRadius: 6).fill(Color.accentColor.opacity(0.12)))
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isExpanded ? "Collapse project setup" : "Expand project setup")
        .accessibilityValue(presentation.collapsedSummary)
    }

    // MARK: Fields

    private var workflowPicker: some View {
        Picker("Workflow", selection: Binding(
            get: { viewModel.selectedWorkflow },
            set: { viewModel.selectWorkflow($0) }
        )) {
            ForEach(ProjectWorkflow.allCases, id: \.self) { workflow in
                Text(workflow.title).tag(workflow)
            }
        }
        .pickerStyle(.segmented)
        .disabled(viewModel.isPreparing || viewModel.isWorkflowLocked)
        .accessibilityHint(viewModel.isWorkflowLocked
            ? "Project type is retained after the first media package is prepared"
            : "Sets safe folder defaults for new project media")
    }

    private var presetNameForHeader: String {
        #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
        if editingRoll { return roll.roll.isEmpty ? "Roll" : String(roll.roll.prefix(16)) }
        #endif
        if viewModel.pendingProjectRetry != nil { return "Retry" }
        return presentation.presetTitle
    }

    private var equipmentLabel: String {
        #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
        if editingRoll && roll.sound { return "Recorder" }
        #endif
        return "Camera"
    }

    private var setupFields: some View {
        let examples = viewModel.selectedWorkflow.fieldExamples
        let stack = AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        return ViewThatFits(in: .horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    setupField("Client", text: $clientName, prompt: examples.client)
                    setupField("Job name", text: $jobName, prompt: examples.job)
                    dateField
                }
                GridRow {
                    setupField(viewModel.selectedWorkflow.contributorLabel, text: $contributorName, prompt: examples.contributor)
                    setupField(equipmentLabel, text: $cameraName, prompt: equipmentLabel == "Recorder" ? "MixPre" : examples.camera)
                    cardNumberField
                }
            }
            stack {
                setupField("Client", text: $clientName, prompt: examples.client)
                setupField("Job name", text: $jobName, prompt: examples.job)
                dateField
                setupField(viewModel.selectedWorkflow.contributorLabel, text: $contributorName, prompt: examples.contributor)
                setupField(equipmentLabel, text: $cameraName, prompt: equipmentLabel == "Recorder" ? "MixPre" : examples.camera)
                cardNumberField
            }
        }
    }

    private var dateField: some View {
        VStack(alignment: .leading, spacing: 8) {
            fieldLabel("Date")
            DatePicker("Date", selection: Binding(get: { eventDate }, set: { eventDate = ProjectDay.chosen($0) }), displayedComponents: .date)
                .labelsHidden()
                .datePickerStyle(.compact)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel("Event date")
        }
    }

    private var cardNumberField: some View {
        VStack(alignment: .leading, spacing: 8) {
            fieldLabel(viewModel.selectedWorkflow.sourceUnitLabel)
            Text(String(format: "%03d", cardNumber))
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.06)))
                .accessibilityLabel("\(viewModel.selectedWorkflow.sourceUnitLabel) number \(cardNumber)")
        }
    }

    // MARK: Layers and presets

    private var layerDisclosure: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    layersToggleButton
                    Spacer()
                    presetMenu
                }
                VStack(alignment: .leading, spacing: 8) {
                    layersToggleButton
                    presetMenu
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            if customizeLayers {
                VStack(spacing: 8) {
                    ForEach(Array(viewModel.draftRecipe.layers.enumerated()), id: \.element.id) { index, layer in
                        layerRow(layer, index: index)
                    }
                    HStack(spacing: 8) {
                        TextField("Preset name", text: $presetName)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Preset name")
                        Button("Save as preset") {
                            viewModel.saveDraftAsPreset(name: presetName)
                            if viewModel.lastError == nil { presetName = "" }
                        }
                        .disabled(!SavePresetButtonPresentation.make(nameField: presetName).canSave)
                        .accessibilityHint("Saves the current folder layer order and enabled layers")
                    }
                }
                .padding(.leading, 16)
            }
        }
    }

    private var layersToggleButton: some View {
        Button {
            customizeLayers.toggle()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: customizeLayers ? "chevron.down" : "chevron.right")
                    .font(.caption2.weight(.bold))
                Text("Customize layers").font(.subheadline)
            }
            .foregroundStyle(.secondary)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(customizeLayers ? "Collapse folder layer customization" : "Expand folder layer customization")
    }

    private var presetMenu: some View {
        let picker = presetPicker
        return Picker("Preset", selection: Binding(
            get: { picker.selectedID },
            set: { viewModel.selectPreset(id: $0) }
        )) {
            ForEach(picker.options) { option in
                Text(option.name).tag(option.id)
            }
        }
        .labelsHidden()
        .frame(maxWidth: 220)
        .accessibilityLabel("Folder preset")
    }

    private func layerRow(_ layer: FolderLayer, index: Int) -> some View {
        HStack(spacing: 8) {
            Toggle(layerTitle(layer.kind), isOn: Binding(
                get: { viewModel.draftRecipe.layers.first { $0.id == layer.id }?.isEnabled ?? false },
                set: { viewModel.setDraftLayer(layer.id, isEnabled: $0) }
            ))
            Spacer()
            Button {
                viewModel.moveDraftLayer(layer.id, direction: .up)
            } label: {
                Image(systemName: "arrow.up").frame(minWidth: 32, minHeight: 32)
            }
            .buttonStyle(.plain)
            .disabled(index == 0)
            .accessibilityLabel("Move \(layerTitle(layer.kind)) layer up")
            .help("Move layer up")
            Button {
                viewModel.moveDraftLayer(layer.id, direction: .down)
            } label: {
                Image(systemName: "arrow.down").frame(minWidth: 32, minHeight: 32)
            }
            .buttonStyle(.plain)
            .disabled(index == viewModel.draftRecipe.layers.count - 1)
            .accessibilityLabel("Move \(layerTitle(layer.kind)) layer down")
            .help("Move layer down")
        }
        .font(.subheadline)
    }

    // MARK: Package route

    private var pathPreview: String {
        if viewModel.pendingProjectRetry != nil, let original = viewModel.activeCard {
            return original.renderedRelativePath
        }
        #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
        if editingRoll {
            return rollPreview?.components.joined(separator: "/") ?? "Check job, equipment and roll names"
        }
        #endif
        return presentation.pathPreview
    }

    private var canSetUp: Bool {
        #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
        if editingRoll && rollPreview == nil { return false }
        #endif
        return presentation.canSetUpCard
    }

    private var packageRoute: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Text("Package route")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(pathPreview)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.03)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Package route: \(pathPreview)")
    }

    // MARK: Feedback and action

    @ViewBuilder
    private var feedback: some View {
        duplicateWarning
        if let setupError = viewModel.preparationError ?? viewModel.lastError {
            Label(setupError, systemImage: "exclamationmark.circle.fill")
                .font(.caption)
                .foregroundStyle(CardSafetyTint.red.color)
        } else if let blockerSentence = presentation.blockerSentence {
            Text(blockerSentence)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
    }

    @ViewBuilder
    private var duplicateWarning: some View {
        if let warning = presentation.duplicateWarningText,
           let linkTitle = presentation.duplicateLinkTitle,
           let earlierID = viewModel.setupDuplicateWarning?.priorCardIngestID {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                Text(warning)
                Button(linkTitle) { viewModel.focusCardIngest(id: earlierID) }
                    .buttonStyle(.borderless)
                    .accessibilityHint("Moves focus to the earlier card ingest row")
            }
            .font(.caption)
            .foregroundStyle(.orange)
        }
    }

    @ViewBuilder
    private var setupAction: some View {
        HStack {
            if viewModel.isPreparing {
                ProgressView().controlSize(.small)
                Text("Preparing \(viewModel.selectedWorkflow.sourceUnitLabel.lowercased())…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Cancel") {
                    viewModel.cancelPreparingDraftCard()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityHint("Stops source analysis and keeps this card setup available")
            }
            Spacer()
            if let state = viewModel.activeCard?.localState,
               state == .locallySafe || state == .issues || state == .cancelled {
                Button("Set up next \(viewModel.selectedWorkflow.sourceUnitLabel.lowercased())") {
                    #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
                    roll.roll = ""
                    #endif
                    viewModel.resetForNextCard()
                    // The next card may already be selected, so its name may
                    // not change again after this.
                    cameraName = viewModel.setupCameraName(
                        current: cameraName, detected: coordinator.cameraLabels.detectedCameraName
                    )
                    isExpanded = true
                }
                .accessibilityHint("Clears the finished card and opens setup for the next card")
            } else {
                Button("Set up \(viewModel.selectedWorkflow.sourceUnitLabel.lowercased())", action: setUpCard)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSetUp || coordinator.isProjectRunInProgress)
                    .keyboardShortcut(claimsDefaultAction ? KeyboardShortcut.defaultAction : nil)
                    .accessibilityHint("Analyzes the selected source and prepares its job package")
            }
        }
        if coordinator.isProjectRunInProgress {
            Text("Available when this card finishes")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func setupField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            fieldLabel(label)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel(label)
        }
    }

    private func fieldLabel(_ label: String) -> some View {
        Text(label)
            .font(.caption2)
            .foregroundStyle(.tertiary)
    }

    private func layerTitle(_ kind: FolderLayerKind) -> String {
        switch kind {
        case .photographer: viewModel.selectedWorkflow.contributorLabel
        case .cardNumber: "\(viewModel.selectedWorkflow.sourceUnitLabel) number"
        case .dateAndJob: "Date and job"
        case .originals: "Originals"
        case .camera: "Camera"
        }
    }

    private func setUpCard() {
        guard !coordinator.isProjectRunInProgress,
              canSetUp,
              let sourceURL = coordinator.sourceURL else { return }
        viewModel.noteSetupCameraName(cameraName)
        viewModel.startPreparingDraftCard(sourceURL: sourceURL, setupSignature: setupSignature)
    }

    private func hydrateOnce() {
        guard !didHydrate else { return }
        didHydrate = true
        #if os(macOS) && (BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT))
        useProductionRoll = viewModel.preparedRoll != nil
        roll = viewModel.preparedRoll ?? ProductionRollDraft()
        #endif
        if let job = viewModel.activeJob {
            clientName = job.clientName
            jobName = job.jobName
            eventDate = job.eventDate
            viewModel.draftRecipe = job.recipe
        }
        if let card = viewModel.activeCard {
            contributorName = card.provenance.photographerName
            cameraName = viewModel.restoredSetupCameraName(for: card)
            isExpanded = viewModel.pendingProjectRetry != nil
        } else {
            cameraName = viewModel.setupCameraName(
                current: cameraName, detected: coordinator.cameraLabels.detectedCameraName
            )
        }
        viewModel.sourceDidChange(to: coordinator.sourceURL)
        viewModel.updateSetupSignature(setupSignature)
    }
}
