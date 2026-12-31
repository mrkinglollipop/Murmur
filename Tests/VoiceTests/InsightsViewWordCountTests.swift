import XCTest
@testable import Voice

final class InsightsViewWordCountTests: XCTestCase {

    @MainActor
    func testSevenCalendarDaysExcludeLastWeekAndFutureEntries() throws {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        let days = try Dictionary(uniqueKeysWithValues: (-7...1).map { offset in
            (try XCTUnwrap(calendar.date(byAdding: .day, value: offset, to: today)), 1)
        })
        XCTAssertEqual(InsightsView.wordsInLastSevenDays(days, today: today, calendar: calendar), 7)
    }

    func testMetricsWordCount_multilineText() {
        let text = "one two\nthree\n\nfour five"
        XCTAssertEqual(InsightsView.metricsWordCount(text), 5)
    }

    func testMetricsWordCount_whitespaceOnlyReturnsZero() {
        XCTAssertEqual(InsightsView.metricsWordCount("  \n\t  "), 0)
    }

    func testMetricsWordCount_singleSpaceSeparated() {
        XCTAssertEqual(InsightsView.metricsWordCount("hello world"), 2)
    }
}
