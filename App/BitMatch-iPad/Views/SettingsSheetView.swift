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
        case .cards: cards
        case .reports: reports
        case .connections: EmptyView()
        }
    }

    // MARK: - General

    @ViewBuilder private var general: some View {
        NotifySection(coordinator: coordinator)
        ScreenWhileCopyingSection()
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
        Section("Verification") {
            Picker("Mode", selection: $coordinator.verificationMode.onlyChanges) {
                ForEach(VerificationMode.allCases) { mode in
                    Text(mode.rawValue).tag(mode)
                }
            }
            Text(coordinator.verificationMode.description)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        Section("Handoff record") {
            Toggle("ASC MHL handoff record", isOn: $coordinator.generateASCMHL)
                .disabled(!TransferOptionsPresentation.ascMHLEnabled(for: coordinator.verificationMode))
            Text(TransferOptionsPresentation.ascMHLFootnote(for: coordinator.verificationMode))
                .font(.footnote).foregroundStyle(.secondary)
        }
        HiddenFilesSection(coordinator: coordinator)
        TransferWorkersSection(settings: generalSettings)
    }

    // MARK: - Cards

    @ViewBuilder private var cards: some View {
        Section {
            Picker("Label position", selection: $coordinator.cameraLabelSettings.position.onlyChanges) {
                ForEach(CameraLabelSettings.LabelPosition.allCases, id: \.self) { position in
                    Text(position.rawValue).tag(position)
                }
            }
            Picker("Separator", selection: $coordinator.cameraLabelSettings.separator.onlyChanges) {
                ForEach(CameraLabelSettings.Separator.allCases, id: \.self) { separator in
                    Text(separator.displayName).tag(separator)
                }
            }
            Toggle("Auto-number if folder exists", isOn: $coordinator.cameraLabelSettings.autoNumber)
            Toggle("Group files by camera type in subfolders", isOn: $coordinator.cameraLabelSettings.groupByCamera)
        } header: {
            Text("Camera folder naming")
        } footer: {
            if let reason = coordinator.settingsLock(.folderName) { Text(reason) }
        }
        .disabled(coordinator.settingsLock(.folderName) != nil)
    }

    // MARK: - Reports

    @ViewBuilder private var reports: some View {
        Section("Reports") {
            SettingsToggle(title: TransferOptionsPresentation.reportToggleTitle(), helper: SettingsText.reportsHelp,
                           isOn: $coordinator.reportSettings.makeReport)
            SettingsToggle(title: SettingsText.clipPictures, helper: SettingsText.clipPicturesHelp,
                           isLocked: !coordinator.reportSettings.makeReport || coordinator.settingsLock(.clipPictures) != nil,
                           isOn: $coordinator.reportSettings.includeThumbnails)
            if let reason = coordinator.settingsLock(.clipPictures) {
                Text(reason).font(.footnote).foregroundStyle(.secondary)
            }
            Button(role: .destructive) {
                clearReportInfo()
            } label: {
                HStack {
                    Image(systemName: "trash")
                    Text("Clear Project Details")
                }
            }
            .disabled(coordinator.settingsLock(.clearJobDetails) != nil)
        }
    }

    private func clearReportInfo() {
        var prefs = coordinator.reportSettings
        prefs.clientName = ""
        prefs.projectName = ""
        prefs.production = ""
        prefs.company = ""
        prefs.notes = ""
        coordinator.reportSettings = prefs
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

struct ScreenWhileCopyingSection: View {
    @AppStorage("PreventAutoLockDuringTransfer") private var staysAwake = true
    @AppStorage("DimScreenWhileAwake") private var dims = false

    var body: some View {
        Section(SettingsText.screenWhileCopying) {
            Toggle(SettingsText.keepAwake, isOn: $staysAwake)
            Toggle(SettingsText.dimIt, isOn: $dims)
                .accessibilityLabel(SettingsText.dimItSpoken)
                .padding(.leading, 20)
                .disabled(!staysAwake)
        }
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
