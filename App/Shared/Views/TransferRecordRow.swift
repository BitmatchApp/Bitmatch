import SwiftUI
import BitMatchEngine

struct TransferRecordRow<Trailing: View>: View {
    let record: LocalTransferRecord
    let history: [LocalTransferRecord]
    let cardChanged: Bool
    let clipMatchLine: String?
    @ViewBuilder var trailing: () -> Trailing

    init(
        record: LocalTransferRecord,
        history: [LocalTransferRecord],
        cardChanged: Bool,
        clipMatchLine: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.record = record
        self.history = history
        self.cardChanged = cardChanged
        self.clipMatchLine = clipMatchLine
        self.trailing = trailing
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let row = TransferLibraryPresentation.rowPresentation(for: record, in: history, cardChanged: cardChanged)
        HStack(alignment: .center, spacing: Spacing.small) {
            VStack(alignment: .leading, spacing: 5) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.row) {
                        title.fixedSize()
                        Spacer(minLength: 4)
                        stateLabel(row.stateLabel).fixedSize()
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        title
                        stateLabel(row.stateLabel)
                    }
                }
                Text(contextLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !row.detailLine.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Spacing.small) {
                            if let names = row.destinationNames {
                                Text(names)
                                Text("·").accessibilityHidden(true)
                            }
                            Text(row.detailLine)
                        }
                        .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 3) {
                            if let names = row.destinationNames {
                                Text(names)
                                    .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                                    .truncationMode(.middle)
                            }
                            Text(row.detailLine)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                }
                if let clipMatchLine {
                    Label(clipMatchLine, systemImage: "magnifyingglass")
                        .font(.caption)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 3)
                        .foregroundStyle(WorkflowColor.accent(scheme))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            trailing()
        }
        .padding(.vertical, Spacing.row)
    }

    private var title: some View {
        Text(record.title)
            .font(.headline)
            .lineLimit(textSize.isAccessibilitySize ? nil : 2)
            .truncationMode(.middle)
            .help(record.title)
    }

    private var contextLine: String {
        let project = record.reportSettings.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let date = record.createdAt.formatted(date: .abbreviated, time: .shortened)
        return project.isEmpty ? date : "\(project) · \(date)"
    }

    private func stateLabel(_ state: TransferLibraryPresentation.StateLabel) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 5) {
            Image(systemName: state.systemImage).accessibilityHidden(true)
            Text(state.historyTitle).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(state.tint == .gray ? Color.secondary
            : state.tint.color(scheme: scheme, increasedContrast: false))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.historyAccessibilityLabel)
        .help(state.historyAccessibilityLabel)
    }
}
