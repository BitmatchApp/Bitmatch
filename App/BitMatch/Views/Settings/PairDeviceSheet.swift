import Accessibility
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Shows a code for a new device and asks before the device may control this
/// Mac. However the sheet closes, the code stops working.
struct PairDeviceSheet: View {
    @EnvironmentObject private var station: MacRemoteStation
    @Environment(\.dismiss) private var dismiss

    private var step: PairingSheetStep {
        .make(code: station.invitation?.code, requestedName: station.requestedName, problem: station.invitationMessage)
    }

    var body: some View {
        VStack(spacing: 16) {
            switch step {
            case .code(let code, let problem):
                Text(SettingsText.pairDeviceTitle).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                if let image = Self.qr(code) {
                    Image(decorative: image, scale: 1).interpolation(.none).resizable()
                        .frame(width: 180, height: 180).padding(12).background(.white)
                }
                Text(code).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                // Only here: closing the sheet ends the code and its reason.
                if let problem { Label(problem, systemImage: "network.slash") }
                Text(SettingsText.pairDeviceHelp).foregroundStyle(.secondary)
                status
                Button("Cancel") { dismiss() }
            case .asking(let name):
                Text(SettingsText.allowQuestion(name)).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text(SettingsText.allowMeaning).foregroundStyle(.secondary)
                // Neither button is the default: this is a decision.
                HStack {
                    Button("Decline") { dismiss() }
                    Button("Allow") { allow() }
                }
            case .ended:
                Text(SettingsText.codeEnded).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                status
                HStack {
                    Button("New Code") { station.invite() }
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
        .padding(24)
        .frame(width: 420)
        .background(SheetAllowsLogOut())
        .onExitCommand { dismiss() }
        .onChange(of: station.requestedName) { _, name in
            if let name { AccessibilityNotification.Announcement(SettingsText.allowQuestion(name)).post() }
        }
        .onChange(of: step.problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .onDisappear { station.endInvitation() }
    }

    @ViewBuilder private var status: some View {
        if !station.status.isEmpty {
            Text(station.status).font(.settingsHelp).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func allow() {
        let before = station.pairs.count
        station.approve()
        // Not saved: the sheet stays and says that the code is over.
        if station.pairs.count > before { dismiss() }
    }

    private static func qr(_ code: String) -> CGImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(code.utf8)
        guard let image = filter.outputImage else { return nil }
        return CIContext().createCGImage(image, from: image.extent)
    }
}
