// Views/PreferencesWindow.swift - Native Settings scene content
import SwiftUI
import BitMatchEngine

struct ParaShootSettingsButton: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Set Up ParaShoot…") {
            UserDefaults.standard.set(PreferencesWindow.PreferencesPane.paraShoot.rawValue,
                                      forKey: PreferencesWindow.selectedPaneKey)
            openSettings()
        }
    }
}

private struct ParaShootReceiverStatus: View {
    let isVisible: Bool
    @Environment(\.scenePhase) private var phase
    @State private var refreshID = UUID()
    @State private var status: Status = .checking

    enum Status: String, Sendable {
        case checking = "Checking ParaShoot…"
        case stopped = "ParaShoot is not running"
        case starting = "Waiting for ParaShoot to finish opening"
        case channel = "ParaShoot is running and its request channel is present"
        case unavailable = "Request channel unavailable. Reopen ParaShoot and check again."
        case untrusted = "Couldn’t verify ParaShoot. Open one official copy on this Mac."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(status.rawValue, systemImage: status == .channel ? "link" : "info.circle")
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("paraShootReceiverStatus")
            HStack {
                Button("Check Again") { refreshID = UUID() }
                    .disabled(status == .checking)
                    .help("Check the running app and request channel without sending a card.")
                Link("Get ParaShoot", destination: URL(string: "https://ottomatic.io/o/parashoot/")!)
            }
        }
        .onChange(of: phase) { _, newValue in
            if newValue == .active { refreshID = UUID() }
        }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification),
                   perform: receiverChanged)
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didTerminateApplicationNotification),
                   perform: receiverChanged)
        .task(id: isVisible ? refreshID : nil) {
            guard isVisible else { return }
            status = .checking
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: ParaShootPipe.bundleID)
            guard let app = running.first, !app.isTerminated else { status = .stopped; return }
            guard running.count == 1, app.processIdentifier > 0 else { status = .untrusted; return }
            let pid = app.processIdentifier
            guard app.isFinishedLaunching else { status = .starting; return }
            let result = await Task.detached(priority: .utility) { () -> Status in
                do { try ParaShootPipe.verifyReceiver(pid: pid) }
                catch { return .untrusted }
                do { try ParaShootPipe.inspectEndpoint(at: ParaShootPipe.endpoint()) }
                catch { return .unavailable }
                return .channel
            }.value
            guard !Task.isCancelled else { return }
            status = app.isTerminated ? .stopped : result
        }
    }

    private func receiverChanged(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        if app?.bundleIdentifier == ParaShootPipe.bundleID { refreshID = UUID() }
    }
}

private struct SettingsPaneHeightKey: PreferenceKey {
    static let defaultValue: [String: CGFloat] = [:]

    static func reduce(value: inout [String: CGFloat], nextValue: () -> [String: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

struct PreferencesWindow: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject private var generalSettings: GeneralSettings
    @ObservedObject private var notifier: TransferNotifier
    let cameraAutoSource: MacCameraAutoSourceController
    let remoteBackups: MacRemoteBackupController
    @ObservedObject var updater: UpdaterController
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    static let selectedPaneKey = "BitMatchSelectedSettingsPane"
    @AppStorage(PreferencesWindow.selectedPaneKey) private var selectedPane = PreferencesPane.general
    @State private var measuredPaneHeights: [String: CGFloat] = [:]

    init(
        coordinator: SharedAppCoordinator,
        cameraAutoSource: MacCameraAutoSourceController,
        remoteBackups: MacRemoteBackupController,
        updater: UpdaterController
    ) {
        self.coordinator = coordinator
        _generalSettings = ObservedObject(wrappedValue: coordinator.generalSettings)
        _notifier = ObservedObject(wrappedValue: coordinator.transferNotifier)
        self.cameraAutoSource = cameraAutoSource
        self.remoteBackups = remoteBackups
        self.updater = updater
    }

    enum PreferencesPane: String, CaseIterable {
        case general = "General"
        case verification = "Verification"
        case backups = "Backups"
        case reports = "Reports"
        case remote = "Remote"
        case paraShoot = "ParaShoot"
        case cameras = "Cameras"
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        case experiments = "Experiments"
        #endif

        var icon: String {
            switch self {
            case .general: return "gearshape"
            case .verification: return "checkmark.shield"
            case .backups: return "externaldrive.badge.plus"
            case .reports: return "doc.text"
            case .remote: return "ipad.and.iphone"
            case .paraShoot: return "sdcard"
            case .cameras: return "camera"
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            case .experiments: return "flask"
            #endif
            }
        }

        var title: String {
            self == .backups ? "Off-site" : rawValue
        }
    }

    var body: some View {
        TabView(selection: $selectedPane) {
            settingsPane(generalPreferences, pane: .general)
                .tabItem { Label(PreferencesPane.general.title, systemImage: PreferencesPane.general.icon) }
                .tag(PreferencesPane.general)
            settingsPane(verificationPreferences, pane: .verification)
                .tabItem { Label(PreferencesPane.verification.title, systemImage: PreferencesPane.verification.icon) }
                .tag(PreferencesPane.verification)
            settingsPane(backupsPreferences, pane: .backups)
                .tabItem { Label(PreferencesPane.backups.title, systemImage: PreferencesPane.backups.icon) }
                .tag(PreferencesPane.backups)
            settingsPane(reportPreferences, pane: .reports)
                .tabItem { Label(PreferencesPane.reports.title, systemImage: PreferencesPane.reports.icon) }
                .tag(PreferencesPane.reports)
            settingsPane(camerasPreferences, pane: .cameras)
                .tabItem { Label(PreferencesPane.cameras.title, systemImage: PreferencesPane.cameras.icon) }
                .tag(PreferencesPane.cameras)
            settingsPane(MacRemoteSettings(), pane: .remote)
                .tabItem { Label("Remote", systemImage: PreferencesPane.remote.icon) }
                .tag(PreferencesPane.remote)
            settingsPane(paraShootPreferences, pane: .paraShoot)
                .tabItem { Label(PreferencesPane.paraShoot.title, systemImage: PreferencesPane.paraShoot.icon) }
                .tag(PreferencesPane.paraShoot)
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            settingsPane(ExperimentSettingsPane(), pane: .experiments)
                .tabItem { Label(PreferencesPane.experiments.title, systemImage: PreferencesPane.experiments.icon) }
                .tag(PreferencesPane.experiments)
            #endif
        }
        .frame(width: 680, height: preferredHeight)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: selectedPane)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: preferredHeight)
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        .onChange(of: selectedPane, initial: true) { _, pane in
            if pane == .experiments { ExperimentPreferences.shared.markSeen() }
        }
        #endif
        .onPreferenceChange(SettingsPaneHeightKey.self) { measuredPaneHeights = $0 }
        .task { await notifier.refreshAuthorizationStatus() }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            Task { await notifier.refreshAuthorizationStatus() }
        }
    }

    private var preferredHeight: CGFloat {
        let contentHeight = measuredPaneHeights[selectedPane.rawValue] ?? 360
        // The tab strip sits outside the measured pane.
        return min(max(contentHeight + 58, 260), 720)
    }

    private func settingsPane<Content: View>(_ content: Content, pane: PreferencesPane) -> some View {
        // Measure the complete form for window sizing, but give capped panes
        // a real viewport. A fixed-height TabView otherwise centers and clips
        // an intrinsically taller form, leaving its first/last rows unreachable.
        ScrollView {
            content
                .frame(width: 680, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .background {
                    GeometryReader { proxy in
                        Color.clear.preference(
                            key: SettingsPaneHeightKey.self,
                            value: [pane.rawValue: proxy.size.height]
                        )
                    }
                }
        }
        .frame(width: 680, alignment: .topLeading)
    }

    // MARK: - General

    @ViewBuilder
    private var generalPreferences: some View {
        Form {
            Section(GeneralSettingsPresentation.notificationsSection) {
                Toggle(GeneralSettingsPresentation.notifyAttention, isOn: $generalSettings.notifyWhenCardNeedsAttention)
                Toggle(GeneralSettingsPresentation.notifyFinish, isOn: $generalSettings.notifyWhenTransferOrQueueFinishes)
                Toggle(GeneralSettingsPresentation.notifyEachQueuedCard, isOn: $generalSettings.notifyForEachCardInQueue)

                LabeledContent(GeneralSettingsPresentation.systemPermission) {
                    HStack(spacing: 10) {
                        Text(notifier.authorization.title).foregroundStyle(.secondary)
                        if notifier.isRequestingAuthorization {
                            ProgressView().controlSize(.small)
                                .accessibilityLabel("Requesting notification permission")
                        }
                        if notifier.authorization.showsEnableButton {
                            Button(NotificationPermissionPromptPresentation.enableTitle) {
                                Task { await coordinator.enableNotificationsFromPrompt() }
                            }
                            .disabled(notifier.isRequestingAuthorization)
                        }
                        if notifier.authorization.showsSettingsButton || notifier.authorizationRequestFailed {
                            Button(GeneralSettingsPresentation.openNotificationSettings) {
                                openURL(GeneralSettingsPresentation.macNotificationSettingsURL())
                            }
                        }
                    }
                }
                if notifier.authorizationRequestFailed {
                    Text(GeneralSettingsPresentation.notificationRequestFailed)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section(GeneralSettingsPresentation.queueSection) {
                Toggle(GeneralSettingsPresentation.queueCardsAutomatically, isOn: $generalSettings.queueNewCardsAutomatically)
                verifiedCardAction
                if generalSettings.verifiedCardAction == .paraShoot {
                    Label("An erase request goes to ParaShoot only after the whole card verifies. Check the card name before confirming in ParaShoot.",
                          systemImage: "sdcard")
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Button("Set up ParaShoot…", systemImage: "arrow.up.right.circle") { selectedPane = .paraShoot }
                    .buttonStyle(.link)
            }

            Section(GeneralSettingsPresentation.soundsSection) {
                Toggle(GeneralSettingsPresentation.playSounds, isOn: $generalSettings.playSounds)
            }

            Section("File handling") {
                AppleDoubleSelectionView(review: coordinator.appleDoubleSelection)
                    .disabled(coordinator.isOperationInProgress || coordinator.isReplayingQueuedTransfer
                              || coordinator.settingsLockReason != nil)
                if let reason = coordinator.settingsLockReason {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
                FinderViewFilesSettingView(settings: generalSettings)
                    .disabled(coordinator.isOperationInProgress || coordinator.isReplayingQueuedTransfer)
            }

            Section("Diagnostics") {
                LocalCrashEvidenceSettingView(settings: generalSettings)
            }

            TransferSettingsSection(coordinator: coordinator)

            Section("Updates") {
                Toggle(
                    "Check for updates automatically",
                    isOn: Binding(
                        get: { updater.automaticallyChecksForUpdates },
                        set: updater.setAutomaticallyChecksForUpdates
                    )
                )
                Button("Check Now") {
                    updater.checkForUpdates()
                }
                .disabled(!updater.canCheckForUpdates)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }

    private var verifiedCardAction: some View {
        Picker("After card verification", selection: $generalSettings.verifiedCardAction) {
            Text("Do nothing").tag(GeneralSettings.VerifiedCardAction.none)
            Text("Eject automatically").tag(GeneralSettings.VerifiedCardAction.eject)
            Text("Send to ParaShoot").tag(GeneralSettings.VerifiedCardAction.paraShoot)
        }
        .disabled(coordinator.isOperationInProgress || coordinator.queueIsRunning
                  || coordinator.isPreparingTransferStart || coordinator.isCommittingSelection)
    }

    private var paraShootPreferences: some View {
        Form {
            Section("ParaShoot on this Mac") {
                ParaShootReceiverStatus(isVisible: selectedPane == .paraShoot)
                verifiedCardAction
                    .pickerStyle(.radioGroup)
                if generalSettings.verifiedCardAction == .paraShoot {
                    Text("BitMatch leaves the card mounted and sends one request to ParaShoot after the whole card verifies. Check the card name before you confirm erasure on the Mac.")
                } else {
                    Text("Choose Send to ParaShoot to review verified cards in ParaShoot instead of ejecting them automatically.")
                }
            }
            Section("Before you copy") {
                Label("Open ParaShoot, set your backup destinations and turn off Prep Mode.", systemImage: "1.circle")
                Label("Select the entire camera card in BitMatch. Use Standard, Thorough or Paranoid.", systemImage: "2.circle")
                Label("Check the copy result. Quick copies, folders and cards still in use won’t trigger a request.", systemImage: "3.circle")
                Text("Remote shows the result of the request. Only the Mac can enable this option. If a request fails, review the card manually.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Verification

    @ViewBuilder
    private var verificationPreferences: some View {
        Form {
            Section {
                LabeledContent("Mode") {
                    Picker("Mode", selection: $coordinator.verificationMode) {
                        ForEach(VerificationMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .onChange(of: coordinator.verificationMode) { _, _ in coordinator.saveVerificationMode() }
                }
                Text(verificationExplanation)
                    .foregroundStyle(.secondary)
                if coordinator.verificationMode == .quick {
                    Label("Quick mode does not check file contents.", systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(ResultStatusTone.warning.color)
                }
            } header: {
                Text("Verification")
            }

            TransferWorkersSection(settings: generalSettings)

            Section("Handoff") {
                ASCMHLPreferenceToggle(shared: coordinator)
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
    }

    // MARK: - Off-site

    @ViewBuilder
    private var backupsPreferences: some View {
        RemoteBackupDestinationManager(
            viewModel: coordinator.photographerJobViewModel,
            remoteBackups: remoteBackups,
            showsDoneButton: false
        )
    }

    // MARK: - Reports

    @ViewBuilder
    private var reportPreferences: some View {
        Form {
            Section {
                Toggle(TransferOptionsPresentation.reportToggleTitle(), isOn: $coordinator.reportSettings.makeReport)
            } header: {
                Text("Reports")
            } footer: {
                Text("Transfer reports are saved in Reports on your first destination.")
            }

            if coordinator.reportSettings.makeReport {
                Section {
                    reportField("Operator", text: $coordinator.reportSettings.operatorName, prompt: "Operator name")
                    reportField("Client", text: $coordinator.reportSettings.clientName, prompt: "Client name")
                    reportField("Project", text: $coordinator.reportSettings.projectName, prompt: "Project name")
                    reportField("Production", text: $coordinator.reportSettings.production, prompt: "Production title")
                    reportField("Company", text: $coordinator.reportSettings.company, prompt: "Production company")
                    LabeledContent("Notes") {
                            ZStack(alignment: .topLeading) {
                                if coordinator.reportSettings.notes.isEmpty {
                                Text("Contacts or handoff details")
                                        .font(.body)
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 8)
                                        .allowsHitTesting(false)
                                }
                                TextEditor(text: $coordinator.reportSettings.notes)
                                    .font(.body)
                                    .scrollContentBackground(.hidden)
                                    .padding(4)
                            }
                            .frame(minHeight: 80)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                    }
                    Divider()
                    Button("Clear Project Details", role: .destructive) {
                        clearReportMetadata()
                    }
                    .disabled(coordinator.settingsLockReason != nil)
                } header: {
                    Text("Project details")
                } footer: {
                    Text(coordinator.projectDetailsNote)
                }

                Section {
                    Toggle("Include clip thumbnails in PDFs", isOn: $coordinator.reportSettings.includeThumbnails)
                } header: {
                    Text("Contents")
                } footer: {
                    Text(coordinator.settingsLockReason
                         ?? "Adds a small frame from supported verified backup clips. Previews are private report content, not verification evidence. Unavailable clips stay listed.")
                }
                .disabled(coordinator.settingsLockReason != nil)

            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: coordinator.reportSettings.makeReport)
    }

    // MARK: - Cameras

    @ViewBuilder
    private var camerasPreferences: some View {
        Form {
            Section {
                Picker("Label position", selection: $coordinator.cameraLabelSettings.position) {
                    ForEach(CameraLabelSettings.LabelPosition.allCases, id: \.self) { position in
                        Text(position.rawValue).tag(position)
                    }
                }
                Picker("Separator", selection: $coordinator.cameraLabelSettings.separator) {
                    ForEach(CameraLabelSettings.Separator.allCases, id: \.self) { separator in
                        Text(separator.displayName).tag(separator)
                    }
                }
                Toggle("Auto-number if folder exists", isOn: $coordinator.cameraLabelSettings.autoNumber)
                Toggle("Group files by camera type in subfolders", isOn: $coordinator.cameraLabelSettings.groupByCamera)
            } header: {
                Text("Folder naming")
            } footer: {
                Text(coordinator.settingsLockReason ?? "These settings apply to camera labels on every transfer.")
            }
            .disabled(coordinator.settingsLockReason != nil)

            Section {
                Toggle("Detect camera cards automatically", isOn: $coordinator.reportSettings.enableAutoCameraDetection)
                    .onChange(of: coordinator.reportSettings.enableAutoCameraDetection) { _, newValue in
                        cameraAutoSource.toggleCameraDetection(newValue)
                    }
            } header: {
                Text("Camera cards")
            } footer: {
                Text(coordinator.settingsLockReason
                     ?? "Recognizes RED, ARRI, Blackmagic, Sony, Canon, Panasonic, GoPro, DJI, and Fujifilm cards.")
            }
            .disabled(coordinator.settingsLockReason != nil)

            if coordinator.reportSettings.enableAutoCameraDetection {
                Section("When detected") {
                    Toggle("Use as source", isOn: $coordinator.reportSettings.autoPopulateSource)
                        .help("Sets a detected camera card as the source")

                    Toggle("Show a notification", isOn: $coordinator.reportSettings.showCameraDetectionNotifications)
                        .help("Shows a notification when a camera card is detected")
                }
                .disabled(coordinator.settingsLockReason != nil)

                Section("Status") {
                    LabeledContent("Detection") {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(Color.accentColor)
                                .frame(width: 8, height: 8)
                            Text("Active").foregroundStyle(.secondary)
                        }
                    }
                    LabeledContent {
                            Button {
                                cameraAutoSource.rescanForCameras()
                            } label: {
                            Label("Rescan Now", systemImage: "arrow.clockwise")
                            }
                            .help("Scans for connected camera cards")
                    } label: {
                        Text("Scan")
                    }
                }
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: coordinator.reportSettings.enableAutoCameraDetection)
    }

    private func reportField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(label) {
            TextField("", text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .accessibilityLabel(label)
                .frame(width: 320)
        }
    }

    private var verificationExplanation: String {
        coordinator.verificationMode.description
    }
}

private extension PreferencesWindow {
    func clearReportMetadata() {
        var prefs = coordinator.reportSettings
        prefs.clientName = ""
        prefs.projectName = ""
        prefs.production = ""
        prefs.company = ""
        prefs.operatorName = ""
        prefs.notes = ""
        coordinator.reportSettings = prefs
    }
}

#if DEBUG
struct PreferencesWindow_Previews: PreviewProvider {
    @MainActor
    static var previews: some View {
        let persistence = BitMatchPersistenceController(inMemory: true)
        let store = CoreDataPhotographerJobStore(persistence: persistence)
        let environment = MacAppEnvironment.makeForTesting(coordinator: SharedAppCoordinator(
            platformManager: MacOSPlatformManager.shared,
            photographerJobViewModel: PhotographerJobViewModel(store: store)
        ))
        return PreferencesWindow(
            coordinator: environment.coordinator,
            cameraAutoSource: environment.cameraAutoSource,
            remoteBackups: environment.remoteBackups,
            updater: UpdaterController(coordinator: environment.coordinator)
        ).environmentObject(environment.remoteStation)
    }
}
#endif

/// The same ASC MHL setting iOS Settings shows, bound to the shared coordinator.
private struct ASCMHLPreferenceToggle: View {
    @ObservedObject var shared: SharedAppCoordinator

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("ASC MHL handoff record", isOn: $shared.generateASCMHL)
                .toggleStyle(.switch)
                .disabled(!TransferOptionsPresentation.ascMHLEnabled(for: shared.verificationMode))
            Text(TransferOptionsPresentation.ascMHLFootnote(for: shared.verificationMode))
                .font(.subheadline)
                .foregroundColor(.secondary)
        }
    }
}
