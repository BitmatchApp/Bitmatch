import CoreImage.CIFilterBuiltins
import SwiftUI

struct MacRemoteSettings: View {
    @EnvironmentObject private var station: MacRemoteStation
    @AppStorage("BitMatchStationAlias") private var alias = "DIT cart"
    @State private var revoking: RemotePair?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Station name", text: $alias.onlyChanges).disabled(station.enabled)
            Toggle("Let paired devices control this Mac", isOn: Binding(
                get: { station.enabled }, set: { if $0 { station.enable(alias: alias) } else { station.disable() } }))
            if station.enabled {
                ForEach(station.pairs, id: \.client) { pair in
                    HStack {
                        Label(pair.name, systemImage: "ipad.and.iphone")
                        if station.connected.contains(pair.client) { Text("Connected").foregroundStyle(.secondary) }
                        Spacer()
                        Button("Revoke") { revoking = pair }
                    }
                }
                if let name = station.requestedName {
                    Text("Allow " + name + " to control this Mac?")
                    HStack {
                        Button("Allow device") { station.approve() }
                        Button("Decline") { station.endInvitation() }
                    }
                } else if let key = station.invitation {
                    if let image = Self.qr(key.code) {
                        Image(decorative: image, scale: 1).interpolation(.none).resizable()
                            .frame(width: 156, height: 156).padding(10).background(.white)
                    }
                    Text(key.code).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    Text("Scan in BitMatch Remote or enter this invitation within two minutes.").font(.caption)
                    Button("Cancel invitation") { station.endInvitation() }
                } else { Button("Pair a Device…") { station.invite() } }
            }
            if let message = station.networkMessage {
                Label(message, systemImage: "network.slash").foregroundStyle(.secondary)
            }
            if !station.status.isEmpty { Text(station.status).foregroundStyle(.secondary) }
        }
        .padding()
        .confirmationDialog("Revoke " + (revoking?.name ?? "this device") + "?", isPresented: Binding(
            get: { revoking != nil }, set: { if !$0 { revoking = nil } }), titleVisibility: .visible, presenting: revoking) { pair in
            Button("Revoke", role: .destructive) { station.revoke(pair) }
        } message: { _ in
            Text("It can’t control this Mac until you pair it again. Transfers on this Mac continue.")
        }
    }

    private static func qr(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
