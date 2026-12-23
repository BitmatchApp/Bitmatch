import Foundation
import Testing
@testable import BitMatch

struct ProjectDayTests {
    /// Plant: return `date` unchanged.
    @Test(arguments: ["America/New_York", "America/Los_Angeles", "Pacific/Honolulu", "Asia/Tokyo", "Australia/Sydney", "Pacific/Auckland", "GMT"])
    func theFolderIsNamedForTheDayOnTheCalendar(zone: String) throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: zone))
        for hour in [0, 1, 7, 12, 19, 23] {
            let moment = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 22, hour: hour, minute: 30)))
            let chosen = ProjectDay.chosen(moment, calendar: calendar)
            let folder = try FolderRecipeRenderer.render(.wedding, context: FolderRecipeContext(
                eventDate: chosen, jobName: "Job", photographer: "Sam", camera: "FX6", cardNumber: 1))
            #expect(folder.components.first?.hasPrefix("2026-12-22_") == true, "\(zone) \(hour)")
            // Showing or choosing the same day again changes nothing.
            #expect(calendar.component(.day, from: chosen) == 22)
            #expect(ProjectDay.chosen(chosen, calendar: calendar) == chosen)
        }
    }
}
