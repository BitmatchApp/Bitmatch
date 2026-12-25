import SwiftUI

/// One switch with its short explanation and, where it matters, its
/// consequence. VoiceOver reads all of it as one label: people can turn hints
/// off, and a consequence must not get lost.
struct SettingsToggle: View {
    let title: String
    /// For a switch whose title only makes sense under its heading.
    var spokenTitle: String? = nil
    var helper: String? = nil
    /// Stays readable while the switch is locked.
    var consequence: String? = nil
    /// Draws the consequence with a warning sign. Off unless asked for, so
    /// that no switch carries a permanent warning by accident.
    var warns = false
    var isLocked = false
    @Binding var isOn: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(isOn: $isOn) {
                Text(title)
                if let helper {
                    // A toggle greys its second line by itself. Asking for
                    // .secondary too made it too pale to read.
                    Text(helper).font(.footnote)
                }
            }
            .accessibilityLabel(Self.spoken(title: spokenTitle ?? title, helper: helper, consequence: consequence))
            .disabled(isLocked)
            if let consequence {
                Group {
                    if warns {
                        WarningLabel(text: consequence)
                    } else {
                        Text(consequence).foregroundStyle(.secondary)
                    }
                }
                .font(.footnote)
                .accessibilityHidden(true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    nonisolated static func spoken(title: String, helper: String?, consequence: String?) -> String {
        [title, helper, consequence].compactMap { $0 }
            .map { $0.hasSuffix(".") ? $0 : $0 + "." }
            .joined(separator: " ")
    }
}
