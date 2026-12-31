// App/ContentView.swift - the Mac window
import SwiftUI
import AppKit
import BitMatchEngine

/// What the window-fit shell remembers between height changes.
private struct WindowFitTracker {
    var lastHeight: CGFloat = 0
    var lastChangeAt = ProcessInfo.processInfo.systemUptime
    var shorterSince: TimeInterval?
    /// Height of the last frame the shell set itself, so only a different
    /// height after a live resize counts as the user's.
    var lastSetHeight: CGFloat = 0
    var userResized = false
    var isLiveResizing = false
    /// Height when the current live resize began.
    var liveResizeStartHeight: CGFloat = 0
    /// True while the shell itself sets a frame, so its own resize
    /// notifications are not mistaken for the user's.
    var isApplyingFrame = false
    var hasFitted = false
    /// Extra height kept at launch; dropped on the first tab or History change.
    var headroom: CGFloat = WindowPresentationPolicy.launchHeadroom
}

private struct MacNoticeHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

@MainActor
private struct MacHostingWindowReader: NSViewRepresentable {
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> WindowCaptureView {
        WindowCaptureView { window = $0 }
    }

    func updateNSView(_ nsView: WindowCaptureView, context: Context) {}

    final class WindowCaptureView: NSView {
        private let capture: (NSWindow?) -> Void

        init(capture: @escaping (NSWindow?) -> Void) {
            self.capture = capture
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            capture(window)
        }
    }
}

/// Owns the Mac app's state for the window's lifetime and hands it to
/// `MacMainView`, which observes each object directly.
struct ContentView: View {
    @StateObject private var environment: MacAppEnvironment

    init(environment: MacAppEnvironment? = nil) {
        _environment = StateObject(wrappedValue: environment ?? MacAppEnvironment.make())
    }

    var body: some View {
        MacMainView(
            coordinator: environment.coordinator
        )
        .macCompanions(environment)
    }
}

struct MacMainView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @EnvironmentObject private var volumeAccess: MacVolumeAccessModel
    @State private var showingTransfers = false
    @State private var isEditingText = false
    @State private var transferToReviewID: UUID?
    @State private var dismissedAttentionIDs: Set<UUID> = []
    
    // Dynamic window height management
    @State private var measuredScrollableContentHeight: CGFloat = 0
    @State private var measuredNoticeHeight: CGFloat = 0
    @State private var measuredActionBarHeight: CGFloat = 0
    @State private var masterReportBar: MasterReportBarRequest?
    @State private var hostingWindow: NSWindow?
    @State private var windowResizeTask: Task<Void, Never>?
    @State private var windowFrameAnimation: Task<Void, Never>?
    @State private var windowFit = WindowFitTracker()
    @State private var queueFlight: MacQueueFlight?
    @State private var flightTarget: CGRect?
    @State private var flightEndTask: Task<Void, Never>?
    @State private var composerFrame: CGRect?
    @State private var pendingFlight: (rowID: UUID, returning: Bool)?
    @State private var scrollTarget: String?
    @State private var hasScrolledSetup = false
    @State private var canScrollWorkspace = false
    @State private var transferOptionsExpanded = false
    @State private var verificationModeExpanded = false
    @State private var showCancelNotice = false
    @State private var showDropRejection = false
    @State private var dropRejectionMessage = ""
    @State private var dropRejectionTask: Task<Void, Never>?
    @Namespace private var queueTransition
    /// Cancel asks once (thesis decision), from the button or ⌘.
    @State private var cancelPrompt = TransferCancelPrompt()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
    @State private var showingExperiments = false
    @Environment(\.openWindow) private var openNewsWindow
    @AppStorage(ExperimentPreferences.invitationKey) private var sawNews = false
    // Closing Welcome makes this window key again. Don't follow it with a
    // second announcement just because the welcome flag has now changed.
    @State private var returningAtLaunch = UserDefaults.standard.bool(forKey: WelcomeGreeting.shownKey)
    @State private var newsWindowActive = false
    private var readyToInvite: Bool {
        !sawNews && !showingExperiments && newsWindowActive && canInvite
    }
    private var canInvite: Bool {
        !showingTransfers && !isEditingText && cancelPrompt.target == nil
            && coordinator.canOfferExperiments
    }
    #endif

    var body: some View {
        configuredMainContentView
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
            .onChange(of: hostingWindow, initial: true) { _, window in
                newsWindowActive = window?.isKeyWindow == true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if note.object as? NSWindow === hostingWindow { newsWindowActive = true }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                if note.object as? NSWindow === hostingWindow { newsWindowActive = false }
            }
            .task(id: readyToInvite) {
                #if DEBUG
                guard !MacUnitTestHost.isRunning() else { return }
                #endif
                guard readyToInvite else { return }
                do { try await Task.sleep(for: WelcomeGreeting.launchDelay) } catch { return }
                guard !Task.isCancelled, readyToInvite, hostingWindow?.isKeyWindow == true,
                      hostingWindow?.attachedSheet == nil else { return }
                if ExperimentPreferences.shared.offerAtLaunch(returning: returningAtLaunch, idle: true) {
                    showingExperiments = true
                }
            }
            .sheet(isPresented: $showingExperiments) { ExperimentSheet() }
            .onChange(of: showingExperiments && !canInvite) { _, busy in
                if busy { showingExperiments = false }
            }
        #endif
    }
    
    private var windowCommandsView: some View {
        let eject: String? = showingTransfers ? nil : menuPresentation.ejectTitle
        return keyboardShortcutsView
            .background(MacHostingWindowReader(window: $hostingWindow).frame(width: 0, height: 0))
            .focusedSceneValue(\.canCancelOperation, coordinator.isOperationInProgress)
            .focusedSceneValue(\.ejectCardTitle, eject)
            .focusedSceneValue(\.canShowTransferHistory, !showingTransfers)
    }

    @ViewBuilder
    private var configuredMainContentView: some View {
        windowCommandsView
            .toolbar { mainToolbar }
            .onAppear {
#if DEBUG
                // The Developer menu's stress test drives this window.
                DevModeManager.shared.attach(coordinator)
                // Screenshot scenario: -BitMatchDemoQueue seeds the real queue.
                // Compiled out of Release; plain launches are unaffected.
                DemoQueueSeeder.seedIfRequested(coordinator: coordinator)
#endif
            }
            .onDisappear { cancelQueueFlight() }
            .onChange(of: coordinator.currentMode) { _, mode in
                guard mode != .copyAndVerify else { return }
                cancelQueueFlight()
            }
            .onChange(of: coordinator.cancellationTargetID) { _, running in
                cancelPrompt.runningChanged(to: running)
            }
            .confirmationDialog(
                TransferProgressPresentation.cancelConfirmationTitle,
                isPresented: Binding(
                    get: { cancelPrompt.isShown(running: coordinator.cancellationTargetID) },
                    set: { if !$0 { cancelPrompt.close() } }
                ),
                titleVisibility: .visible,
                presenting: cancelPrompt.target
            ) { target in
                Button(TransferProgressPresentation.cancelConfirmationAction, role: .destructive) {
                    cancelPrompt.close()
                    coordinator.cancelOperation(ifCurrentTargetID: target, origin: .menu)
                }
                Button(TransferProgressPresentation.cancelKeepAction, role: .cancel) {
                    cancelPrompt.close()
                }
            } message: { _ in
                Text(TransferProgressPresentation.cancelConfirmationMessage)
            }
    }
    
    @ViewBuilder
    private var styledMainContentView: some View {
        mainContentView
            .preferredColorScheme(.dark)
    }
    
    @ViewBuilder
    private var mainContentView: some View {
        ZStack {
            mainContentArea
                .id(contentTransitionID)
                .transition(.opacity)
                .animation(
                    reduceMotion ? nil : Motion.quick,
                    value: contentTransitionID
                )
            // Lightweight toast overlays
            VStack {
                if showCancelNotice {
                    ToastView(
                        icon: "xmark.circle",
                        message: coordinator.currentMode == .compareFolders ? "Check cancelled" : "Transfer cancelled",
                        tint: .red
                    )
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if showDropRejection {
                    ToastView(icon: "exclamationmark.triangle", message: dropRejectionMessage, tint: .orange)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
            }
            .padding(.top, 16)
        }
    }
    
    @ViewBuilder
    private var mainContentArea: some View {
        Group {
            if showingTransfers {
                TransferLibraryView(
                    coordinator: coordinator,
                    journal: coordinator.transferJournal,
                    initialRecordID: transferToReviewID,
                    onBack: closeHistory
                )
            } else {
                VStack(spacing: 0) {
                    // The edge under the toolbar. Without it the scroll view
                    // reaches the window's top and slides under the buttons.
                    VStack(spacing: 0) {
                        noticeRow
                        Rectangle()
                            .fill(Color(nsColor: .separatorColor).opacity(hasScrolledSetup ? 1 : 0))
                            .frame(height: 1)
                            .accessibilityHidden(true)
                    }
                        .background {
                            GeometryReader { proxy in
                                Color.clear.preference(key: MacNoticeHeightKey.self, value: proxy.size.height)
                            }
                        }
                    mainScrollView.clipped()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(darkBackground)
    }
    
    @ViewBuilder
    private var mainScrollView: some View {
        ScrollViewReader { proxy in
            workspace
                .onChange(of: scrollTarget) { _, target in
                    guard let target else { return }
                    withAnimation(reduceMotion ? nil : Motion.quick) {
                        proxy.scrollTo(target, anchor: .top)
                    }
                    scrollTarget = nil
                }
        }
    }

    private var workspace: some View {
        ScrollView {
            VStack(spacing: 24) {
                mainContentSwitch
            }
            .padding(.horizontal, Spacing.gutter)
            .padding(.vertical, Spacing.section)
            .id(QueueFlightSpace.setup)
            .frame(maxWidth: MacWorkflowActionBar.contentWidth)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                guard !showingTransfers else { return }
                measuredScrollableContentHeight = height
                resizeWindowToMeasuredContent()
            }
            .coordinateSpace(name: QueueFlightSpace.name)
            .environment(\.hiddenQueueRowID, queueFlight?.rowID)
            .overlay(alignment: .topLeading) { queueFlightCard }
            .onPreferenceChange(ComposerFrameKey.self) { frame in
                if let frame {
                    composerFrame = frame
                    if queueFlight?.returnsToComposer == true, frame != flightTarget {
                        flightTarget = frame
                        withAnimation(Motion.settle) { queueFlight?.frame = frame }
                    }
                }
            }
            .backgroundPreferenceValue(QueueRowFramesKey.self) { frames in
                // The queue can relayout many times per second. Observe
                // only the one row taking part in a local handoff.
                if let id = pendingFlight?.rowID ?? queueFlight?.rowID {
                    let frame = frames[id]
                    Color.clear
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .task(id: frame) { @MainActor in
                            guard !Task.isCancelled else { return }
                            queueRowFrameChanged(id, frame: frame)
                        }
                        .id(id)
                }
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { cancelQueueFlight() }
            }
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 8
        } action: { _, moved in
            hasScrolledSetup = moved
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            // The container already excludes the toolbar and action bar.
            geometry.contentSize.height > geometry.containerSize.height + 8
        } action: { _, scrollable in
            canScrollWorkspace = scrollable
        }
        // The bar sits outside the scroll content, so the flight's
        // coordinate space and frame preferences are unchanged.
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if !showingTransfers, let bar = actionBar {
                MacWorkflowActionBar(
                    presentation: bar.presentation, action: bar.action, isEditingText: isEditingText,
                    transferSession: coordinator.currentMode == .copyAndVerify ? coordinator : nil,
                    jumpTarget: canScrollWorkspace ? (hasScrolledSetup ? .setup : .transfers) : nil,
                    jump: { scrollTarget = hasScrolledSetup ? QueueFlightSpace.setup : QueueFlightSpace.transfers }
                )
                .focusedSceneValue(\.canStartOperation, canStartFromMenu(bar.presentation))
            }
        }
        .onPreferenceChange(MasterReportBarKey.self) { masterReportBar = $0 }
    }

    /// The current tab's presentation and the action the inline button used
    /// to call. Nil only for a Master Report that has not reported yet.
    private var actionBar: (presentation: WorkflowActionBarPresentation, action: () -> Void)? {
        switch coordinator.currentMode {
        case .copyAndVerify:
            let setup = SetupPresentation.make(coordinator: coordinator)
            let actions = CoordinatorSetupActions.make(
                coordinator: coordinator,
                enqueueSelection: { runSetupAdmission(startBatch: false) },
                startSetupTransfers: { runSetupAdmission(startBatch: true) },
                performQueueTransition: { operation in
                    performQueueTransition(reduceMotion: reduceMotion, operation: operation)
                }
            )
            return (.make(setup: setup), actions.start)
        case .compareFolders:
            return (.make(compare: ComparePresentation.make(coordinator: coordinator)),
                    { ComparePresentation.startIfReady(coordinator) })
        case .masterReport:
            return masterReportBar.map { ($0.presentation, $0.action) }
        }
    }

    private func canStartFromMenu(_ presentation: WorkflowActionBarPresentation) -> Bool {
        HeaderPresentationPolicy.canStartFromMenu(
            mode: coordinator.currentMode, showingHistory: showingTransfers,
            editingText: isEditingText, enabled: presentation.isEnabled
        )
    }

    private func runSetupAdmission(startBatch: Bool) {
        CoordinatorSetupActions.runPreparedAdmission(
            coordinator: coordinator,
            startBatch: startBatch,
            reduceMotion: reduceMotion,
            completed: performCompletedQueueTransition
        )
    }

    // MARK: - Composer to queue flight

    @ViewBuilder
    private var queueFlightCard: some View {
        if let flight = queueFlight {
            MacQueueFlightCard(flight: flight)
                .id(flight.rowID)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private func cancelQueueFlight() {
        flightEndTask?.cancel()
        flightEndTask = nil
        pendingFlight = nil
        flightTarget = nil
        queueFlight = nil
    }

    private func queueRowFrameChanged(_ id: UUID, frame: CGRect?) {
        if let request = pendingFlight, request.rowID == id, let frame, let composerFrame {
            launchQueueFlight(id, from: request.returning ? frame : composerFrame,
                              to: request.returning ? composerFrame : frame, returning: request.returning)
        } else if let flight = queueFlight, flight.rowID == id, !flight.returnsToComposer {
            guard let frame else { cancelQueueFlight(); return }
            if frame != flightTarget {
                flightTarget = frame
                withAnimation(Motion.settle) { queueFlight?.frame = frame }
            }
        }
    }

    /// Only explicit admission or editing starts a handoff. A restored row,
    /// another device's enqueue, a resize or a manual clear never does.
    private func beginQueueFlight(_ id: UUID, returning: Bool) {
        cancelQueueFlight()
        guard !reduceMotion, !showingTransfers, coordinator.currentMode == .copyAndVerify,
              composerFrame != nil else { return }
        pendingFlight = (id, returning)
        flightEndTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            pendingFlight = nil
        }
    }

    private func launchQueueFlight(_ id: UUID, from: CGRect, to: CGRect, returning: Bool) {
        cancelQueueFlight()
        guard !reduceMotion, !from.isEmpty, !to.isEmpty,
              let record = coordinator.transferJournal.records.first(where: { $0.id == id }),
              returning || coordinator.sourceURL == nil else { return }
        flightTarget = to
        let targets = record.destinations.map {
            $0.displayName ?? DestinationIdentityPresentation.title(for: $0.url)
        }
        queueFlight = MacQueueFlight(rowID: id, name: record.title, targets: targets.joined(separator: " + "),
                                     mode: record.verificationMode.rawValue, frame: from, returnsToComposer: returning)
        // Give SwiftUI one frame to install the overlay at its real starting
        // size. Two writes in the admission transaction can skip that frame.
        flightEndTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(16))
            guard !Task.isCancelled, let target = flightTarget else { return }
            withAnimation(Motion.settle) { queueFlight?.frame = target }
            try? await Task.sleep(for: .seconds(Motion.settleDuration))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.quick) { queueFlight = nil }
            flightTarget = nil
        }
    }

    @ViewBuilder
    private var mainContentSwitch: some View {
        modeSpecificView
    }
    
    // MARK: - View Components

    @ToolbarContentBuilder
    private var mainToolbar: some ToolbarContent {
        if showingTransfers {
            ToolbarItem(placement: .navigation) {
                Button(action: closeHistory) {
                    Label("Back", systemImage: "chevron.left")
                }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(coordinator.inspectingBackup)
                .accessibilityHint("Returns to the transfer screen")
            }
        }
        #if BITMATCH_OFFLOAD_PREVIEW || (DEBUG && BITMATCH_EXPERIMENTAL_DIT)
        // A queued card or recovery can suppress automatic presentation for
        // an entire session. Keep the news accessible without clearing work.
        if !sawNews && !showingTransfers && !canInvite && !coordinator.isOperationInProgress {
            ToolbarItem(placement: .navigation) {
                Button { openNewsWindow(id: "transfer-news") } label: {
                    Label("What’s New", systemImage: "sparkles")
                }
                .help("What’s new in BitMatch")
            }
        }
        #endif
        ToolbarItem(placement: .principal) {
            // No segment is highlighted in History, so choosing the current
            // tab there still fires and leaves History.
            Picker("Mode", selection: Binding<AppMode?>(
                get: { showingTransfers ? nil : coordinator.currentMode },
                set: { mode in
                    guard let mode else { return }
                    selectTab(mode)
                }
            )) {
                ForEach(AppMode.allCases) { mode in
                    Text(mode.rawValue).tag(Optional(mode))
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.regular)
            .frame(width: HeaderPresentationPolicy.modePickerWidth)
            .disabled(isModeSwitchLocked)
            .accessibilityLabel("Mode")
        }
        if !showingTransfers {
        // Standard toolbar spacing: no custom frames, padding, or button
        // styles on these items, so the icons sit evenly at system size.
        ToolbarItemGroup(placement: .primaryAction) {
            Button(action: openHistory) {
                Image(systemName: "clock.arrow.circlepath")
            }
            .accessibilityLabel("History")
            .help("Show History (⌘Y)")

            Button { openSettings() } label: {
                Image(systemName: "gearshape")
            }
            .accessibilityLabel("Settings")
            .help("Settings")
        }
        }
    }

    @ViewBuilder
    private var noticeRow: some View {
        if let failure = volumeAccess.shownAutoQueueFailure {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityHidden(true)
                Text(failure.message)
                    .font(.callout)
                    .lineLimit(2)
                    .help(failure.message)
                Spacer(minLength: 8)
                Button { volumeAccess.dismissAutoQueueFailure() } label: {
                    Image(systemName: "xmark")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss queue notice")
                .help("Dismiss")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 2)
            .frame(minHeight: 36)
            .background(.regularMaterial)
            .overlay(alignment: .bottom) { Divider() }
        } else if coordinator.currentMode == .copyAndVerify,
           !coordinator.showsOutcomeSummary,
           let notice = activeAttentionNotice {
            HStack(spacing: 8) {
                Image(systemName: notice.systemImage)
                    .foregroundStyle(notice.tint.color)
                    .accessibilityHidden(true)
                Text(notice.title)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("Review") {
                    transferToReviewID = notice.recordID
                    showingTransfers = true
                }
                .buttonStyle(.bordered)
                .buttonBorderShape(.roundedRectangle(radius: 6))
                Button {
                    dismissedAttentionIDs.insert(notice.recordID)
                    coordinator.dismissAttention(for: notice.recordID)
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss transfer notice")
                .help("Dismiss")
            }
            .padding(.horizontal, 20)
            .frame(height: 36)
            .background(.regularMaterial)
            .overlay(alignment: .bottom) { Divider() }
        } else if coordinator.showsNotificationOffer {
            HStack(spacing: 8) {
                Image(systemName: "bell.badge").accessibilityHidden(true)
                Text(NotificationPermissionPromptPresentation.question)
                    .font(.callout)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(NotificationPermissionPromptPresentation.notNowTitle) {
                    coordinator.declineNotificationsFromPrompt()
                }
                .controlSize(.small)
                Button(NotificationPermissionPromptPresentation.enableTitle) {
                    Task { await coordinator.enableNotificationsFromPrompt() }
                }
                .controlSize(.small)
            }
            .onAppear { coordinator.notificationOfferAppeared() }
            .padding(.horizontal, 20)
            .frame(height: 36)
            .background(.regularMaterial)
            .overlay(alignment: .bottom) { Divider() }
        } else if !coordinator.isOperationInProgress && !coordinator.queueIsRunning
            && !coordinator.showsOutcomeSummary && coordinator.showsServerUploadNotice {
            HStack(spacing: 8) {
                Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(ServerUploadRetirement.sentence)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(ServerUploadRetirement.dismissTitle) { coordinator.dismissServerUploadNotice() }
                    .controlSize(.small)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 6)
            .frame(minHeight: 36)
            .background(.regularMaterial)
            .overlay(alignment: .bottom) { Divider() }
        }
    }
    
    @ViewBuilder
    private var modeSpecificView: some View {
        Group {
            switch coordinator.currentMode {
            case .copyAndVerify:
                CopyAndVerifyView(
                    coordinator: coordinator,
                    optionsExpanded: $transferOptionsExpanded,
                    transferTransitionContext: queueTransferTransitionContext
                )
                
            case .compareFolders:
                CompareFoldersView(
                    coordinator: coordinator,
                    advancedExpanded: $verificationModeExpanded
                )
                
            case .masterReport:
                MasterReportView(coordinator: coordinator)
            }
        }
    }
    
    private var darkBackground: some View {
        Color(nsColor: .windowBackgroundColor)
    }
    
    // MARK: - Helpers

    private var menuPresentation: TransferMenuPresentation {
        let outcome = coordinator.showsOutcomeSummary
            ? TransferOutcomePresentation.make(coordinator: coordinator)
            : nil
        return TransferMenuPresentation.make(
            isTransferRunning: coordinator.isOperationInProgress,
            outcome: outcome,
            sourceName: coordinator.outcomeRecord?.title ?? "",
            sourceIsEjectable: coordinator.outcomeSourceIsEjectable
        )
    }

    private func ejectCardFromMenu() {
        guard !showingTransfers, menuPresentation.ejectTitle != nil else { return }
        Task {
            if let error = await coordinator.ejectOutcomeSource() {
                await coordinator.showAlert(title: TransferMenuPresentation.ejectErrorTitle, message: error)
            }
        }
    }

    private var activeAttentionNotice: TransferLibraryPresentation.AttentionNotice? {
        TransferLibraryPresentation.attentionNotice(
            records: coordinator.transferJournal.records,
            isTransferRunning: coordinator.isOperationInProgress || coordinator.queueIsRunning,
            dismissedIDs: dismissedAttentionIDs,
            suppressedIDs: Set([coordinator.queuePausedRecordID].compactMap { $0 })
        )
    }

    private var isModeSwitchLocked: Bool {
        coordinator.isModeSwitchLocked
    }

    private var queueTransferTransitionContext: QueueTransferTransitionContext {
        QueueTransferTransitionContext(
            namespace: queueTransition,
            // Only the flight card moves on Mac. A second matched-geometry
            // animation would drag the new setup's summary across live rows.
            activeID: .constant(nil),
            perform: performQueueTransition,
            performCompleted: performCompletedQueueTransition
        )
    }

    private func performQueueTransition(
        reduceMotion: Bool,
        operation: @escaping () -> UUID?
    ) {
        let previousEditingID = coordinator.editingSetupTransferID
        let id = withAnimation(reduceMotion ? nil : Motion.settle) { operation() }
        if let id {
            performCompletedQueueTransition(reduceMotion: reduceMotion, previousEditingID: previousEditingID,
                                            committedID: id)
        }
    }

    private func performCompletedQueueTransition(
        reduceMotion: Bool,
        previousEditingID: UUID?,
        committedID: UUID
    ) {
        guard !reduceMotion else { return }
        let returning = previousEditingID == nil && coordinator.editingSetupTransferID == committedID
        beginQueueFlight(committedID, returning: returning)
    }

    /// One identity for every full-window content replacement. The root uses
    /// it for the same short crossfade across modes, transfer phases, and
    /// History; individual screens do not choose their own motion.
    private var contentTransitionID: String {
        if showingTransfers { return "history" }
        switch coordinator.currentMode {
        case .compareFolders:
            if coordinator.isOperationInProgress { return "compare-running" }
            if coordinator.lastCompareEnd != nil { return "compare-finished" }
            return "compare-setup"
        case .masterReport:
            return "master-report"
        case .copyAndVerify:
            return "copy-setup"
        }
    }

    /// The one way to pick a tab (strip, ⌘1/2/3): History closes first.
    private func selectTab(_ mode: AppMode) {
        guard !isModeSwitchLocked else { return }
        if HeaderPresentationPolicy.modeSelectionClosesHistory(showingHistory: showingTransfers) {
            closeHistory()
        }
        coordinator.switchMode(to: mode)
    }

    private func openHistory() {
        guard !showingTransfers else { return }
        transferToReviewID = nil
        showingTransfers = true
    }

    private func closeHistory() {
        guard !coordinator.inspectingBackup else { return }
        showingTransfers = false
        transferToReviewID = nil
    }

    /// Follows the content's height with the rules in `MacWindowFitPolicy`:
    /// wait for the measurement to settle, grow at once, shrink slowly, and
    /// leave a window the user resized alone until the next tab switch or
    /// History toggle. A cancellable sleep re-evaluates after the last change.
    private func resizeWindowToMeasuredContent() {
        let combined = MacMeasuredContentHeight.combined(
            scrollable: measuredScrollableContentHeight,
            notice: measuredNoticeHeight,
            actionBar: measuredActionBarHeight
        )
        if abs(combined - windowFit.lastHeight) > 0.5 {
            windowFit.lastHeight = combined
            windowFit.lastChangeAt = ProcessInfo.processInfo.systemUptime
        }
        if windowFit.hasFitted {
            evaluateWindowFit()
        } else {
            // Launch: the first measurements arrive in steps; fit once they
            // have stopped, without waiting for the settle or shrink delays.
            windowResizeTask?.cancel()
            windowResizeTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }
                evaluateWindowFit()
            }
        }
    }

    private func evaluateWindowFit() {
        windowResizeTask?.cancel()
        guard let window = hostingWindow, measuredScrollableContentHeight > 0,
              !window.styleMask.contains(.fullScreen) else { return }
        let chromeHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        let now = ProcessInfo.processInfo.systemUptime
        let contentHeight = windowFit.lastHeight + windowFit.headroom
        let windowContentHeight = window.frame.height - chromeHeight
        let isShorter = windowContentHeight - contentHeight >= MacWindowFitPolicy.shrinkSlack
        if !isShorter {
            windowFit.shorterSince = nil
        } else if windowFit.shorterSince == nil {
            windowFit.shorterSince = now
        }
        let stableFor = windowFit.hasFitted ? now - windowFit.lastChangeAt : MacWindowFitPolicy.settleDelay
        let shorterFor = windowFit.hasFitted
            ? (windowFit.shorterSince.map { now - $0 } ?? 0)
            : MacWindowFitPolicy.shrinkDelay
        let input = MacWindowFitPolicy.Input(
            contentHeight: contentHeight,
            windowContentHeight: windowContentHeight,
            stableFor: stableFor,
            shorterFor: shorterFor,
            userResizedSinceLastTabSwitch: windowFit.userResized,
            isLiveResizing: windowFit.isLiveResizing
        )
        windowFit.hasFitted = true
        switch MacWindowFitPolicy.decide(input) {
        case .fit(let height):
            applyFit(toContentHeight: height, window: window)
        case .hold:
            guard !windowFit.userResized, !windowFit.isLiveResizing else { return }
            var wait: TimeInterval = 0
            if stableFor < MacWindowFitPolicy.settleDelay {
                wait = MacWindowFitPolicy.settleDelay - stableFor
            } else if isShorter, shorterFor < MacWindowFitPolicy.shrinkDelay {
                wait = MacWindowFitPolicy.shrinkDelay - shorterFor
            } else {
                return
            }
            windowResizeTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(wait + 0.02))
                guard !Task.isCancelled else { return }
                evaluateWindowFit()
            }
        }
    }

    private func applyFit(toContentHeight height: CGFloat, window: NSWindow) {
        guard let visibleFrame = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        let chromeHeight = max(0, window.frame.height - window.contentLayoutRect.height)
        let newFrame = MacWindowFramePolicy.fittedFrame(
            currentFrame: window.frame,
            measuredContentHeight: height,
            windowChromeHeight: chromeHeight,
            visibleFrame: visibleFrame
        )
        guard !NSEqualRects(window.frame, newFrame) else { return }
        windowFit.lastSetHeight = newFrame.height
        setWindowFrame(newFrame, window: window)
        saveWindowFrame(newFrame)
    }

    /// A tab switch or History toggle is a new screen: let the window follow
    /// it again, and drop the launch headroom once the user has moved on.
    private func resetWindowFitForNewScreen() {
        windowFit.userResized = false
        windowFit.headroom = 0
        windowFit.lastChangeAt = ProcessInfo.processInfo.systemUptime
        evaluateWindowFit()
    }

    /// A height change outside the shell's own frames and live resizes is the
    /// user's: zoom, macOS tiling, Stage Manager. Leave the window alone until
    /// the next tab switch or History toggle.
    private func windowDidResize(_ window: NSWindow) {
        guard !windowFit.isLiveResizing, !windowFit.isApplyingFrame,
              !window.styleMask.contains(.fullScreen) else { return }
        if MacWindowFitPolicy.isUserHeightChange(from: windowFit.lastSetHeight, to: window.frame.height) {
            windowFit.userResized = true
            windowResizeTask?.cancel()
            windowFrameAnimation?.cancel()
        }
        windowFit.lastSetHeight = window.frame.height
    }

    /// Sets a frame the shell chose, marked so `windowDidResize` skips it.
    private func applyShellFrame(_ frame: NSRect, window: NSWindow, display: Bool = true) {
        windowFit.isApplyingFrame = true
        window.setFrame(frame, display: display)
        windowFit.isApplyingFrame = false
    }

    private func windowDidEndLiveResize() {
        windowFit.isLiveResizing = false
        if let window = hostingWindow {
            if MacWindowFitPolicy.isUserHeightChange(from: windowFit.liveResizeStartHeight, to: window.frame.height) {
                windowFit.userResized = true
            }
            // Later width-only drags must compare against this height.
            windowFit.lastSetHeight = window.frame.height
        }
        windowResizeTask?.cancel()
    }

    private func setWindowFrame(_ frame: NSRect, window: NSWindow) {
        // Grow the window the way a live edge-drag does: a short series of
        // plain frame changes. AppKit's animated resize (animate: true or the
        // animator proxy) briefly drew the SwiftUI content over the title bar
        // and toolbar, which read as the whole window jumping up.
        windowFrameAnimation?.cancel()
        guard !reduceMotion else {
            applyShellFrame(frame, window: window)
            return
        }
        let start = window.frame
        windowFrameAnimation = Task { @MainActor in
            let steps = 14
            for step in 1...steps {
                guard !Task.isCancelled else { return }
                let t = Double(step) / Double(steps)
                let eased = t < 0.5 ? 2 * t * t : 1 - pow(-2 * t + 2, 2) / 2
                applyShellFrame(MacWindowFramePolicy.interpolated(from: start, to: frame, progress: eased), window: window)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
    }

    private func saveWindowFrame(_ frame: NSRect) {
        let dict: [String: CGFloat] = [
            "x": frame.origin.x, "y": frame.origin.y,
            "w": frame.size.width, "h": frame.size.height
        ]
        UserDefaults.standard.set(dict, forKey: "BitMatch.windowFrame")
    }

    private func restoreWindowFrame(in window: NSWindow) {
        guard let dict = UserDefaults.standard.dictionary(forKey: "BitMatch.windowFrame"),
              let x = dict["x"] as? CGFloat, let y = dict["y"] as? CGFloat else { return }
        var frame = window.frame
        // Restore placement, constraining the current size until the measured
        // content pass immediately replaces its height.
        frame.origin = NSPoint(x: x, y: y)
        let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(frame) }) ?? NSScreen.main
        guard let visibleFrame = screen?.visibleFrame else { return }
        let constrained = MacWindowFramePolicy.constrainedFrame(frame, to: visibleFrame)
        applyShellFrame(constrained, window: window, display: false)
        windowFit.lastSetHeight = constrained.height
    }

    private func updateWindowTitle() {
        guard let hostingWindow else { return }
        hostingWindow.title = HeaderPresentationPolicy.windowTitle(mode: coordinator.currentMode, showingHistory: showingTransfers)
        hostingWindow.titleVisibility = showingTransfers ? .visible : .hidden
    }
    
    // MARK: - View Modifier Methods
    @ViewBuilder
    private var windowObserversView: some View {
        styledMainContentView
            .onPreferenceChange(MacNoticeHeightKey.self) { height in
                measuredNoticeHeight = height
                resizeWindowToMeasuredContent()
            }
            .onPreferenceChange(MacActionBarHeightKey.self) { height in
                measuredActionBarHeight = height
                resizeWindowToMeasuredContent()
            }
            .onChange(of: hostingWindow != nil) { _, hasWindow in
                guard hasWindow, let hostingWindow else { return }
                restoreWindowFrame(in: hostingWindow)
                resizeWindowToMeasuredContent()
                updateWindowTitle()
            }
            .onChange(of: showingTransfers) { _, visible in
                if visible {
                    cancelQueueFlight()
                    measuredScrollableContentHeight = 0
                }
                updateWindowTitle()
                resetWindowFitForNewScreen()
            }
            .onChange(of: coordinator.currentMode) { _, _ in
                updateWindowTitle()
                resetWindowFitForNewScreen()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willStartLiveResizeNotification)) { note in
                guard let window = note.object as? NSWindow, window === hostingWindow else { return }
                windowFit.isLiveResizing = true
                windowFit.liveResizeStartHeight = window.frame.height
                windowResizeTask?.cancel()
                windowFrameAnimation?.cancel()
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { note in
                guard let window = note.object as? NSWindow, window === hostingWindow else { return }
                windowDidResize(window)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSText.didBeginEditingNotification)) { note in
                guard (note.object as? NSText)?.window === hostingWindow else { return }
                isEditingText = true
            }
            .onReceive(NotificationCenter.default.publisher(for: NSText.didEndEditingNotification)) { note in
                guard (note.object as? NSText)?.window === hostingWindow else { return }
                isEditingText = false
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { note in
                guard let window = note.object as? NSWindow, window === hostingWindow else { return }
                windowDidEndLiveResize()
            }
    }
    
    @ViewBuilder
    private var notificationObserversView: some View {
        windowObserversView
    }
    
    @ViewBuilder
    private var keyboardShortcutsView: some View {
        notificationObserversView
            .onReceive(NotificationCenter.default.publisher(for: .showTransferHistory)) { _ in
                guard hostingWindow?.isKeyWindow == true else { return }
                openHistory()
            }
            .onReceive(NotificationCenter.default.publisher(for: .switchToCopyMode)) { _ in
                guard !isModeSwitchLocked else { return }
                selectTab(.copyAndVerify)
            }
            .onReceive(NotificationCenter.default.publisher(for: .switchToCompareMode)) { _ in
                guard !isModeSwitchLocked else { return }
                selectTab(.compareFolders)
            }
            .onReceive(NotificationCenter.default.publisher(for: .switchToMasterReportMode)) { _ in
                guard !isModeSwitchLocked else { return }
                selectTab(.masterReport)
            }
            .onReceive(NotificationCenter.default.publisher(for: .startVerification)) { _ in
                // Never start the underlying composer from a History search.
                guard !showingTransfers, let bar = actionBar, canStartFromMenu(bar.presentation) else { return }
                bar.action()
            }
            .onReceive(NotificationCenter.default.publisher(for: .cancelOperation)) { _ in
                // ⌘. does nothing when nothing runs. A transfer asks first,
                // like its Cancel button; Compare cancels at once as before.
                guard coordinator.isOperationInProgress else { return }
                if coordinator.currentMode == .copyAndVerify {
                    guard let target = coordinator.cancellationTargetID else { return }
                    cancelPrompt.ask(about: target)
                } else {
                    coordinator.cancelOperation(origin: .menu)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .ejectCard)) { _ in
                ejectCardFromMenu()
            }
            .onReceive(NotificationCenter.default.publisher(for: .operationCancelledByUser)) { _ in
                showUserCancelToast()
            }
            .onReceive(NotificationCenter.default.publisher(for: .dropRejected)) { notification in
                if let reason = notification.userInfo?["reason"] as? String {
                    showDropRejectionToast(reason)
                }
            }
            // Dev-only shortcuts
#if DEBUG
            .onReceive(NotificationCenter.default.publisher(for: .fillTestData)) { _ in
                DevModeManager.shared.fillTestDataOnly(coordinator: coordinator)
            }
#endif
            .onReceive(NotificationCenter.default.publisher(for: .clearTestData)) { _ in
                coordinator.resetForNewOperation()
            }
    }
}

// MARK: - Notification Names
extension Notification.Name {
    static let startVerification = Notification.Name("startVerification")
    static let cancelOperation = Notification.Name("cancelOperation")
    static let ejectCard = Notification.Name("ejectCard")
    static let showTransferHistory = Notification.Name("BitMatch.showTransferHistory")
    static let findTransferHistory = Notification.Name("BitMatch.findTransferHistory")
    static let switchToCopyMode = Notification.Name("switchToCopyMode")
    static let switchToCompareMode = Notification.Name("switchToCompareMode")
    static let switchToMasterReportMode = Notification.Name("switchToMasterReportMode")
    // Developer mode notifications
    static let fillTestData = Notification.Name("fillTestData")
    static let clearTestData = Notification.Name("clearTestData")
    static let dropRejected = Notification.Name("dropRejected")
    // operationCancelledByUser is defined in Shared/Core/Models/SharedModels.swift
}

/// How long a refusal stays up: long enough to read, several reasons included.
enum RefusalToastTiming {
    static func duration(for message: String) -> Duration {
        let words = message.split(whereSeparator: \.isWhitespace).count
        return .seconds(min(15, max(2.5, 1.5 + 0.4 * Double(words))))
    }
}

// MARK: - Helpers
private extension MacMainView {
    func showUserCancelToast() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            showCancelNotice = true
        }
        // Audit M10: a toast that lasts under two seconds is otherwise silent.
        AccessibilityNotification.Announcement("Cancelled").post()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                showCancelNotice = false
            }
        }
    }

    func showDropRejectionToast(_ reason: String) {
        dropRejectionMessage = reason
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            showDropRejection = true
        }
        // Audit M10: the rejection reason is otherwise only on screen briefly.
        AccessibilityNotification.Announcement(reason).post()
        // An earlier message's timer must not hide this one.
        dropRejectionTask?.cancel()
        dropRejectionTask = Task { @MainActor in
            try? await Task.sleep(for: RefusalToastTiming.duration(for: reason))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                showDropRejection = false
            }
        }
    }
}
