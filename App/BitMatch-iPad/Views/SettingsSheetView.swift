import SwiftUI
import BitMatchEngine

/// Settings on iPhone and iPad: a list that says what is chosen, and one page
/// for each part.
struct SettingsSheetView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject private var generalSettings: GeneralSettings
    private let notifier: TransferNotifier
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var path: [SettingsPane]

    init(coordinator: SharedAppCoordinator, path: [SettingsPane] = []) {
        self.coordinator = coordinator
        _generalSettings = ObservedObject(wrappedValue: coordinator.generalSettings)
        notifier = coordinator.transferNotifier
        _path = State(initialValue: path)
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    ForEach(SettingsPane.shown) { pane in
                        NavigationLink(value: pane) { row(pane) }
                    }
                }
                Section("Help") {
                    Link(destination: URL(string: "https://github.com/BitmatchApp/Bitmatch/blob/main/docs/GUIDE.md")!) {
                        Label("BitMatch guide", systemImage: "book")
                    }
                    Link(destination: URL(string: "https://github.com/BitmatchApp/Bitmatch/blob/main/PRIVACY.md")!) {
                        Label("Privacy policy", systemImage: "hand.raised")
                    }
                    NavigationLink { SoftwareLicensesView() } label: { Label("Software licenses", systemImage: "doc.text") }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { done }
            .navigationDestination(for: SettingsPane.self) { pane in
                Form { page(pane) }
                    .navigationTitle(pane.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { done }
            }
        }
        // Blue, because green means that a card is safe to erase.
        .toggleStyle(SwitchToggleStyle(tint: .accentColor))
        .task { await notifier.refreshAuthorizationStatus() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await notifier.refreshAuthorizationStatus() }
        }
    }

    private var done: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
    }

    private func row(_ pane: SettingsPane) -> some View {
        let summary = SettingsRowSummary.make(pane, mode: coordinator.verificationMode,
                                              makesReports: coordinator.reportSettings.makeReport)
        return LabeledContent {
            HStack(spacing: 6) {
                if summary.warns {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(ResultStatusTone.warning.color)
                }
                Text(summary.value ?? "")
            }
        } label: {
            Label(pane.title, systemImage: pane.icon)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.spoken)
    }

    @ViewBuilder private func page(_ pane: SettingsPane) -> some View {
        switch pane {
        case .general: general
        case .transfers: transfers
        case .cards: FolderNameSection(coordinator: coordinator)
        case .reports: ReportSections(coordinator: coordinator)
        case .connections: EmptyView()
        }
    }

    // MARK: - General

    @ViewBuilder private var general: some View {
        NotifySection(coordinator: coordinator)
        ScreenSection()
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        Section { ExperimentsLink() }
        #endif
        TransferSettingsSection(coordinator: coordinator)
        Section(SettingsText.crashes) {
            LocalCrashEvidenceSettingView(settings: generalSettings)
        }
    }

    // MARK: - Transfers

    @ViewBuilder private var transfers: some View {
        CheckingSection(coordinator: coordinator)
        HiddenFilesSection(coordinator: coordinator)
        SpeedSection(settings: generalSettings, mode: coordinator.speedMode)
    }
}

/// What a row of the list says about its page.
struct SettingsRowSummary: Equatable, Sendable {
    let value: String?
    let warns: Bool
    let spoken: String

    static func make(_ pane: SettingsPane, mode: VerificationMode, makesReports: Bool) -> Self {
        switch pane {
        case .transfers:
            let warns = mode == .quick
            return .init(value: mode.rawValue, warns: warns,
                         spoken: "\(pane.title), \(mode.rawValue)." + (warns ? " Never marks a card safe to erase." : ""))
        case .reports:
            let value = makesReports ? "On" : "Off"
            return .init(value: value, warns: false, spoken: "\(pane.title), \(value)")
        case .general, .cards, .connections:
            return .init(value: nil, warns: false, spoken: pane.title)
        }
    }
}

struct ScreenSection: View {
    @AppStorage("PreventAutoLockDuringTransfer") private var staysAwake = true
    @AppStorage("DimScreenWhileAwake") private var dims = false

    var body: some View {
        Section(SettingsText.screen) {
            SettingsToggle(title: SettingsText.keepAwake, consequence: staysAwake ? nil : SettingsText.screenMayLock,
                           isOn: $staysAwake)
            SettingsToggle(title: SettingsText.dimIt, isLocked: !staysAwake, isOn: $dims)
                .padding(.leading, 20)
        }
        .onChange(of: [staysAwake, dims]) { _, _ in IOSBackgroundTaskService.shared.screenChoicesChanged() }
    }
}

#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
private struct ExperimentsLink: View {
    @ObservedObject private var preferences = ExperimentPreferences.shared

    var body: some View {
        NavigationLink {
            ScrollView { ExperimentSettingsPane() }
                .background(Color(uiColor: .systemGroupedBackground))
                .navigationTitle("Experiments")
                .navigationBarTitleDisplayMode(.inline)
                .onAppear { preferences.markSeen() }
        } label: {
            LabeledContent("Experiments", value: SettingsText.experiments(count: preferences.enabled.count))
        }
    }
}
#endif
