import SwiftUI

/// What may reach this Mac from another device.
struct ConnectionsPage: View {
    @EnvironmentObject private var station: MacRemoteStation
    @AppStorage("BitMatchStationAlias") private var alias = "DIT cart"
    @State private var removing: RemotePair?
    @State private var accessRefusal: String?
    @ObservedObject var volumeAccess: MacVolumeAccessModel
    let openSheet: (PreferencesWindow.Sheet) -> Void

    var body: some View {
        Form {
            Section(SettingsText.remote) {
                SettingsToggle(title: SettingsText.letDevicesControl, helper: SettingsText.letDevicesControlHelp,
                               isOn: Binding(get: { station.enabled },
                                             set: { if $0 { turnOn() } else { station.disable() } }))
                if Self.asksForAccess(needsDriveAccess: volumeAccess.needsDriveAccess, isOn: station.enabled) { driveAccess }
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent(SettingsText.macName) {
                        SettingsTextField(title: SettingsText.macName, text: $alias.onlyChanges)
                            .disabled(station.enabled)
                    }
                    if station.enabled { note(SettingsText.macNameLocked) }
                }
                if station.enabled {
                    ForEach(station.pairs, id: \.client) { device($0) }
                    Button(SettingsText.pairDevice) {
                        station.invite()
                        // No code, no sheet: the reason stands below.
                        if station.invitation != nil { openSheet(.pairing) }
                    }
                }
                if station.enabled {
                    SettingsToggle(title: SettingsText.remoteKeepsAwake, helper: SettingsText.remoteKeepsAwakeHelp, isOn: $station.keepsAwake)
                }
                if let message = station.networkMessage {
                    Label(message, systemImage: "network.slash").foregroundStyle(.secondary)
                }
                if !station.status.isEmpty { note(station.status) }
            }
            if station.enabled { SharedFoldersSection(folders: station.sharedFolders) }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .alert("Remove \(removing?.name ?? "this device")?",
               isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
               presenting: removing) { pair in
            Button("Remove", role: .destructive) { station.revoke(pair) }
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
        } message: { _ in
            Text(SettingsText.removeDeviceMessage)
        }
    }

    /// Without it a paired device sees no drives, and nobody may be at the Mac.
    static func asksForAccess(needsDriveAccess: Bool, isOn: Bool) -> Bool { needsDriveAccess && isOn }

    private func turnOn() {
        station.enable(alias: alias)
        accessRefusal = nil
        Task {
            await volumeAccess.requestVolumeAccessIfStillNeeded(when: { station.enabled }, explain: { accessRefusal = $0 })
        }
    }

    private func askForAccess() {
        accessRefusal = nil
        volumeAccess.requestVolumeAccess(explain: { accessRefusal = $0 })
    }

    private var driveAccess: some View {
        VStack(alignment: .leading, spacing: 6) {
            WarningLabel(text: SettingsText.remoteNeedsAccess)
            if let accessRefusal { note(accessRefusal) }
            Button(SettingsText.allowAccess, action: askForAccess)
        }
    }

    private func device(_ pair: RemotePair) -> some View {
        HStack {
            Label(pair.name, systemImage: "ipad.and.iphone")
            if station.connected.contains(pair.client) { Text("Connected").foregroundStyle(.secondary) }
            Spacer()
            Button("Remove…") { removing = pair }.accessibilityLabel("Remove \(pair.name)…")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.settingsHelp).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}

/// The Mac's own folders that paired devices may look through.
private struct SharedFoldersSection: View {
    @ObservedObject var folders: MacRemoteFolders
    @State private var problem = ""

    var body: some View {
        Section {
            ForEach(folders.folders) { folder in
                HStack {
                    Label(folder.name, systemImage: "folder")
                    if !folder.isAvailable { Text(SettingsText.sharedFolderMissing).foregroundStyle(.secondary) }
                    Spacer()
                    Button("Remove") { folders.remove(id: folder.id) }.accessibilityLabel("Stop sharing \(folder.name)")
                }
                .help(folder.url?.path ?? "")
            }
            Button(SettingsText.addSharedFolder) {
                let chosen = MacRemoteFolders.choose()
                problem = ""
                Task { for url in chosen { if let reason = await folders.add(url) { problem = reason } } }
            }
            if !problem.isEmpty { Text(problem).font(.settingsHelp).foregroundStyle(.secondary) }
        } header: {
            Text(SettingsText.sharedFolders)
        } footer: {
            Text(SettingsText.sharedFoldersHelp).font(.settingsHelp).foregroundStyle(.secondary)
        }
    }
}
