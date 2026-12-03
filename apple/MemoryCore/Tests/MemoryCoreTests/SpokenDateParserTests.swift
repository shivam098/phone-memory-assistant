import Foundation
import XCTest
@testable import MemoryCore

/// Shared fixed clock: Wednesday 12 March 2025, 10:00 in India.
enum OrganizerFixture {
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Kolkata")!
        c.locale = Locale(identifier: "en_IN")
        return c
    }()

    static func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    static let now = date(2025, 3, 12, 10, 0)
    static let defaultLists = ["Inbox", "Personal", "Work", "Groceries"]

    /// Scratch space inside the package's build folder (never the system temp directory).
    static func scratchDirectory(_ name: String) -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(".build/test-scratch/\(name)-\(UUID().uuidString)", isDirectory: true)
    }
}

final class SpokenDateParserTests: XCTestCase {
    private let parser = SpokenDateParser(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar)
    private func d(_ m: Int, _ day: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        OrganizerFixture.date(2025, m, day, h, min)
    }

    private func assertParses(
        _ text: String,
        _ expected: Date,
        hasTime: Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let result = parser.parse(text) else {
            XCTFail("No date found in “\(text)”", file: file, line: line)
            return
        }
        XCTAssertEqual(result.date, expected, "“\(text)” → \(result.date)", file: file, line: line)
        XCTAssertEqual(result.hasTime, hasTime, "hasTime for “\(text)”", file: file, line: line)
    }

    func testDayWordsInEnglishAndHinglish() {
        assertParses("tomorrow", d(3, 13), hasTime: false)
        assertParses("kal", d(3, 13), hasTime: false)
        assertParses("कल", d(3, 13), hasTime: false)
        assertParses("today", d(3, 12), hasTime: false)
        assertParses("aaj", d(3, 12), hasTime: false)
        assertParses("day after tomorrow", d(3, 14), hasTime: false)
        assertParses("parso", d(3, 14), hasTime: false)
        assertParses("परसों", d(3, 14), hasTime: false)
        assertParses("tonight", d(3, 12, 21), hasTime: true)
        assertParses("eod", d(3, 12, 18), hasTime: true)
    }

    func testClockTimes() {
        assertParses("tomorrow at 5 pm", d(3, 13, 17), hasTime: true)
        assertParses("tomorrow at 5 p.m.", d(3, 13, 17), hasTime: true)
        assertParses("at 5:30pm", d(3, 12, 17, 30), hasTime: true)
        assertParses("by 17:00", d(3, 12, 17), hasTime: true)
        assertParses("at 5", d(3, 12, 17), hasTime: true)
        // 9 o'clock has passed today, so it means tomorrow morning.
        assertParses("at 9", d(3, 13, 9), hasTime: true)
        assertParses("half past five", d(3, 12, 17, 30), hasTime: true)
        assertParses("quarter to nine", d(3, 13, 8, 45), hasTime: true)
        assertParses("five thirty pm", d(3, 12, 17, 30), hasTime: true)
        assertParses("noon", d(3, 12, 12), hasTime: true)
        assertParses("midnight", d(3, 13, 0), hasTime: true)
        assertParses("tonight at 11", d(3, 12, 23), hasTime: true)
        assertParses("9 in the morning", d(3, 13, 9), hasTime: true)
        assertParses("tomorrow morning", d(3, 13, 9), hasTime: true)
        assertParses("friday evening", d(3, 14, 18), hasTime: true)
    }

    func testHinglishTimes() {
        assertParses("kal shaam 6 baje", d(3, 13, 18), hasTime: true)
        assertParses("kal subah 9 baje", d(3, 13, 9), hasTime: true)
        assertParses("कल सुबह 9 बजे", d(3, 13, 9), hasTime: true)
        assertParses("शाम 5 बजे", d(3, 12, 17), hasTime: true)
        assertParses("saade paanch baje", d(3, 12, 17, 30), hasTime: true)
        assertParses("sava das baje", d(3, 12, 10, 15), hasTime: true)
        assertParses("dedh baje", d(3, 12, 13, 30), hasTime: true)
        assertParses("raat 10 baje", d(3, 12, 22), hasTime: true)
        assertParses("subah 9", d(3, 13, 9), hasTime: true)
    }

    func testRelativeTimes() {
        let now = OrganizerFixture.now
        assertParses("in 10 minutes", now.addingTimeInterval(600), hasTime: true)
        assertParses("in half an hour", now.addingTimeInterval(1800), hasTime: true)
        assertParses("in an hour", now.addingTimeInterval(3600), hasTime: true)
        assertParses("10 minute mein", now.addingTimeInterval(600), hasTime: true)
        assertParses("do ghante baad", now.addingTimeInterval(7200), hasTime: true)
        assertParses("in 2 days", d(3, 14), hasTime: false)
    }

    func testWeekdaysAndCalendarDates() {
        assertParses("next monday", d(3, 17), hasTime: false)
        assertParses("agle somvar", d(3, 17), hasTime: false)
        assertParses("सोमवार को", d(3, 17), hasTime: false)
        assertParses("on friday", d(3, 14), hasTime: false)
        // A weekday never means today.
        assertParses("wednesday", d(3, 19), hasTime: false)
        assertParses("next week", d(3, 17), hasTime: false)
        assertParses("this weekend", d(3, 15), hasTime: false)
        assertParses("15 march", d(3, 15), hasTime: false)
        assertParses("march 15th", d(3, 15), hasTime: false)
        assertParses("on the 20th", d(3, 20), hasTime: false)
        assertParses("2 march", OrganizerFixture.date(2026, 3, 2), hasTime: false)
        assertParses("20 tarikh ko", d(3, 20), hasTime: false)
    }

    func testIgnoresNumbersThatAreNotTimes() {
        XCTAssertNil(parser.parse("call mom"))
        XCTAssertNil(parser.parse("buy 5 apples"))
        XCTAssertNil(parser.parse("may i borrow the book"))
        XCTAssertNil(parser.parse("read chapter 12"))
        let tokens = SpokenTokenizer.tokenize("call Mom in the morning. 9 stamps for the parcel")
        XCTAssertNil(parser.parse(tokens: tokens, in: 5..<tokens.count))
    }

    func testRepeatingTimesAreNotOneDate() {
        XCTAssertNil(parser.parse("a habit tracker that texts me every morning"))
        XCTAssertNil(parser.parse("water the plants every Sunday at 9 am"))
        XCTAssertNil(parser.parse("har subah yoga karna"))
        XCTAssertNil(parser.parse("roz shaam 7 baje walk"))
        XCTAssertNil(parser.parse("take my medicine every day at 9 pm"))
        XCTAssertNil(parser.parse("take my medicine at 9 pm every day"))
        XCTAssertNil(parser.parse("paani dena 9 baje har somvar"))
        assertParses("water every plant at 9 pm", d(3, 12, 21), hasTime: true)
        assertParses("call her tomorrow at 5", d(3, 13, 17), hasTime: true)
        assertParses("ask Hari on Friday", d(3, 14), hasTime: false)
    }

    func testReportsTheWordsItUsed() throws {
        let text = "call the bank tomorrow at 5 pm please"
        let tokens = SpokenTokenizer.tokenize(text)
        let result = try XCTUnwrap(parser.parse(tokens: tokens, in: 0..<tokens.count))
        let words = result.tokenIndices.map { tokens[$0].raw }
        XCTAssertEqual(words, ["tomorrow", "at", "5", "pm"])
    }
}
