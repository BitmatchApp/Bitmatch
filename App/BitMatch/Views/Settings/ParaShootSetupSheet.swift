import SwiftUI

struct ParaShootSettingsButton: View {
    let router: SettingsRouter
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button("Set Up ParaShoot…") {
            router.request = .paraShootSetup
            openSettings()
        }
    }
}

/// How to get ParaShoot ready. The choice itself stands on the Transfers page.
struct ParaShootSetupSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Set Up ParaShoot").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            ParaShootReceiverStatus(isVisible: true)
            VStack(alignment: .leading, spacing: 8) {
                Label("Open ParaShoot, set your backup destinations and turn off Prep Mode.", systemImage: "1.circle")
                Label(SettingsText.paraShootChoiceStep, systemImage: "2.circle")
                Label("Select the entire camera card in BitMatch. Use Standard, Thorough or Paranoid.", systemImage: "3.circle")
                Label("Check the copy result. Quick copies, folders and cards still in use won’t trigger a request.",
                      systemImage: "4.circle")
            }
            Text("A paired iPad or iPhone can’t turn this on. If a request fails, review the card manually.")
                .font(.footnote).foregroundStyle(.secondary)
            HStack {
                Link("Get ParaShoot", destination: URL(string: "https://ottomatic.io/o/parashoot/")!)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 480)
        .background(SheetAllowsLogOut())
        .onExitCommand { dismiss() }
    }
}

struct ParaShootReceiverStatus: View {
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
            Button("Check Again") { refreshID = UUID() }
                .disabled(status == .checking)
                .help("Check the running app and request channel without sending a card.")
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
