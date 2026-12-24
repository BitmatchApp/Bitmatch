import SwiftUI

/// What may reach this Mac from another device.
struct ConnectionsPage: View {
    @EnvironmentObject private var station: MacRemoteStation
    @AppStorage("BitMatchStationAlias") private var alias = "DIT cart"
    @State private var removing: RemotePair?
    let openSheet: (PreferencesWindow.Sheet) -> Void

    var body: some View {
        Form {
            Section(SettingsText.remote) {
                SettingsToggle(title: SettingsText.letDevicesControl, helper: SettingsText.letDevicesControlHelp,
                               isOn: Binding(get: { station.enabled },
                                             set: { if $0 { station.enable(alias: alias) } else { station.disable() } }))
                VStack(alignment: .leading, spacing: 4) {
                    LabeledContent(SettingsText.macName) {
                        TextField("", text: $alias.onlyChanges)
                            .textFieldStyle(.roundedBorder)
                            .multilineTextAlignment(.leading)
                            .frame(width: 320)
                            .accessibilityLabel(SettingsText.macName)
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
                if let message = station.networkMessage {
                    Label(message, systemImage: "network.slash").foregroundStyle(.secondary)
                }
                if !station.status.isEmpty { note(station.status) }
            }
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

    private func device(_ pair: RemotePair) -> some View {
        HStack {
            Label(pair.name, systemImage: "ipad.and.iphone")
            if station.connected.contains(pair.client) { Text("Connected").foregroundStyle(.secondary) }
            Spacer()
            Button("Remove…") { removing = pair }.accessibilityLabel("Remove \(pair.name)…")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
