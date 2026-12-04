import Foundation
import XCTest
@testable import MemoryCore

final class OrganizerVerifierTests: XCTestCase {
    private let verifier = OrganizerVerifier(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar)

    private func slice(_ text: String, _ c: OrganizerCandidate) -> String? {
        UnicodeScalarSlice.slice(text, startScalar: c.evidenceRange.lowerBound, endScalar: c.evidenceRange.upperBound)
    }

    func testKeepsQuotedItemsAndAnchorsEvidence() throws {
        let text = "Remind me to call mom on Friday at 6 pm and I should renew my passport."
        let out = verifier.verify([
            ModelProposal(kind: .reminder, title: "Call Mom", quote: "call mom on Friday at 6 pm", when: "Friday at 6 pm"),
            ModelProposal(kind: .task, title: "Renew passport", quote: "renew my passport")
        ], transcript: text, listNames: OrganizerFixture.defaultLists)
        XCTAssertEqual(out.engine, .appleIntelligence)
        XCTAssertEqual(out.dropped, [])
        XCTAssertEqual(out.candidates.map(\.title), ["Call Mom", "Renew passport"])
        let reminder = try XCTUnwrap(out.candidates.first)
        XCTAssertEqual(slice(text, reminder), "call mom on Friday at 6 pm")
        XCTAssertEqual(reminder.remindAt, OrganizerFixture.date(2025, 3, 14, 18))
        XCTAssertEqual(slice(text, out.candidates[1]), "renew my passport")
    }

    func testDropsSuggestionsThatWereNeverSaid() {
        let out = verifier.verify([
            ModelProposal(kind: .task, title: "Book flights to Goa", quote: "book flights to Goa"),
            ModelProposal(kind: .task, title: "Buy milk", quote: "buy milk")
        ], transcript: "I need to buy milk")
        XCTAssertEqual(out.candidates.map(\.title), ["Buy milk"])
        XCTAssertEqual(out.dropped, ["Book flights to Goa"])
    }

    func testDatesComeFromTheSpokenWordsNotTheModel() throws {
        // The model claims "tomorrow at 9", but only "Friday" was said.
        let text = "pay the electricity bill on Friday"
        let out = verifier.verify([
            ModelProposal(kind: .task, title: "Pay electricity bill", quote: "pay the electricity bill", when: "tomorrow at 9")
        ], transcript: text)
        let task = try XCTUnwrap(out.candidates.first)
        XCTAssertEqual(task.dueDate, OrganizerFixture.date(2025, 3, 14))
        XCTAssertFalse(task.dueHasTime)

        let noDate = verifier.verify([
            ModelProposal(kind: .task, title: "Water the plants", quote: "water the plants", when: "tomorrow at 9")
        ], transcript: "water the plants")
        XCTAssertNil(noDate.candidates.first?.dueDate)
    }

    func testFuzzyQuoteMatchesTheClause() throws {
        let text = "okay so I really need to finally call the plumber about the leak"
        let out = verifier.verify([
            ModelProposal(kind: .task, title: "Call plumber about leak", quote: "call plumber about leak")
        ], transcript: text)
        let task = try XCTUnwrap(out.candidates.first)
        XCTAssertEqual(task.title, "Call plumber about leak")
        XCTAssertTrue(slice(text, task)?.contains("call the plumber about the leak") == true)
    }

    func testUnrelatedTitleIsReplacedWithTheSpokenWords() throws {
        let text = "get dosa batter from the store"
        let out = verifier.verify([
            ModelProposal(kind: .task, title: "Shopping errand", quote: "get dosa batter from the store")
        ], transcript: text)
        XCTAssertEqual(try XCTUnwrap(out.candidates.first).title, "Get dosa batter from the store")
    }

    func testTitleMustBeMadeOfTheQuotedWords() throws {
        // One shared word ("call") doesn't make "Call Dad" something that was said.
        let text = "Remind me to call Mom tomorrow at 6 pm"
        let out = verifier.verify([
            ModelProposal(kind: .reminder, title: "Call Dad", quote: "call Mom tomorrow at 6 pm")
        ], transcript: text)
        let reminder = try XCTUnwrap(out.candidates.first)
        XCTAssertEqual(reminder.title, "Call Mom")
        XCTAssertEqual(reminder.remindAt, OrganizerFixture.date(2025, 3, 13, 18))

        // A word said in another sentence doesn't count either.
        let elsewhere = verifier.verify([
            ModelProposal(kind: .reminder, title: "Call Dad at 6 pm", quote: "call Mom tomorrow at 6 pm")
        ], transcript: "Remind me to call Mom tomorrow at 6 pm. Dad's car needs a wash.")
        XCTAssertEqual(elsewhere.candidates.first?.title, "Call Mom")

        // Other forms of a spoken word still count.
        let inflected = verifier.verify([
            ModelProposal(kind: .task, title: "Call the plumber", quote: "calling the plumber")
        ], transcript: "I keep forgetting about calling the plumber")
        XCTAssertEqual(inflected.candidates.first?.title, "Call the plumber")
    }

    func testRepeatingTimeIsNotScheduledWhenTheQuoteLeavesOutEvery() {
        let text = "Remind me every Monday at 9 am to water the plants"
        let narrowQuote = verifier.verify([
            ModelProposal(kind: .reminder, title: "Water the plants", quote: "Monday at 9 am to water the plants", when: "Monday at 9 am")
        ], transcript: text)
        XCTAssertEqual(narrowQuote.candidates.map(\.title), ["Water the plants"])
        XCTAssertNil(narrowQuote.candidates.first?.dueDate)
        XCTAssertNil(narrowQuote.candidates.first?.remindAt)

        let whenOnly = verifier.verify([
            ModelProposal(kind: .reminder, title: "Water the plants", quote: "water the plants", when: "Monday at 9 am")
        ], transcript: text)
        XCTAssertEqual(whenOnly.candidates.count, 1)
        XCTAssertNil(whenOnly.candidates.first?.dueDate)
    }

    func testDaySaidOutsideTheQuoteIsKept() throws {
        let text = "Remind me tomorrow to call mom at 6 pm and buy milk on Friday"
        let out = verifier.verify([
            ModelProposal(kind: .reminder, title: "Call mom", quote: "call mom at 6 pm"),
            ModelProposal(kind: .task, title: "Buy milk", quote: "buy milk")
        ], transcript: text)
        XCTAssertEqual(out.candidates.map(\.title), ["Call mom", "Buy milk"])
        let reminder = try XCTUnwrap(out.candidates.first)
        XCTAssertEqual(slice(text, reminder), "call mom at 6 pm")
        XCTAssertEqual(reminder.remindAt, OrganizerFixture.date(2025, 3, 13, 18))
        // Another clause's day isn't borrowed.
        XCTAssertEqual(out.candidates.last?.dueDate, OrganizerFixture.date(2025, 3, 14))
    }

    func testSameTitleAtTwoTimesIsTwoReminders() {
        let text = "Remind me to take a pill tomorrow at 9 am and remind me to take a pill tomorrow at 9 pm"
        let out = verifier.verify([
            ModelProposal(kind: .reminder, title: "Take a pill", quote: "take a pill tomorrow at 9 am"),
            ModelProposal(kind: .reminder, title: "Take a pill", quote: "take a pill tomorrow at 9 pm"),
            ModelProposal(kind: .reminder, title: "Take a pill", quote: "take a pill tomorrow at 9 pm")
        ], transcript: text)
        XCTAssertEqual(out.candidates.map(\.remindAt), [
            OrganizerFixture.date(2025, 3, 13, 9),
            OrganizerFixture.date(2025, 3, 13, 21)
        ])
        XCTAssertEqual(out.dropped, [])
    }

    func testTrailingRepeatIsNotAOneOffInEitherOrganizer() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let friday = utc.date(from: DateComponents(year: 2025, month: 3, day: 14, hour: 5))!
        let text = "Remind me to water the plants at 9 am every Monday and remind me to stretch at 9 pm"
        let verified = OrganizerVerifier(now: friday, calendar: utc).verify([
            ModelProposal(kind: .reminder, title: "Water the plants", quote: "water the plants at 9 am", when: "at 9 am"),
            ModelProposal(kind: .reminder, title: "Stretch", quote: "stretch")
        ], transcript: text)
        for out in [RulesOrganizer(now: friday, calendar: utc).organize(text), verified] {
            XCTAssertEqual(out.candidates.map(\.kind), [.reminder, .reminder])
            let expected: [Date?] = [nil, utc.date(bySettingHour: 21, minute: 0, second: 0, of: friday)]
            XCTAssertEqual(out.candidates.map(\.dueDate), expected)
            XCTAssertEqual(out.candidates.map(\.remindAt), expected)
            XCTAssertEqual(out.dropped, [])
        }
    }

    func testFrequencyBeforeTheActionIsNotAOneOffInEitherOrganizer() {
        var utc = Calendar(identifier: .gregorian)
        utc.timeZone = TimeZone(secondsFromGMT: 0)!
        let friday = utc.date(from: DateComponents(year: 2025, month: 3, day: 14, hour: 5))!
        for (text, action, when) in [
            ("Remind me daily to stretch at 9 am", "stretch", "at 9 am"),
            ("Remind me roz paani peene ke liye subah 9 baje", "paani peene", "subah 9 baje"),
            ("मुझे रोज़ पानी पीने के लिए सुबह ९ बजे याद दिलाना", "पानी पीने", "सुबह ९ बजे"),
            ("Remind me daily, call Mom at 9 am", "call Mom", "at 9 am"),
            ("Daily, remind me to call Mom at 9 am", "call Mom", "at 9 am")
        ] {
            let verified = OrganizerVerifier(now: friday, calendar: utc).verify([
                ModelProposal(kind: .reminder, title: action, quote: action, when: when)
            ], transcript: text)
            for out in [RulesOrganizer(now: friday, calendar: utc).organize(text), verified] {
                XCTAssertEqual(out.candidates.map(\.kind), [.reminder], text)
                XCTAssertNil(out.candidates.first?.dueDate, text)
                XCTAssertNil(out.candidates.first?.remindAt, text)
                XCTAssertTrue(out.dropped.isEmpty, text)
            }
        }
    }

    func testFrequencyOnlyQualifiesItsOwnAction() {
        let text = "Remind me to send the daily report at 2 pm and daily remind me to stretch at 9 am"
        let verified = verifier.verify([
            ModelProposal(kind: .reminder, title: "Send the daily report", quote: "send the daily report", when: "at 2 pm"),
            ModelProposal(kind: .reminder, title: "Stretch", quote: "stretch", when: "at 9 am")
        ], transcript: text)
        for out in [RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar).organize(text), verified] {
            XCTAssertEqual(out.candidates.map(\.kind), [.reminder, .reminder])
            let expected: [Date?] = [OrganizerFixture.date(2025, 3, 12, 14), nil]
            XCTAssertEqual(out.candidates.map(\.dueDate), expected)
            XCTAssertEqual(out.candidates.map(\.remindAt), expected)
            XCTAssertTrue(out.dropped.isEmpty)
        }
    }

    func testTimeFromAnotherReminderInTheSentenceIsNotEvidence() {
        let text = "Remind me to water the plants and remind me to stretch at 9 pm"
        let verified = verifier.verify([
            ModelProposal(kind: .reminder, title: "Water the plants", quote: "water the plants", when: "at 9 pm"),
            ModelProposal(kind: .reminder, title: "Stretch", quote: "stretch", when: "at 9 pm")
        ], transcript: text)
        for out in [RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar).organize(text), verified] {
            XCTAssertEqual(out.candidates.map(\.title), ["Water the plants", "Stretch"])
            XCTAssertEqual(out.candidates.map(\.remindAt), [nil, OrganizerFixture.date(2025, 3, 12, 21)])
            XCTAssertNil(out.candidates.first?.dueDate)
        }

        let broadQuote = verifier.verify([
            ModelProposal(kind: .reminder, title: "Water the plants", quote: text, when: "at 9 pm")
        ], transcript: text)
        XCTAssertEqual(broadQuote.candidates.map(\.title), ["Water the plants"])
        XCTAssertEqual(broadQuote.candidates.first.flatMap { slice(text, $0) }, "Remind me to water the plants")
        XCTAssertNil(broadQuote.candidates.first?.remindAt)
    }

    func testRepeatedShortQuotesUseTheTimeOfEachActualOccurrence() {
        let text = "Remind me to stretch tomorrow at 9 am and remind me to stretch tomorrow at 9 pm"
        func stretch(_ when: String?) -> ModelProposal {
            ModelProposal(kind: .reminder, title: "Stretch", quote: "stretch", when: when)
        }
        let evening = stretch("tomorrow at 9 pm")
        let out = verifier.verify([evening, stretch("tomorrow at 9 am"), evening], transcript: text)
        XCTAssertEqual(out.candidates.map(\.remindAt), [
            OrganizerFixture.date(2025, 3, 13, 21), OrganizerFixture.date(2025, 3, 13, 9)
        ])
        let stretches = SpokenTokenizer.tokenize(text).filter { $0.raw == "stretch" }
        XCTAssertEqual(out.candidates.map(\.evidenceRange), stretches.reversed().map(\.range))
        XCTAssertEqual(out.dropped, [])

        for when in [nil, "tomorrow at 9", "tomorrow at 5 pm"] {
            let ambiguous = verifier.verify([stretch(when)], transcript: text)
            XCTAssertEqual(ambiguous.candidates, [])
            XCTAssertEqual(ambiguous.dropped, ["Stretch"])
        }
    }

    func testOneActionWithCompetingClocksDoesNotVerifyTwoOccurrences() {
        let text = "Remind me to stretch tomorrow at 9 am or at 9 pm"
        let rules = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar).organize(text)
        XCTAssertEqual(rules.candidates.map(\.kind), [.reminder])
        XCTAssertNil(rules.candidates.first?.dueDate)
        let verified = verifier.verify(["at 9 am", "at 9 pm"].map {
            ModelProposal(kind: .reminder, title: "Stretch", quote: "stretch", when: $0)
        }, transcript: text)
        XCTAssertTrue(verified.candidates.isEmpty)
        XCTAssertEqual(verified.dropped, ["Stretch", "Stretch"])
    }

    func testListNamesMustExistOrBeSpoken() {
        let text = "add sunscreen to my packing list and buy stamps"
        let out = verifier.verify([
            ModelProposal(kind: .task, title: "Sunscreen", quote: "add sunscreen to my packing list", listName: "Packing"),
            ModelProposal(kind: .task, title: "Buy stamps", quote: "buy stamps", listName: "Errands"),
            ModelProposal(kind: .task, title: "Get sunscreen", quote: "sunscreen", listName: "grocery")
        ], transcript: text, listNames: OrganizerFixture.defaultLists)
        XCTAssertEqual(out.candidates.map(\.listName), ["Packing", nil, "Groceries"])
    }

    func testCommandOnlySuggestionsAreNotItems() {
        let text = "Add this to my stack, read the paper on transformers."
        let out = verifier.verify([
            ModelProposal(kind: .later, title: "Add to stack", quote: "Add this to my stack"),
            ModelProposal(kind: .later, title: "Read the paper on transformers", quote: "read the paper on transformers")
        ], transcript: text)
        XCTAssertEqual(out.candidates.map(\.title), ["Read the paper on transformers"])
        XCTAssertEqual(out.dropped, [])
    }

    func testSpokenCommandsDecideTheKind() {
        let text = "Buy milk, add it to my stack. Call the bank and remind me to pay rent at 6 pm."
        let out = verifier.verify([
            ModelProposal(kind: .task, title: "Buy milk", quote: "Buy milk"),
            ModelProposal(kind: .task, title: "Call the bank", quote: "Call the bank"),
            ModelProposal(kind: .task, title: "Pay rent", quote: "pay rent at 6 pm")
        ], transcript: text)
        XCTAssertEqual(out.candidates.map(\.kind), [.later, .task, .reminder])
        XCTAssertEqual(out.candidates.last?.remindAt, OrganizerFixture.date(2025, 3, 12, 18))
        XCTAssertTrue(out.candidates[0].reason.hasSuffix("Heard “add it to my stack”"), out.candidates[0].reason)
    }

    func testLaterStackModeAndLimits() {
        let text = "watch the WWDC session on SwiftUI"
        let out = verifier.verify([
            ModelProposal(kind: .task, title: "Watch WWDC SwiftUI session", quote: "watch the WWDC session on SwiftUI")
        ], transcript: text, mode: .laterStack)
        XCTAssertEqual(out.candidates.map(\.kind), [.later])

        let many = (0..<20).map { _ in ModelProposal(kind: .note, title: "Watch", quote: "watch the WWDC session") }
        let capped = verifier.verify(many, transcript: text)
        XCTAssertEqual(capped.candidates.count, 1, "duplicates are merged")

        let long = String(repeating: "very ", count: 60) + "long title"
        XCTAssertLessThanOrEqual(OrganizerVerifier.capped(long).count, OrganizerVerifier.maxTitleLength + 1)
    }
}
