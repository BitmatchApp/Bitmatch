import SwiftUI
import UniformTypeIdentifiers
import BitMatchEngine

/// Finished transfers in the same window as the operational workflow.
struct TransferLibraryView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject var journal: LocalTransferJournal
    @State private var search = ""
    @FocusState private var searchFocused: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme
    #if os(macOS)
    @State private var selectedRecordID: UUID?
    @FocusState private var listFocused: Bool
    #endif
    @State private var pdfTask: Task<Void, Never>?
    @State private var retryTask: Task<Void, Never>?
    @State private var preparingPDF = false
    @State private var errorMessage: String?
    @State private var exportDocument: TransferHistoryDocument?
    @State private var showExport = false
    @State private var showDiagnostics = false
    @State private var showingImports = false
    @State private var diagnosticsDocument: TransferDiagnosticsDocument?
    @State private var backupTool: BackupHistoryTool?
    @State private var reauthorizeRecord: LocalTransferRecord?
    @State private var retriedFromReconnect = false
    @State private var reportsToMarkHandled: LocalTransferRecord?
    @State private var repairToConfirm: JournalRepairPlan?
    @State private var exportType = UTType.json
    @State private var expandedIDs: Set<UUID> = []
    @StateObject private var historySearch = TransferHistorySearchModel()
    private let initialRecordID: UUID?
    private let onBack: (() -> Void)?

    init(
        coordinator: SharedAppCoordinator,
        journal: LocalTransferJournal,
        initialRecordID: UUID? = nil,
        onBack: (() -> Void)? = nil
    ) {
        self.initialRecordID = initialRecordID
        self.onBack = onBack
        _coordinator = ObservedObject(wrappedValue: coordinator)
        _journal = ObservedObject(wrappedValue: journal)
        _expandedIDs = State(initialValue: initialRecordID.map { Set([$0]) } ?? [])
    }

    private var visibleMatches: [TransferLibraryPresentation.SearchMatch] {
        if search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return journal.records.compactMap { record in
                guard TransferLibraryPresentation.isVisible(state: record.state, showHistory: true) else { return nil }
                return TransferLibraryPresentation.SearchMatch(record: record, clipLine: nil)
            }
        }
        return historySearch.matches
    }

    private var searchBinding: Binding<String> {
        Binding(get: { search }, set: { query in
            search = query
            historySearch.updateQuery(query)
        })
    }

    private var tabCounts: (queue: Int, history: Int) {
        TransferLibraryPresentation.tabCounts(journal.records)
    }

    var body: some View {
        // One scan set per body pass: visibleMatches/tabCounts used to be
        // recomputed by every property the body touched (list, placeholder,
        // review target, searchable gate).
        let matches = visibleMatches
        let counts = tabCounts
        return listContent(matches: matches, historyCount: counts.history)
            .navigationTitle("History")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            #endif
            // Search only makes sense once History has something to search,
            // and it never grabs focus on its own — `.searchable` never autofocuses.
            .modifier(OptionalSearchable(isActive: counts.history > 0, text: searchBinding, focus: $searchFocused))
            .onAppear {
                historySearch.resume(records: journal.records, query: search)
                journal.historyAppeared()
            }
            .onReceive(journal.$records) { records in
                historySearch.replaceRecords(records)
            }
            .onDisappear {
                pdfTask?.cancel()
                retryTask?.cancel()
                historySearch.cancel()
            }
            .alert("Mark reports as handled?", isPresented: Binding(
                get: { reportsToMarkHandled != nil },
                set: { if !$0 { reportsToMarkHandled = nil } }
            ), presenting: reportsToMarkHandled) { record in
                Button("Mark reports as handled", role: .destructive) {
                    reportsToMarkHandled = nil
                    Task {
                        do {
                            try await journal.markReportsHandled(id: record.id, displayedPaths: record.pendingWithdrawalPaths ?? [], displayedRevision: record.revision)
                        } catch LocalTransferJournal.ReportHandlingError.changed {
                            if let current = journal.records.first(where: { $0.id == record.id }), !(current.pendingWithdrawalPaths ?? []).isEmpty {
                                try? await Task.sleep(for: .milliseconds(300))
                                reportsToMarkHandled = journal.records.first(where: { $0.id == current.id && !($0.pendingWithdrawalPaths ?? []).isEmpty })
                            } else {
                                errorMessage = LocalTransferJournal.ReportHandlingError.changed.localizedDescription
                            }
                        } catch { errorMessage = error.localizedDescription }
                    }
                }
                Button("Cancel", role: .cancel) { reportsToMarkHandled = nil }
            } message: { record in
                Text("These files may still read safe:\n" + (record.pendingWithdrawalPaths ?? []).joined(separator: "\n"))
            }
            .sheet(isPresented: $showingImports) {
                ImportedBackupView(coordinator: coordinator, journal: journal.fileURL)
            }
            .sheet(item: $backupTool) { tool in
                BackupHistoryView(coordinator: coordinator, tool: tool, journal: journal.fileURL)
            }
            .sheet(item: $reauthorizeRecord, onDismiss: {
                guard retriedFromReconnect else { return }
                retriedFromReconnect = false
                onBack?()
            }) { record in
                ReauthorizeLocationsView(coordinator: coordinator, journal: journal, recordID: record.id,
                                         onRetryAdmitted: { retriedFromReconnect = true })
            }
            .fileExporter(isPresented: $showExport, document: exportDocument, contentType: exportType,
                          defaultFilename: "BitMatch-transfer") { result in
                if case .failure(let error) = result { errorMessage = error.localizedDescription }
            }
            .fileExporter(isPresented: $showDiagnostics, document: diagnosticsDocument,
                          contentType: .json, defaultFilename: "BitMatch-diagnostics") { result in
                if case .failure(let error) = result { errorMessage = error.localizedDescription }
            }
        #if os(macOS)
        .onExitCommand {
            guard !coordinator.inspectingBackup else { return }
            if !search.isEmpty || searchFocused { clearSearch() }
            else { onBack?() }
        }
        #endif
    }

    private func clearSearch() {
        searchBinding.wrappedValue = ""
        searchFocused = false
    }

    @ViewBuilder
    private func listContent(matches: [TransferLibraryPresentation.SearchMatch], historyCount: Int) -> some View {
        if !journal.historyAvailable, journal.records.isEmpty, let message = journal.persistenceError {
            // Keep the action reachable at accessibility sizes and in a short
            // landscape sheet without showing a misleading empty-history state.
            ScrollView {
                historyRecovery(message)
                diagnosticsFooter
            }
        } else {
            historyList(matches: matches, historyCount: historyCount)
        }
    }

    private func historyList(matches: [TransferLibraryPresentation.SearchMatch], historyCount: Int) -> some View {
        VStack(spacing: 0) {
            if !journal.historyAvailable, let message = journal.persistenceError {
                historyRecovery(message)
            } else if let message = coordinator.queueMessage ?? journal.persistenceError ?? errorMessage {
                HistoryMessage(text: message)
                    .font(.callout)
                    .foregroundStyle(ResultStatusTone.warning.color)
                    .padding(.horizontal)
                    .padding(.vertical, 12)
            } else if let message = coordinator.activeOutputFolderMessage {
                Label(message, systemImage: "folder")
                    .font(.callout)
                    .padding(.horizontal)
                    .padding(.vertical, 12)
            }

            if let placeholder = searchPlaceholder(matches: matches, historyCount: historyCount) {
                TransferHistorySearchPlaceholderView(
                    state: placeholder,
                    retry: { historySearch.resume(records: journal.records, query: search) },
                    clearSearch: clearSearch
                )
            } else {
                ScrollViewReader { proxy in
                    recordsList(matches)
                    .task(id: reviewTargetID(matches: matches)) {
                        guard let targetID = reviewTargetID(matches: matches) else { return }
                        await Task.yield()
                        guard !Task.isCancelled else { return }
                        proxy.scrollTo(targetID, anchor: .top)
                    }
                    #if os(macOS)
                    .listStyle(.inset)
                    #else
                    .listStyle(.plain)
                    #endif
                }
            }
            diagnosticsFooter
        }
    }

    @ViewBuilder
    private func recordsList(_ matches: [TransferLibraryPresentation.SearchMatch]) -> some View {
        #if os(macOS)
        List(selection: $selectedRecordID) { recordRows(matches) }
            .focused($listFocused)
            .onKeyPress(keys: [.return, .leftArrow, .rightArrow]) { press in
                guard press.modifiers.isEmpty, listFocused, !searchFocused, !coordinator.inspectingBackup,
                      let id = selectedRecordID, matches.contains(where: { $0.id == id })
                else { return .ignored }
                let binding = expandedBinding(id)
                let expand = press.key == .return ? !binding.wrappedValue : press.key == .rightArrow
                if binding.wrappedValue != expand { binding.wrappedValue = expand }
                return .handled
            }
        #else
        List { recordRows(matches) }
        #endif
    }

    private func recordRows(_ matches: [TransferLibraryPresentation.SearchMatch]) -> some View {
        ForEach(matches) { match in
            rowView(match.record, clipLine: match.clipLine)
                .id(match.id)
                .tag(match.id)
                .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                .listRowSeparator(.visible)
                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                .alignmentGuide(.listRowSeparatorTrailing) { dimensions in dimensions.width }
        }
    }

    @ViewBuilder
    private var historyActions: some View {
        Button { showingImports = true } label: {
            Label("History from a backup…", systemImage: "externaldrive")
        }
        .modifier(TouchTarget())
        .accessibilityHint("Opens a saved receipt on a backup drive")
        Button { exportDiagnostics() } label: {
            Label("Export diagnostics…", systemImage: "doc.badge.gearshape")
        }
        .modifier(TouchTarget())
        .accessibilityHint("Saves a file locally. Nothing is sent automatically.")
    }

    private var diagnosticsFooter: some View {
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: Spacing.section) { historyActions }
                    .fixedSize(horizontal: true, vertical: false)
                if textSize.isAccessibilitySize || verticalSize == .compact {
                    Menu("History tools", systemImage: "ellipsis.circle") { historyActions }
                        .modifier(TouchTarget())
                } else {
                    VStack(alignment: .leading, spacing: 0) { historyActions }
                }
            }
            .labelStyle(.titleAndIcon)
            .font(.subheadline)
            .buttonStyle(.plain)
            .foregroundStyle(WorkflowColor.accent(scheme))
            .padding(.horizontal, Spacing.container)
            .padding(.vertical, Spacing.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func searchPlaceholder(
        matches: [TransferLibraryPresentation.SearchMatch], historyCount: Int
    ) -> TransferHistorySearchPlaceholder? {
        if historySearch.isSearching { return .searching }
        if historySearch.searchFailed { return .failed }
        guard matches.isEmpty else { return nil }
        return historyCount > 0 ? .noMatches : .emptyHistory
    }

    private func reviewTargetID(matches: [TransferLibraryPresentation.SearchMatch]) -> UUID? {
        TransferLibraryPresentation.reviewTargetRecordID(
            requested: initialRecordID,
            visibleRecords: matches.map(\.record)
        )
    }

    #if os(iOS)
    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if let onBack {
            ToolbarItem(placement: .navigation) {
                Button(action: onBack) { Label("Back", systemImage: "chevron.left") }
                    .keyboardShortcut("[", modifiers: .command)
                    .disabled(coordinator.inspectingBackup)
                    .accessibilityHint("Returns to the transfer screen")
            }
        }
    }
    #endif

    private func historyRecovery(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HistoryMessage(text: message)
            if journal.repairingHistory {
                ProgressView("Archiving original History…")
            } else if let plan = journal.repairPlan {
                Button("Review recovery…") { repairToConfirm = plan }
                    .buttonStyle(.bordered)
                    .fixedSize(horizontal: false, vertical: true)
                    .modifier(TouchTarget())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding()
        .alert("Recover transfer history?", isPresented: Binding(
            get: { repairToConfirm != nil },
            set: { if !$0 { repairToConfirm = nil } }
        ), presenting: repairToConfirm) { plan in
            Button("Archive and recover") {
                Task { await journal.repairUnreadableResults(plan) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { plan in
            Text("Unreadable results affect \(plan.affectedCount) of \(plan.recordCount) saved transfers.\n\nBitMatch will archive the original History and mark affected transfers as interrupted with no verified files. Reopen BitMatch after recovery. Keep the cards and recheck the backups.")
        }
    }

    private func exportDiagnostics() {
        do {
            diagnosticsDocument = TransferDiagnosticsDocument(data: try TransferDiagnosticStore.shared.exportData())
            showDiagnostics = true
        } catch { errorMessage = "Diagnostics could not be exported. \(error.localizedDescription)" }
    }

    private func rowView(_ record: LocalTransferRecord, clipLine: String?) -> some View {
        let actions = TransferLibraryPresentation.actions(for: record, history: journal.records)
        return DisclosureGroup(isExpanded: expandedBinding(record.id)) {
            if expandedIDs.contains(record.id) {
                detailsView(record, actions: actions)
                    .onAppear { journal.retryPendingReportWithdrawalsFromView(id: record.id) }
            }
        } label: {
            TransferRecordRow(record: record, history: journal.records,
                              cardChanged: journal.laterCheckFailed(record.id), clipMatchLine: clipLine) {
                Menu {
                    menuItems(record, actions: actions)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                #if os(iOS)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
                #endif
                .accessibilityLabel("More actions for \(record.title)")
            }
        }
        .onAppear { journal.retryPendingReportWithdrawalsFromView(id: record.id) }
        .contextMenu { menuItems(record, actions: actions) }
        #if os(iOS)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if actions.removeFromQueue {
                Button("Remove", role: .destructive) {
                    do { try coordinator.removeQueuedTransfer(record.id) }
                    catch { errorMessage = error.localizedDescription }
                }
            }
            if actions.retry {
                Button("Retry") { retry(record.id) }.tint(.blue).disabled(retryTask != nil)
            }
        }
        #endif
    }

    private func expandedBinding(_ id: UUID) -> Binding<Bool> {
        Binding(
            get: { expandedIDs.contains(id) },
            set: { isExpanded in
                if isExpanded { journal.retryPendingReportWithdrawalsFromView(id: id) }
                withAnimation(reduceMotion ? nil : Motion.quick) {
                    if isExpanded { expandedIDs.insert(id) }
                    else { expandedIDs.remove(id) }
                }
            }
        )
    }

    @ViewBuilder
    private func recordActions(_ record: LocalTransferRecord, actions: TransferLibraryPresentation.Actions) -> some View {
        if actions.retry {
            Button("Retry") { retry(record.id) }
                .disabled(retryTask != nil)
        }
        if actions.reconnect {
            let label = actions.folderConflict == nil ? "Reconnect…" : "Review original folders…"
            #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            Button(record.offersFreshRecovery ? "Review recovery…" : label) { reauthorizeRecord = record }
            #else
            Button(label) { reauthorizeRecord = record }
            #endif
        }
        if actions.export {
            if record.verificationMode != .quick && (record.state == .completed || record.state == .issues) {
                #if os(macOS) && DEBUG
                Button("Check or recover a backup…") { backupTool = BackupHistoryTool(record: record, sound: false) }
                #else
                Button("Check a backup…") { backupTool = BackupHistoryTool(record: record, sound: false) }
                #endif
            }
            Menu("Export report") {
                Button(preparingPDF ? "Preparing PDF…" : "PDF report") { exportPDF(record, previews: false) }.disabled(preparingPDF)
                Button("PDF with clip pictures") { exportPDF(record, previews: true) }.disabled(preparingPDF)
                Button("JSON report") { export(record, asCSV: false) }
                Button("CSV results") { export(record, asCSV: true) }
                if ProductionSoundReport.canOfferReport(record) {
                    Button("Sound report (CSV)…") { backupTool = BackupHistoryTool(record: record, sound: true) }
                }
            }
        }
    }

    private func evidenceActions(_ record: LocalTransferRecord, actions: TransferLibraryPresentation.Actions) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.small) { recordActions(record, actions: actions) }.fixedSize()
            VStack(alignment: .leading, spacing: Spacing.small) { recordActions(record, actions: actions) }
        }
        .font(.callout)
        .buttonStyle(.bordered)
        #if os(iOS)
        .controlSize(.large)
        #else
        .menuStyle(.button)
        #endif
    }

    @ViewBuilder
    private func menuItems(_ record: LocalTransferRecord, actions: TransferLibraryPresentation.Actions) -> some View {
        recordActions(record, actions: actions)
        if actions.retryWithoutASCMHL {
            Button("Retry without ASC MHL") { retry(record.id, generateASCMHL: false) }
                .disabled(retryTask != nil)
        }
        if actions.removeFromQueue {
            Divider()
            Button("Move to top") {
                do { try coordinator.moveQueuedTransferToTop(record.id) }
                catch { errorMessage = error.localizedDescription }
            }
            Button("Remove from queue", role: .destructive) {
                do { try coordinator.removeQueuedTransfer(record.id) }
                catch { errorMessage = error.localizedDescription }
            }
        }
    }

    private func historyLocation(_ label: String, symbol: String, url: URL) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(label, systemImage: symbol).font(.subheadline.weight(.semibold))
            Text(url.path)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    @ViewBuilder
    private func detailsView(_ record: LocalTransferRecord, actions: TransferLibraryPresentation.Actions) -> some View {
        let changed = journal.laterCheckFailed(record.id)
        let savedState = TransferLibraryPresentation.safetyState(for: record, in: journal.records)
        let safetyState = changed && savedState.isSafe ? CardSafetyState.needsAttention : savedState
        VStack(alignment: .leading, spacing: Spacing.row) {
            if let warning = safetyState.eraseWarning {
                Label(warning, systemImage: safetyState.symbol)
                    .labelStyle(.titleAndIcon)
                    .font(.headline)
                    .foregroundStyle(safetyState.tint.color(scheme: scheme, increasedContrast: false))
            }
            Text(TransferLibraryPresentation.historyMessage(
                for: record, in: journal.records, safety: safetyState, cardChanged: changed))
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let conflict = actions.folderConflict {
                Label(conflict, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !(record.pendingWithdrawalPaths ?? []).isEmpty {
                if let note = record.pendingWithdrawalNote {
                    Text(note)
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if journal.reportHandlingAccessUnavailable(id: record.id) {
                    Text("BitMatch could not look at the backup; try again when it is reachable.")
                        .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if journal.canMarkReportsHandled(id: record.id) {
                    HistoryDetailButton("Mark reports as handled") { reportsToMarkHandled = record }
                        .disabled(journal.withdrawalRetryIsInFlight(id: record.id))
                    if journal.withdrawalRetryIsInFlight(id: record.id) {
                        Text("Wait for the report withdrawal retry to finish.")
                            .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            savedVerification(record)
            if let operatorName = EvidenceWriter.normalizedNotes(record.reportSettings.operatorName) {
                Text("Operator: \(operatorName)").font(.caption).textSelection(.enabled)
            }
            if let notes = EvidenceWriter.normalizedNotes(record.reportSettings.notes) {
                Text(notes).font(.caption).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if let notice = coordinator.receiptNotices[record.id] {
                Label(notice, systemImage: "exclamationmark.triangle").font(.caption)
            }
            if actions.showsProjectReviewNote {
                Text("Review this card in its project before preparing another ingest.")
                    .foregroundStyle(.secondary)
            }
            TransferRecoveryDetails(record: record, history: journal.records)
            evidenceActions(record, actions: actions)
            if actions.retryWithoutASCMHL {
                HistoryDetailButton("Retry without ASC MHL") {
                    retry(record.id, generateASCMHL: false)
                }
                .disabled(retryTask != nil)
                Text("Rechecks copies and retries unfinished work. Existing ASC MHL histories are preserved; this attempt won’t create new ones.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 0) {
                DisclosureGroup {
                    historyLocations(record)
                } label: {
                    Label("Source and backup folders", systemImage: "externaldrive")
                }
                Divider()
                DisclosureGroup {
                    TransferMeasurementsView(record: record)
                        .padding(.vertical, Spacing.small)
                } label: {
                    Label("Timing and speed", systemImage: "gauge.with.dots.needle.50percent")
                }
                if !record.results.isEmpty {
                    Divider()
                    DisclosureGroup {
                        historyResults(record)
                    } label: {
                        Label("File results (\(record.results.count.formatted()))", systemImage: "doc.on.doc")
                    }
                }
            }
            .disclosureGroupStyle(HistoryEvidenceStyle())
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, Spacing.row)
    }

    private func savedVerification(_ record: LocalTransferRecord) -> some View {
        let scope = VerificationScopeEvidence(record: record)
        return VStack(alignment: .leading, spacing: Spacing.small) {
            Label("Verification · \(scope.selectedMode.rawValue)", systemImage: "doc.text.magnifyingglass")
                .labelStyle(.titleAndIcon)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            Text(scope.historyCounts).monospacedDigit().fixedSize(horizontal: false, vertical: true)
            if let checks = scope.configuredChecks {
                Text(checks).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                Text("The original check settings weren’t recorded.").foregroundStyle(.secondary)
            }
            if let exclusion = scope.exclusionLine {
                Text(exclusion).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let skip = TransferCompletion.finderMetadataSkipSummary(results: record.results, skipsProven: TransferJournal.finderMetadataSkipsProven(record)) {
                Text(skip).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let setting = scope.finderViewFilesSettingLine {
                Text(setting).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if record.plannedFileCounts == nil {
                Text("The original file list wasn’t saved. Only recorded results are shown.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if TransferLibraryPresentation.savedResultsCoverSelectedPlan(record) == false {
                Text("The saved results don’t cover the full selection.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if [.interrupted, .cancelled, .failed].contains(record.state) {
                Text("The transfer stopped before all checks finished.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(Spacing.row)
        .background(WorkflowPanel())
    }

    private func historyLocations(_ record: LocalTransferRecord) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            historyLocation("Source", symbol: "sdcard", url: record.source.url)
            ForEach(record.destinations.indices, id: \.self) { index in
                Divider()
                historyLocation("Destination \(index + 1)", symbol: "externaldrive",
                                url: record.destinations[index].url)
            }
        }
        .padding(Spacing.row)
        .background(WorkflowPanel())
    }

    private func historyResults(_ record: LocalTransferRecord) -> some View {
        VStack(alignment: .leading, spacing: Spacing.small) {
            ForEach(TransferHistoryResultPresentation.previewRows(record.results, limit: 100)) { row in
                VStack(alignment: .leading) {
                    Text(row.fileName)
                    Text("\(row.destination ?? "Destination"): \(TransferHistoryResultPresentation.statusText(for: row, mode: record.verificationMode))")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
            }
            if record.results.count > 100 { Text("Showing 100 results, problems first. Export includes every result.") }
        }
        .font(.callout)
        .padding(.top, Spacing.small)
    }

    private func exportPDF(_ record: LocalTransferRecord, previews: Bool) {
        pdfTask?.cancel()
        preparingPDF = true
        pdfTask = Task {
            defer { preparingPDF = false }
            do {
                let data = try await journal.historyPDF(for: record, includeThumbnails: previews)
                try Task.checkCancellation()
                exportDocument = TransferHistoryDocument(data: data)
                exportType = .pdf
                showExport = true
            } catch is CancellationError { }
            catch { errorMessage = "PDF could not be exported. \(error.localizedDescription)" }
        }
    }

    private func export(_ record: LocalTransferRecord, asCSV: Bool) {
        do {
            exportDocument = try journal.historyDocument(for: record, asCSV: asCSV)
            exportType = asCSV ? .commaSeparatedText : .json
            showExport = true
        } catch { errorMessage = error.localizedDescription }
    }

    private func retry(_ id: UUID, generateASCMHL: Bool? = nil) {
        guard retryTask == nil else { return }
        retryTask = Task { @MainActor in
            defer { retryTask = nil }
            let retryID = await coordinator.retryTransferPrepared(id, generateASCMHL: generateASCMHL)
            // Keep the error and Reconnect action on screen if admission failed.
            guard !Task.isCancelled else { return }
            guard retryID != nil else {
                errorMessage = coordinator.takeRetryRefusal() ?? errorMessage
                if let errorMessage { AccessibilityNotification.Announcement(errorMessage).post() }
                return
            }
            onBack?()
        }
    }
}

/// A button inside an expanded History entry. On iPhone and iPad a List
/// gives a button without an explicit style the whole row, so a tap on the
/// text around it would run the action.
struct HistoryDetailButton: View {
    let title: String
    let action: () -> Void

    init(_ title: String, action: @escaping () -> Void) {
        self.title = title
        self.action = action
    }

    var body: some View {
        Button(title, action: action)
            .buttonStyle(.bordered)
            .modifier(TouchTarget())
    }
}

/// A List can hide nested disclosure chevrons. Keep the entire heading
/// clickable, with the same keyboard and spoken state on both platforms.
private struct HistoryEvidenceStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var scheme

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : Motion.quick) { configuration.isExpanded.toggle() }
            } label: {
                HStack(spacing: Spacing.small) {
                    configuration.label
                        .labelStyle(.titleAndIcon)
                        .font(.callout.weight(.medium))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    Image(systemName: configuration.isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(WorkflowColor.accent(scheme))
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 34)
                .modifier(TouchTarget())
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content
                    .padding(.bottom, Spacing.small)
                    .transition(.opacity)
            }
        }
    }
}

/// Avoid a search field when there is nothing to find.
private struct OptionalSearchable: ViewModifier {
    let isActive: Bool
    @Binding var text: String
    let focus: FocusState<Bool>.Binding

    private var prompt: Text {
        #if os(macOS)
        // The Mac toolbar already identifies the field with a magnifying glass.
        Text("Cards, clips, or backups")
            .accessibilityLabel("Search cards, clips, or backups")
        #else
        Text("Search cards, clips, or backups")
        #endif
    }

    func body(content: Content) -> some View {
        if isActive {
            content.searchable(text: $text, prompt: prompt)
                .searchFocused(focus)
                #if os(macOS)
                .focusedSceneValue(\.canFindTransferHistory, true)
                .onReceive(NotificationCenter.default.publisher(for: .findTransferHistory)) { _ in
                    focus.wrappedValue = true
                }
                #endif
        } else {
            content
        }
    }
}

/// Gives a control a 44 pt touch target on iPhone and iPad. The Mac keeps
/// its native control size.
private struct TouchTarget: ViewModifier {
    func body(content: Content) -> some View {
        #if os(iOS)
        content.frame(minHeight: 44).contentShape(Rectangle())
        #else
        content
        #endif
    }
}

/// Reconnects expired transfer locations to their identical original folders.
/// A different drive or folder is rejected, never substituted; earlier attempts
/// and their evidence stay untouched.
struct ReauthorizeLocationsView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject var journal: LocalTransferJournal
    let recordID: UUID
    let onRetryAdmitted: () -> Void
    @State private var reviewingOriginals = false
    @State private var confirmingRecovery = false
    @Environment(\.dismiss) private var dismiss
    @State private var stale: [Int]?
    @State private var checkedRevision: UInt64?
    @State private var retrying = false
    @State private var pickingIndex: Int?
    @State private var showingPicker = false
    @State private var accessTask: Task<Void, Never>?
    @State private var requestGeneration = UUID()
    @State private var accessError: String?
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dynamicTypeSize) private var textSize
    #endif

    private var isBusy: Bool { accessTask != nil || retrying }

    private var reconnectAction: TransferLibraryPresentation.ReconnectAction {
        guard let record else { return .none }
        return TransferLibraryPresentation.reconnectAction(
            record, stale: stale, checkedRevision: checkedRevision, history: journal.records)
    }

    private var canRetry: Bool {
        !isBusy && !showingPicker && accessError == nil && reconnectAction == .retry
    }

    /// Beside a plain retry once the half copy was moved aside. While it may
    /// still have the clip's name, only behind the conflict review.
    private var offersRecovery: Bool {
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        return record?.offersFreshRecovery == true && (reconnectAction == .reviewConflict || reconnectAction == .retry)
        #else
        return false
        #endif
    }

    private var locationLayout: AnyLayout {
        #if os(iOS)
        if sizeClass == .compact || textSize.isAccessibilitySize {
            return AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
        }
        #endif
        return AnyLayout(HStackLayout())
    }

    private var record: LocalTransferRecord? {
        journal.records.first { $0.id == recordID }
    }

    private var locations: [(index: Int, title: String, url: URL, identityCanBeConfirmed: Bool)] {
        guard let record else { return [] }
        let resources = [record.source] + record.destinations
        let urls = resources.map(\.url)
        return urls.indices.map { i in
            (index: i, title: i == 0 ? "Source" : "Backup \(i)", url: urls[i],
             identityCanBeConfirmed: TransferLibraryPresentation.canConfirmIdentity(resources[i]))
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let record {
                    Section {
                        if retrying {
                            ProgressView("Preparing retry…")
                        } else if let accessError {
                            Label(accessError, systemImage: "exclamationmark.triangle")
                                .fixedSize(horizontal: false, vertical: true)
                        } else if reconnectAction == .checkAgain {
                            Text("This transfer changed. Check the folders again.")
                        } else if reconnectAction == .alreadyQueued {
                            Text("A retry is already in the queue.")
                        } else if let guidance = TransferLibraryPresentation.reconnectGuidance(for: record, stale: stale) {
                            Text(guidance)
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            ProgressView("Checking folder access…")
                        }
                        if offersRecovery && reconnectAction == .reviewConflict {
                            recoveryButton(for: record)
                                .buttonStyle(.borderedProminent)
                                #if os(iOS)
                                .tint(CardSafetyTint.blue.lightComponents.color)
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                                #endif
                        }
                        if canRetry {
                            Button { retry() } label: { mainActionLabel("Retry transfer") }
                            .buttonStyle(.borderedProminent)
                            #if os(iOS)
                            .tint(CardSafetyTint.blue.lightComponents.color)
                            .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                            #endif
                        } else if reconnectAction == .reviewConflict {
                            Button("Review retry…") { reviewingOriginals = true }
                                .disabled(isBusy || showingPicker || accessError != nil)
                                .confirmationDialog("Have you resolved the file conflict?",
                                                    isPresented: $reviewingOriginals, titleVisibility: .visible) {
                                    Button("Retry original folders") { retry(conflictReviewed: true) }
                                    Button("Cancel", role: .cancel) {}
                                } message: {
                                    Text("Retry checks the same folders and won’t replace conflicting files. To use an empty folder, start a new transfer.")
                                }
                        }
                        // Retry copies only what is missing, so it comes first.
                        if offersRecovery && reconnectAction == .retry {
                            recoveryButton(for: record)
                                #if os(iOS)
                                .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                                #endif
                        }
                        Button { refresh() } label: {
                            Text("Check again")
                                #if os(iOS)
                                .frame(maxWidth: .infinity, alignment: canRetry || offersRecovery ? .center : .leading)
                                #endif
                        }
                        .disabled(isBusy)
                        #if os(iOS)
                        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
                        #endif
                    }
                    Section("Locations") {
                        ForEach(locations, id: \.index) { location in
                            locationLayout {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(location.title, systemImage: location.index == 0 ? "sdcard" : "externaldrive")
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.secondary)
                                        .accessibilityAddTraits(.isHeader)
                                    Text(TransferOutcomePresentation.destinationLabel(location.url))
                                        .font(.headline)
                                        .fixedSize(horizontal: false, vertical: true)
                                    #if os(iOS)
                                    DisclosureGroup("Full path") {
                                        pathText(location.url)
                                    }
                                    .font(.subheadline)
                                    .accessibilityHint("Show the saved path for \(location.title)")
                                    #else
                                    pathText(location.url)
                                    #endif
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                if stale == nil && isBusy {
                                    ProgressView().controlSize(.small)
                                } else if stale == nil || reconnectAction == .checkAgain {
                                    Label("Status unavailable", systemImage: "exclamationmark.triangle")
                                        .font(.callout)
                                        .foregroundStyle(ResultStatusTone.warning.color)
                                        .labelStyle(.titleAndIcon)
                                } else if stale?.contains(location.index) == true && !location.identityCanBeConfirmed {
                                    Label("Cannot reconnect", systemImage: "exclamationmark.triangle")
                                        .font(.callout)
                                        .foregroundStyle(ResultStatusTone.warning.color)
                                        .labelStyle(.titleAndIcon)
                                } else if stale?.contains(location.index) == true {
                                    Button("Choose original folder…") {
                                        pickingIndex = location.index
                                        showingPicker = true
                                    }
                                    .disabled(isBusy)
                                    .buttonStyle(.bordered)
                                    .accessibilityLabel("Choose folder for \(location.title)")
                                    .modifier(TouchTarget())
                                } else {
                                    Label("Connected", systemImage: "checkmark.circle.fill")
                                        .font(.callout)
                                        .foregroundStyle(NonVerificationSuccessPresentation.tone.color)
                                        .labelStyle(.titleAndIcon)
                                }
                            }
                        }
                    }
                } else {
                    Section {
                        Text("This transfer is no longer in history.")
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Reconnect folders")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #else
            .formStyle(.grouped)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.disabled(retrying) }
            }
            .interactiveDismissDisabled(retrying)
            .fileImporter(isPresented: $showingPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
                guard let index = pickingIndex else { return }
                pickingIndex = nil
                switch result {
                case .success(let urls):
                    if let url = urls.first { refresh(reconnecting: (index, url)) }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled {
                        accessError = error.localizedDescription
                    }
                }
            }
            .onAppear {
                // Returning from the picker must not cancel a reconnect it just started.
                // A picker or retry error stays visible until an explicit check.
                guard accessError == nil, !retrying, !showingPicker else { return }
                if accessTask?.isCancelled == true || (accessTask == nil && checkedRevision == nil) { refresh() }
            }
            .onDisappear {
                accessTask?.cancel()
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 560, minHeight: 440)
        #endif
    }

    // A Form lays out a Label's icon in a separate gutter.
    // Keep the title centered inside the button itself.
    private func mainActionLabel(_ title: String) -> some View {
        Text(title)
            #if os(iOS)
            .fontWeight(.semibold)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, minHeight: 34)
            #endif
    }

    private func recoveryMessage(for record: LocalTransferRecord) -> String {
        let steps = "Keep the original connected. BitMatch will check the saved portion, copy the entire selection into new folders and verify it. Each drive needs space for another full copy. The old folders stay untouched."
        guard let notice = TransferLibraryPresentation.recoveryKeepsCardNotice(for: record, in: journal.records) else { return steps }
        return steps + " " + notice
    }

    private func pathText(_ url: URL) -> some View {
        Text(url.path)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
    }

    private func recoveryButton(for record: LocalTransferRecord) -> some View {
        Button { confirmingRecovery = true } label: { mainActionLabel("Recover in new folders…") }
            .disabled(isBusy || showingPicker || accessError != nil)
            .confirmationDialog("Make another full backup on every drive?",
                                isPresented: $confirmingRecovery, titleVisibility: .visible) {
                Button("Recover in new folders") { retry(conflictReviewed: true, recoverInNewFolders: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text(recoveryMessage(for: record))
            }
    }

    private func retry(conflictReviewed: Bool = false, recoverInNewFolders: Bool = false) {
        guard !isBusy, !showingPicker, accessError == nil, let reviewedRevision = checkedRevision,
              recoverInNewFolders ? offersRecovery : reconnectAction == (conflictReviewed ? .reviewConflict : .retry) else { return }
        retrying = true
        accessTask = Task { @MainActor in
            defer { retrying = false; accessTask = nil }
            let admitted = await coordinator.retryTransferPrepared(recordID, reviewedRevision: reviewedRevision,
                                                                    recoverInNewFolders: recoverInNewFolders)
            guard !Task.isCancelled else { return }
            guard admitted != nil else {
                stale = nil
                checkedRevision = nil
                accessError = coordinator.takeRetryRefusal() ?? "Couldn’t retry this transfer. Check the folders again."
                return
            }
            onRetryAdmitted()
            dismiss()
        }
    }

    private func refresh(reconnecting pick: (index: Int, url: URL)? = nil) {
        guard !retrying else { return }
        accessTask?.cancel()
        let request = UUID()
        requestGeneration = request
        stale = nil
        checkedRevision = nil
        accessError = nil
        let scoped = pick?.url.startAccessingSecurityScopedResource() == true
        accessTask = Task { @MainActor in
            defer {
                if requestGeneration == request { accessTask = nil }
            }
            if let pick {
                // Keep this pick's grant through its durable write. Release it before
                // checking that the saved bookmarks work without the picker.
                defer { if scoped { pick.url.stopAccessingSecurityScopedResource() } }
                do {
                    try await coordinator.reauthorizeTransferPrepared(
                        recordID, resourceIndex: pick.index, url: pick.url
                    )
                } catch {
                    guard !Task.isCancelled, requestGeneration == request else { return }
                    accessError = "Could not reconnect this folder. \(error.localizedDescription)"
                    // Recheck the original bookmarks so the user can choose
                    // again immediately after picking a different folder.
                }
            }
            guard !Task.isCancelled, requestGeneration == request else { return }
            do {
                let revision = record?.revision ?? 0
                let result = try await coordinator.reauthorizationStatusPrepared(id: recordID)
                guard !Task.isCancelled, requestGeneration == request else { return }
                guard revision == (record?.revision ?? 0) else {
                    accessError = "This transfer changed. Check the folders again."
                    return
                }
                checkedRevision = revision
                stale = result
            } catch {
                guard !Task.isCancelled, requestGeneration == request else { return }
                accessError = "Could not check folder access. \(error.localizedDescription)"
            }
        }
    }
}

private struct TransferDiagnosticsDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Kept inside expanded transfer details on every platform.
struct TransferRecoveryDetails: View {
    let record: LocalTransferRecord
    let history: [LocalTransferRecord]

    private var isRecovery: Bool {
        record.retryOf != nil || record.results.contains(where: \.wasReused)
            || [.interrupted, .cancelled, .failed, .issues].contains(record.state)
    }

    var body: some View {
        if isRecovery {
            let summaries = TransferRecoverySummary.make(record)
            VStack(alignment: .leading, spacing: 8) {
                if let previousID = record.retryOf {
                    if let previous = history.first(where: { $0.id == previousID }) {
                        Text("Retry of \(previous.createdAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text("Retry · previous attempt no longer in history")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                ForEach(summaries) { summary in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(summary.title).font(.subheadline.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        if let note = summary.reviewNote {
                            Label(note, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        }
                        if let advice = summary.recoveryAdvice {
                            Label(advice, systemImage: "exclamationmark.triangle")
                                .font(.callout)
                                .labelStyle(.titleAndIcon)
                        }
                        Text("Verified: \(summary.reused) reused · \(summary.copied) copied")
                        if summary.unverified > 0 {
                            if summary.reviewNote == nil { Text("\(summary.unverified) copied, unverified") }
                            else { Text("\(summary.unverified) unverified") }
                        }
                        Text("\(summary.failed) failed · \(summary.pending.map(String.init) ?? "—") pending")
                        if summary.excluded > 0 { Text("\(summary.excluded) excluded") }
                        if summary.skipped > 0 {
                            Text("\(summary.skipped) Finder view \(summary.skipped == 1 ? "file" : "files") skipped")
                        }
                    }
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
                }
                if summaries.contains(where: { $0.pending == nil || ($0.pending ?? 0) > 0 }) {
                    Text(summaries.contains(where: { $0.pending == nil })
                         ? "Pending files have no saved result. A dash means the pending count can’t be confirmed."
                         : "Pending files have no saved result.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}


/// Keep the all-backups wall rate and active device writes visually separate.
struct TransferMeasurementsView: View {
    let record: LocalTransferRecord

    var body: some View {
        let writes = TransferHistoryMetrics.activeWrites(record)
        VStack(alignment: .leading, spacing: 9) {
            metrics(TransferHistoryMetrics.make(record))
            Text("File counts include exclusions. A dash means no measurement was saved.")
                .font(.caption).foregroundStyle(.secondary)
            if !writes.isEmpty {
                Divider().padding(.vertical, 3)
                Label("Active write speed", systemImage: "externaldrive")
                    .font(.subheadline.weight(.semibold))
                metrics(writes)
                Text("Each speed includes file flushes and excludes time spent waiting for other drives.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(12)
        .background(WorkflowPanel())
        .textSelection(.enabled)
    }

    private func metrics(_ items: [TransferHistoryMetric]) -> some View {
        ForEach(items) { item in
            let title = Text(item.title).foregroundStyle(.secondary)
            let value = Text(item.value).fontWeight(.medium).monospacedDigit()
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    title.fixedSize()
                    Spacer(minLength: 0)
                    value.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    title
                    value
                }
            }
            .font(.callout)
            .accessibilityElement(children: .combine)
        }
    }
}

/// A message above the History list, always shown in full.
struct HistoryMessage: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle")
            .fixedSize(horizontal: false, vertical: true)
            // macOS asks for the height at no width to find the window's
            // smallest size. One letter to a line, that is thousands of points.
            .frame(minWidth: 260, alignment: .leading)
    }
}
