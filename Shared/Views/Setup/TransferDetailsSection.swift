import SwiftUI
import BitMatchEngine

/// Optional handoff context, shared by Mac, iPad and iPhone. The Mac keeps it
/// inside Advanced; iOS shows it as a collapsed row above the Card box.
struct TransferDetailsSection: View {
    @Binding var prefs: ReportPrefs
    @State var isExpanded = false
    @Environment(\.setupAdvancedInitiallyExpanded) private var opensExpanded
#if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
#endif

    var body: some View {
        disclosure
            .onAppear { if opensExpanded { isExpanded = true } }
    }

#if os(macOS)
    private var disclosure: some View {
        DisclosureGroup("Transfer details", isExpanded: $isExpanded) { fields }
    }
#else
    /// A plain row like Advanced, not a `DisclosureGroup`: that one tints its
    /// label, which made this row look like a link beside its neighbours.
    private var disclosure: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : Motion.quick) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Text("Transfer details")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Spacer(minLength: 8)
                    // Details carry over to the next card, so the collapsed
                    // row still says that some are set.
                    if !isExpanded, let summary {
                        Text(summary)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .accessibilityHidden(true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Transfer details")
            .accessibilityValue(isExpanded ? "Expanded" : (summary ?? "Collapsed"))
            .accessibilityHint("Shows operator and notes")
            if isExpanded {
                fields
                    .padding(.bottom, 10)
                    .transition(.opacity)
            }
        }
    }

    private var summary: String? {
        let name = prefs.operatorName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty { return name }
        return prefs.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : "Notes added"
    }
#endif

    private var fields: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Operator").font(.caption).foregroundStyle(.secondary)
                TextField("Optional", text: $prefs.operatorName)
                    .accessibilityLabel("Operator")
            }
            VStack(alignment: .leading, spacing: 4) {
                Text("Notes").font(.caption).foregroundStyle(.secondary)
                TextField("Optional", text: $prefs.notes, axis: .vertical)
                    .lineLimit(2...5)
                    .accessibilityLabel("Transfer notes")
            }
            Text("Saved for the next card. Included in reports and ASC MHL.")
                .font(.caption).foregroundStyle(.secondary)
            if !prefs.operatorName.isEmpty || !prefs.notes.isEmpty {
                Button("Clear details") {
                    prefs.operatorName = ""
                    prefs.notes = ""
                }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .frame(minHeight: 44, alignment: .leading)
            }
        }.textFieldStyle(.roundedBorder).padding(.top, 8)
    }
}
