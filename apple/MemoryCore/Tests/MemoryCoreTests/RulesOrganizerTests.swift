import Foundation
import XCTest
@testable import MemoryCore

final class RulesOrganizerTests: XCTestCase {
    private let organizer = RulesOrganizer(now: OrganizerFixture.now, calendar: OrganizerFixture.calendar)
    private func d(_ m: Int, _ day: Int, _ h: Int = 0, _ min: Int = 0) -> Date {
        OrganizerFixture.date(2025, m, day, h, min)
    }

    private func organize(_ text: String, mode: QuickCaptureMode = .organize) -> [OrganizerCandidate] {
        let out = organizer.organize(text, mode: mode, listNames: OrganizerFixture.defaultLists)
        XCTAssertEqual(out.engine, .rules)
        return out.candidates
    }

    private func evidence(_ c: OrganizerCandidate, in text: String) -> String? {
        UnicodeScalarSlice.slice(text, startScalar: c.evidenceRange.lowerBound, endScalar: c.evidenceRange.upperBound)
    }

    func testReminderWithTime() throws {
        let text = "Remind me to call mom tomorrow at 5 pm"
        let items = organize(text)
        XCTAssertEqual(items.count, 1)
        let r = try XCTUnwrap(items.first)
        XCTAssertEqual(r.kind, .reminder)
        XCTAssertEqual(r.title, "Call mom")
        XCTAssertEqual(r.remindAt, d(3, 13, 17))
        XCTAssertEqual(r.dueDate, d(3, 13, 17))
        XCTAssertTrue(r.dueHasTime)
        XCTAssertEqual(evidence(r, in: text), text)
        XCTAssertTrue(r.reason.contains("Remind me"), r.reason)
    }

    func testReminderWithoutTimeAsksForOne() throws {
        let r = try XCTUnwrap(organize("Remind me tomorrow to submit the expense report").first)
        XCTAssertEqual(r.kind, .reminder)
        XCTAssertEqual(r.title, "Submit the expense report")
        XCTAssertEqual(r.dueDate, d(3, 13))
        XCTAssertFalse(r.dueHasTime)
        XCTAssertNil(r.remindAt)
    }

    func testTaskFromNeedTo() throws {
        let items = organize("I need to buy a birthday gift for Riya by Friday")
        XCTAssertEqual(items.count, 1)
        let t = try XCTUnwrap(items.first)
        XCTAssertEqual(t.kind, .task)
        XCTAssertEqual(t.title, "Buy a birthday gift for Riya")
        XCTAssertEqual(t.dueDate, d(3, 14))
        XCTAssertFalse(t.dueHasTime)
        XCTAssertNil(t.remindAt)
        XCTAssertNil(t.listName)
    }

    func testLaterStackPhrases() throws {
        let a = try XCTUnwrap(organize("Add this to my stack: check out the new Swift concurrency talk").first)
        XCTAssertEqual(a.kind, .later)
        XCTAssertEqual(a.title, "Check out the new Swift concurrency talk")

        let b = try XCTUnwrap(organize("Look into solar panels for the roof later").first)
        XCTAssertEqual(b.kind, .later)
        XCTAssertEqual(b.title, "Look into solar panels for the roof")

        let c = try XCTUnwrap(organize("baad mein dekhna, Rust ka async book").first)
        XCTAssertEqual(c.kind, .later)
        XCTAssertEqual(c.title, "Rust ka async book")

        let e = try XCTUnwrap(organize("बाद में देखना नया कैमरा रिव्यू").first)
        XCTAssertEqual(e.kind, .later)
        XCTAssertEqual(e.title, "नया कैमरा रिव्यू")
    }

    func testHinglishTaskWithDate() throws {
        let t = try XCTUnwrap(organize("kal subah 9 baje doctor ko call karna hai").first)
        XCTAssertEqual(t.kind, .task)
        XCTAssertEqual(t.title, "Doctor ko call karna")
        XCTAssertEqual(t.dueDate, d(3, 13, 9))
        XCTAssertTrue(t.dueHasTime)
    }

    func testHinglishReminderWithoutTime() throws {
        let r = try XCTUnwrap(organize("yaad dilana kal mummy ko call karna").first)
        XCTAssertEqual(r.kind, .reminder)
        XCTAssertEqual(r.title, "Mummy ko call karna")
        XCTAssertEqual(r.dueDate, d(3, 13))
        XCTAssertNil(r.remindAt)
    }

    func testDevanagariTask() throws {
        let text = "कल सुबह 9 बजे दूध लाना है"
        let t = try XCTUnwrap(organize(text).first)
        XCTAssertEqual(t.kind, .task)
        XCTAssertEqual(t.title, "दूध लाना")
        XCTAssertEqual(t.dueDate, d(3, 13, 9))
        XCTAssertEqual(evidence(t, in: text), text)
    }

    func testSeveralItemsFromOneUtterance() {
        let text = "Remind me to call mom at 6. Also I need to buy milk, and add this to my stack: read the paper on transformers."
        let items = organize(text)
        XCTAssertEqual(items.map(\.kind), [.reminder, .task, .later])
        XCTAssertEqual(items.map(\.title), ["Call mom", "Buy milk", "Read the paper on transformers"])
        XCTAssertEqual(items.first?.remindAt, d(3, 12, 18))
        XCTAssertEqual(items.map { evidence($0, in: text) }, [
            "Remind me to call mom at 6",
            "I need to buy milk",
            "add this to my stack: read the paper on transformers"
        ])
    }

    func testListOfGroceries() {
        let items = organize("Add milk, eggs and bread to my groceries list")
        XCTAssertEqual(items.map(\.title), ["Milk", "Eggs", "Bread"])
        XCTAssertEqual(Set(items.map(\.kind)), [.task])
        XCTAssertEqual(Set(items.compactMap(\.listName)), ["Groceries"])
    }

    func testKnownListWithoutTheWordList() {
        let items = organize("put batteries on groceries")
        XCTAssertEqual(items.map(\.title), ["Batteries"])
        XCTAssertEqual(items.first?.listName, "Groceries")
    }

    func testNewListNameIsKeptAsSpoken() {
        let items = organize("add sunscreen and a hat to my packing list")
        XCTAssertEqual(items.map(\.title), ["Sunscreen", "Hat"])
        XCTAssertEqual(items.first?.listName, "Packing")
    }

    func testHinglishList() {
        let items = organize("groceries list mein doodh aur ande daal do")
        XCTAssertEqual(items.map(\.title), ["Doodh", "Ande"])
        XCTAssertEqual(Set(items.compactMap(\.listName)), ["Groceries"])
    }

    func testPronounFollowUpChangesThePreviousItem() throws {
        let text = "Check out the new Pixel camera review. Add it to my stack."
        let items = organize(text)
        XCTAssertEqual(items.count, 1)
        let item = try XCTUnwrap(items.first)
        XCTAssertEqual(item.kind, .later)
        XCTAssertEqual(item.title, "Check out the new Pixel camera review")
        XCTAssertEqual(evidence(item, in: text), "Check out the new Pixel camera review. Add it to my stack")
    }

    func testNotesAndIdeas() throws {
        let idea = try XCTUnwrap(organize("Idea: a podcast about Indian startups").first)
        XCTAssertEqual(idea.kind, .note)
        XCTAssertEqual(idea.title, "A podcast about Indian startups")

        let plain = organize("The client meeting went well and they liked the demo")
        XCTAssertEqual(plain.map(\.kind), [.note])
        XCTAssertEqual(plain.first?.title, "The client meeting went well and they liked the demo")
        XCTAssertNil(plain.first?.dueDate)
    }

    func testFollowUpSentenceBecomesNotes() throws {
        let items = organize("Idea for the app: a weekly digest. It could go out every Sunday.")
        XCTAssertEqual(items.count, 1)
        let note = try XCTUnwrap(items.first)
        XCTAssertEqual(note.kind, .note)
        XCTAssertEqual(note.title, "Idea for the app: a weekly digest")
        XCTAssertEqual(note.notes, "It could go out every Sunday.")
    }

    func testLaterStackModeFilesEverythingAsLater() {
        let items = organize("buy a new charger and call the plumber tomorrow", mode: .laterStack)
        XCTAssertFalse(items.isEmpty)
        XCTAssertEqual(Set(items.map(\.kind)), [.later])
        XCTAssertEqual(items.first?.title, "Buy a new charger")
    }

    func testEmptyAndFillerOnlyTranscripts() {
        XCTAssertTrue(organize("").isEmpty)
        XCTAssertTrue(organize("   ").isEmpty)
        XCTAssertTrue(organize("um okay so").isEmpty)
    }

    func testEvidenceAlwaysPointsInsideTheTranscript() {
        let samples = [
            "Remind me to call mom at 6. Also I need to buy milk, and add this to my stack: read the paper on transformers.",
            "कल सुबह 9 बजे दूध लाना है और बाद में देखना नया कैमरा रिव्यू",
            "groceries list mein doodh aur ande daal do",
            "Idea for the app: a weekly digest. It could go out every Sunday."
        ]
        for text in samples {
            let count = text.unicodeScalars.count
            for c in organize(text) {
                XCTAssertGreaterThanOrEqual(c.evidenceRange.lowerBound, 0)
                XCTAssertLessThanOrEqual(c.evidenceRange.upperBound, count)
                XCTAssertFalse(c.evidenceRange.isEmpty)
                XCTAssertFalse(c.reason.isEmpty)
            }
        }
    }

    func testClausesSplitOnlyWhenANewCommandStarts() {
        let text = "buy milk, eggs and bread and then call the bank"
        let tokens = SpokenTokenizer.tokenize(text)
        let clauses = RulesOrganizer.clauses(tokens: tokens, scalars: Array(text.unicodeScalars))
        let words = clauses.map { c in c.tokens.map { tokens[$0].raw }.joined(separator: " ") }
        XCTAssertEqual(words, ["buy milk eggs and bread", "call the bank"])
    }
}
