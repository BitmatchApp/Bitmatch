import SwiftUI

/// Pass stable references through the setup tree. Updating the transfer
/// percentage should not invalidate the pickers via a new closure.
struct MobileQueueAdmission: Equatable {
    let state: MobileQueueState
    let coordinator: SharedAppCoordinator

    @MainActor func callAsFunction(_ id: UUID) {
        state.didAdmit(id, rows: coordinator.queuePresentation.rows)
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.state === rhs.state && lhs.coordinator === rhs.coordinator
    }
}

extension EnvironmentValues {
    @Entry var mobileQueueAdmission: MobileQueueAdmission? = nil
}

@MainActor
final class MobileQueueState: ObservableObject {
    @Published var showingQueue = false
    @Published var detent: PresentationDetent = .medium
    @Published private(set) var flashedSafeRecordID: UUID?
    @Published private(set) var addedCardID: UUID?
    private var admissionTask: Task<Void, Never>?

    /// Only the local commit callback triggers this cue. Restoration, progress
    /// refreshes and changes to the order never impersonate a new admission.
    func didAdmit(_ id: UUID, rows: [QueueSessionRow]) {
        guard let row = rows.first(where: { $0.id == id && $0.isEditable }) else { return }
        admissionTask?.cancel()
        addedCardID = id
        AccessibilityNotification.Announcement("\(row.cardName) queued").post()
        admissionTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self?.addedCardID == id else { return }
            self?.addedCardID = nil
        }
    }
    @Published private(set) var acknowledgedAttention: Set<QueueAttentionToken> = []
    @Published private(set) var successFeedbackCount = 0
    @Published private(set) var warningFeedbackCount = 0
    @Published private(set) var errorFeedbackCount = 0
    private var flashTask: Task<Void, Never>?
    private var announcedSafeIDs: Set<UUID> = []

    func openQueue(rows: [QueueSessionRow], expanded: Bool = false) {
        guard !showingQueue, !rows.isEmpty else { return }
        // Choose once per opening. A finishing card must not yank a sheet
        // down when the operator is scrolling or reviewing a receipt.
        detent = expanded || rows.count > 1 ? .large : .medium
        acknowledgedAttention.formUnion(QueueAccessoryPresentation.attentionTokens(in: rows))
        showingQueue = true
    }

    func update(previousRows: [QueueSessionRow], currentRows: [QueueSessionRow]) {
        if let id = addedCardID, !currentRows.contains(where: { $0.id == id && $0.isEditable }) {
            admissionTask?.cancel()
            addedCardID = nil
        }
        if currentRows.isEmpty { showingQueue = false }
        acknowledgedAttention = QueueAccessoryPresentation.reconciledAcknowledgements(
            acknowledgedAttention,
            with: currentRows
        )
        showSafeFlash(previousRows: previousRows, currentRows: currentRows)
        announceProblems(previousRows: previousRows, currentRows: currentRows)
    }

    private func announceProblems(previousRows: [QueueSessionRow], currentRows: [QueueSessionRow]) {
        // A restored row, a normal eject and a pending recheck are quiet.
        // Speak the actual result once, including a later withdrawn claim.
        let eligible = Set(previousRows.lazy.filter {
            !$0.isFinished || $0.safetyState == .safeToErase || $0.liveHold == .rechecking
        }.map(\.id))
        let finished = currentRows.filter {
            eligible.contains($0.id) && $0.isFinished && $0.liveHold == nil && $0.safetyState != .safeToErase
        }
        guard !finished.isEmpty else { return }
        if finished.contains(where: { $0.safetyState == .failed || $0.safetyState == .interrupted }) {
            errorFeedbackCount += 1
        } else if finished.contains(where: { !$0.selectedFilesVerified }) {
            warningFeedbackCount += 1
        }
        AccessibilityNotification.Announcement(finished.map(\.accessibilityStatus).joined(separator: ". ")).post()
    }

    private func showSafeFlash(previousRows: [QueueSessionRow], currentRows: [QueueSessionRow]) {
        // Refreshing an existing verification can hide the claim and bring
        // it back. That is not another completed transfer.
        announcedSafeIDs.formUnion(previousRows.filter { $0.safetyState == .safeToErase }.map(\.id))
        announcedSafeIDs.formIntersection(currentRows.map(\.id))
        if let id = flashedSafeRecordID, !currentRows.contains(where: { $0.id == id && QueueAccessoryPresentation.canAnnounceSafe($0, among: currentRows) }) {
            flashTask?.cancel()
            flashedSafeRecordID = nil
        }
        let newlySafe = currentRows.filter { $0.safetyState == .safeToErase && !announcedSafeIDs.contains($0.id) }
        announcedSafeIDs.formUnion(newlySafe.map(\.id))
        // A spoken name alone cannot distinguish two cards named UNTITLED.
        // Suppress ambiguous announcements, even after the other card leaves.
        guard let row = newlySafe.first(where: { candidate in
            QueueAccessoryPresentation.canAnnounceSafe(candidate, among: currentRows)
        }) else { return }
        beginSafeFlash(for: row)
    }

    private func beginSafeFlash(for row: QueueSessionRow) {
        guard flashedSafeRecordID != row.id else { return }
        flashedSafeRecordID = row.id
        successFeedbackCount += 1
        AccessibilityNotification.Announcement(row.cardName + " is safe to erase").post()
        flashTask?.cancel()
        flashTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled, let self else { return }
            if self.flashedSafeRecordID == row.id {
                self.flashedSafeRecordID = nil
            }
        }
    }
}

/// The height of the compact shell's pinned bottom bar. A `safeAreaInset`
/// applied around a `NavigationStack` does not reach the scroll view inside
/// it, so the content pads itself by this much (see `PhoneContentView`).
private struct CompactBottomBarHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}
extension EnvironmentValues {
    var compactBottomBarHeight: CGFloat {
        get { self[CompactBottomBarHeightKey.self] }
        set { self[CompactBottomBarHeightKey.self] = newValue }
    }
}

struct MobileQueuePresentation<Content: View>: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @ObservedObject var state: MobileQueueState
    @ObservedObject private var progress: LiveProgressFeed
    @ObservedObject private var background: IOSBackgroundTaskService
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var bottomBarHeight: CGFloat = 0
    private let content: Content
    private let showsTransferActions: Bool

    init(
        coordinator: SharedAppCoordinator,
        state: MobileQueueState,
        showsTransferActions: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.coordinator = coordinator
        self.state = state
        self.showsTransferActions = showsTransferActions
        _progress = ObservedObject(wrappedValue: coordinator.liveProgress)
        _background = ObservedObject(wrappedValue: IOSBackgroundTaskService.shared)
        self.content = content()
    }

    var body: some View {
        let status = accessory
        let showsStatus = status.isVisible
        return content
            .environment(\.compactBottomBarHeight, bottomBarHeight)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    if showsStatus {
                        QueueAccessoryButton(
                            presentation: status,
                            reduceMotion: reduceMotion,
                            successEffectValue: state.successFeedbackCount,
                            action: openQueue
                        )
                        .frame(maxWidth: 640)
                        .frame(maxWidth: .infinity)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(.bar)
                        .transition(reduceMotion
                            ? .opacity
                            : .move(edge: .bottom).combined(with: .opacity))
                    }
                    if showsTransferActions {
                        MobileTransferActionBar(coordinator: coordinator,
                            showsRunningContext: !showsStatus || status.attentionRecordID != nil)
                    }
                }
                // Reserve the same inset under the sheet. Removing these
                // controls would shift the scrolled setup page on dismissal.
                .opacity(state.showingQueue ? 0 : 1)
                .allowsHitTesting(!state.showingQueue)
                .accessibilityHidden(state.showingQueue)
                .transformEnvironment(\.workflowActionBoundsObserver) { observer in
                    if state.showingQueue { observer = nil }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.height
                } action: { newHeight in
                    bottomBarHeight = newHeight
                }
            }
            .animation(
                reduceMotion ? .easeInOut(duration: 0.15) : .snappy(duration: 0.28),
                value: showsStatus
            )
            .sensoryFeedback(.success, trigger: state.successFeedbackCount)
            .sensoryFeedback(.warning, trigger: state.warningFeedbackCount)
            .sensoryFeedback(.error, trigger: state.errorFeedbackCount)
            .onChange(of: coordinator.editingSetupTransferID) { _, id in
                if id != nil { state.showingQueue = false }
            }
            .environment(\.mobileQueueAdmission, MobileQueueAdmission(state: state, coordinator: coordinator))
    }

    private var accessory: QueueAccessoryPresentation {
        let live = TransferProgressPresentation.make(coordinator: coordinator)
        let keepOpen = live.deviceNotes.first {
            $0.text == TransferProgressPresentation.iOSBackgroundLimit
        }?.text
        return QueueAccessoryPresentation.make(
            queue: coordinator.queuePresentation,
            timeRemaining: live.timeRemaining,
            isPaused: live.phase == .paused,
            waitingForProgress: live.waitingForProgress,
            backgroundMessage: keepOpen,
            flashedSafeRecordID: state.flashedSafeRecordID,
            addedCardID: state.addedCardID,
            liveTitle: live.title,
            acknowledgedAttention: state.acknowledgedAttention,
            isQueueRunning: coordinator.queueIsRunning
        )
    }

    private func openQueue() {
        state.openQueue(rows: coordinator.queuePresentation.rows, expanded: typeSize.isAccessibilitySize)
    }
}

private struct QueueAccessoryButton: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var typeSize
    let presentation: QueueAccessoryPresentation
    let reduceMotion: Bool
    let successEffectValue: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 10) {
                    if !typeSize.isAccessibilitySize {
                        statusIcon
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(tint)
                            .frame(width: 28)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(presentation.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(typeSize.isAccessibilitySize ? 2 : 1)
                            .truncationMode(.middle)
                        if !typeSize.isAccessibilitySize {
                            detailLine
                        }
                    }
                    Spacer(minLength: 0)
                    if !typeSize.isAccessibilitySize, let percent = presentation.activePercent {
                        Text(percent)
                            .font(.headline.monospacedDigit())
                            .foregroundStyle(tint)
                            .fixedSize()
                    }
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                }
                if typeSize.isAccessibilitySize {
                    detailLine
                }
                if let message = presentation.backgroundMessage {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, typeSize.isAccessibilitySize ? 0 : 38)
                }
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                // Only the named card drives this fill. Appending another
                // card must never move the current card's progress backwards.
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        tint.opacity(0.1)
                        if let fraction = presentation.progressFraction {
                            tint.opacity(0.22)
                                .frame(width: proxy.size.width * min(1, max(0, fraction)))
                                .animation(reduceMotion ? nil : .linear(duration: 0.3), value: fraction)
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .stroke(tint.opacity(0.24), lineWidth: 1)
            }
        }
        .animation(reduceMotion ? nil : Motion.quick, value: presentation.addedCardName)
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityHint("Opens the transfer queue")
        .accessibilityIdentifier("queue.open")
    }

    // Keep the live detail in layout so the acknowledgement cannot move
    // Pause and Cancel. At large sizes the percentage shares this full line.
    @ViewBuilder
    private var detailLine: some View {
        if let detail = presentation.detail {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if typeSize.isAccessibilitySize, let percent = presentation.activePercent {
                    Text(percent)
                        .font(.caption.weight(.bold).monospacedDigit())
                        .foregroundStyle(tint)
                        .fixedSize()
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .opacity(presentation.addedCardName == nil ? 1 : 0)
                    .overlay(alignment: .leading) {
                        if let added = presentation.addedCardName {
                            Label("\(added) queued", systemImage: "tray.and.arrow.down.fill")
                                .font(.caption.weight(.semibold))
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .id(added)
                                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .clipped()
            }
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if reduceMotion {
            Image(systemName: presentation.symbol)
        } else {
            Image(systemName: presentation.symbol)
                .symbolEffect(.bounce, value: successEffectValue)
        }
    }

    private var tint: Color {
        switch presentation.tone {
        case .safeToErase: CardSafetyTint.green.color(scheme: colorScheme, increasedContrast: false)
        case .warning, .paused: CardSafetyTint.amber.color(scheme: colorScheme, increasedContrast: false)
        case .failure: CardSafetyTint.red.color(scheme: colorScheme, increasedContrast: false)
        case .neutral: .secondary
        case .progress: .accentColor
        }
    }
}
