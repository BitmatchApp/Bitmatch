// BitMatch_iPadApp.swift - iPad app entry point
import SwiftUI
import UserNotifications
import BitMatchEngine

@main
struct BitMatch_iPadApp: App {
    private let notifDelegate = NotificationDelegate()
    
    init() {
        SharedLogger.transferEvent(.appStarted, run: nil)
        MetricKitCrashEvidenceCollector.shared.configure(
            enabled: UserDefaults.standard.bool(forKey: LocalCrashEvidenceStore.consentKey))
        UNUserNotificationCenter.current().delegate = notifDelegate
    }
    
    var body: some Scene {
        WindowGroup {
            BitMatchWindow()
        }
    }
}

/// Keep this preference with its SwiftUI window. A narrow window can
/// temporarily lose its sidebar without changing the user's choice.
private struct BitMatchWindow: View {
    @SceneStorage("BitMatch.sidebarHidden") private var sidebarHidden = false

    var body: some View {
        ContentView(sidebarHidden: $sidebarHidden)
    }
}
