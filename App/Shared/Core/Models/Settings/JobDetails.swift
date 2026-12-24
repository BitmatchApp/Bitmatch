import BitMatchEngine

/// What belongs to one job. The operator's name is the person's own and stays.
extension ReportPrefs {
    /// A single space counts: something is saved, so it can be cleared.
    var hasJobDetails: Bool {
        ![clientName, production, company, projectName, notes].allSatisfy(\.isEmpty)
    }

    mutating func clearJobDetails() {
        clientName = ""
        production = ""
        company = ""
        projectName = ""
        notes = ""
    }
}
