// PhoneContentView.swift - Compact iPhone layout reusing shared components
import SwiftUI

struct PhoneContentView: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @State private var showSettings = false
    @Binding var showingTransfers: Bool
    let openRemote: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.compactBottomBarHeight) private var bottomBarHeight

    var body: some View {
        NavigationStack {
            ZStack {
                Group {
                    if showingTransfers {
                        TransferLibraryView(
                            coordinator: coordinator,
                            journal: coordinator.transferJournal,
                            onBack: { showingTransfers = false }
                        )
                    } else {
                        ScrollView {
                            VStack(spacing: 16) {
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
                                    ServerUploadNoticeBanner(coordinator: coordinator)
                                }

                                switch coordinator.currentMode {
                                case .copyAndVerify:
                                    copyAndVerifyStack
                                case .compareFolders:
                                    CompareFoldersView(coordinator: coordinator)
                                        .padding(.horizontal, 16)
                                case .masterReport:
                                    MasterReportView(coordinator: coordinator)
                                        .padding(.horizontal, 16)
                                }
                            }
                            .padding(.bottom, 20)
                        }
                    }
                }
                .id(contentTransitionID)
                .transition(.opacity)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: contentTransitionID)
            }
            // The pinned bar is inset around this navigation stack, which
            // does not pass that inset on: without this the page could not
            // scroll its last controls (Advanced) out from under the bar.
            .safeAreaPadding(.bottom, bottomBarHeight)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if !showingTransfers {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { showingTransfers = true } label: {
                            Label("History", systemImage: "clock.arrow.circlepath")
                        }
                        .keyboardShortcut("y", modifiers: .command)
                    }
                    ToolbarItem(placement: .principal) {
                        MobileTaskMenu(coordinator: coordinator, openRemote: openRemote)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: {
                        Image(systemName: "gear")
                    }
                    .accessibilityLabel("Settings")
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsSheetView(coordinator: coordinator)
            }
        }
    }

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

    private var copyAndVerifyStack: some View {
        CopyAndVerifyView(coordinator: coordinator, openRemote: openRemote)
    }
}
