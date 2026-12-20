#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import SwiftUI

private enum ExperimentCategory: String, Sendable {
    case coverage = "Coverage"
    case compatibility = "Compatibility"
    case organization = "Organization"
    case recovery = "Recovery"
    case speed = "Speed"

    var tint: Color {
        switch self {
        case .coverage: .blue
        case .compatibility: .indigo
        case .organization: .teal
        case .recovery: .orange
        case .speed: .purple
        }
    }
}

private struct ExperimentDescription: Sendable {
    let category: ExperimentCategory
    let symbol: String
    let title: String
    let detail: String
}

private extension OffloadExperiment {
    var summary: ExperimentDescription {
        switch self {
        case .returningCards:
            .init(category: .coverage, symbol: "sdcard", title: "Recheck returning cards",
                  detail: "Select a previously verified card to see what’s new or missing. BitMatch automatically checks connected backups and may read the whole card.")
        case .classicMHL:
            .init(category: .compatibility, symbol: "doc.text.magnifyingglass", title: "Read classic MHL lists",
                  detail: "If Check can’t identify an older checksum list, you’ll get an option to try XXH64BE. Only listed files are checked.")
        #if os(macOS)
        case .productionFolders:
            .init(category: .organization, symbol: "folder", title: "Organize camera and sound rolls",
                  detail: "In Video / DIT projects, put the shoot day or department first. Preview the folder for each roll before copying.")
        case .projectRetry:
            .init(category: .recovery, symbol: "arrow.clockwise", title: "Review a project retry",
                  detail: "In Project media, reopen a failed transfer with its original backup folders. Nothing copies until you press Start.")
        #endif
        }
    }
}

/// Informational only. These are not settings and cannot enter the saved choices.
private let transferTrials: [ExperimentDescription] = [
    .init(category: .speed, symbol: "externaldrive", title: "Cascading transfers",
          detail: "The first drive sends each verified file to two more drives. You may get one verified backup sooner. Keep the card connected until all three finish."),
    .init(category: .speed, symbol: "speedometer", title: "Adaptive writes",
          detail: "A small buffer lets a fast drive write a few blocks ahead of a slower one. The transfer still waits for both backups."),
    .init(category: .speed, symbol: "forward", title: "Read-ahead",
          detail: "BitMatch reads the next block from the card while the drives write the current one. This can reduce idle time between blocks."),
    .init(category: .recovery, symbol: "arrow.counterclockwise", title: "Partial file recovery",
          detail: "BitMatch checks the part already copied against the card. If it matches, a new copy reuses those bytes. Verification still reads the whole original.")
]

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
    @State private var showingTrials = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(preferences: ExperimentPreferences = .shared) {
        self.preferences = preferences
        _initial = State(initialValue: preferences.enabled)
        _draft = State(initialValue: preferences.enabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { reader in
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
                                 : "Happy with your setup? Leave these off. If you’re curious, try one on footage you’ve already backed up. — Mike")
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
                        Text("You can change these in Settings on this device. A match alone doesn’t mean it’s safe to erase a card.")
                            .foregroundStyle(.primary.opacity(0.72)).font(.callout)
                        trialsDisclosure.id("transfer-trials")
                    }
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 540, alignment: .leading)
                    .padding(22)
                }
                .onChange(of: showingTrials) { _, expanded in
                    guard expanded else { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
                        reader.scrollTo("transfer-trials", anchor: .top)
                    }
                }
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
        .frame(width: 580, height: 640)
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

    private func badge(_ info: ExperimentDescription) -> some View {
        Label(info.category.rawValue, systemImage: info.symbol)
            .labelStyle(.titleAndIcon)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(info.category.tint.opacity(0.15), in: Capsule())
    }

    private func heading(_ info: ExperimentDescription) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 9) {
                Text(info.title).font(.headline)
                badge(info)
            }
            .fixedSize()
            VStack(alignment: .leading, spacing: 6) {
                badge(info)
                Text(info.title).font(.headline)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func explanation(_ info: ExperimentDescription) -> some View {
        Text(info.detail)
            .font(.callout)
            .foregroundStyle(.primary.opacity(0.8))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func row(_ feature: OffloadExperiment) -> some View {
        let info = feature.summary
        return VStack(alignment: .leading, spacing: 5) {
            Toggle(isOn: Binding(
                get: { draft.contains(feature) },
                set: { enabled in
                    if enabled { draft.insert(feature) } else { draft.remove(feature) }
                }
            )) {
                heading(info)
            }
            .toggleStyle(.switch)
            .accessibilityLabel(Text("\(info.title), \(info.category.rawValue)"))
            .accessibilityIdentifier("experiments." + feature.id)
            explanation(info)
        }
        .padding(.vertical, 12)
    }

    private var trialsDisclosure: some View {
        DisclosureGroup(isExpanded: $showingTrials) {
            VStack(alignment: .leading, spacing: 14) {
                Text("These run on test files only. You can’t enable them for your transfers.")
                    .font(.callout)
                ForEach(transferTrials, id: \.title) { info in
                    VStack(alignment: .leading, spacing: 5) {
                        heading(info)
                        explanation(info)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.vertical, 10)
        } label: {
            Text("Still in testing · Speed and recovery").font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("experiments.testing")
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
