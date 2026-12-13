import SwiftUI
import BitMatchEngine

struct TransferRecordRow<Trailing: View>: View {
    let record: LocalTransferRecord
    let history: [LocalTransferRecord]
    let clipMatchLine: String?
    @ViewBuilder var trailing: () -> Trailing

    init(
        record: LocalTransferRecord,
        history: [LocalTransferRecord],
        clipMatchLine: String? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.record = record
        self.history = history
        self.clipMatchLine = clipMatchLine
        self.trailing = trailing
    }

    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        let row = TransferLibraryPresentation.rowPresentation(for: record, in: history)
        HStack(alignment: .center, spacing: Spacing.small) {
            VStack(alignment: .leading, spacing: 5) {
                #if os(iOS)
                // The disclosure control can collapse labels to their symbol
                // in compact space. Keep the verdict on a line of its own.
                title
                stateLabel(row.stateLabel)
                #else
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .firstTextBaseline, spacing: Spacing.row) {
                        title.fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 4)
                        stateLabel(row.stateLabel).fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 5) {
                        title
                        stateLabel(row.stateLabel)
                    }
                }
                #endif
                Text(contextLine)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if !row.detailLine.isEmpty {
                    Text(row.detailLine)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .textSelection(.enabled)
                }
                if let clipMatchLine {
                    Label(clipMatchLine, systemImage: "magnifyingglass")
                        .font(.caption)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 3)
                        .foregroundStyle(WorkflowColor.accent(scheme))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            trailing()
        }
        .padding(.vertical, 9)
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
            Text(state.title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(needsAction || state.tint == .green
            ? state.tint.color(scheme: scheme, increasedContrast: false) : Color.secondary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(state.accessibilityLabel)
        .help(state.accessibilityLabel)
    }

    private var needsAction: Bool {
        switch record.state {
        case .failed, .interrupted, .cancelled, .issues: true
        case .queued, .running, .completed: false
        }
    }
}
