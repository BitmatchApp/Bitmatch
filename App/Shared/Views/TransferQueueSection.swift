import SwiftUI
import Accessibility
import UniformTypeIdentifiers
import BitMatchEngine

/// One journal-backed transfer list rendered directly below Setup on every
/// platform. Platform-only capabilities are injected: iOS can offer its Files
/// importer, while only macOS supplies an eject action and transition context.
struct TransferQueueSection: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject private var progress: LiveProgressFeed
    @ObservedObject private var stateService: OperationStateService
    @ObservedObject private var background: IOSBackgroundTaskService
    @State private var expandedIDs: Set<UUID> = []
    @State private var showsAllWaiting = false
    @State private var showsOlderReceipts = false
    @State private var selectedWaitingID: UUID?
    @State private var heroID: UUID?
    @State private var editTask: Task<Void, Never>?
    @State private var retryTask: Task<Void, Never>?
    @State private var confirmingCancel = false
    @State private var errorMessage: String?
    @State private var ejectFailures = QueueEjectFailures()
    @State private var alertError: String?
    @State private var pendingRemoval: QueueSessionRow?
    @State private var exportDocument: TransferHistoryDocument?
    @State private var exportType = UTType.json
    @State private var showingExporter = false
    @State private var copiedSummary: CopiedSummary?

    private struct CopiedSummary {
        let token = UUID()
        let rowID: UUID
        let text: String
    }

    @State private var choosingSource = false
    @FocusState private var focusedWaitingID: UUID?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hiddenQueueRowID) private var hiddenQueueRowID
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize
    @Environment(\.colorSchemeContrast) private var accessibilityContrast
    /// Rows playing the commit flash right now; see `playCommit(for:)`.
    @State private var commitFlashIDs: Set<UUID> = []
    @State private var commitTasks: [UUID: Task<Void, Never>] = [:]
    @State private var hoveredRowID: UUID?
    #if os(macOS)
    /// iPad and iPhone speak results from `MobileQueueState` instead, because
    /// this list is in a sheet there.
    @State private var resultAnnouncements = QueueResultAnnouncements()
    #endif

    private let offersAddCard: Bool
    private let showsHeaderTitle: Bool
    private let hasPinnedTransferControls: Bool
    private let ejectSource: ((UUID) async -> String?)?
    private let transferTransitionContext: QueueTransferTransitionContext?

    init(
        coordinator: SharedAppCoordinator,
        offersAddCard: Bool = false,
        showsHeaderTitle: Bool = true,
        hasPinnedTransferControls: Bool = false,
        initiallyExpandedIDs: Set<UUID> = [],
        ejectSource: ((UUID) async -> String?)? = nil,
        transferTransitionContext: QueueTransferTransitionContext? = nil
    ) {
        self.coordinator = coordinator
        self.offersAddCard = offersAddCard
        self.showsHeaderTitle = showsHeaderTitle
        self.hasPinnedTransferControls = hasPinnedTransferControls
        _expandedIDs = State(initialValue: initiallyExpandedIDs)
        self.ejectSource = ejectSource
        self.transferTransitionContext = transferTransitionContext
        _progress = ObservedObject(wrappedValue: coordinator.liveProgress)
        _stateService = ObservedObject(wrappedValue: coordinator.stateService)
        _background = ObservedObject(wrappedValue: IOSBackgroundTaskService.shared)
    }

    var body: some View {
        let presentation = coordinator.queuePresentation
        Group {
            if !presentation.rows.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    if presentation.pausedCardID != nil {
                        QueuePauseBanner(
                            presentation: presentation,
                            isReviewed: presentation.pausedCardID.map(coordinator.reviewedQueueAttentionIDs.contains) ?? false
                        )
                    }
                    header(presentation)
                    if let reason = stopReason(presentation) {
                        Text(reason)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    queueRunningNotice(presentation)
                    rows(presentation.rows)
                    addCardButton(presentation)
                    ForEach(ejectFailures.lines(in: presentation.rows), id: \.self) { line in
                        Text(line).font(.caption).foregroundStyle(CardSafetyTint.red.color)
                    }
                    if let errorMessage {
                        Text(errorMessage).font(.caption).foregroundStyle(CardSafetyTint.red.color)
                    }
                }
                .alert(
                    pendingRemoval.flatMap(QueueSessionPresentation.removeConfirmation(for:))?.title
                        ?? "Remove from the queue?",
                    isPresented: Binding(get: { pendingRemoval != nil }, set: { if !$0 { pendingRemoval = nil } }),
                    presenting: pendingRemoval
                ) { row in
                    Button("Remove", role: .destructive) { confirmRemove(row.id) }
                    Button("Cancel", role: .cancel) {}
                } message: { row in
                    if let confirmation = QueueSessionPresentation.removeConfirmation(for: row) {
                        Text(confirmation.message)
                    }
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.primary.opacity(0.03))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.primary.opacity(0.08)))
                )
                .transition(
                    reduceMotion
                        ? .opacity
                        : .move(edge: .top)
                            .combined(with: .scale(scale: 0.96, anchor: .top))
                            .combined(with: .opacity)
                )
            }
        }
        .animation(
            reduceMotion ? nil : Motion.settle,
            value: presentation.rows.map(\.id)
        )
        .onChange(of: presentation.rows.map(QueueRowTransitionState.init)) { oldRows, _ in
            handleRowChanges(from: oldRows, to: presentation.rows)
        }
        .onReceive(coordinator.$autoEjectFailure.compactMap { $0 }.receive(on: RunLoop.main)) { message in
            errorMessage = message
            coordinator.clearAutoEjectFailure()
        }
        .onReceive(coordinator.$addCardFailure.compactMap { $0 }.receive(on: RunLoop.main)) { message in
            errorMessage = message
            coordinator.clearAddCardFailure()
        }
        #if os(macOS)
        .onReceive(VolumeMonitorService.shared.$connectedVolumes.receive(on: RunLoop.main)) { volumes in
            let ids = Set(volumes.compactMap(\.volumeID))
            guard ids != ejectFailures.connectedVolumeIDs else { return }
            ejectFailures.updateConnectedVolumes(ids)
        }
        #endif
        #if os(iOS)
        // iPadOS and iOS don't report a card being connected, so look for one.
        .task(id: scenePhase == .active && coordinator.isWaitingForPulledCard) {
            guard scenePhase == .active, coordinator.isWaitingForPulledCard else { return }
            while !Task.isCancelled {
                coordinator.checkReturnedCards()
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
        #endif
        .onChange(of: reduceMotion) { _, reduced in
            if reduced { cancelCommitEffects() }
        }
        .task(id: copiedSummary?.token) {
            guard let token = copiedSummary?.token else { return }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, copiedSummary?.token == token else { return }
            copiedSummary = nil
        }
        .onDisappear {
            copiedSummary = nil
            retryTask?.cancel()
            cancelCommitEffects()
        }
        .fileImporter(
            isPresented: $choosingSource,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false,
            onCompletion: addCard
        )
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: exportType,
            defaultFilename: "BitMatch-transfer"
        ) { result in
            if case .failure(let error) = result { errorMessage = error.localizedDescription }
        }
        .alert(
            "Couldn't do that",
            isPresented: Binding(get: { alertError != nil }, set: { if !$0 { alertError = nil } }),
            presenting: alertError
        ) { _ in
            Button("OK") {}
        } message: { Text($0) }
    }

    @ViewBuilder
    private func header(_ presentation: QueueSessionPresentation) -> some View {
        if showsHeaderTitle {
            #if os(macOS)
            headerRow(presentation)
            #else
            ViewThatFits(in: .horizontal) {
                headerRow(presentation)
                VStack(alignment: .leading, spacing: 8) {
                    headerTitle(presentation)
                    HStack(spacing: 8) {
                        Spacer(minLength: 0)
                        headerActions(presentation)
                    }
                }
                .controlSize(.large)
            }
            #endif
        } else {
            HStack(spacing: 8) {
                if !presentation.tally.queueHeaderText.isEmpty {
                    tallyText(presentation.tally.queueHeaderText).font(.callout)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                }
                Spacer(minLength: 0)
                headerActions(presentation)
            }
            #if os(iOS)
            .controlSize(.large)
            #endif
        }
    }

    private func headerRow(_ presentation: QueueSessionPresentation) -> some View {
        HStack(alignment: .firstTextBaseline) {
            headerTitle(presentation)
            Spacer()
            headerActions(presentation)
        }
    }

    private func headerTitle(_ presentation: QueueSessionPresentation) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Transfers").font(.headline).accessibilityAddTraits(.isHeader)
                if !presentation.tally.queueHeaderText.isEmpty {
                    tallyText(presentation.tally.queueHeaderText).font(.callout)
                        .lineLimit(textSize.isAccessibilitySize ? nil : 2)
                }
            }
            if let detail = presentation.headerDetail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// "2 safe to erase · 1 to review · 1 didn't copy", with the states that matter in colour.
    private func tallyText(_ text: String) -> Text {
        var result = Text("")
        for (index, part) in text.components(separatedBy: " \u{00B7} ").enumerated() {
            let color: Color = QueueTally.headerTint(for: part)?
                .color(scheme: scheme, increasedContrast: false) ?? .secondary
            result = result + Text(index == 0 ? part : " \u{00B7} " + part).foregroundColor(color)
        }
        return result
    }

    @ViewBuilder
    private func headerActions(_ presentation: QueueSessionPresentation) -> some View {
        if presentation.showsClearFinished {
            Button { coordinator.clearFinishedQueueRows() } label: {
                #if os(macOS)
                Label("Clear finished", systemImage: "xmark.circle")
                    .labelStyle(.titleAndIcon)
                    .font(.callout)
                #else
                Text("Clear finished")
                    .font(.subheadline)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                #endif
            }
            .buttonStyle(.borderless)
            .help("Remove finished rows from this list. They remain in History.")
            .accessibilityHint("Removes finished transfers from this list and keeps them in History.")
        }
        if !coordinator.queueIsRunning,
           QueueCommandPolicy.showsResume(
            hasSessionStarted: coordinator.canResumeQueue,
            waitingCount: presentation.rows.filter(\.isEditable).count,
            pausedRecordID: coordinator.queuePausedRecordID,
            reviewedIDs: coordinator.reviewedQueueAttentionIDs
           ) {
            #if os(macOS)
            Button("Resume queue") { coordinator.resumeQueue() }
                .controlSize(.small)
                .disabled(!coordinator.queueRunCommandEnabled)
            #else
            Button("Resume queue") { coordinator.resumeQueue() }
                .controlSize(.large)
                .disabled(!coordinator.queueRunCommandEnabled)
            #endif
        }
    }

    private func stopReason(_ presentation: QueueSessionPresentation) -> String? {
        let pausedID = coordinator.queuePausedRecordID
        return QueueCommandPolicy.stopReason(
            message: coordinator.queueMessage,
            queueIsRunning: coordinator.queueIsRunning,
            waitingCount: presentation.rows.filter(\.isEditable).count,
            pausedRecordID: pausedID,
            pausedSummary: pausedID.flatMap { id in coordinator.transferJournal.records.first { $0.id == id }?.summary },
            reviewedIDs: coordinator.reviewedQueueAttentionIDs
        )
    }

    @ViewBuilder
    private func rows(_ rows: [QueueSessionRow]) -> some View {
        let editing = [coordinator.editingSetupTransferID, focusedWaitingID].compactMap { $0 }
        let display = TransferQueueDisplay(rows: rows, pausedID: coordinator.queuePausedRecordID,
            expanded: showsAllWaiting, showsOlder: showsOlderReceipts,
            keepVisible: expandedIDs.union(editing))
        #if os(macOS)
        VStack(spacing: 8) { queueItems(display) }
            .animation(reduceMotion ? nil : Motion.settle, value: display.visible.map(\.id))
        #else
        // A large queue still scrolls lazily when the operator opens all cards.
        LazyVStack(spacing: 8) { queueItems(display) }
            .animation(reduceMotion ? nil : Motion.quick, value: display.visible.map(\.id))
        #endif
    }

    @ViewBuilder
    private func queueItems(_ display: TransferQueueDisplay) -> some View {
        ForEach(display.visible) { row in
            if display.middleCount > 0 && row.id == display.waiting.last?.id {
                queueDisclosure(
                    showsAllWaiting ? "Show fewer queued cards" : "\(display.middleCount) more queued before this card",
                    symbol: showsAllWaiting ? "chevron.up" : "ellipsis",
                    expanded: $showsAllWaiting
                )
            }
            transferItem(row, rows: display.waiting)
        }
        if display.olderCount > 0 {
            queueDisclosure(
                showsOlderReceipts ? "Hide earlier results" : "Earlier results (\(display.olderCount))",
                symbol: showsOlderReceipts ? "chevron.up" : "chevron.down",
                expanded: $showsOlderReceipts
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func queueDisclosure(_ title: String, symbol: String, expanded: Binding<Bool>) -> some View {
        Button {
            expanded.wrappedValue.toggle()
        } label: {
            Label(title, systemImage: symbol)
                #if os(iOS)
                .font(.subheadline.weight(.medium))
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
                #endif
        }
        #if os(macOS)
        .controlSize(.small)
        #else
        .buttonStyle(.borderless)
        #endif
        .accessibilityValue(expanded.wrappedValue ? "Expanded" : "Collapsed")
    }

    private func transferItem(_ row: QueueSessionRow, rows: [QueueSessionRow]) -> some View {
        Group {
            if row.isEditable { reorderableWaitingRow(row, rows: rows) }
            else { transferRow(row) }
        }
        .opacity(hiddenQueueRowID == row.id ? 0 : 1)
        .allowsHitTesting(hiddenQueueRowID != row.id)
        .background {
            GeometryReader { proxy in
                Color.clear.preference(
                    key: QueueRowFramesKey.self,
                    value: [row.id: proxy.frame(in: .named(QueueFlightSpace.name))]
                )
            }
        }
    }

    private func reorderableWaitingRow(_ row: QueueSessionRow, rows: [QueueSessionRow]) -> some View {
        let position = rows.firstIndex(where: { $0.id == row.id }).map { $0 + 1 }
        return transferRow(row, waitingPosition: position)
            .focusable()
            .focused($focusedWaitingID, equals: row.id)
            .draggable(row.id.uuidString)
            .dropDestination(for: String.self) { values, _ in
                guard let value = values.first, let draggedID = UUID(uuidString: value) else { return false }
                return moveWaitingCard(draggedID, to: row.id, rows: rows)
            }
            .onKeyPress(.upArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.contains(.option) else { return .ignored }
                moveWaitingCard(row.id, offset: -1, rows: rows)
                return .handled
            }
            .onKeyPress(.downArrow, phases: [.down, .repeat]) { press in
                guard press.modifiers.contains(.option) else { return .ignored }
                moveWaitingCard(row.id, offset: 1, rows: rows)
                return .handled
            }
            .onKeyPress(.delete) {
                remove(row.id)
                return .handled
            }
            .accessibilityAction(named: "Move up") { moveWaitingCard(row.id, offset: -1, rows: rows) }
            .accessibilityAction(named: "Move down") { moveWaitingCard(row.id, offset: 1, rows: rows) }
            .accessibilityAction(named: "Edit") { edit(row.id) }
            .accessibilityAction(named: "Remove from queue") { remove(row.id) }
    }

    private func transferRow(_ row: QueueSessionRow, waitingPosition: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            collapsedRow(row, waitingPosition: waitingPosition)
            #if os(macOS)
            if let notice = coordinator.paraShootNotices[row.id] {
                Text(notice)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 8)
            }
            #endif
            if row.isFinished {
                FinishedQueueRowExpansion(
                    isExpanded: expandedIDs.contains(row.id),
                    reduceMotion: reduceMotion
                ) {
                    // Measure the receipt as one unit, including its divider.
                    VStack(alignment: .leading, spacing: 0) {
                        Divider().padding(.horizontal, Spacing.row)
                        VStack(alignment: .leading, spacing: Spacing.row) { expandedContent(row) }
                            .padding(Spacing.row)
                    }
                }
            } else if expandedIDs.contains(row.id) {
                Divider().padding(.horizontal, 10)
                expandedContent(row)
                    .padding(12)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .opacity.combined(with: .move(edge: .top))
                    )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.container).fill(baseColor(for: row)))
        .overlay {
            // Commit flash: green over the row, settling back to the plain
            // surface so the pill stays the only persistent green.
            if row.showsSafeHero && !reduceMotion {
                RoundedRectangle(cornerRadius: Radius.container)
                    .fill(CardSafetyTint.green.color.opacity(commitFlashIDs.contains(row.id) ? 0.09 : 0))
                    .animation(.easeOut(duration: commitFlashIDs.contains(row.id)
                        ? Motion.commitFlashDuration : Motion.commitSettleDuration), value: commitFlashIDs.contains(row.id))
                    .transition(.identity)
                    .allowsHitTesting(false)
            }
        }
        .overlay {
            // Hover only brightens the surface; the row never lifts.
            RoundedRectangle(cornerRadius: Radius.container)
                .fill(Color.primary.opacity(hoveredRowID == row.id ? 0.03 : 0))
                .animation(reduceMotion ? nil : Motion.quick, value: hoveredRowID == row.id)
                .allowsHitTesting(false)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Radius.container).strokeBorder(borderColor(for: row))
                .allowsHitTesting(false)
        }
        .overlay(alignment: .leading) { attentionEdge(for: row).allowsHitTesting(false) }
        .clipShape(RoundedRectangle(cornerRadius: Radius.container))
        #if os(macOS)
        .onHover { hovering in
            hoveredRowID = hovering ? row.id : (hoveredRowID == row.id ? nil : hoveredRowID)
        }
        #endif
        .accessibilityElement(children: .contain)
    }

    private func collapsedRow(_ row: QueueSessionRow, waitingPosition: Int?) -> some View {
        let detail = row.isRunning
            ? row.runningDetail(progress: progress.progress, live: liveProgressPresentation)
            : nil
        let showsReceipt = expandedIDs.contains(row.id) && row.showsSafeHero
            && row.outcome?.destinations.count == row.destinationNames.count
        let meta = detail?.metaLine ?? row.metaLine(destinationsShownBelow: showsReceipt, waitingPosition: waitingPosition)
        let showMeta = !row.isFinished || !expandedIDs.contains(row.id) || row.cause == nil
        return VStack(alignment: .leading, spacing: 5) {
            if coordinator.editingSetupTransferID == row.id {
                Spacer(minLength: 0).frame(maxWidth: .infinity, minHeight: 30)
            } else {
                QueueRowContent(row: row, metaLine: showMeta ? meta : "", showsReceipt: showsReceipt,
                                detail: detail, headline: headline(row)) {
                    rowControls(row)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 46)
        .background {
            // The header strip is the progress bar; when the row expands,
            // the fill stays here and becomes the hero's background.
            if row.isRunning {
                RowProgressFill(
                    fraction: row.progressFraction ?? 0,
                    isVerifying: isVerifying(row)
                )
                .equatable()
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { selectOrExpand(row) }
        .contextMenu { rowMenuItems(row) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            row.isFinished && row.cause != nil ? row.accessibilityStatus :
                (row.isFinished ? row.accessibilityStatus : "\(detail?.title ?? row.queueLabel), \(row.cardName)")
                    + ", " + meta.replacingOccurrences(of: " · ", with: ", ")
        )
        .accessibilityValue(row.isFinished
            ? (expandedIDs.contains(row.id) ? "Expanded" : "Collapsed")
            : runningAccessibilityValue(row, detail: detail))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { selectOrExpand(row) }
        .accessibilityActions { rowAccessibilityActions(row) }
    }

    private func isVerifying(_ row: QueueSessionRow) -> Bool {
        if case .verifying = row.safetyState { return true }
        return false
    }

    private func runningAccessibilityValue(_ row: QueueSessionRow, detail: RunningRowDetail?) -> String {
        guard row.isRunning, let fraction = row.progressFraction else { return "" }
        let percent = Int((min(max(fraction, 0), 1) * 100).rounded(.down))
        return ["\(percent)%", detail?.timeAndRate?.replacingOccurrences(of: " · ", with: ", ")]
            .compactMap { $0 }.joined(separator: ", ")
    }

    private var menuHitSize: CGFloat {
        #if os(iOS)
        44
        #else
        24
        #endif
    }

    private enum RowPrimary { case pause, resume, eject, review, retry, markReviewed }

    /// A paused card is settled for the user even while its journal record is
    /// still `.running`: it can be reviewed, skipped or removed.
    private func isLive(_ row: QueueSessionRow) -> Bool {
        row.isRunning && !isPaused(row)
    }

    /// A displayed row is already in the queue presentation. Reading the
    /// paused record ID here avoids rebuilding every row for each row's actions.
    private func isPaused(_ row: QueueSessionRow) -> Bool {
        coordinator.queuePausedRecordID == row.id
    }

    private func primary(for row: QueueSessionRow, accessibility: Bool = false) -> RowPrimary? {
        if isLive(row) {
            // The control is already pinned on screen. Keep the VoiceOver
            // action on the row too, so it doesn't require moving focus.
            guard accessibility || !hasPinnedTransferControls else { return nil }
            #if os(macOS)
            if !accessibility && expandedIDs.contains(row.id) { return nil }
            #endif
            switch liveProgressPresentation.controls.primary {
            case .some(.pause): return .pause
            case .some(.resume): return .resume
            case .none: return nil
            }
        }
        switch row.action {
        case .some(.eject):
            guard QueueEjectPolicy.canOfferEject(row: row, platformSupportsEject: ejectSource != nil),
                  !expandedIDs.contains(row.id) else { return nil }
            return .eject
        case .some(.review):
            guard expandedIDs.contains(row.id) else { return row.offersRetry ? .retry : .review }
            // Disclosure alone never acknowledges an issue. After an explicit
            // review, leave the warning visible and give Retry the emphasis.
            return coordinator.reviewedQueueAttentionIDs.contains(row.id) ? nil : .markReviewed
        default: return nil
        }
    }

    private func runPrimary(_ kind: RowPrimary, for row: QueueSessionRow) {
        switch kind {
        case .pause: Task { await coordinator.pauseOperation() }
        case .resume: Task { await coordinator.resumeOperation() }
        case .eject: eject(row.id)
        case .markReviewed: coordinator.markQueueTransferReviewed(row.id)
        case .retry: retry(row.id)
        case .review:
            coordinator.markQueueTransferReviewed(row.id)
            expand(row.id)
        }
    }

    private func primaryName(_ kind: RowPrimary) -> String {
        switch kind {
        case .pause: "Pause"
        case .resume: "Resume"
        case .eject: "Eject"
        case .review: "Review"
        case .retry: "Retry"
        case .markReviewed: "Mark reviewed"
        }
    }

    /// One primary button, then the menu. Everything else lives in the menu.
    private func rowControls(_ row: QueueSessionRow) -> some View {
        HStack(spacing: 6) {
            if let kind = primary(for: row) {
                switch kind {
                case .review:
                    Button(primaryName(kind)) { runPrimary(kind, for: row) }
                        .buttonStyle(.borderedProminent)
                case .retry:
                    Button(primaryName(kind)) { runPrimary(kind, for: row) }
                        .buttonStyle(.borderedProminent)
                        .disabled(retryTask != nil)
                        .modifier(AttentionGlow())
                        .accessibilityLabel("Retry \(row.cardName)")
                case .eject:
                    Button(primaryName(kind)) { runPrimary(kind, for: row) }
                        .buttonStyle(.bordered)
                        .accessibilityLabel("Eject \(row.cardName)")
                case .markReviewed, .pause, .resume:
                    Button(primaryName(kind)) { runPrimary(kind, for: row) }
                        .buttonStyle(.bordered)
                }
            } else if ejectSource != nil {
                EjectProgressLabel(action: row.action)
            }
            if !isLive(row) {
                Menu {
                    rowMenuItems(row)
                } label: {
                    Group {
                        if justCopied(row) && !expandedIDs.contains(row.id) {
                            Image(systemName: "doc.on.clipboard")
                        } else {
                            Text("\u{22EF}").font(.title3.weight(.semibold))
                        }
                    }
                    .frame(minWidth: menuHitSize, minHeight: menuHitSize)
                    .contentShape(Rectangle())
                    .accessibilityLabel("More actions for \(row.cardName)")
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
            }
            if !row.isEditable { expandButton(row) }
        }
        #if os(iOS)
        .controlSize(.large)
        #endif
    }

    @ViewBuilder
    private func rowMenuItems(_ row: QueueSessionRow) -> some View {
        if isPaused(row) {
            Button("Skip and continue") { coordinator.skipPausedCardAndContinue(row.id) }
        }
        if row.isEditable {
            Button("Edit") { edit(row.id) }
                .disabled(editTask != nil)
            Button("Move to top") { moveToTop(row.id) }
        }
        if row.isFinished {
            Button("Copy Summary", systemImage: "doc.on.doc") { copySummary(row.id) }
            if row.outcome?.canExport == true {
                Menu("Export Report", systemImage: "square.and.arrow.up") { reportFormats(row.id) }
            }
            Divider()
        }
        if !isLive(row) {
            Button("Remove from queue", role: .destructive) { requestRemove(row) }
        }
    }

    /// The row reads as one element, so its buttons are offered as actions.
    /// Waiting rows get Edit and Remove from their reorderable wrapper.
    @ViewBuilder
    private func rowAccessibilityActions(_ row: QueueSessionRow) -> some View {
        if let kind = primary(for: row, accessibility: true) {
            Button(primaryName(kind)) { runPrimary(kind, for: row) }
        }
        if isPaused(row) {
            Button("Skip and continue") { coordinator.skipPausedCardAndContinue(row.id) }
        }
        if row.isFinished {
            Button("Copy Summary") { copySummary(row.id) }
        }
        if !isLive(row) && !row.isEditable {
            Button("Remove from queue") { requestRemove(row) }
        }
        if row.isFinished, let outcome = row.outcome, outcome.canExport {
            Button("Export JSON report") { export(row.id, asCSV: false) }
            Button("Export CSV results") { export(row.id, asCSV: true) }
        }
        if !row.isEditable {
            Button(expandedIDs.contains(row.id) ? "Collapse" : "Expand") { toggleExpanded(row.id) }
        }
    }

    private func expandButton(_ row: QueueSessionRow) -> some View {
        Button { toggleExpanded(row.id) } label: {
            #if os(macOS)
            Image(systemName: expandedIDs.contains(row.id) ? "chevron.up" : "chevron.down")
                .frame(width: 24, height: 24)
            #else
            Image(systemName: expandedIDs.contains(row.id) ? "chevron.up" : "chevron.down")
                .frame(width: 44, height: 44)
            #endif
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expandedIDs.contains(row.id) ? "Collapse \(row.cardName)" : "Expand \(row.cardName)")
    }

    private func selectOrExpand(_ row: QueueSessionRow) {
        if row.isEditable {
            selectedWaitingID = row.id
            focusedWaitingID = row.id
        } else {
            toggleExpanded(row.id)
        }
    }

    private var headlineFont: Font { .headline }

    /// Carries the composer flight's matched geometry.
    @ViewBuilder
    private func headline(_ row: QueueSessionRow) -> some View {
        let text = Text(row.cardName)
            .font(headlineFont)
            .lineLimit(textSize.isAccessibilitySize ? nil : 1).truncationMode(.middle)
            .frame(maxWidth: .infinity, alignment: .leading)
        if let transferTransitionContext {
            if reduceMotion {
                text.transition(.opacity)
            } else {
                text.matchedGeometryEffect(
                    id: transferTransitionContext.activeID.wrappedValue == row.id
                        ? AnyHashable("composer-transfer")
                        : AnyHashable(row.id),
                    in: transferTransitionContext.namespace
                )
            }
        } else {
            text
        }
    }

    @ViewBuilder
    private func queueRunningNotice(_ presentation: QueueSessionPresentation) -> some View {
        #if os(iOS)
        if let note = QueueRunningNoticePolicy.sectionNote(
            isRunning: presentation.rows.contains(where: \.isRunning),
            isMobile: true,
            progress: liveProgressPresentation,
            showsExpandedRunningProgress: presentation.rows.contains { $0.isRunning && expandedIDs.contains($0.id) }
        ) {
            Label(note.text, systemImage: note.symbol)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
        }
        #endif
    }

    @ViewBuilder
    private func expandedContent(_ row: QueueSessionRow) -> some View {
        if row.isRunning {
            ProgressScreen(
                presentation: liveProgressPresentation,
                actions: ProgressActions(
                    pause: { Task { await coordinator.pauseOperation() } },
                    resume: { Task { await coordinator.resumeOperation() } },
                    cancel: { coordinator.cancelOperation() }
                ),
                confirmingCancel: $confirmingCancel
            )
        } else if let outcome = row.outcome {
            finishedDetails(row, outcome: outcome)
        }
        if row.isFinished, let record = coordinator.transferJournal.records.first(where: { $0.id == row.id }) {
            DisclosureGroup("Verification details") {
                let scope = VerificationScopeEvidence(record: record)
                VStack(alignment: .leading, spacing: 6) {
                    Text(scope.selectedModeLine)
                    Text(scope.recordedResultsLine)
                    if let exclusion = scope.exclusionLine { Text(exclusion) }
                    if let skip = TransferCompletion.finderMetadataSkipSummary(results: record.results, skipsProven: TransferJournal.finderMetadataSkipsProven(record)) { Text(skip) }
                    if let setting = scope.finderViewFilesSettingLine { Text(setting) }
                }
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                if row.selectedFilesVerified {
                    TransferRecoveryDetails(record: record, history: coordinator.transferJournal.records)
                }
            }
            .font(.caption)
            if !row.selectedFilesVerified {
                TransferRecoveryDetails(record: record, history: coordinator.transferJournal.records)
            }
        }
    }

    private var liveProgressPresentation: TransferProgressPresentation {
        // These observed services publish independently of the coordinator.
        // Reading them here keeps pause/resume and the iOS background-time
        // line live while a row remains collapsed.
        _ = stateService.currentState
        _ = background.isInBackground
        _ = background.backgroundTimeRemainingSeconds
        return TransferProgressPresentation.make(coordinator: coordinator)
    }

    private func finishedDetails(_ row: QueueSessionRow, outcome: TransferOutcomePresentation) -> some View {
        VStack(alignment: .leading, spacing: Spacing.row) {
            if row.showsSafeHero {
                SafeTransferHero(outcome: outcome, animate: heroID == row.id && !reduceMotion && scenePhase == .active)
            } else {
                VStack(alignment: .leading, spacing: Spacing.xs) {
                    Text(outcome.verdict.detail)
                        .font(.callout.weight(.medium))
                    if let cause = row.cause, !outcome.verdict.detail.localizedCaseInsensitiveContains(cause) {
                        Label(cause, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(outcome.tint.color(scheme: scheme, increasedContrast: false))
                    }
                    if let guidance = outcome.bannerGuidance {
                        Text(guidance).font(.callout.weight(.semibold))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityElement(children: .combine)
            }
            ForEach(outcome.advisoryLines, id: \.self) { advisory in
                WarningLabel(text: advisory)
                    .font(.callout)
            }
            ForEach(outcome.clipFailureLines, id: \.self) { issue in
                Label(issue, systemImage: "film")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !outcome.destinations.isEmpty {
                VStack(alignment: .leading, spacing: Spacing.small) {
                    ForEach(outcome.destinations) { destination in
                        destinationLine(destination)
                    }
                }
                .padding(Spacing.row)
                .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: Radius.control))
            }
            finishedActions(row, outcome: outcome)
        }
    }

    private func destinationLine(_ destination: OutcomeDestinationLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Spacing.small) {
            Image(systemName: destination.needsAttention ? "exclamationmark.triangle" : "externaldrive")
                .foregroundStyle(destination.needsAttention
                    ? CardSafetyTint.amber.color(scheme: scheme, increasedContrast: false) : Color.secondary)
                .accessibilityHidden(true)
            let title = Text(destination.title).font(.subheadline.weight(.semibold))
            let detail = Text(destination.detail).font(.callout).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: Spacing.row) {
                    title.fixedSize()
                    Spacer(minLength: 0)
                    detail.fixedSize()
                }
                VStack(alignment: .leading, spacing: 2) {
                    title
                    detail
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func finishedActions(_ row: QueueSessionRow, outcome: TransferOutcomePresentation) -> some View {
        #if os(iOS)
        VStack(alignment: .leading, spacing: Spacing.small) {
            finishedPrimaryAction(row, outcome: outcome)
            reportActions(row, outcome: outcome)
        }
        .frame(maxWidth: 360, alignment: .leading)
        #else
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.small) {
                finishedPrimaryAction(row, outcome: outcome)
                reportButtons(row, outcome: outcome)
            }
            .fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: Spacing.small) {
                finishedPrimaryAction(row, outcome: outcome)
                reportActions(row, outcome: outcome)
            }
        }
        #endif
    }

    @ViewBuilder
    private func finishedPrimaryAction(_ row: QueueSessionRow, outcome: TransferOutcomePresentation) -> some View {
        #if os(macOS)
        if QueueEjectPolicy.canOfferEject(
            row: row,
            platformSupportsEject: ejectSource != nil
        ) {
            Button("Eject") { eject(row.id) }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("Eject \(row.cardName)")
        } else if ejectSource != nil {
            EjectProgressLabel(action: row.action)
        }
        #endif
        if outcome.canRetry, outcome.safetyState != .safeToErase {
            Button { retry(row.id) } label: {
                Text("Retry")
                    #if os(iOS)
                    .frame(maxWidth: .infinity)
                    #endif
            }
            .buttonStyle(.borderedProminent)
            .disabled(retryTask != nil)
            #if os(iOS)
            .controlSize(.large)
            #endif
        }
    }

    private func reportActions(_ row: QueueSessionRow, outcome: TransferOutcomePresentation) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Spacing.small) { reportButtons(row, outcome: outcome) }
            VStack(alignment: .leading, spacing: Spacing.small) { reportButtons(row, outcome: outcome) }
        }
    }

    @ViewBuilder
    private func reportButtons(_ row: QueueSessionRow, outcome: TransferOutcomePresentation) -> some View {
        if outcome.canExport {
            Menu {
                reportFormats(row.id)
            } label: {
                receiptLabel("Export Report", symbol: "square.and.arrow.up")
            }
            #if os(macOS)
            .menuStyle(.button)
            #else
            .buttonStyle(.borderless)
            #endif
            .accessibilityHint("Choose JSON or CSV")
        }
        Button { copySummary(row.id) } label: {
            ZStack {
                // Keep the control and its neighbours still during confirmation.
                receiptLabel("Copy Summary", symbol: "doc.on.doc").opacity(justCopied(row) ? 0 : 1)
                if justCopied(row) {
                    receiptLabel("Copied", symbol: "checkmark")
                }
            }
        }
        .accessibilityLabel("Copy Summary")
        .help("Copy the transfer summary to the clipboard")
        #if os(macOS)
        .buttonStyle(.bordered)
        #else
        .buttonStyle(.borderless)
        #endif
    }

    @ViewBuilder
    private func addCardButton(_ presentation: QueueSessionPresentation) -> some View {
        if offersAddCard && !presentation.showsQueueSummary {
            Button { choosingSource = true } label: {
                Label("Add card", systemImage: "plus")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(!canAddCard || coordinator.isAddingInlineCard)
            .accessibilityHint("Choose another card to run with the current destinations")
        }
    }

    private var queueTemplate: LocalTransferRecord? {
        coordinator.runningOneTimeTransfer
            ?? coordinator.transferJournal.records.first(where: {
                coordinator.queueSessionRecordIDs.contains($0.id) && $0.projectID == nil
            })
    }

    private var queueDestinations: [URL] {
        queueTemplate?.destinations.map(\.url) ?? coordinator.destinationURLs
    }

    private var canAddCard: Bool {
        ActiveQueuePresentation.canAddCard(
            isOperationInProgress: coordinator.runningOneTimeTransfer != nil,
            queueIsRunning: coordinator.queueIsRunning,
            destinationCount: queueDestinations.count
        )
    }

    private func addCard(_ result: Result<[URL], Error>) {
        do {
            guard let source = try result.get().first else { return }
            // Keep the queue's transfer settings fixed while the worker prepares
            // the selected source and destination identities.
            let destinations = queueDestinations
            let mode = queueTemplate?.verificationMode ?? coordinator.verificationMode
            let mhl = queueTemplate?.generateASCMHL ?? coordinator.generateASCMHL
            coordinator.addInlineCard(source: source, destinations: destinations,
                                      verificationMode: mode, generateASCMHL: mhl)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func baseColor(for row: QueueSessionRow) -> Color {
        // Only problems tint a finished row; a safe card stays on the plain surface.
        if row.isFinished {
            return row.statusTint == .green ? Color.primary.opacity(0.025) : row.statusTint.color.opacity(0.08)
        }
        if selectedWaitingID == row.id { return Color.accentColor.opacity(0.08) }
        return Color.primary.opacity(0.025)
    }

    private func borderColor(for row: QueueSessionRow) -> Color {
        row.isFinished && row.statusTint != .green ? row.statusTint.color.opacity(0.28) : Color.primary.opacity(0.07)
    }

    @ViewBuilder
    private func attentionEdge(for row: QueueSessionRow) -> some View {
        switch row.isNeutralResult ? CardSafetyState.safeToErase : row.safetyState {
        case .needsAttention, .interrupted:
            // Increase Contrast widens the edge from 4 pt to 6 pt.
            AttentionEdge(
                color: CardSafetyTint.amber.color,
                width: accessibilityContrast == .increased ? 6 : 4
            )
        case .failed:
            AttentionEdge(color: CardSafetyTint.red.color, width: 6)
        default:
            EmptyView()
        }
    }

    private func toggleExpanded(_ id: UUID) {
        if heroID == id { heroID = nil }
        let update = {
            if expandedIDs.contains(id) { expandedIDs.remove(id) }
            else { expandedIDs.insert(id) }
        }
        if reduceMotion { update() }
        else { withAnimation(Motion.settle, update) }
    }

    private func expand(_ id: UUID) {
        if reduceMotion { expandedIDs.insert(id) }
        else { withAnimation(Motion.settle) { _ = expandedIDs.insert(id) } }
    }

    /// The commit choreography plays only for a row that lands while it is
    /// on screen and the app is frontmost; otherwise the row simply takes
    /// its final state. Finishes stagger by 120 ms, capped at three. No
    /// Eject lockout: the button is live from the same state change.
    private func playCommit(for ids: [UUID]) {
        guard scenePhase == .active, !reduceMotion else { return }
        for (index, id) in ids.prefix(Motion.commitStaggerCap).enumerated() {
            commitTasks[id]?.cancel()
            commitTasks[id] = Task { @MainActor in
                try? await Task.sleep(for: .seconds(Double(index) * Motion.commitStagger))
                guard !Task.isCancelled else { return }
                commitFlashIDs.insert(id)
                try? await Task.sleep(for: .seconds(Motion.commitSettleDuration))
                guard !Task.isCancelled else { return }
                commitFlashIDs.remove(id)
                commitTasks[id] = nil
            }
        }
    }

    private func cancelCommitEffects() {
        commitTasks.values.forEach { $0.cancel() }
        commitTasks.removeAll()
        commitFlashIDs.removeAll()
    }

    #if os(macOS)
    private func announceResults(from oldRows: [QueueRowTransitionState], to newRows: [QueueSessionRow]) {
        let results = resultAnnouncements.update(previous: oldRows, current: newRows)
        // The window already says "Cancelled" for these.
        let cancelled: Set<UUID> = results.finished.isEmpty ? [] : Set(
            coordinator.transferJournal.records.lazy.filter { $0.state == .cancelled }.map(\.id))
        let spoken = QueueResultAnnouncements.Results(
            safe: results.safe, finished: results.finished.filter { !cancelled.contains($0.id) })
        // One message, so the second result cannot cut off the first.
        let text = [spoken.safeText, spoken.finishedText].compactMap { $0 }.joined(separator: ". ")
        guard !text.isEmpty else { return }
        AccessibilityNotification.Announcement(text).post()
    }
    #endif

    private func handleRowChanges(from oldRows: [QueueRowTransitionState], to newRows: [QueueSessionRow]) {
        #if os(macOS)
        announceResults(from: oldRows, to: newRows)
        #endif
        let newlySafeIDs = newRows.compactMap { row -> UUID? in
            // A recheck can restore the display after a reconnect. It must
            // never replay completion effects.
            guard row.showsSafeHero,
                  oldRows.first(where: { $0.id == row.id })?.isFinished != true
            else { return nil }
            return row.id
        }
        // Retiring a verdict also retires any staggered colour or ring.
        // Keep the details open so the operator can see the new warning.
        let safeIDs = Set(newRows.filter(\.showsSafeHero).map(\.id))
        for id in Array(commitTasks.keys) where !safeIDs.contains(id) {
            commitTasks.removeValue(forKey: id)?.cancel()
            commitFlashIDs.remove(id)
        }
        if let heroID, !safeIDs.contains(heroID) { self.heroID = nil }
        if let heroID, newRows.contains(where: { $0.id != heroID && $0.isRunning }) {
            toggleExpanded(heroID)
        }
        playCommit(for: newlySafeIDs)
        for row in newRows where newlySafeIDs.contains(row.id) {
            if QueueHeroPolicy.shouldExpand(
                row: row, wasSafe: false,
                otherCardIsRunning: newRows.contains { $0.id != row.id && $0.isRunning }
            ) {
                // No timer. A result stays readable until closed or the next
                // transfer starts. Leave manually opened details alone.
                if !expandedIDs.contains(row.id) { heroID = row.id }
                expand(row.id)
            }
        }
    }

    private func remove(_ id: UUID) { perform { try coordinator.removeQueuedTransfer(id) } }
    private func removeFinished(_ id: UUID) { perform { try coordinator.removeFinishedQueueRow(id) } }
    private func edit(_ id: UUID) {
        guard editTask == nil else { return }
        let previousEditingID = coordinator.editingSetupTransferID
        editTask = Task { @MainActor in
            defer { editTask = nil }
            do {
                try await coordinator.editSetupTransferPrepared(id: id)
                errorMessage = nil
                transferTransitionContext?.performCompleted?(
                    reduceMotion,
                    previousEditingID,
                    id
                )
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
    private func retry(_ id: UUID) {
        guard retryTask == nil else { return }
        retryTask = Task { @MainActor in
            defer { retryTask = nil }
            let retryID = await coordinator.retryTransferPrepared(id)
            guard !Task.isCancelled else { return }
            if retryID == nil { alertError = coordinator.takeRetryRefusal() }
        }
    }
    private func removePausedCard(_ id: UUID) { perform { try coordinator.removePausedCardFromQueue(id) } }

    /// Asks first unless the card is safe to erase (or still waiting, with nothing copied).
    private func requestRemove(_ row: QueueSessionRow) {
        if !row.isEditable, QueueSessionPresentation.removeConfirmation(for: row) != nil {
            pendingRemoval = row
        } else {
            removeFromList(row)
        }
    }

    /// The alert holds a snapshot; act on the live row, and do nothing if it
    /// is gone or has started running since the question was asked.
    private func confirmRemove(_ id: UUID) {
        pendingRemoval = nil
        guard let live = coordinator.queuePresentation.rows.first(where: { $0.id == id }),
              !isLive(live) else { return }
        removeFromList(live)
    }

    private func removeFromList(_ row: QueueSessionRow) {
        if isPaused(row) { removePausedCard(row.id) }
        else if row.isFinished { removeFinished(row.id) }
        else if row.isEditable { remove(row.id) }
    }

    private func moveToTop(_ id: UUID) {
        perform { try coordinator.moveQueuedTransferToTop(id) }
        selectedWaitingID = id
        focusedWaitingID = id
    }

    private func perform(_ action: () throws -> Void) {
        do { try action(); errorMessage = nil; alertError = nil }
        catch { alertError = error.localizedDescription }
    }

    private func moveWaitingCard(_ id: UUID, offset: Int, rows: [QueueSessionRow]) {
        let waiting = rows.filter(\.isEditable)
        guard let index = waiting.firstIndex(where: { $0.id == id }) else { return }
        let destination = index + offset
        guard waiting.indices.contains(destination) else { return }
        showsAllWaiting = true
        perform { try coordinator.moveQueuedTransfer(id: id, to: destination) }
        selectedWaitingID = id
        focusedWaitingID = id
    }

    @discardableResult
    private func moveWaitingCard(_ id: UUID, to targetID: UUID, rows: [QueueSessionRow]) -> Bool {
        let waiting = rows.filter(\.isEditable)
        guard let destination = waiting.firstIndex(where: { $0.id == targetID }),
              waiting.contains(where: { $0.id == id }) else { return false }
        do {
            try coordinator.moveQueuedTransfer(id: id, to: destination)
            showsAllWaiting = true
            errorMessage = nil
            selectedWaitingID = id
            focusedWaitingID = id
            return true
        } catch {
            errorMessage = error.localizedDescription
            return false
        }
    }

    private func eject(_ id: UUID) {
        guard let ejectSource,
              let row = coordinator.queuePresentation.rows.first(where: { $0.id == id }),
              QueueEjectPolicy.canOfferEject(row: row, platformSupportsEject: true)
        else { return }
        ejectFailures.begin(
            id, volumeID: coordinator.transferJournal.records.first(where: { $0.id == id })?.source.volumeID
        )
        Task { if let error = await ejectSource(id) { ejectFailures.record(error, for: id) } }
    }

    @ViewBuilder
    private func receiptLabel(_ title: LocalizedStringKey, symbol: String) -> some View {
        #if os(macOS)
        Label(title, systemImage: symbol).labelStyle(.titleAndIcon)
        #else
        HStack(spacing: 4) {
            Image(systemName: symbol).imageScale(.small).accessibilityHidden(true)
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
        .font(.subheadline.weight(.medium))
        .foregroundStyle(WorkflowColor.accent(scheme))
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Color.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: Radius.container))
        .contentShape(Rectangle())
        #endif
    }

    @ViewBuilder
    private func reportFormats(_ id: UUID) -> some View {
        Button("JSON report") { export(id, asCSV: false) }
        Button("CSV results") { export(id, asCSV: true) }
    }

    private func justCopied(_ row: QueueSessionRow) -> Bool {
        copiedSummary?.rowID == row.id && copiedSummary?.text == row.copySummary
    }

    private func copySummary(_ id: UUID) {
        guard let text = coordinator.queuePresentation.finishedSummary(for: id) else {
            alertError = "This transfer is no longer in the finished list."
            return
        }
        guard TransferSummaryPasteboard.copy(text) else {
            copiedSummary = nil
            alertError = "Couldn’t copy the summary. Try again."
            return
        }
        copiedSummary = CopiedSummary(rowID: id, text: text)
        AccessibilityNotification.Announcement("Summary copied").post()
    }

    private func export(_ id: UUID, asCSV: Bool) {
        guard let record = coordinator.transferJournal.records.first(where: { $0.id == id }) else {
            errorMessage = "The transfer record is no longer available."
            return
        }
        do {
            exportDocument = try coordinator.transferJournal.historyDocument(for: record, asCSV: asCSV)
            exportType = asCSV ? .commaSeparatedText : .json
            showingExporter = true
        } catch { errorMessage = error.localizedDescription }
    }
}

/// Finished details stay laid out while collapsed so expansion and collapse
/// animate the same known height. Running progress remains conditional, so a
/// collapsed live row does no extra work when progress publishes.
private struct FinishedQueueRowExpansion<Content: View>: View {
    let isExpanded: Bool
    let reduceMotion: Bool
    private let content: Content
    @State private var naturalHeight: CGFloat = 0

    init(
        isExpanded: Bool,
        reduceMotion: Bool,
        @ViewBuilder content: () -> Content
    ) {
        self.isExpanded = isExpanded
        self.reduceMotion = reduceMotion
        self.content = content()
    }

    @ViewBuilder
    var body: some View {
        if reduceMotion {
            if isExpanded {
                content.transition(.identity)
            }
        } else {
            content
                .fixedSize(horizontal: false, vertical: true)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { height in
                    naturalHeight = height
                }
                .frame(height: isExpanded ? naturalHeight : 0, alignment: .top)
                .opacity(isExpanded ? 1 : 0)
                .clipped()
                .allowsHitTesting(isExpanded)
                .disabled(!isExpanded)
                .accessibilityHidden(!isExpanded)
        }
    }
}

/// Where a card is after Eject: unmounting, safe to pull, or gone from the
/// reader. Shown in place of the Eject button at the button's width so the
/// row does not reflow. Nothing renders where the platform cannot eject.
private struct EjectProgressLabel: View {
    let action: QueueRowAction?

    var body: some View {
        switch action {
        case .some(.ejecting):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                label("Ejecting\u{2026}")
            }
        case .some(.ejected): label("Ejected \u{00B7} safe to remove")
        case .some(.removed): label("Removed")
        default: EmptyView()
        }
    }

    private func label(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary)
            .frame(minWidth: 72, alignment: .trailing)
    }
}

/// The attention edge grows in over 150 ms when a row starts needing a
/// decision. No sweep, no wiggle: the fill has already stopped.
private struct AttentionEdge: View {
    let color: Color
    let width: CGFloat
    @State private var grown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Rectangle()
            .fill(color)
            .frame(width: reduceMotion || grown ? width : 0)
            .onAppear {
                withAnimation(reduceMotion ? nil : Motion.attention) { grown = true }
            }
            .accessibilityHidden(true)
    }
}

struct SafeTransferHero: View {
    let outcome: TransferOutcomePresentation
    let animate: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var closesRing = false

    var body: some View {
        let green = CardSafetyTint.green.color(scheme: scheme, increasedContrast: false)
        HStack(alignment: .center, spacing: Spacing.row) {
            if !textSize.isAccessibilitySize {
                ZStack {
                    Circle().stroke(green.opacity(0.18), lineWidth: 3)
                    Circle()
                        .trim(from: 0, to: !animate || closesRing ? 1 : 0.06)
                        .stroke(green, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Image(systemName: "checkmark").font(.headline.bold()).foregroundStyle(green)
                }
                .frame(width: 38, height: 38)
                .accessibilityHidden(true)
            }
            Text(outcome.heroSubtitle)
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear {
            // Closed either way: `animate` can turn true later, when the
            // window comes to the front, and must not reopen the ring.
            withAnimation(animate ? Motion.commitRing(reduceMotion: false) : nil) { closesRing = true }
        }
        .accessibilityAddTraits(.isHeader)
    }
}

extension CardSafetyTint {
    var color: Color {
        switch self {
        case .gray: .gray
        case .blue: .blue
        case .green: .green
        case .amber: .orange
        case .red: .red
        }
    }
}

/// One amber line that says which card the queue stopped at. Review, Skip and
/// Remove live on that card's row.
struct QueuePauseBanner: View {
    let presentation: QueueSessionPresentation
    var isReviewed = false

    var body: some View {
        if let text = presentation.pauseStripText(isReviewed: isReviewed) {
            Text(text)
                .font(.callout.weight(.medium))
                .lineLimit(2)
                .truncationMode(.middle)
                .help(text)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(CardSafetyTint.amber.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

/// Draws the eye to a button that has just become the next step: a few soft
/// pulses, then a steady glow. With Reduce Motion it is steady from the start.
struct AttentionGlow: ViewModifier {
    @State private var isDim = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .shadow(color: .accentColor.opacity(isDim ? 0.15 : 0.7), radius: 7)
            .task {
                guard !reduceMotion else { return }
                for _ in 0..<4 {
                    for dim in [true, false] {
                        withAnimation(.easeInOut(duration: 0.6)) { isDim = dim }
                        do { try await Task.sleep(for: .milliseconds(600)) } catch { isDim = false; return }
                    }
                }
            }
    }
}
