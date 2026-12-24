import Foundation
import XCTest
@testable import QQInvoiceDownloaderCore

final class MailDateRangeTests: XCTestCase {
    func testBuildsInclusiveIMAPDateSearchCriteria() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = DateComponents(calendar: calendar, year: 2026, month: 6, day: 8).date!
        let end = DateComponents(calendar: calendar, year: 2026, month: 7, day: 8).date!

        let criteria = MailDateRange(start: start, end: end).imapSearchCriteria(calendar: calendar)

        XCTAssertEqual(criteria, "ALL SINCE 8-Jun-2026 BEFORE 9-Jul-2026")
    }

    func testParsesIMAPInternalDate() {
        let date = MailDateParser.parseInternalDate("7-Jul-2026 19:15:00 +0800")

        XCTAssertNotNil(date)
    }

    func testDefaultIMAPDateSearchUsesChinaCalendar() throws {
        let calendar = MailDateRange.chinaCalendar
        let start = DateComponents(calendar: calendar, year: 2026, month: 7, day: 8).date!
        let end = DateComponents(calendar: calendar, year: 2026, month: 7, day: 8).date!

        let criteria = MailDateRange(start: start, end: end).imapSearchCriteria()

        XCTAssertEqual(criteria, "ALL SINCE 8-Jul-2026 BEFORE 9-Jul-2026")
    }
}
