import AVFoundation
import BitMatchEngine
import SwiftUI
import VisionKit

struct MobileRemoteView: View {
    @ObservedObject var session: MobileRemoteSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var code = ""
    @State private var name = UIDevice.current.userInterfaceIdiom == .pad ? "Cart iPad" : "Cart iPhone"
    @State private var scanning = false
    @State private var cameraMessage: String?
    @State private var testingConnection = false

    var body: some View {
        NavigationStack {
            Group {
                if let pair = session.saved {
                    RemoteTransferControls(remote: session.view, networkPath: session.networkPath,
                                           message: session.message, forget: session.forget)
                        .id(pair.client)
                } else {
                    Form {
                        Section("Pair with a Mac") {
                            HStack(alignment: .top, spacing: Spacing.row) {
                                MediaGlyph(symbol: "desktopcomputer", size: 40)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("On the Mac, open BitMatch Settings → Connections.")
                                        .font(.headline)
                                    Text("Turn on “Let paired devices control this Mac”, then choose “Pair a Device…”. In older versions of BitMatch, the tab is called Remote.")
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            .padding(.vertical, Spacing.xs)
                        }
                        Section {
                            LabeledContent("Device name") {
                                TextField("Device name", text: $name).multilineTextAlignment(.trailing)
                            }
                            if DataScannerViewController.isSupported {
                                Button("Scan code", systemImage: "qrcode.viewfinder") {
                                    Task {
                                        if await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable {
                                            scanning = true
                                        } else { cameraMessage = "Camera unavailable. Enter the code below or allow camera access in Settings." }
                                    }
                                }
                            }
                            if let cameraMessage { Text(cameraMessage) }
                            SecureField("Code from the Mac", text: $code)
                                .textContentType(.oneTimeCode).textInputAutocapitalization(.characters).autocorrectionDisabled()
                            Button {
                                session.pair(code: code, name: name)
                            } label: {
                                Text("Pair").font(.headline).frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.large)
                            .disabled(code.isEmpty)
                        } header: {
                            Text(DataScannerViewController.isSupported ? "Scan or enter the code" : "Enter the code")
                        } footer: {
                            Text("Approve this device on the Mac to finish pairing.")
                        }
                        .disabled(session.pairing)
                        if !session.message.isEmpty { Text(session.message) }
                        if session.pairing {
                            Button("Cancel pairing", action: session.cancelPairing)
                        }
                    }
                }
            }
            .navigationTitle("BitMatch Remote")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .accessibilityHint("Return to this device. Transfers on the Mac continue.")
                }
                if session.saved != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Connection test", systemImage: "waveform.path.ecg") { testingConnection = true }
                            .accessibilityIdentifier("remoteConnectionTest")
                    }
                }
            }
            .sheet(isPresented: $testingConnection) {
                RemoteConnectionTestView(remote: session.view, session: session)
            }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    InvitationScanner { value in
                        scanning = false
                        if let value { code = value; session.pair(code: value, name: name) }
                        else { cameraMessage = "Camera unavailable. Enter the code from the Mac." }
                    }
                    .navigationTitle("Scan code")
                    .toolbar { Button("Cancel") { scanning = false } }
                }
            }
        }
        .onAppear { if phase == .active { session.resume() } }
        .onDisappear { session.suspend() }
        .onChange(of: phase) { _, new in
            if new == .active { session.resume() }
            else if new == .background || !session.pairing { session.suspend() }
        }
    }
}

struct RemoteTransferControls: View {
    @ObservedObject var remote: RemoteCoordinatorView
    let networkPath: MobileRemotePath
    let message: String
    let forget: () -> Void
    @State private var lastConnectedName: String?
    @State private var feedback = ""
    @State private var waiting = false
    private struct ProjectSheet: Identifiable {
        let id = UUID()
        let snapshot: RemoteSnapshot
        let state: RemoteProjectState
    }
    @State private var projectSheet: ProjectSheet?
    @State private var browsing: RemoteFolderUse?
    @State private var labelSnapshot: RemoteSnapshot?
    @State private var editingLabel = false
    @State private var label = ""
    @State private var showHistory = false
    @State private var showCart = false
    @State private var showChangeNotice = false
    @State private var changedStart = false
    @State private var confirmCancel = false
    @State private var confirmForget = false
    @State private var cancellationSnapshot: RemoteSnapshot?

    var body: some View {
        Form {
            if remote.connection == .live, let snapshot = remote.snapshot {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        connectionStatus("Connected to " + snapshot.hostName, symbol: "desktopcomputer")
                            .font(.headline)
                        if networkPath.interfaces != "unknown" {
                            Text(networkPath.label)
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("remoteNetworkPath")
                        }
                    }
                    .padding(.vertical, Spacing.xs)
                    if snapshot.operationID == nil {
                        Text(snapshot.readinessWording)
                    }
                    if let message = snapshot.controls?.message { Text(message) }
                    if snapshot.operationID != nil {
                        TimelineView(.periodic(from: .now, by: 1)) { _ in
                            if let display = remote.cartDisplay(at: Date()) {
                                liveProgress(display, existingMessage: snapshot.controls?.message)
                            } else {
                                Label("Waiting for the Mac", systemImage: "clock")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if snapshot.controls?.paused == true {
                            Button("Resume", systemImage: "play.fill") { run { await remote.resumeOperation(from: snapshot) } }
                        } else {
                            Button("Pause", systemImage: "pause.fill") { run { await remote.pauseOperation(from: snapshot) } }
                        }
                    }
                    Button("Cart display", systemImage: "arrow.up.left.and.arrow.down.right") { showCart = true }
                        .font(.headline)
                        .accessibilityIdentifier("remoteCartDisplay")
                        .accessibilityHint("Show transfer progress full screen.")
                    Button("Mac transfer history", systemImage: "clock.arrow.circlepath") { showHistory = true }
                }
                // Keep a finished result and any handoff instructions in
                // sight on reconnect. Live work takes priority on a phone.
                if snapshot.operationID == nil, let outcome = snapshot.outcome {
                    finishedTransfer(outcome)
                }
                if remote.canBrowseFolders, let mode = remote.currentMode, mode != .copyAndVerify {
                    Section {
                        Text("The Mac is showing \(mode.shortTitle).")
                        Button("Switch to Copy & Verify") { run { await remote.switchToCopyAndVerify(from: snapshot) } }
                    }
                }
                Section(snapshot.operationID == nil ? "Source on the Mac" : "Next source on the Mac") {
                    if let selected = snapshot.controls?.selectedSourceName,
                       selected != snapshot.cards.first(where: { $0.id == snapshot.selectedCardID })?.name {
                        LabeledContent("Selected folder", value: selected)
                    } else if snapshot.cards.isEmpty {
                        Text(remote.canBrowseFolders ? "No camera card detected." : "No camera card detected. Choose a source on the Mac.")
                    }
                    ForEach(snapshot.cards, id: \.id) { card in
                        Button { run { await remote.chooseSourcePrepared(cardID: card.id, from: snapshot) } } label: {
                            choice(card.name, selected: card.id == snapshot.selectedCardID, bytes: card.capacityBytes)
                        }
                        .disabled(snapshot.operationID != nil && snapshot.controls?.project?.enabled == true)
                        // Another card may be copying above, so name this one.
                        if let verdict = remote.cardVerdict(for: card, at: Date()) {
                            Text(verdict.text).bold()
                            if let title = verdict.ejectTitle {
                                Button(title) { run { await remote.ejectQueueSource(verdict.recordID, cardID: card.id, from: snapshot) } }
                            }
                        }
                    }
                    if remote.canBrowseFolders {
                        Button("Choose source…", systemImage: "folder") { browsing = .source }
                            .disabled(remote.currentMode != .copyAndVerify || (snapshot.operationID != nil && snapshot.controls?.project?.enabled == true))
                            .accessibilityIdentifier("remoteChooseSource")
                    }
                }
                Section("Backups on the Mac") {
                    if snapshot.backups.isEmpty, !remote.canBrowseFolders {
                        Text("Choose a backup folder on the Mac to make it available here.")
                    }
                    ForEach(snapshot.backups, id: \.id) { backup in
                        let selected = snapshot.selectedBackupIDs.contains(backup.id)
                        Button {
                            run {
                                if selected { return await remote.removeDestinationFolder(backupID: backup.id, from: snapshot) }
                                return await remote.addDestination(backupID: backup.id, from: snapshot)
                            }
                        } label: { choice(backup.name, selected: selected, bytes: backup.freeBytes, suffix: " free") }
                    }
                    if remote.canBrowseFolders {
                        Button("Add backup…", systemImage: "folder.badge.plus") { browsing = .backup }
                            .disabled(remote.currentMode != .copyAndVerify)
                            .accessibilityIdentifier("remoteAddBackup")
                    }
                }.disabled(snapshot.operationID != nil && snapshot.controls?.project?.enabled == true)
                if let project = snapshot.controls?.project {
                    Section("Workflow") {
                        Toggle("Project transfer", isOn: Binding(get: { project.enabled }, set: { value in
                            run { await remote.project(.enable(value), from: snapshot) }
                        })).disabled(project.prepared || snapshot.operationID != nil || snapshot.controls?.runningQueue == true)
                        if project.enabled {
                            if let route = project.route { Text(route) }
                            if let note = project.setupMessage { Text(note) }
                            if !project.prepared {
                                Button("Set up project card") {
                                    projectSheet = ProjectSheet(snapshot: snapshot, state: project)
                                }.disabled(snapshot.operationID != nil)
                            }
                        }
                    }
                }
                Section(snapshot.operationID == nil ? "Transfer" : "Next transfer") {
                    startConfirmation
                    if snapshot.operationID != nil {
                        Text(snapshot.readinessWording)
                    } else {
                        Picker("Verification", selection: Binding(get: { snapshot.verificationMode }, set: { mode in
                            run { await remote.saveVerificationMode(mode, from: snapshot) }
                        })) {
                            ForEach(VerificationMode.allCases) { Text($0.rawValue).tag($0) }
                        }
                        if snapshot.verificationMode == .quick {
                            Label("Quick checks file sizes only. Keep the source.", systemImage: "exclamationmark.triangle")
                                .font(.footnote)
                        }
                        let waitingCards = snapshot.queue.filter { $0.stateRaw == "queued" }.count
                        if waitingCards > 0, snapshot.controls?.project?.enabled != true {
                            Text(waitingCards == 1 ? "Starting this copy also starts the waiting card." :
                                    "Starting this copy also starts the \(waitingCards) waiting cards.")
                                .font(.footnote)
                        }
                        Button("Start copy on Mac") { run(starting: true) { await remote.startSetupTransfersPrepared(from: snapshot) } }
                            .disabled(remote.startBlocked || snapshot.readinessStatus != "ready" || (snapshot.controls?.project?.enabled == true && snapshot.controls?.project?.prepared != true))
                        if waitingCards > 0 {
                            Button("Start queue") { run(starting: true) { await remote.startQueue(from: snapshot) } }
                                .disabled(remote.startBlocked)
                        }
                    }
                    Button("Add to queue") { run { await remote.enqueueSelectionPrepared(from: snapshot) } }
                        .disabled(snapshot.readinessStatus != "ready" || snapshot.controls?.project?.enabled == true)
                    if let id = snapshot.controls?.pausedCard {
                        Button("Mark card reviewed") {
                            run(done: RemoteReplyFeedback.reviewed(snapshot)) { await remote.reviewPaused(id, skip: false, from: snapshot) }
                        }
                        Button("Skip card and continue") { run { await remote.reviewPaused(id, skip: true, from: snapshot) } }
                    }
                }
                if snapshot.cancellationTargetID != nil {
                    Section {
                        Button("Cancel transfer", role: .destructive) {
                            cancellationSnapshot = snapshot
                            confirmCancel = true
                        }
                    }
                }
                let macSettings = RemoteSettingsPresentation(snapshot, makesReport: remote.reportSettings?.makeReport ?? true)
                Section {
                    DisclosureGroup("Mac transfer settings") {
                        let settings = snapshot.settings
                        Button("Camera label" + ((snapshot.controls?.cameraLabel).flatMap { $0.isEmpty ? nil : " · " + $0 } ?? "")) {
                            label = snapshot.controls?.cameraLabel ?? ""
                            labelSnapshot = snapshot
                            editingLabel = true
                        }
                        SettingsToggle(title: SettingsText.companionFiles, consequence: macSettings.companionFiles,
                                       warns: macSettings.companionFilesWarn,
                                       isOn: setting(snapshot.controls?.appleDoubleEnabled ?? false, from: snapshot) { enabled in
                            var patch = RemoteSettingsPatch()
                            patch.appleDoubleEnabled = enabled
                            return patch
                        })
                        if let summary = snapshot.controls?.appleDoubleSummary {
                            DisclosureGroup(summary) {
                                ForEach(snapshot.controls?.appleDoublePaths ?? [], id: \.self) { Text($0).font(.caption) }
                                if snapshot.controls?.appleDoublePaths?.count == 25 {
                                    Text(SettingsText.Remote.companionFilesFullList).font(.caption)
                                }
                            }
                        }
                        SettingsToggle(title: SettingsText.Remote.ascMHL, consequence: macSettings.ascMHLLock,
                                       isLocked: macSettings.ascMHLLock != nil,
                                       isOn: setting(settings.generateASCMHL, from: snapshot) { RemoteSettingsPatch(generateASCMHL: $0) })
                        toggle(SettingsText.Remote.queueNewCards, settings.queueNewCardsAutomatically, from: snapshot) { RemoteSettingsPatch(queueNewCardsAutomatically: $0) }
                        if settings.paraShootEnabled == true {
                            LabeledContent(SettingsText.Remote.whenSafe, value: SettingsText.Remote.whenSafeParaShoot)
                        } else {
                            toggle(SettingsText.Remote.ejectWhenSafe, settings.autoEjectWhenSafe, from: snapshot) { RemoteSettingsPatch(autoEjectWhenSafe: $0) }
                        }
                        toggle(SettingsText.finderFiles, settings.skipFinderViewFiles ?? false, from: snapshot) { RemoteSettingsPatch(skipFinderViewFiles: $0) }
                        if macSettings.showsCheckWhileCopying {
                            toggle(SettingsText.Remote.checkWhileCopying, settings.verifyWhileCopying, from: snapshot) { RemoteSettingsPatch(verifyWhileCopying: $0) }
                        }
                        workers(SettingsText.Remote.copyWorkers, settings.copyWorkers, from: snapshot) { RemoteSettingsPatch(copyWorkers: $0) }
                        if macSettings.showsFilesChecked {
                            workers(SettingsText.Remote.checkWorkers, settings.verifyWorkers, from: snapshot) { RemoteSettingsPatch(verifyWorkers: $0) }
                        }
                        if let prefs = remote.reportSettings {
                            toggle(TransferOptionsPresentation.reportToggleTitle(), prefs.makeReport, from: snapshot) { value in
                                var new = prefs
                                new.makeReport = value
                                return RemoteSettingsPatch(reportSettingsJSON: try? JSONEncoder().encode(new))
                            }
                            SettingsToggle(title: SettingsText.clipPictures, consequence: macSettings.clipPicturesLock,
                                           isLocked: macSettings.clipPicturesAreLocked,
                                           isOn: setting(prefs.includeThumbnails, from: snapshot) { value in
                                var new = prefs
                                new.includeThumbnails = value
                                return RemoteSettingsPatch(reportSettingsJSON: try? JSONEncoder().encode(new))
                            })
                        }
                    }.disabled(macSettings.lock != nil)
                } footer: {
                    if let lock = macSettings.lock { Text(lock) }
                }
                if !snapshot.queue.isEmpty {
                    Section("Transfer queue") {
                        ForEach(snapshot.queue, id: \.recordID) { row in
                            VStack(alignment: .leading) {
                                Text(row.title).bold()
                                Text(row.stateLabel)
                                if row.stateRaw == "queued" {
                                    Button("Move to front") { run { await remote.moveQueuedTransfer(id: row.recordID, to: 0, from: snapshot) } }
                                    Button("Remove from queue") { run { await remote.removeQueuedTransfer(row.recordID, from: snapshot) } }
                                } else if row.canRetry == true {
                                    Button("Retry") { run { await remote.retryTransferPrepared(row.recordID, from: snapshot) } }
                                }
                            }.buttonStyle(.borderless)
                        }
                    }
                }
                if snapshot.operationID != nil, let outcome = snapshot.outcome {
                    finishedTransfer(outcome)
                }
            } else {
                Section("Connection") {
                    connectionStatus(lastConnectedName.map { "Reconnecting to " + $0 + "…" } ?? "Connecting to paired Mac…",
                                     symbol: "arrow.triangle.2.circlepath")
                    if remote.connection == .disconnected, !message.isEmpty {
                        Text(message).font(.footnote)
                    }
                }
            }
            Section {
                Button("Forget this Mac", role: .destructive) { confirmForget = true }
                    .confirmationDialog("Forget this Mac?", isPresented: $confirmForget, titleVisibility: .visible) {
                        Button("Forget", role: .destructive, action: forget)
                    } message: {
                        Text("You’ll need a new code from the Mac to pair again. Transfers on the Mac continue.")
                    }
            }
        }
        .onChange(of: remote.connection == .live ? remote.snapshot?.hostName : nil, initial: true) { _, name in
            if let name { lastConnectedName = name }
        }
        .modifier(RemoteReplyAnnouncements(remote: remote))
        // “Tap Start queue” is out of date once the queue moves on.
        .onChange(of: remote.snapshot?.controls?.pausedCard) { _, _ in
            if feedback.hasPrefix("Reviewed.") { feedback = "" }
        }
        .disabled(waiting)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !feedback.isEmpty {
                HStack(alignment: .firstTextBaseline) {
                    Text(feedback).font(.callout).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Dismiss") { feedback = "" }
                        .frame(minHeight: 44)
                }
                .padding(.horizontal)
                .padding(.vertical, 6)
                .background(.regularMaterial)
            }
        }
        .alert(changedStart ? "Review before starting" : "The Mac’s setup changed", isPresented: $showChangeNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            if changedStart {
                Text("The setup changed. Review the waiting cards, backups and verification settings before starting again.")
            } else {
                Text("The action didn’t run. Check the current transfer and settings before trying again.")
            }
        }
        .alert("Camera label", isPresented: $editingLabel) {
            TextField("Label", text: $label)
            Button("Save") {
                guard let snapshot = labelSnapshot else { return }
                var patch = RemoteSettingsPatch()
                patch.cameraLabel = label
                run { await remote.changeSettings(patch, from: snapshot) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(item: $browsing) { use in RemoteFolderBrowserView(remote: remote, use: use) }
        .sheet(item: $projectSheet) { draft in
            RemoteProjectForm(remote: remote, snapshot: draft.snapshot, state: draft.state)
        }
        // Keep the display mounted while the connected section disappears.
        // A reconnect should restore the cart without another tap.
        .navigationDestination(isPresented: $showCart) {
            RemoteCartScreen(remote: remote)
        }
        .sheet(isPresented: $showHistory) { RemoteHistoryView(remote: remote) }
        .confirmationDialog("Cancel this transfer on the Mac?", isPresented: $confirmCancel) {
            Button("Cancel transfer", role: .destructive) {
                if let snapshot = cancellationSnapshot, let id = snapshot.cancellationTargetID {
                    run { await remote.cancelOperation(ifCurrentTargetID: id, from: snapshot) }
                }
            }
        }
    }

    @ViewBuilder
    private var startConfirmation: some View {
        switch remote.startConfirmation {
        case .sending:
            ProgressView("Waiting for the Mac to confirm Start…")
        case .unconfirmed:
            Text(RemoteReplyFeedback.startNotice(remote.startConfirmation) ?? "")
                .accessibilityIdentifier("remoteStartUnconfirmed")
            Button("Review Mac history") { showHistory = true }
            Button("I’ve checked the Mac") { remote.acknowledgeStart() }
                .accessibilityHint("Enables Start again without sending a command.")
        case .accepted:
            Text(RemoteReplyFeedback.startNotice(remote.startConfirmation) ?? "")
            Button("Dismiss") { remote.acknowledgeStart() }
        case .refused:
            Text(RemoteReplyFeedback.startNotice(remote.startConfirmation) ?? "")
            Button("Dismiss") { remote.acknowledgeStart() }
        case nil:
            EmptyView()
        }
    }

    private func finishedTransfer(_ outcome: RemoteOutcome) -> some View {
        Section("Last finished transfer") {
            VStack(alignment: .leading, spacing: 5) {
                Text(outcome.title).font(.headline)
                if remote.isSafeToErase(outcome, at: Date()) {
                    Label { Text("Safe to erase") } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
                        .font(.headline)
                        .accessibilityIdentifier("remoteLastTransferSafe")
                }
                Text(outcome.message)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("remoteLastTransferMessage")
            }
        }
    }

    // The form and full-screen cart share freshness, pause and timing rules.
    private func liveProgress(_ display: RemoteCartDisplay, existingMessage: String?) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(display.source)
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            let phase = Text(display.title).font(.headline)
            if let fraction = display.fraction {
                let percent = Text("\(Int((fraction * 100).rounded(.down)))%")
                    .font(.title3.weight(.semibold)).monospacedDigit()
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline) {
                        phase.fixedSize()
                        Spacer(minLength: 8)
                        percent.fixedSize()
                    }
                    VStack(alignment: .leading) { phase; percent }
                }
                ProgressView(value: fraction)
                    .tint(display.paused ? .orange : .accentColor)
                    .accessibilityHidden(true)
            } else if display.paused {
                Label(display.title, systemImage: "pause.circle.fill").font(.headline)
            } else {
                ProgressView { phase }
            }
            if let detail = display.detail { Text(detail).monospacedDigit() }
            if let remaining = display.timeRemaining { Text(remaining).fontWeight(.medium) }
            ForEach(display.backups.indices, id: \.self) { index in
                Label(display.backups[index], systemImage: "externaldrive")
                    .font(.subheadline).monospacedDigit()
            }
            if let issue = display.issue, issue != existingMessage {
                Label(issue, systemImage: "exclamationmark.triangle").font(.headline)
            }
        }
    }

    private func connectionStatus(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityIdentifier("remoteConnectionStatus")
    }

    private func toggle(_ title: String, _ value: Bool, from snapshot: RemoteSnapshot, patch: @escaping (Bool) -> RemoteSettingsPatch) -> some View {
        Toggle(title, isOn: setting(value, from: snapshot, patch: patch))
    }

    private func setting(_ value: Bool, from snapshot: RemoteSnapshot, patch: @escaping (Bool) -> RemoteSettingsPatch) -> Binding<Bool> {
        Binding(get: { value }, set: { new in run { await remote.changeSettings(patch(new), from: snapshot) } })
    }

    private func workers(_ title: String, _ value: Int, from snapshot: RemoteSnapshot, patch: @escaping (Int) -> RemoteSettingsPatch) -> some View {
        Picker(title, selection: Binding(get: { value }, set: { new in run { await remote.changeSettings(patch(new), from: snapshot) } })) {
            ForEach(GeneralSettings.choices(including: value), id: \.self) { count in
                Text(GeneralSettingsPresentation.workerChoice(count)).tag(count)
            }
        }
    }

    private func choice(_ title: String, selected: Bool, bytes: Int64?, suffix: String = "") -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(title)
                if let bytes {
                    Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + suffix)
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if selected { Image(systemName: "checkmark") }
        }.accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func run(starting: Bool = false, done: String? = nil, _ intent: @escaping @MainActor () async -> RemoteCommandOutcome) {
        guard !waiting else { return }
        waiting = true
        feedback = ""
        Task {
            defer { waiting = false }
            let outcome = await intent()
            // A late Start reply can replace this notice while Remote stays open.
            if starting, remote.startConfirmation != nil { return }
            switch outcome {
            case .done: feedback = done ?? ""
            case .rejected(.staleRevision), .rejected(.mediaChanged):
                changedStart = starting
                showChangeNotice = true
            default: feedback = RemoteReplyFeedback.text(for: outcome) ?? ""
            }
            if !feedback.isEmpty { AccessibilityNotification.Announcement(feedback).post() }
        }
    }
}

private struct InvitationScanner: UIViewControllerRepresentable {
    let finish: (String?) -> Void
    func makeCoordinator() -> Delegate { Delegate(finish: finish) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() }
        catch { Task { @MainActor in finish(nil) } }
        return scanner
    }
    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Delegate) { controller.stopScanning() }

    @MainActor final class Delegate: DataScannerViewControllerDelegate {
        var finish: ((String?) -> Void)?
        init(finish: @escaping (String?) -> Void) { self.finish = finish }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                if let code = barcode.payloadStringValue, RemoteNetworkKey(code: code) != nil {
                    let action = finish
                    finish = nil
                    action?(code)
                    return
                }
            }
        }
    }
}
