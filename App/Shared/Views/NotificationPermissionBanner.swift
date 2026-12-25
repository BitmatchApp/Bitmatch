import SwiftUI

extension SharedAppCoordinator {
    /// The offer comes once copying stops, beside the result as well: the
    /// result stays up until the next card is set up.
    var showsNotificationOffer: Bool {
        showsNotificationPermissionPrompt && !isOperationInProgress && !queueIsRunning
    }

    /// Ignoring the offer is an answer too, so a later launch does not ask again.
    func notificationOfferAppeared() {
        generalSettings.markNotificationPromptAnswered()
    }
}

/// A contextual, non-modal permission offer. Starting the transfer never
/// waits for either choice.
struct NotificationPermissionBanner: View {
    @ObservedObject var coordinator: SharedAppCoordinator

    var body: some View {
        if coordinator.showsNotificationOffer {
            HStack(spacing: 10) {
                Image(systemName: "bell.badge")
                Text(NotificationPermissionPromptPresentation.question)
                    .font(.callout.weight(.medium))
                    .lineLimit(2)
                Spacer(minLength: 8)
                Button(NotificationPermissionPromptPresentation.notNowTitle) {
                    coordinator.declineNotificationsFromPrompt()
                }
                .buttonStyle(.bordered)
                Button(NotificationPermissionPromptPresentation.enableTitle) {
                    Task { await coordinator.enableNotificationsFromPrompt() }
                }
                .buttonStyle(.borderedProminent)
                .disabled(coordinator.transferNotifier.isRequestingAuthorization)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
            .onAppear { coordinator.notificationOfferAppeared() }
        }
    }
}
