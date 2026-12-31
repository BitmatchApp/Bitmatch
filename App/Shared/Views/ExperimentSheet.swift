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
        case .partialRecovery:
            .init(category: .recovery, symbol: "arrow.counterclockwise", title: "Partial file recovery",
                  detail: "Save progress every 256 MiB on a local FAT or exFAT first backup. After an interruption, open History to recover into new folders. This uses extra space and still reads the entire original.")
        case .independent:
            .init(category: .speed, symbol: "rectangle.split.3x1", title: "Independent writers",
                  detail: "On one-time transfers, faster drives can keep writing while a slower drive catches up. They wait only when the shared buffer fills.")
        case .cascade:
            .init(category: .speed, symbol: "arrow.triangle.branch", title: "Cascading transfers",
                  detail: "For one-time transfers, put a fast local SSD first. As each file verifies there, the SSD feeds the other drives. If the SSD can’t supply a file, the card does. Leave verification while copying on and keep the card connected.")
        case .adaptiveWrites:
            .init(category: .speed, symbol: "speedometer", title: "Adaptive writes",
                  detail: "Copying to a mix of fast and slow drives? A small buffer lets the faster drive write a few blocks ahead. Every backup still has to finish and verify.")
        case .readAhead:
            .init(category: .speed, symbol: "forward", title: "Read-ahead",
                  detail: "While your drives write one block, BitMatch reads the next from the card. This can cut idle time on long clips.")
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

/// Visible alongside the choices, with no controls or saved settings.
private let emptyRecordingCheck = ExperimentDescription(
    category: .coverage, symbol: "exclamationmark.triangle", title: "Empty recording warning",
    detail: "BitMatch flags recognized audio and video files that contain zero bytes. Even a perfect copy of an empty clip has no footage to recover."
)

private let builtIn = ExperimentDescription(
    category: .compatibility, symbol: "doc.text.magnifyingglass", title: "Classic MHL in Check",
    detail: "Choose a folder in Check. BitMatch reads classic MHL 1.1 lists with MD5, SHA-1 or XXH64BE when no report or ASC history takes priority. A match covers only the listed files."
)

/// Settings applies switches immediately. The invitation below stages edits
/// until Save so dismissing it never opts someone in.
struct ExperimentSettingsPane: View {
    @ObservedObject var preferences: ExperimentPreferences = .shared
    @State private var reviewing = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Saved on this device. Running transfers keep their settings.")
                .foregroundStyle(.primary.opacity(0.76))
                .fixedSize(horizontal: false, vertical: true)
            if preferences.suspendedChoices != nil {
                Button("Review unsaved changes…") { reviewing = true }
            }
            ExperimentOptions(choices: Binding(
                get: { preferences.enabled },
                set: { preferences.save($0, startingFrom: preferences.enabled) }
            ))
        }
        .frame(maxWidth: 560, alignment: .leading)
        .padding(20)
        .frame(maxWidth: .infinity)
        .sheet(isPresented: $reviewing) { ExperimentSheet(preferences: preferences, restoring: true) }
    }
}

struct ExperimentSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @ObservedObject private var preferences: ExperimentPreferences
    @State private var initial: ExperimentPreferences.Choices
    @State private var draft: ExperimentPreferences.Choices
    @State private var closedExplicitly = false
    @State private var reviewingInterrupted: Bool
    init(preferences: ExperimentPreferences = .shared, restoring: Bool = false) {
        self.preferences = preferences
        _initial = State(initialValue: preferences.enabled)
        _reviewingInterrupted = State(initialValue: restoring)
        _draft = State(initialValue: restoring ? preferences.suspendedChoices ?? preferences.enabled : preferences.enabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("What’s new in BitMatch", systemImage: "sparkles")
                            .font(.title.bold()).accessibilityAddTraits(.isHeader)
                        Text("You can now let drives work at different speeds, copy from a verified SSD or recover part of an interrupted clip.")
                            .fixedSize(horizontal: false, vertical: true)
                        Text("Happy with your setup? Leave these off. Try them on footage you’ve already backed up. — Mike")
                        Text("Turn features on or off anytime in **Settings → General → Experiments** on this device.")
                            .font(.callout)
                    }
                    if draft == initial, let suspended = preferences.suspendedChoices {
                        Button("Review unsaved changes") {
                            draft = suspended
                            reviewingInterrupted = true
                        }
                    }
                    ExperimentOptions(choices: $draft)
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 540, alignment: .leading)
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
        if reviewingInterrupted { preferences.discardSuspendedChoices() }
        preferences.markSeen()
        dismiss()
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

private struct ExperimentOptions: View {
    @Binding var choices: ExperimentPreferences.Choices

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            group("Transfer speed", detail: "Choose one for Standard transfers to multiple drives. Leave all off for regular copying.") {
                row(.independent)
                Divider()
                row(.cascade)
                Divider()
                row(.adaptiveWrites)
                Divider()
                row(.readAhead)
            }
            group("Recovery", detail: "For one-time Standard transfers. Choosing recovery turns off the speed options. Saving progress can slow copying.") {
                row(.partialRecovery)
            }
            group("Workflow") {
                row(.returningCards)
                #if os(macOS)
                Divider()
                row(.productionFolders)
                Divider()
                row(.projectRetry)
                #endif
            }
            group("Already built in") {
                information(builtIn)
                Divider()
                information(emptyRecordingCheck)
            }
            Text("Keep the original until you’ve confirmed every backup. A checksum match alone can’t tell you whether the entire card was copied.")
                .foregroundStyle(.secondary).font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func group<Content: View>(_ title: String, detail: String? = nil,
                                      @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if let detail {
                Text(detail).font(.callout).foregroundStyle(.primary.opacity(0.76))
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0, content: content)
                .padding(.horizontal, 15)
                .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private func information(_ info: ExperimentDescription) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            heading(info)
            explanation(info)
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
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
                get: { choices.contains(feature) },
                set: { enabled in
                    choices = ExperimentPreferences.setting(feature, to: enabled, in: choices)
                }
            )) {
                heading(info)
            }
            // A phone already shows a switch. Naming the style here would lose
            // the blue that the Settings sheet sets.
            #if os(macOS)
            .toggleStyle(.switch)
            #endif
            .accessibilityLabel(Text("\(info.title), \(info.category.rawValue)"))
            .accessibilityIdentifier("experiments." + feature.id)
            .accessibilityHint(OffloadExperiment.transferChoices.contains(feature)
                               ? "Choosing this turns off other transfer speed and recovery options." : "")
            explanation(info)
        }
        .padding(.vertical, 12)
    }
}
#endif
