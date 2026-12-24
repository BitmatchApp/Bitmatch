// ModularContentView.swift - Refactored modular iPad interface using components
import SwiftUI
import UIKit
import BitMatchEngine

enum MobileNavigationLayout {
    static func usesTabletHeader(width: CGFloat, isPad: Bool, regularWidth: Bool) -> Bool {
        isPad && regularWidth && width >= AdaptiveNavigationPolicy.toolbarThreshold
    }
}

struct ModularContentView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @State private var showingSettings = false
    @Binding var showingTransfers: Bool
    let openRemote: () -> Void
    @State private var showingVolumeSelector = false
    @State private var showCancelToast = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    
    // Outcome logic lives on the coordinator so phone, pad, and Mac share
    // one definition of which states keep results visible.
    
    var body: some View {
        // System background, not a painted gradient: the navigation and tab
        // chrome stay translucent and both color schemes work.
        ZStack {
            Group {
                if showingTransfers {
                    NavigationStack {
                        TransferLibraryView(
                            coordinator: coordinator,
                            journal: coordinator.transferJournal,
                            onBack: { showingTransfers = false }
                        )
                    }
                } else {
                    mainContentArea
                }
            }
            .id(contentTransitionID)
            .transition(.opacity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: contentTransitionID)
            VStack {
                if showCancelToast {
                    ToastView(
                        icon: "xmark.circle",
                        message: coordinator.currentMode == .compareFolders ? "Check cancelled" : "Transfer cancelled",
                        tint: .red
                    )
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer()
            }
            .padding(.top, 16)
        }
        .onChange(of: coordinator.operationState) { oldValue, newValue in
            // Handle transfer completion logic
            if case .completed = newValue {
                SharedLogger.info("Transfer completed, showing summary")
            }
        }
        .sheet(isPresented: $showingSettings) {
            SettingsSheetView(coordinator: coordinator)
        }
        .sheet(isPresented: $showingVolumeSelector) {
            VolumeSelector(coordinator: coordinator, showingVolumeSelector: $showingVolumeSelector)
        }
        .onReceive(NotificationCenter.default.publisher(for: .operationCancelledByUser)) { _ in
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                showCancelToast = true
            }
            // Audit M10: this toast is gone in 1.8s and was otherwise silent.
            AccessibilityNotification.Announcement(
                coordinator.currentMode == .compareFolders ? "Check cancelled" : "Transfer cancelled"
            ).post()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    showCancelToast = false
                }
            }
        }
    }
}

// MARK: - Main Content Area

extension ModularContentView {
    private var contentTransitionID: String {
        if showingTransfers { return "history" }
        if coordinator.currentMode == .compareFolders {
            if coordinator.isOperationInProgress { return "compare-running" }
            if coordinator.lastCompareEnd != nil { return "compare-finished" }
            return "compare-setup"
        }
        if coordinator.currentMode == .masterReport { return "master-report" }
        return "copy-setup"
    }

    @ViewBuilder
    private var mainContentArea: some View {
        VStack(spacing: 0) {
            // Header with gear icon (always visible)  
            HeaderSectionView(
                coordinator: coordinator,
                showingSettings: $showingSettings,
                showingTransfers: $showingTransfers,
                openRemote: openRemote
            )
            let attentionCount = TransferLibraryPresentation.needsAttentionCount(
                coordinator.transferJournal.records,
                excluding: Set([coordinator.queuePausedRecordID].compactMap { $0 })
            )
            if !coordinator.isOperationInProgress && !coordinator.queueIsRunning
                && !coordinator.showsOutcomeSummary && attentionCount > 0 {
                TransferAttentionBanner(needsAttentionCount: attentionCount) { showingTransfers = true }
                    .padding(.horizontal)
            } else if !coordinator.isOperationInProgress && !coordinator.queueIsRunning
                && !coordinator.showsOutcomeSummary {
                NotificationPermissionBanner(coordinator: coordinator)
                    .padding(.top, 8)
                ServerUploadNoticeBanner(coordinator: coordinator)
                    .padding(.vertical, 8)
            }
            
            IdleStateView(coordinator: coordinator, showingTransfers: $showingTransfers, openRemote: openRemote)
        }
        .frame(maxWidth: .infinity)
    }
}

// MARK: - Header Section Component

struct HeaderSectionView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @Binding var showingSettings: Bool
    @Binding var showingTransfers: Bool
    let openRemote: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        HStack(spacing: 8) {
            Button { showingTransfers = true } label: {
                ViewThatFits(in: .horizontal) {
                    if !typeSize.isAccessibilitySize {
                        Label("History", systemImage: "clock.arrow.circlepath")
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Image(systemName: "clock.arrow.circlepath")
                }
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
            }
            .keyboardShortcut("y", modifiers: .command)
            .accessibilityLabel("History")
            .frame(minWidth: 44, maxWidth: .infinity, alignment: .leading)

            TabletTaskStrip(coordinator: coordinator, openRemote: openRemote)
                .layoutPriority(1)

            Button {
                showingSettings = true
            } label: {
                Image(systemName: "gear")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(.secondary)
                    // Audit H6: the icon alone was well under 44pt.
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Settings")
            .frame(minWidth: 44, maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }
}

// MARK: - Idle State View Component

struct IdleStateView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @Binding var showingTransfers: Bool
    let openRemote: () -> Void
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                switch coordinator.currentMode {
                case .copyAndVerify:
                    CopyAndVerifyView(coordinator: coordinator, openRemote: openRemote)
                        .frame(maxWidth: 1_100)
                    if horizontalSizeClass == .regular && UIDevice.current.userInterfaceIdiom == .pad
                        && !coordinator.isOperationInProgress && !coordinator.showsOutcomeSummary {
                        RecentTransfersSection(journal: coordinator.transferJournal) {
                            showingTransfers = true
                        }
                        .padding(.horizontal, 20)
                        .frame(maxWidth: 1_100)
                    }
                case .compareFolders:
                    CompareFoldersView(coordinator: coordinator)
                        .frame(maxWidth: 1_100)
                        .padding(.horizontal, 20)
                case .masterReport:
                    MasterReportView(coordinator: coordinator)
                        .frame(maxWidth: 1_100)
                        .padding(.horizontal, 20)
                }
            }
            .padding(.bottom, 20)
        }
    }
}

private struct RecentTransfersSection: View {
    @ObservedObject var journal: LocalTransferJournal
    let showAll: () -> Void

    var body: some View {
        let records = TransferLibraryPresentation.recent(journal.records, limit: 3)
        if !records.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Recent transfers")
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    Button("Show all", action: showAll)
                        .frame(minHeight: 44)
                        .accessibilityLabel("Show all transfers")
                }
                ForEach(records) { record in
                    TransferRecordRow(record: record, history: journal.records) { EmptyView() }
                }
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 12))
        }
    }
}

// MARK: - Compare Folders (adapter over the shared CompareScreen)

/// Builds the shared `ComparePresentation` from `SharedAppCoordinator`.
/// Readiness, progress and the outcome all render inside `CompareScreen`;
/// Compare never uses the transfer rows' progress or finished content.
struct CompareFoldersView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    /// Compare draws its progress inline; the coordinator does not republish
    /// progress ticks, so this view observes them itself.
    @ObservedObject private var liveProgress: LiveProgressFeed
    @State private var advancedExpanded = false

    init(coordinator: SharedAppCoordinator) {
        _coordinator = ObservedObject(wrappedValue: coordinator)
        _liveProgress = ObservedObject(wrappedValue: coordinator.liveProgress)
    }

    var body: some View {
        CompareScreen(
            presentation: ComparePresentation.make(coordinator: coordinator),
            checkAgainst: $coordinator.checkAgainst,
            verificationMode: $coordinator.verificationMode,
            advancedExpanded: $advancedExpanded,
            actions: CompareActions(
                pickLeft: { Task { await coordinator.selectLeftFolder() } },
                pickRight: { Task { await coordinator.selectRightFolder() } },
                clearLeft: { coordinator.leftURL = nil },
                clearRight: { coordinator.rightURL = nil },
                dropLeft: nil,
                dropRight: nil,
                compare: { ComparePresentation.startIfReady(coordinator) },
                cancel: { coordinator.cancelOperation() }
            ).withChecksumControls(coordinator)
        )
    }
}

// MARK: - Volume Selector Component (Placeholder)

struct VolumeSelector: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @Binding var showingVolumeSelector: Bool
    
    var body: some View {
        VStack {
            Text("Volume Selector")
                .font(.largeTitle)
                .foregroundColor(.white)
            
            Spacer()
            
            Text("Volume selection functionality would go here")
                .font(.system(size: 14))
                .foregroundColor(.white.opacity(0.7))
                .multilineTextAlignment(.center)
                .padding()
            
            Spacer()
            
            Button("Close") {
                showingVolumeSelector = false
            }
            .foregroundColor(.blue)
            .padding()
        }
        .background(Color.black)
    }
}
