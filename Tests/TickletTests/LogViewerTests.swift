import Foundation
import Testing
@testable import Ticklet

@Suite @MainActor
struct LogViewerTests {
    @Test(arguments: [
        (29, 30, LogViewerWindowController.TimeSeparator.halfHour as LogViewerWindowController.TimeSeparator?),
        (30, 29, .halfHour),
        (30, 59, nil),
        (59, 60, .hour),
        (60, 59, .hour),
        (29, 91, .hour),
    ])
    func timeSeparators(previousMinute: Int, currentMinute: Int, expected: LogViewerWindowController.TimeSeparator?) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = calendar.date(from: DateComponents(year: 2026, month: 1, day: 1, hour: 9))!
        let previous = start.addingTimeInterval(TimeInterval(previousMinute * 60))
        let current = start.addingTimeInterval(TimeInterval(currentMinute * 60))

        #expect(LogViewerWindowController.timeSeparator(between: previous, and: current, calendar: calendar) == expected)
    }
}
