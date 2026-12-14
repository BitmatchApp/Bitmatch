// Views/WelcomeView.swift - One-time welcome from the maintainer
import AppKit
import SwiftUI

struct WelcomeView: View {
    let starOnGitHub: () -> Void
    let getIOSAlpha: () -> Void
    let close: () -> Void

    static let size = CGSize(width: 472, height: 484)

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
                    Text("I built BitMatch so anyone on a shoot could make verified backups for free.  — Mike")
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 14) {
                step("sdcard", "Choose a card or folder", "Try a few nonessential files on your first run.")
                step("externaldrive", "Pick your backups", "Choose a folder on each backup drive.")
                step("checkmark.shield", "Copy and verify", "Standard mode reads each copy back. Keep the card until you’ve confirmed every backup.")
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(WorkflowPanel())

            VStack(alignment: .leading, spacing: 6) {
                Text("Pair your iPhone or iPad in Settings → Remote. For ParaShoot, choose BitMatch → Set Up ParaShoot.")
                    .foregroundStyle(.secondary)
                HStack(spacing: 18) {
                    Button("Get the iPhone and iPad beta", action: getIOSAlpha)
                        .accessibilityHint("Opens TestFlight in your browser")
                    Button("Star on GitHub", action: starOnGitHub)
                        .accessibilityHint("Opens the BitMatch project in your browser")
                }
                .buttonStyle(.link)
            }
            .font(.callout)

            Button("Get Started", action: close)
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityHint("Closes this welcome window")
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
