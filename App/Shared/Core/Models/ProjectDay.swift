import Foundation

/// A project's date is a day, not a moment. Folder names read it in GMT, so
/// a plain evening `Date()` in the Americas would be named for tomorrow.
enum ProjectDay {
    /// 10:00 GMT falls on the chosen day from Hawaii to New Zealand.
    static func chosen(_ date: Date, calendar: Calendar = .current) -> Date {
        var gmt = Calendar(identifier: .gregorian)
        gmt.timeZone = TimeZone(secondsFromGMT: 0)!
        var local = Calendar(identifier: .gregorian)
        local.timeZone = calendar.timeZone
        var day = local.dateComponents([.year, .month, .day], from: date)
        day.hour = 10
        return gmt.date(from: day) ?? date
    }
}
