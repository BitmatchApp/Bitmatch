import SwiftUI

/// Said once on iPhone and iPad to whoever set up a server upload. It waits
/// for OK and never blocks a transfer.
struct ServerUploadNoticeBanner: View {
    @ObservedObject var coordinator: SharedAppCoordinator

    var body: some View {
        if coordinator.showsServerUploadNotice && !coordinator.showsNotificationPermissionPrompt
            && !coordinator.isOperationInProgress && !coordinator.queueIsRunning && !coordinator.showsOutcomeSummary {
            HStack(spacing: 10) {
                Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                Text(ServerUploadRetirement.sentence)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button { coordinator.dismissServerUploadNotice() } label: {
                    Text(ServerUploadRetirement.dismissTitle).frame(minWidth: 28, minHeight: 30)
                }
                .buttonStyle(.bordered)
            }
            .padding(12)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .accessibilityElement(children: .contain)
        }
    }
}
