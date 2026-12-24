import SwiftUI

struct ReportsPage: View {
    @ObservedObject var coordinator: SharedAppCoordinator

    var body: some View {
        Form { ReportSections(coordinator: coordinator) }
            .formStyle(.grouped)
            .toggleStyle(.switch)
    }
}
