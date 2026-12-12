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
                    RemoteTransferControls(remote: session.view, message: session.message, forget: session.forget)
                        .id(pair.client)
                } else {
                    Form {
                        Section("Pair with a Mac") {
                            Text("On the Mac, open BitMatch Settings → Remote and choose Pair a device.")
                            TextField("Device name", text: $name)
                            if DataScannerViewController.isSupported {
                                Button("Scan invitation", systemImage: "qrcode.viewfinder") {
                                    Task {
                                        if await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable {
                                            scanning = true
                                        } else { cameraMessage = "Camera unavailable. Enter the invitation below or allow camera access in Settings." }
                                    }
                                }
                            }
                            if let cameraMessage { Text(cameraMessage) }
                            SecureField("Invitation from the Mac", text: $code)
                                .textContentType(.oneTimeCode).textInputAutocapitalization(.characters).autocorrectionDisabled()
                            Button("Pair") { session.pair(code: code, name: name) }
                                .disabled(code.isEmpty)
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
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                if session.saved != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Connection test", systemImage: "waveform.path.ecg") { testingConnection = true }
                            .accessibilityIdentifier("remoteConnectionTest")
                    }
                }
            }
            .sheet(isPresented: $testingConnection) {
                RemoteConnectionTestView(remote: session.view) { session.connectionInterfaces }
            }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    InvitationScanner { value in
                        scanning = false
                        if let value { code = value; session.pair(code: value, name: name) }
                        else { cameraMessage = "Camera unavailable. Enter the invitation from the Mac." }
                    }
                    .navigationTitle("Scan invitation")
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

private struct RemoteTransferControls: View {
    @ObservedObject var remote: RemoteCoordinatorView
    let message: String
    let forget: () -> Void
    @State private var lastConnectedName: String?
    @State private var feedback = ""
    @State private var waiting = false
    @State private var showProject = false
    @State private var editingLabel = false
    @State private var label = ""
    @State private var showHistory = false
    @State private var reviewChangedStart = false
    @State private var confirmCancel = false
    @State private var cancelID: UUID?

    var body: some View {
        Form {
            if remote.connection == .live, let snapshot = remote.snapshot {
                Section {
                    connectionStatus("Connected to " + snapshot.hostName, symbol: "link")
                    Text(snapshot.readinessWording)
                    if let message = snapshot.controls?.message { Text(message) }
                    Button("Mac transfer history") { showHistory = true }
                    if let sample = remote.latestProgress, sample.operationID == snapshot.operationID {
                        ProgressView(value: sample.display?.fraction) {
                            Text(sample.display?.title ?? "Transfer in progress")
                        }
                        if let display = sample.display {
                            if let speed = display.speed { LabeledContent("Speed", value: speed) }
                            if let remaining = display.timeRemaining { LabeledContent("Time left", value: remaining) }
                            ForEach(display.destinations.indices, id: \.self) { index in Text(display.destinations[index]) }
                            if let issue = display.issue { Text(issue) }
                        }
                        Text("\(sample.progress.filesProcessed) of \(sample.progress.totalFiles) files")
                    }
                    if let claim = remote.currentSafetyClaim(at: Date()) {
                        Text(claim.wording).bold()
                        if claim.isSafeToErase, let card = snapshot.cards.first(where: { $0.media == claim.media })?.id {
                            Button("Eject card") { run { await remote.ejectQueueSource(claim.recordID, cardID: card) } }
                        }
                    }
                }
                // Keep a finished result and any handoff instructions in
                // sight on reconnect. Live work takes priority on a phone.
                if snapshot.operationID == nil, let outcome = snapshot.outcome {
                    finishedTransfer(outcome)
                }
                Section("Source on the Mac") {
                    if let selected = snapshot.controls?.selectedSourceName,
                       selected != snapshot.cards.first(where: { $0.id == snapshot.selectedCardID })?.name {
                        LabeledContent("Selected folder", value: selected)
                    } else if snapshot.cards.isEmpty { Text("No camera card detected. Choose a source on the Mac.") }
                    ForEach(snapshot.cards, id: \.id) { card in
                        Button { run { await remote.chooseSourcePrepared(cardID: card.id) } } label: {
                            choice(card.name, selected: card.id == snapshot.selectedCardID, bytes: card.capacityBytes)
                        }
                    }
                }.disabled(snapshot.operationID != nil && snapshot.controls?.project?.enabled == true)
                Section("Backups on the Mac") {
                    if snapshot.backups.isEmpty { Text("Choose a backup folder on the Mac to make it available here.") }
                    ForEach(snapshot.backups, id: \.id) { backup in
                        let selected = snapshot.selectedBackupIDs.contains(backup.id)
                        Button {
                            run {
                                if selected { return await remote.removeDestinationFolder(backupID: backup.id) }
                                return await remote.addDestination(backupID: backup.id)
                            }
                        } label: { choice(backup.name, selected: selected, bytes: backup.freeBytes, suffix: " free") }
                    }
                }.disabled(snapshot.operationID != nil && snapshot.controls?.project?.enabled == true)
                if let project = snapshot.controls?.project {
                    Section("Workflow") {
                        Toggle("Project transfer", isOn: Binding(get: { project.enabled }, set: { value in
                            run { await remote.project(.enable(value)) }
                        })).disabled(project.prepared || snapshot.operationID != nil || snapshot.controls?.runningQueue == true)
                        if project.enabled {
                            if let route = project.route { Text(route) }
                            if let note = project.setupMessage { Text(note) }
                            if !project.prepared {
                                Button("Set up project card") { showProject = true }.disabled(snapshot.operationID != nil)
                            }
                            ForEach(project.uploadStatus.indices, id: \.self) { index in
                                Text("Off-site backup · " + project.uploadStatus[index])
                            }
                        }
                    }
                }
                Section("Transfer") {
                    startConfirmation
                    if snapshot.operationID != nil {
                        if snapshot.controls?.paused == true {
                            Button("Resume") { run { await remote.resumeOperation() } }
                        } else { Button("Pause") { run { await remote.pauseOperation() } } }
                    } else {
                        Picker("Verification", selection: Binding(get: { snapshot.verificationMode }, set: { mode in
                            run { await remote.saveVerificationMode(mode) }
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
                        Button("Start copy on Mac") { run(starting: true) { await remote.startSetupTransfersPrepared() } }
                            .disabled(remote.startBlocked || snapshot.readinessStatus != "ready" || (snapshot.controls?.project?.enabled == true && snapshot.controls?.project?.prepared != true))
                        if waitingCards > 0 {
                            Button("Start queue") { run(starting: true) { await remote.startQueue() } }
                                .disabled(remote.startBlocked)
                        }
                    }
                    Button("Add to queue") { run { await remote.enqueueSelectionPrepared() } }
                        .disabled(snapshot.readinessStatus != "ready" || snapshot.controls?.project?.enabled == true)
                    if let id = snapshot.controls?.pausedCard {
                        Button("Mark card reviewed") { run { await remote.reviewPaused(id, skip: false) } }
                        Button("Skip card and continue") { run { await remote.reviewPaused(id, skip: true) } }
                    }
                    if let target = snapshot.cancellationTargetID {
                        Button("Cancel transfer", role: .destructive) { cancelID = target; confirmCancel = true }
                    }
                }
                Section {
                    DisclosureGroup("Mac transfer settings") {
                        let settings = snapshot.settings
                        Button("Camera label" + ((snapshot.controls?.cameraLabel).flatMap { $0.isEmpty ? nil : " · " + $0 } ?? "")) {
                            label = snapshot.controls?.cameraLabel ?? ""
                            editingLabel = true
                        }
                        toggle("Ignore AppleDouble metadata files", snapshot.controls?.appleDoubleEnabled ?? false) { enabled in
                            var patch = RemoteSettingsPatch()
                            patch.appleDoubleEnabled = enabled
                            return patch
                        }
                        if let summary = snapshot.controls?.appleDoubleSummary {
                            DisclosureGroup(summary) {
                                ForEach(snapshot.controls?.appleDoublePaths ?? [], id: \.self) { Text($0).font(.caption) }
                                if snapshot.controls?.appleDoublePaths?.count == 25 {
                                    Text("Open Mac Settings for the full inventory.").font(.caption)
                                }
                            }
                        }
                        toggle("Generate ASC MHL", settings.generateASCMHL) { RemoteSettingsPatch(generateASCMHL: $0) }
                            .disabled(!TransferOptionsPresentation.ascMHLEnabled(for: snapshot.verificationMode))
                        toggle("Queue new cards automatically", settings.queueNewCardsAutomatically) { RemoteSettingsPatch(queueNewCardsAutomatically: $0) }
                        if settings.paraShootEnabled == true {
                            LabeledContent("Verified cards", value: "ParaShoot on Mac")
                        } else {
                            toggle("Auto-eject verified cards", settings.autoEjectWhenSafe) { RemoteSettingsPatch(autoEjectWhenSafe: $0) }
                        }
                        toggle("Skip proven Finder view files", settings.skipFinderViewFiles ?? false) { RemoteSettingsPatch(skipFinderViewFiles: $0) }
                        toggle("Verify while copying", settings.verifyWhileCopying) { RemoteSettingsPatch(verifyWhileCopying: $0) }
                        workers("Copy workers", settings.copyWorkers) { RemoteSettingsPatch(copyWorkers: $0) }
                        workers("Verify workers", settings.verifyWorkers) { RemoteSettingsPatch(verifyWorkers: $0) }
                        if let prefs = remote.reportSettings {
                            toggle("Generate report", prefs.makeReport) { value in
                                var new = prefs
                                new.makeReport = value
                                return RemoteSettingsPatch(reportSettingsJSON: try? JSONEncoder().encode(new))
                            }
                            toggle("Include thumbnails", prefs.includeThumbnails) { value in
                                var new = prefs
                                new.includeThumbnails = value
                                return RemoteSettingsPatch(reportSettingsJSON: try? JSONEncoder().encode(new))
                            }
                        }
                    }.disabled(snapshot.operationID != nil || snapshot.controls?.runningQueue == true)
                }
                if !snapshot.queue.isEmpty {
                    Section("Transfer queue") {
                        ForEach(snapshot.queue, id: \.recordID) { row in
                            VStack(alignment: .leading) {
                                Text(row.title).bold()
                                Text(row.stateLabel)
                                if row.stateRaw == "queued" {
                                    Button("Move to front") { run { await remote.moveQueuedTransfer(id: row.recordID, to: 0) } }
                                    Button("Remove from queue") { run { await remote.removeQueuedTransfer(row.recordID) } }
                                } else if row.canRetry == true {
                                    Button("Retry") { run { await remote.retryTransferPrepared(row.recordID) } }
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
            if !feedback.isEmpty { Text(feedback) }
            Section { Button("Forget this Mac", role: .destructive, action: forget) }
        }
        .onChange(of: remote.connection == .live ? remote.snapshot?.hostName : nil, initial: true) { _, name in
            if let name { lastConnectedName = name }
        }
        .disabled(waiting)
        .alert("The Mac declined Start", isPresented: $reviewChangedStart) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("The setup changed. Review the waiting cards, backups and verification settings before starting again.")
        }
        .alert("Camera label", isPresented: $editingLabel) {
            TextField("Label", text: $label)
            Button("Save") {
                var patch = RemoteSettingsPatch()
                patch.cameraLabel = label
                run { await remote.changeSettings(patch) }
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showProject) {
            if let state = remote.snapshot?.controls?.project {
                RemoteProjectForm(state: state) { action in run { await remote.project(action) } }
            }
        }
        .sheet(isPresented: $showHistory) { RemoteHistoryView(remote: remote) }
        .confirmationDialog("Cancel this transfer on the Mac?", isPresented: $confirmCancel) {
            Button("Cancel transfer", role: .destructive) {
                if let id = cancelID { run { await remote.cancelOperation(ifCurrentTargetID: id) } }
            }
        }
    }

    @ViewBuilder
    private var startConfirmation: some View {
        switch remote.startConfirmation {
        case .sending:
            ProgressView("Waiting for the Mac to confirm Start…")
        case .unconfirmed:
            Text("Start may have reached the Mac. Check progress or transfer history before starting again.")
                .accessibilityIdentifier("remoteStartUnconfirmed")
            Button("Review Mac history") { showHistory = true }
            Button("I’ve checked the Mac") { remote.acknowledgeStart() }
                .accessibilityHint("Enables Start again without sending a command.")
        case .accepted:
            Text("The Mac accepted the earlier Start request. Check progress or history for the result.")
            Button("Dismiss") { remote.acknowledgeStart() }
        case .refused:
            Text("The Mac declined the earlier Start request. Review the setup before trying again.")
            Button("Dismiss") { remote.acknowledgeStart() }
        case nil:
            EmptyView()
        }
    }

    private func finishedTransfer(_ outcome: RemoteOutcome) -> some View {
        Section("Last finished transfer") {
            VStack(alignment: .leading, spacing: 5) {
                Text(outcome.title).font(.headline)
                Text(outcome.message)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("remoteLastTransferMessage")
            }
        }
    }

    private func connectionStatus(_ title: String, symbol: String) -> some View {
        Label(title, systemImage: symbol)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(title)
            .accessibilityIdentifier("remoteConnectionStatus")
    }

    private func toggle(_ title: String, _ value: Bool, patch: @escaping (Bool) -> RemoteSettingsPatch) -> some View {
        Toggle(title, isOn: Binding(get: { value }, set: { new in run { await remote.changeSettings(patch(new)) } }))
    }

    private func workers(_ title: String, _ value: Int, patch: @escaping (Int) -> RemoteSettingsPatch) -> some View {
        Picker(title, selection: Binding(get: { value }, set: { new in run { await remote.changeSettings(patch(new)) } })) {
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

    private func run(starting: Bool = false, _ intent: @escaping @MainActor () async -> RemoteCommandOutcome) {
        guard !waiting else { return }
        waiting = true
        feedback = ""
        Task {
            defer { waiting = false }
            let outcome = await intent()
            // A late Start reply can replace this notice while Remote stays open.
            if starting, remote.startConfirmation != nil { return }
            switch outcome {
            case .done: break
            case .pending: feedback = "The Mac is still handling this request."
            case .unknown(let reason): feedback = "Check the Mac before trying again. " + reason
            case .rejected(let cause):
                switch cause {
                case .hostRefused(let text), .unsupported(let text), .notSafeToErase(let text): feedback = text
                case .staleRevision, .mediaChanged:
                    // The general feedback row is below the queue, often off
                    // screen on a phone. A refused Start needs a visible answer.
                    if starting { reviewChangedStart = true }
                    else { feedback = "The selection changed on the Mac. Review it and try again." }
                case .unauthorized, .contentMismatch: feedback = "The Mac refused this command."
                }
            }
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
