import SwiftUI
#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
import BitMatchEngine
#endif

struct PhotographerSessionDashboard: View {
    @ObservedObject var viewModel: PhotographerJobViewModel
    let job: PhotographerJob
    let changedCards: Set<UUID>
    @AccessibilityFocusState private var accessibilityFocusedCardID: UUID?
    @FocusState private var keyboardFocusedCardID: UUID?
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    @EnvironmentObject private var coordinator: SharedAppCoordinator
    @State private var retryReview: LocalTransferRecord?
    @ObservedObject private var experiments = ExperimentPreferences.shared
    #endif

    private var presentation: PhotographerSessionPresentation {
        PhotographerSessionPresentation.make(job: job, changedCards: changedCards)
    }

    var body: some View {
        if !presentation.rows.isEmpty {
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.sm) {
                HStack {
                    Text(presentation.heading)
                        .font(DesignSystem.Typography.heading)
                        .foregroundColor(DesignSystem.Colors.textPrimary)
                    Spacer()
                    Text(presentation.requiredCopyTitle)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textTertiary)
                }
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: DesignSystem.Spacing.xs) {
                            ForEach(presentation.rows) { row in
                                cardRow(row)
                                    .id(row.id)
                            }
                        }
                    }
                    .frame(maxHeight: 190)
                    .onChange(of: viewModel.focusedCardIngestID) { _, id in
                        guard let id else { return }
                        withAnimation { proxy.scrollTo(id, anchor: .center) }
                        keyboardFocusedCardID = id
                        accessibilityFocusedCardID = id
                    }
                    .onAppear {
                        if let id = viewModel.focusedCardIngestID {
                            proxy.scrollTo(id, anchor: .center)
                            keyboardFocusedCardID = id
                            accessibilityFocusedCardID = id
                        }
                    }
                }
            }
            .padding(DesignSystem.Spacing.md)
            .background(
                RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.large)
                    .fill(DesignSystem.Colors.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.large)
                            .stroke(DesignSystem.Colors.border, lineWidth: 1)
                    )
            )
            .accessibilityElement(children: .contain)
            .accessibilityLabel("\(presentation.title). \(presentation.requiredCopyTitle)")
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            .onChange(of: experiments.enabled.contains(.projectRetry)) { _, enabled in
                if !enabled { retryReview = nil }
            }
            .sheet(item: $retryReview) { record in
                ProjectRetryReview(record: record, coordinator: coordinator)
            }
            #endif
        }
    }

    private func cardRow(_ row: PhotographerCardRowPresentation) -> some View {
        HStack(alignment: .top, spacing: DesignSystem.Spacing.sm) {
            Image(systemName: row.statusSymbol)
                .foregroundColor(row.status.color)
                .frame(width: 16)
            VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
                HStack(spacing: DesignSystem.Spacing.xs) {
                    Text(row.photographerName).font(DesignSystem.Typography.body)
                    Text("· \(row.cameraName) · \(sourceUnitTitle(row.cardTitle))")
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                    Spacer()
                    Text(row.statusTitle)
                        .font(DesignSystem.Typography.micro)
                        .foregroundColor(row.status.color)
                }
                Text("\(row.fileCountTitle) · \(row.byteCountTitle) · \(row.verifiedCopyTitle)")
                    .font(DesignSystem.Typography.caption)
                    .foregroundColor(DesignSystem.Colors.textTertiary)
                Text(row.renderedPath)
                    .font(DesignSystem.Typography.monoSmall)
                    .foregroundColor(DesignSystem.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ForEach(row.serverUploadLines, id: \.self) { line in
                    Text(line)
                        .font(DesignSystem.Typography.caption)
                        .foregroundColor(DesignSystem.Colors.textSecondary)
                }
                #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
                if experiments.enabled.contains(.projectRetry),
                   let record = coordinator.projectRetryCandidate(jobID: job.id, cardID: row.id) {
                    Button("Review retry…") { retryReview = record }
                        .disabled(!coordinator.canReviewProjectRetry)
                        .accessibilityLabel("Review retry for \(row.cameraName), \(row.cardTitle)")
                }
                #endif
            }
        }
        .padding(DesignSystem.Spacing.sm)
        .background(
            RoundedRectangle(cornerRadius: DesignSystem.CornerRadius.medium)
                .fill(viewModel.focusedCardIngestID == row.id
                    ? DesignSystem.Colors.surfaceActive
                    : DesignSystem.Colors.background.opacity(0.22))
        )
        .accessibilityElement(children: .combine)
        .focusable()
        .focused($keyboardFocusedCardID, equals: row.id)
        .accessibilityFocused($accessibilityFocusedCardID, equals: row.id)
        .accessibilityLabel(row.spokenLabel)
    }

    private func sourceUnitTitle(_ cardTitle: String) -> String {
        switch job.workflow {
        case .photography:
            cardTitle
        case .videoDIT:
            cardTitle.replacingOccurrences(of: "Card", with: "Media")
        case .general:
            cardTitle.replacingOccurrences(of: "Card", with: "Package")
        }
    }
}

#if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
/// The operator reviews one captured attempt. The coordinator checks that
/// exact ID and revision again on acceptance, before changing the draft.
private struct ProjectRetryReview: View {
    let record: LocalTransferRecord
    @ObservedObject var coordinator: SharedAppCoordinator
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var experiments = ExperimentPreferences.shared

    private var current: Bool {
        guard experiments.enabled.contains(.projectRetry), let job = record.projectID, let card = record.projectCardID,
              let latest = coordinator.projectRetryCandidate(jobID: job, cardID: card) else { return false }
        return latest.id == record.id && latest.revision == record.revision && coordinator.canReviewProjectRetry
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Last attempt") {
                    Text(record.createdAt, format: .dateTime)
                    Text(record.summary).textSelection(.enabled)
                    TransferRecoveryDetails(record: record, history: coordinator.transferJournal.records)
                    let lineage = SourceFaultLineage.assess(for: record, in: coordinator.transferJournal.records)
                    if !lineage.faults.isEmpty {
                        Label("Earlier attempts had source read problems. Keep the card and check the reader.",
                              systemImage: "exclamationmark.triangle")
                    }
                    if let concern = SourceFaultLineage.mediaConcern(for: record, in: coordinator.transferJournal.records),
                       !record.summary.contains(concern) {
                        BackupReviewWarning(message: concern)
                    } else if case .lineageIncomplete = lineage, record.sourceMediaConcern == nil {
                        Text("Earlier verification is incomplete. Keep the original card.")
                    }
                }
                Section("Original locations") {
                    Text(verbatim: record.source.url.path).textSelection(.enabled)
                    ForEach(record.destinations.indices, id: \.self) { i in
                        let root = record.destinations[i].url
                        let parts = record.outputReservation?.components ?? SafetyValidator.destinationRootComponents(
                            source: record.source.url, settings: record.cameraSettings)
                        let folder = parts.reduce(root) { $0.appendingPathComponent($1) }
                        Text(verbatim: "Backup \(i + 1) · \(folder.path)").textSelection(.enabled)
                    }
                }
                if current {
                    Text("This replaces the setup draft. Check the card and folders before you start. Nothing copies yet.")
                    if let message = coordinator.queueMessage {
                        Text(message).foregroundStyle(.secondary)
                    }
                } else {
                    Label("The project or transfer changed. Close this review and select the card again.",
                          systemImage: "exclamationmark.triangle")
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Retry \(record.title)")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Review in setup") {
                        if coordinator.reviewProjectRetry(record) { dismiss() }
                    }.disabled(!current)
                }
            }
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 420, idealHeight: 535)
    }
}
#endif
