import AppKit
import Testing
@testable import Ticklet

@Suite @MainActor
struct LogViewerTests {
    @Test
    func dateNavigationUsesNativeCalendarOverlay() throws {
        _ = NSApplication.shared
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ticklet-test-\(UUID().uuidString)")
        defer {
            do {
                try FileManager.default.removeItem(at: directory)
            } catch {
                Issue.record("Could not remove temporary log directory: \(error)")
            }
        }
        let controller = LogViewerWindowController(logger: try CSVLogger(logsDirectory: directory))
        let content = try #require(controller.window?.contentView)
        let field = try #require(content.subviews.compactMap { $0 as? NSDatePicker }.first)
        let back = try #require(content.subviews.compactMap { $0 as? NSButton }.first { $0.accessibilityLabel() == "Previous day" })
        let today = Calendar.current.startOfDay(for: Date())

        #expect(field.presentsCalendarOverlay)
        #expect(field.datePickerStyle == .textField)
        #expect(Calendar.current.isDate(field.dateValue, inSameDayAs: today))
        back.performClick(nil)
        let previous = try #require(Calendar.current.date(byAdding: .day, value: -1, to: today))
        #expect(Calendar.current.isDate(field.dateValue, inSameDayAs: previous))
    }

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
