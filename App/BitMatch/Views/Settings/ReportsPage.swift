import SwiftUI
import BitMatchEngine

struct ReportsPage: View {
    @ObservedObject var coordinator: SharedAppCoordinator
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Form {
            Section("After each copy") {
                SettingsToggle(title: TransferOptionsPresentation.reportToggleTitle(), helper: SettingsText.reportsHelp,
                               isOn: $coordinator.reportSettings.makeReport)
            }

            if coordinator.reportSettings.makeReport {
                Section {
                    reportField("Operator", text: $coordinator.reportSettings.operatorName.onlyChanges, prompt: "Operator name")
                    reportField("Client", text: $coordinator.reportSettings.clientName.onlyChanges, prompt: "Client name")
                    reportField("Project", text: $coordinator.reportSettings.projectName.onlyChanges, prompt: "Project name")
                    reportField("Production", text: $coordinator.reportSettings.production.onlyChanges, prompt: "Production title")
                    reportField("Company", text: $coordinator.reportSettings.company.onlyChanges, prompt: "Production company")
                    LabeledContent("Notes") {
                            ZStack(alignment: .topLeading) {
                                if coordinator.reportSettings.notes.isEmpty {
                                Text("Contacts or handoff details")
                                        .font(.body)
                                        .foregroundStyle(.tertiary)
                                        .padding(.horizontal, 9)
                                        .padding(.vertical, 8)
                                        .allowsHitTesting(false)
                                }
                                TextEditor(text: $coordinator.reportSettings.notes.onlyChanges)
                                    .font(.body)
                                    .scrollContentBackground(.hidden)
                                    .padding(4)
                            }
                            .frame(minHeight: 80)
                            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8)
                                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                            )
                    }
                    Divider()
                    Button("Clear Project Details", role: .destructive) {
                        clearReportMetadata()
                    }
                    .disabled(coordinator.settingsLock(.clearJobDetails) != nil)
                } header: {
                    Text("Project details")
                } footer: {
                    Text(coordinator.projectDetailsNote)
                }

                Section {
                    SettingsToggle(title: SettingsText.clipPictures, helper: SettingsText.clipPicturesHelp,
                                   isLocked: coordinator.settingsLock(.clipPictures) != nil,
                                   isOn: $coordinator.reportSettings.includeThumbnails)
                } footer: {
                    if let reason = coordinator.settingsLock(.clipPictures) { Text(reason) }
                }

            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: coordinator.reportSettings.makeReport)
    }

    private func reportField(_ label: String, text: Binding<String>, prompt: String) -> some View {
        LabeledContent(label) {
            TextField("", text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.leading)
                .accessibilityLabel(label)
                .frame(width: 320)
        }
    }

    private func clearReportMetadata() {
        var prefs = coordinator.reportSettings
        prefs.clientName = ""
        prefs.projectName = ""
        prefs.production = ""
        prefs.company = ""
        prefs.operatorName = ""
        prefs.notes = ""
        coordinator.reportSettings = prefs
    }
}
