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

    func testPeriodOfPmEndsTheSentenceBeforeANewCommand() {
        let text = "Remind me to call Mom at 6 p.m. I need to buy milk."
        let items = organize(text)
        XCTAssertEqual(items.map(\.kind), [.reminder, .task])
        XCTAssertEqual(items.map(\.title), ["Call Mom", "Buy milk"])
        XCTAssertEqual(items.first?.remindAt, d(3, 12, 18))
        XCTAssertEqual(items.first.flatMap { evidence($0, in: text) }, "Remind me to call Mom at 6 p.m")

        // Mid-sentence, "a.m." stays part of the sentence.
        let one = organize("I need to meet Ravi at 11 a.m. with the documents")
        XCTAssertEqual(one.map(\.title), ["Meet Ravi with the documents"])
        XCTAssertEqual(one.first?.dueDate, d(3, 12, 11))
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

    func testCaptureCutOffMidSentenceKeepsWhatCameBefore() throws {
        // Stop, the silence auto-stop or a microphone change can end a capture mid-sentence.
        let text = "Remind me to call mom tomorrow at 6 PM. Also, I need to"
        let items = organize(text)
        XCTAssertEqual(items.count, 1)
        let r = try XCTUnwrap(items.first)
        XCTAssertEqual(r.kind, .reminder)
        XCTAssertEqual(r.title, "Call mom")
        XCTAssertEqual(r.remindAt, d(3, 13, 18))
        XCTAssertEqual(evidence(r, in: text), "Remind me to call mom tomorrow at 6 PM")

        // … or right after "I" (the app killed mid-capture in the tour's test08 filed a note "I").
        let lone = "Remind me to call mom tomorrow at 6 PM. Also, I"
        let loneItems = organize(lone)
        XCTAssertEqual(loneItems.map(\.kind), [.reminder])
        XCTAssertEqual(loneItems.first.flatMap { evidence($0, in: lone) }, "Remind me to call mom tomorrow at 6 PM")
        XCTAssertEqual(organize("Doodh lena hai. Aur main").map(\.title), ["Doodh lena"])
        XCTAssertEqual(organize("दूध लेना है। और मैं").map(\.title), ["दूध लेना"])
        XCTAssertEqual(organize("I").count, 0)
        XCTAssertEqual(organize("I love this idea for the app").map(\.kind), [.note])

        let later = organize("Add this to my stack: read the paper on transformers. Mujhe")
        XCTAssertEqual(later.map(\.kind), [.later])

        // "Do it" refers back to the reminder; it is already something to do, so it keeps its alert.
        let kept = try XCTUnwrap(organize("Remind me to call mom at 6 pm. I need to do it.").first)
        XCTAssertEqual(kept.kind, .reminder)
        XCTAssertEqual(kept.remindAt, d(3, 12, 18))

        // A whole command still refers back.
        XCTAssertEqual(organize("A podcast about Indian startups. Add a task.").map(\.kind), [.task])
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

    // MARK: - What the on-device recognizer actually returned for synthesized test speech

    private func summary(_ items: [OrganizerCandidate]) -> [String] {
        items.map { "\($0.kind.rawValue.lowercased()): \($0.title)\($0.listName.map { " → \($0)" } ?? "")" }
    }

    func testRecognizerDroppedTheListVerb() {
        // Said "Add milk, eggs and bread to my groceries list"; the recognizer dropped "Add".
        let items = organize("Milk, eggs and bread to my groceries list.")
        XCTAssertEqual(summary(items), ["task: Milk → Groceries", "task: Eggs → Groceries", "task: Bread → Groceries"])
        XCTAssertEqual(summary(organize("Talk to my manager about the list.")), ["note: Talk to my manager about the list"])
    }

    func testLeadInBeforeACommaPointsForward() throws {
        let text = "Remind me to call mom tomorrow at 6 PM. Also, I need to buy milk and add this to my stack, "
            + "read the paper on Transformers. Idea for the app, a wiki digest that goes out every Sunday."
        let items = organize(text)
        XCTAssertEqual(summary(items), [
            "reminder: Call mom",
            "task: Buy milk",
            "later: Read the paper on Transformers",
            "note: Idea for the app, a wiki digest that goes out every Sunday"
        ])
        XCTAssertEqual(items.first?.remindAt, d(3, 13, 18))
        XCTAssertEqual(evidence(items[2], in: text), "add this to my stack, read the paper on Transformers")
        // "it" points back: the stack phrase still moves the previous item.
        XCTAssertEqual(summary(organize("Buy a new charger, add it to my stack")), ["later: Buy a new charger"])
    }

    func testHindiCommandsSplitAfterTheirVerb() throws {
        let devanagariSpeech = organize("So behen nau baje Doctor ko Kaul karna hai baad mein dekhna nava camera review")
        XCTAssertEqual(summary(devanagariSpeech), ["task: Behen Doctor ko Kaul karna", "later: Nava camera review"])
        XCTAssertEqual(devanagariSpeech.first?.dueDate, d(3, 13, 9))
        XCTAssertEqual(devanagariSpeech.first?.dueHasTime, true)

        let text = "Shaam panch bej mummy ko call kar yaad dilana baad mein dekhna nava camera review "
            + "Doodh aur bread groceries list mein dal Do."
        let items = organize(text)
        XCTAssertEqual(summary(items), [
            "reminder: Mummy ko call kar",
            "later: Nava camera review",
            "task: Doodh → Groceries",
            "task: Bread → Groceries"
        ])
        XCTAssertEqual(items.first?.remindAt, d(3, 12, 17))
        XCTAssertEqual(evidence(items[1], in: text), "baad mein dekhna nava camera review")

        // A time after the verb belongs to the same command.
        let one = organize("mummy ko call karna hai shaam ko, yaad dilana")
        XCTAssertEqual(summary(one), ["reminder: Mummy ko call karna"])
        XCTAssertEqual(summary(organize("doodh lena hai aur bijli ka bill bharna hai")), [
            "task: Doodh lena", "task: Bijli ka bill bharna"
        ])
    }
}
