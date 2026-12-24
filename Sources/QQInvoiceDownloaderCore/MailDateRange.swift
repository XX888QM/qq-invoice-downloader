import Foundation

public struct MailDateRange: Equatable, Sendable {
    public static let chinaTimeZone = TimeZone(identifier: "Asia/Shanghai")!
    public static var chinaCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = chinaTimeZone
        return calendar
    }

    public var start: Date?
    public var end: Date?

    public init(start: Date? = nil, end: Date? = nil) {
        self.start = start
        self.end = end
    }

    public var isEmpty: Bool {
        start == nil && end == nil
    }

    public func imapSearchCriteria(calendar: Calendar = Self.chinaCalendar) -> String {
        var parts = ["ALL"]
        if let start {
            parts.append("SINCE \( Self.imapDate(calendar.startOfDay(for: start), calendar: calendar))")
        }
        if let end,
           let dayAfterEnd = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: end)) {
            parts.append("BEFORE \( Self.imapDate(dayAfterEnd, calendar: calendar))")
        }
        return parts.joined(separator: " ")
    }

    private static func imapDate(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "d-MMM-yyyy"
        return formatter.string(from: date)
    }
}
