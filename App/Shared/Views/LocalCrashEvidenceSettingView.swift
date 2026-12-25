import BitMatchEngine
import SwiftUI

/// One shared control for Mac, iPhone and iPad. The collector is never started
/// unless the operator explicitly turns this on.
struct LocalCrashEvidenceSettingView: View {
    @ObservedObject var settings: GeneralSettings
    @State private var collectionAvailable = true
    @State private var deletionFailed = false

    var body: some View {
        SettingsToggle(title: SettingsText.crashDetails, helper: SettingsText.crashDetailsHelp, isOn: Binding(
            get: { settings.collectLocalCrashEvidence },
            set: { enabled in
                if !enabled { MetricKitCrashEvidenceCollector.shared.configure(enabled: false) }
                settings.collectLocalCrashEvidence = enabled
                if enabled { MetricKitCrashEvidenceCollector.shared.configure(enabled: true) }
                refreshStatus()
            }
        ))
        .onAppear { refreshStatus() }
        if deletionFailed {
            WarningLabel(text: SettingsText.crashDetailsNotDeleted).font(.settingsHelp)
            Button("Try Again") {
                if settings.collectLocalCrashEvidence {
                    LocalCrashEvidenceStore.shared.clear()
                    MetricKitCrashEvidenceCollector.shared.configure(enabled: true)
                } else {
                    MetricKitCrashEvidenceCollector.shared.configure(enabled: false)
                }
                refreshStatus()
            }
        }
        if settings.collectLocalCrashEvidence {
            if !collectionAvailable {
                WarningLabel(text: SettingsText.crashDetailsUnavailable).font(.settingsHelp)
            }
            Button(SettingsText.clearCrashDetails) {
                LocalCrashEvidenceStore.shared.clear()
                MetricKitCrashEvidenceCollector.shared.configure(enabled: settings.collectLocalCrashEvidence)
                refreshStatus()
            }
        }
    }

    private func refreshStatus() {
        let status = LocalCrashEvidenceStore.shared.snapshot()
        collectionAvailable = status.enabled
        deletionFailed = status.deletionHadErrors
    }
}
