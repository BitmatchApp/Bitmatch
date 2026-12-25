import SwiftUI
import BitMatchEngine

/// Reports and what stands in them, on Mac, iPad and iPhone. The names stay
/// while reports are off: the ASC MHL record and History use them too.
struct ReportSections: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @State private var asksToClear = false
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var typeSize
    /// At large type the value stands under its title, so both start at the left.
    private var valueAlignment: TextAlignment { typeSize.isAccessibilitySize ? .leading : .trailing }
    #endif

    var body: some View {
        if let text = coordinator.reportsEditNote { Section { note(text) } }
        Section(SettingsText.afterEachCopy) {
            SettingsToggle(title: TransferOptionsPresentation.reportToggleTitle(), helper: SettingsText.reportsHelp,
                           isOn: $coordinator.reportSettings.makeReport.onlyChanges)
            let lock = coordinator.settingsLock(.clipPictures)
            SettingsToggle(title: SettingsText.clipPictures, helper: SettingsText.clipPicturesHelp, consequence: lock,
                           isLocked: !coordinator.reportSettings.makeReport || lock != nil,
                           isOn: $coordinator.reportSettings.includeThumbnails.onlyChanges)
        }
        Section(SettingsText.yourName) {
            field(SettingsText.operatorName, $coordinator.reportSettings.operatorName, prompt: SettingsText.yourName)
        }
        Section {
            field(SettingsText.client, $coordinator.reportSettings.clientName)
            field(SettingsText.production, $coordinator.reportSettings.production)
            field(SettingsText.company, $coordinator.reportSettings.company)
            VStack(alignment: .leading, spacing: 4) {
                field(SettingsText.project, $coordinator.reportSettings.projectName)
                note(SettingsText.projectHelp)
            }
            VStack(alignment: .leading, spacing: 4) {
                LabeledContent(SettingsText.notes) { notes }
                note(SettingsText.notesHelp)
            }
            Button(SettingsText.clearJobDetails, role: .destructive) { asksToClear = true }
                .disabled(!coordinator.reportSettings.hasJobDetails || coordinator.settingsLock(.clearJobDetails) != nil)
                .alert(SettingsText.clearJobQuestion, isPresented: $asksToClear) {
                    Button("Clear", role: .destructive) { clear() }
                    Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
                } message: {
                    Text(SettingsText.clearJobMessage)
                }
            // With nothing to clear, the edit is not why the button is off.
            if coordinator.reportSettings.hasJobDetails, let reason = coordinator.settingsLock(.clearJobDetails) { note(reason) }
        } header: {
            Text(SettingsText.thisJob)
        } footer: {
            if let text = coordinator.jobDetailsNote { Text(text).font(.settingsHelp) }
        }
    }

    private func clear() {
        // An edit can begin while the question stands there.
        guard coordinator.settingsLock(.clearJobDetails) == nil else { return }
        coordinator.reportSettings.clearJobDetails()
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.settingsHelp).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func field(_ title: String, _ text: Binding<String>, prompt: String = SettingsText.optional) -> some View {
        LabeledContent(title) {
            #if os(macOS)
            SettingsTextField(title: title, text: text.onlyChanges, prompt: prompt)
            #else
            TextField("", text: text.onlyChanges, prompt: Text(prompt))
                .accessibilityLabel(title)
                .multilineTextAlignment(valueAlignment)
            #endif
        }
    }

    @ViewBuilder private var notes: some View {
        let text = $coordinator.reportSettings.notes.onlyChanges
        #if os(macOS)
        // A text editor, so Return starts a new line.
        TextEditor(text: text)
            .font(.body)
            .scrollContentBackground(.hidden)
            .accessibilityLabel(SettingsText.notes)
            // The editor itself keeps 5 points free beside its text.
            .padding(.horizontal, SettingsFieldBox.textInset - 5)
            .frame(height: 72)
            .overlay(alignment: .topLeading) {
                if text.wrappedValue.isEmpty {
                    Text(SettingsText.optional).font(.body).foregroundStyle(.secondary)
                        .padding(.horizontal, SettingsFieldBox.textInset)
                        .allowsHitTesting(false).accessibilityHidden(true)
                }
            }
            .modifier(SettingsFieldBox())
            .alignmentGuide(.firstTextBaseline) { _ in SettingsFieldBox.firstBaseline }
        #else
        TextField("", text: text, prompt: Text(SettingsText.optional), axis: .vertical)
            .lineLimit(1...6)
            .multilineTextAlignment(valueAlignment)
            .accessibilityLabel(SettingsText.notes)
        #endif
    }
}
