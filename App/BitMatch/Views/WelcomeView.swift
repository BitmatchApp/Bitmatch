// Views/WelcomeView.swift - One-time welcome from the maintainer
import AppKit
import SwiftUI

struct WelcomeView: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let starOnGitHub: () -> Void
    let getIOSAlpha: () -> Void
    let joinDiscussion: () -> Void
    let close: () -> Void

    static let size = CGSize(width: 510, height: 556)

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .frame(width: 76, height: 76)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Welcome to BitMatch")
                        .font(.title.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text("Hi, I’m Mike. I work on film sets, and I built BitMatch so even the smallest crew could make verified backups for free.")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                step("sdcard", "Choose a card or folder", "I can’t test every setup. Start with files you’ve already backed up.")
                step("externaldrive", "Pick your backups", "Choose a folder on each backup drive.")
                step("checkmark.shield", "Copy and verify", "Standard mode reads each copy back. Keep the card until you’ve confirmed every backup.")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkflowPanel())

            VStack(alignment: .leading, spacing: 10) {
                Text("Pair an iPhone or iPad in Settings → Connections. To review cards in ParaShoot, choose BitMatch → Set Up ParaShoot.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    Button(action: getIOSAlpha) {
                        Label("Get the iPhone and iPad beta", systemImage: "ipad.and.iphone")
                    }
                    .accessibilityHint("Opens TestFlight in your browser")
                    Button(action: starOnGitHub) {
                        Label("Star on GitHub", systemImage: "star")
                    }
                    .accessibilityHint("Opens the BitMatch project in your browser")
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.bordered)
                .controlSize(.large)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("What would make your day on set easier?")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text("ParaShoot is here because someone asked for it on GitHub. BitMatch is open source, and you don’t have to write code to help. I’d love to hear what worked on your shoot and what got in the way.")
                    .foregroundStyle(.secondary)
            }

            HStack {
                Button(action: joinDiscussion) {
                    Label("Join the discussion", systemImage: "bubble.left.and.bubble.right")
                }
                .labelStyle(.titleAndIcon)
                .buttonStyle(.borderless)
                .accessibilityHint("Opens BitMatch Discussions on GitHub")
                Spacer()
                Button("Get Started", action: close)
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .background {
                        if !reduceTransparency && contrast == .standard {
                            Capsule()
                                .fill(WorkflowColor.accent(.dark).opacity(0.28))
                                .shadow(color: WorkflowColor.accent(.dark).opacity(0.48), radius: 8)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                    .accessibilityHint("Closes this welcome window")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 28)
        .frame(width: Self.size.width, height: Self.size.height)
        .background(RadialGradient(colors: [WorkflowColor.accent(.dark).opacity(0.10), .clear],
                                   center: .topLeading, startRadius: 0, endRadius: 320))
        .onExitCommand(perform: close)
        .preferredColorScheme(.dark)
    }

    private func step(_ symbol: String, _ title: String, _ description: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            MediaGlyph(symbol: symbol, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(description).font(.callout).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
