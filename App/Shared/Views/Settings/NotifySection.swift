import SwiftUI

/// Which notices BitMatch sends, and the way to the system's permission when
/// it is missing.
struct NotifySection: View {
    let coordinator: SharedAppCoordinator
    @ObservedObject private var settings: GeneralSettings
    @ObservedObject private var notifier: TransferNotifier
    @Environment(\.openURL) private var openURL

    init(coordinator: SharedAppCoordinator) {
        self.coordinator = coordinator
        _settings = ObservedObject(wrappedValue: coordinator.generalSettings)
        _notifier = ObservedObject(wrappedValue: coordinator.transferNotifier)
    }

    var body: some View {
        Section {
            row(SettingsText.notifyAttention, $settings.notifyWhenCardNeedsAttention)
            row(SettingsText.notifyFinish, $settings.notifyWhenTransferOrQueueFinishes)
            row(SettingsText.notifyEachCard, $settings.notifyForEachCardInQueue)
            if let notice { permission(notice) }
        } header: {
            Text(SettingsText.notifyMe)
        } footer: {
            Text(SettingsText.notifyFootnote).font(.settingsHelp)
        }
    }

    private func row(_ title: String, _ isOn: Binding<Bool>) -> some View {
        SettingsToggle(title: title, spokenTitle: SettingsText.spokenNotify(title), isOn: isOn)
    }

    private var notice: NotificationPermissionNotice? {
        .make(wantsNotices: settings.notifyWhenCardNeedsAttention || settings.notifyWhenTransferOrQueueFinishes
                || settings.notifyForEachCardInQueue,
              isKnown: notifier.authorizationIsKnown, authorization: notifier.authorization,
              isRequesting: notifier.isRequestingAuthorization, requestFailed: notifier.authorizationRequestFailed)
    }

    private func permission(_ notice: NotificationPermissionNotice) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            switch notice {
            case .ask: Text(SettingsText.notifyNeedsPermission)
            case .failed: Text(GeneralSettingsPresentation.notificationRequestFailed)
            case .off: WarningLabel(text: SettingsText.notifyIsOff)
            }
            HStack(spacing: 10) {
                if notice != .off {
                    Button(NotificationPermissionPromptPresentation.enableTitle) {
                        Task { await coordinator.enableNotificationsFromPrompt() }
                    }
                    .disabled(notice == .ask(isAsking: true))
                }
                if notice == .ask(isAsking: true) {
                    ProgressView().controlSize(.small).accessibilityLabel("Requesting notification permission")
                }
                if notice == .failed || notice == .off {
                    Button(GeneralSettingsPresentation.openNotificationSettings) { openSystemSettings() }
                }
            }
            #if os(iOS)
            .buttonStyle(.borderless)
            #endif
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func openSystemSettings() {
        #if os(macOS)
        openURL(GeneralSettingsPresentation.macNotificationSettingsURL())
        #else
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { openURL(url) }
        #endif
    }
}
