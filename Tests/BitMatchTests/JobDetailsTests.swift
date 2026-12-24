import Testing
import BitMatchEngine
@testable import BitMatch

struct JobDetailsTests {
    /// Plant: clear the operator too.
    @Test func clearingAJobKeepsThePersonsName() {
        var prefs = ReportPrefs(includeThumbnails: true, clientName: "Northlight Films", projectName: "Harbour",
                                production: "Tide", company: "Northlight", notes: "Call Anna", makeReport: false,
                                operatorName: "Mika")
        #expect(prefs.hasJobDetails)
        prefs.clearJobDetails()
        #expect([prefs.clientName, prefs.projectName, prefs.production, prefs.company, prefs.notes] == ["", "", "", "", ""])
        #expect(prefs.operatorName == "Mika")
        #expect(prefs.includeThumbnails && !prefs.makeReport)
        #expect(!prefs.hasJobDetails)
    }

    /// Plant: leave one of the five out of `hasJobDetails`, or trim it.
    @Test func eachDetailCountsEvenASpace() {
        let details: [WritableKeyPath<ReportPrefs, String>] = [\.clientName, \.production, \.company, \.projectName, \.notes]
        for detail in details {
            var prefs = ReportPrefs(operatorName: "Mika")
            #expect(!prefs.hasJobDetails)
            prefs[keyPath: detail] = " "
            #expect(prefs.hasJobDetails)
        }
    }
}
