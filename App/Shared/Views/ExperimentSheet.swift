#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import SwiftUI

private extension OffloadExperiment {
    var title: String {
        switch self {
        case .returningCards: "Check returning cards automatically"
        case .classicMHL: "Classic MHL checks"
        #if os(macOS)
        case .productionFolders: "Production folders"
        case .projectRetry: "Project retries"
        #endif
        }
    }

    var detail: String {
        switch self {
        case .returningCards:
            "When you select a familiar card, compare it with connected backups. This can read the whole card and slow other work."
        case .classicMHL:
            "In Check, try older XXH64BE manifests if automatic detection fails. Only listed files are checked."
        #if os(macOS)
        case .productionFolders:
            "Add shoot day, department and roll options to Video / DIT projects. Preview the paths before you copy."
        case .projectRetry:
            "Reopen a failed project transfer with its original folders. Review the setup before you start."
        #endif
        }
    }

    var symbol: String {
        switch self {
        case .returningCards: "sdcard"
        case .classicMHL: "doc.text.magnifyingglass"
        #if os(macOS)
        case .productionFolders: "folder.badge.gearshape"
        case .projectRetry: "arrow.clockwise"
        #endif
        }
    }
}

struct ExperimentSettingsSection: View {
    @State private var showing = false
    var body: some View {
        Section {
            Button { showing = true } label: {
                Label("Experimental features…", systemImage: "flask")
            }
            .accessibilityIdentifier("experiments.settings")
            .sheet(isPresented: $showing, onDismiss: {
                ExperimentPreferences.shared.markSeen()
            }) { ExperimentSheet() }
        }
    }
}

struct ExperimentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject private var preferences: ExperimentPreferences
    @State private var initial: ExperimentPreferences.Choices
    @State private var draft: ExperimentPreferences.Choices
    @State private var closedExplicitly = false

    init(preferences: ExperimentPreferences = .shared) {
        self.preferences = preferences
        _initial = State(initialValue: preferences.enabled)
        _draft = State(initialValue: preferences.enabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !typeSize.isAccessibilitySize {
                        Label("BitMatch", systemImage: "flask.fill")
                            .font(.headline).foregroundStyle(.tint)
                    }
                    VStack(alignment: .leading, spacing: 7) {
                        Text("Experimental features")
                            .font(.title.bold()).accessibilityAddTraits(.isHeader)
                        Text(typeSize.isAccessibilitySize
                             ? "Optional. Try these on footage you’ve already backed up."
                             : "Happy with your setup? Leave it as is. If you’re curious, try these on footage you’ve already backed up. — Mike")
                            .foregroundStyle(.primary.opacity(0.78))
                    }
                    if draft == initial, let suspended = preferences.suspendedChoices {
                        Button("Review unsaved changes") {
                            draft = suspended
                            preferences.discardSuspendedChoices()
                        }
                    }
                    VStack(spacing: 0) {
                        ForEach(OffloadExperiment.allCases) { feature in
                            if feature != OffloadExperiment.allCases.first { Divider() }
                            row(feature)
                        }
                    }
                    .padding(.horizontal, 15)
                    .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
                    Text("Change these in Settings for future setups. A matching card or manifest alone doesn’t mean it’s safe to erase.")
                        .foregroundStyle(.primary.opacity(0.72)).font(.callout)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 520, alignment: .leading)
                .padding(22)
            }
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack {
                    Spacer(minLength: 0)
                    cancel.fixedSize()
                    save.fixedSize()
                }
                VStack { save; cancel }
            }
            .frame(maxWidth: 540)
            .controlSize(.large)
            .padding(16)
        }
        #if os(macOS)
        .frame(width: 540, height: 590)
        #else
        .presentationDragIndicator(.visible)
        #endif
        .onChange(of: preferences.enabled, initial: true) { _, current in
            draft = ExperimentPreferences.merging(draft, startingFrom: initial, onto: current)
            initial = current
        }
        .onDisappear {
            if !closedExplicitly { preferences.suspend(draft, startingFrom: initial) }
        }
        #if os(macOS)
        .onExitCommand { close() }
        #else
        .interactiveDismissDisabled(initial != draft)
        #endif
    }

    private func close() {
        closedExplicitly = true
        preferences.discardSuspendedChoices()
        preferences.markSeen()
        dismiss()
    }

    private func row(_ feature: OffloadExperiment) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            featureToggle(feature)
            #if os(iOS)
            explanation(feature)
            #endif
        }
        .padding(.vertical, 13)
    }

    private func explanation(_ feature: OffloadExperiment) -> some View {
        Text(feature.detail).font(.callout).foregroundStyle(.primary.opacity(0.76))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func featureToggle(_ feature: OffloadExperiment) -> some View {
        Toggle(isOn: Binding(
            get: { draft.contains(feature) },
            set: { enabled in
                if enabled { draft.insert(feature) } else { draft.remove(feature) }
            }
        )) {
            HStack(alignment: .top, spacing: 11) {
                if !typeSize.isAccessibilitySize {
                    Image(systemName: feature.symbol)
                        .font(.title3).foregroundStyle(.tint).frame(width: 24)
                        .accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text(feature.title).font(.headline)
                    #if os(macOS)
                    explanation(feature)
                    #endif
                }
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 2)
            }
        }
        .toggleStyle(.switch)
        .accessibilityLabel(Text(feature.title))
        .accessibilityHint(Text(feature.detail))
        .accessibilityIdentifier("experiments." + feature.id)
    }

    @ViewBuilder private var cancel: some View {
        if initial != draft {
            Button("Cancel", role: .cancel) { close() }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
        }
    }

    private var save: some View {
        Button(initial == draft ? "Done" : (typeSize.isAccessibilitySize ? "Save" : "Save Choices")) {
            preferences.save(draft, startingFrom: initial)
            close()
        }
        .buttonStyle(.borderedProminent)
        .keyboardShortcut(.defaultAction)
    }
}
#endif
