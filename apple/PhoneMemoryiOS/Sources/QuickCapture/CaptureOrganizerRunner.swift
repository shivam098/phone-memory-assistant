import Foundation
import FoundationModels
import MemoryCore

@available(iOS 26.0, *)
@Generable
enum GeneratedItemKind {
    case task
    case reminder
    case later
    case note
}

@available(iOS 26.0, *)
@Generable
struct GeneratedItem {
    @Guide(description: "task: something to do. reminder: the speaker asks to be reminded, or it must happen at a time. later: something to look at, read, watch or think about later, or something they say to add to their stack. note: an idea, observation or fact to keep.")
    var kind: GeneratedItemKind

    @Guide(description: "A short title using the speaker's own words, at most 12 words, without filler such as 'remind me to' or 'I need to'.")
    var title: String

    @Guide(description: "The exact words from the transcript that this item comes from, copied character for character.")
    var quote: String

    @Guide(description: "Time words exactly as spoken, such as 'tomorrow at 5 pm', 'kal shaam' or 'next Monday'. Empty if no time was said.")
    var when: String

    @Guide(description: "The name of a list the speaker asked to put this in, or empty.")
    var list: String
}

@available(iOS 26.0, *)
@Generable
struct GeneratedCapture {
    @Guide(description: "One entry per separate thing the speaker wants to remember, in the order spoken.", .maximumCount(8))
    var items: [GeneratedItem]
}

struct OrganizerTimeout: LocalizedError {
    var errorDescription: String? { "Apple Intelligence took too long." }
}

/// Runs `operation`, giving up after `seconds` (the operation is cancelled, and not awaited).
func withDeadline<T: Sendable>(seconds: Double, _ operation: @escaping @Sendable () async throws -> T) async throws -> T {
    let gate = OnceGate()
    return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        let work = Task {
            do {
                let value = try await operation()
                if gate.claim() { continuation.resume(returning: value) }
            } catch {
                if gate.claim() { continuation.resume(throwing: error) }
            }
        }
        Task {
            try? await Task.sleep(for: .seconds(seconds))
            if gate.claim() {
                work.cancel()
                continuation.resume(throwing: OrganizerTimeout())
            }
        }
    }
}

enum OrganizeOutcome {
    case organized(OrganizerOutput, reason: String)
    /// "Apple Intelligence only" was chosen and it couldn't run; the capture waits for a decision.
    case needsAttention(problem: String)
}

/// Chooses and runs the organizer for a transcript (spec: Speech and organizers). Every outcome carries the reason
/// that organizer ran; nothing switches silently.
@MainActor
final class CaptureOrganizerRunner {
    private var prewarmed: AnyObject?

    struct Availability {
        var isAvailable: Bool
        var reason: String
    }

    static func appleIntelligenceAvailability(for language: CaptureLanguage) -> Availability {
        guard #available(iOS 26.0, *) else {
            return Availability(isAvailable: false, reason: "Apple Intelligence organizing needs iOS 26 or later.")
        }
        let model = SystemLanguageModel.default
        switch model.availability {
        case .available:
            if model.supportsLocale(language.locale) {
                return Availability(isAvailable: true, reason: "Apple Intelligence is on and supports \(language.label).")
            }
            // iOS 26 lists English for the US, UK and Australia but not India. An Indian English
            // transcript is still English, so the language decides (Hindi isn't listed in iOS 26).
            if let code = language.locale.language.languageCode?.identifier,
               model.supportsLocale(Locale(identifier: code)) {
                let name = Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
                return Availability(isAvailable: true, reason: "Apple Intelligence is on and supports \(name).")
            }
            return Availability(isAvailable: false, reason: "Apple Intelligence doesn't support \(language.label) yet.")
        case .unavailable(.deviceNotEligible):
            return Availability(isAvailable: false, reason: "This iPhone doesn't support Apple Intelligence.")
        case .unavailable(.appleIntelligenceNotEnabled):
            return Availability(isAvailable: false, reason: "Apple Intelligence is turned off in Settings.")
        case .unavailable(.modelNotReady):
            return Availability(isAvailable: false, reason: "Apple Intelligence is still getting ready on this iPhone.")
        case .unavailable:
            return Availability(isAvailable: false, reason: "Apple Intelligence isn't available right now.")
        }
    }

    /// Loads the model while the user is still speaking, so organizing starts sooner.
    func prewarm(preference: OrganizerPreference, language: CaptureLanguage, listNames: [String]) {
        guard preference != .rulesOnly, #available(iOS 26.0, *),
              Self.appleIntelligenceAvailability(for: language).isAvailable else { return }
        let session = Self.makeSession(listNames: listNames)
        session.prewarm()
        prewarmed = session
    }

    func organize(
        transcript: String,
        mode: QuickCaptureMode,
        listNames: [String],
        preference: OrganizerPreference,
        language: CaptureLanguage,
        now: Date
    ) async -> OrganizeOutcome {
        defer { prewarmed = nil }
        // A Recorder transcript can be much longer than a spoken thought. Keep tokenization,
        // rule parsing and proposal verification off the UI/recording-control actor.
        func runRules() async -> OrganizerOutput {
            await Task.detached(priority: .utility) {
                RulesOrganizer(now: now).organize(transcript, mode: mode, listNames: listNames)
            }.value
        }
        if preference == .rulesOnly {
            return .organized(
                await runRules(),
                reason: "You chose the rules organizer."
            )
        }

        let availability = Self.appleIntelligenceAvailability(for: language)
        guard availability.isAvailable, #available(iOS 26.0, *) else {
            if preference == .appleIntelligenceOnly {
                return .needsAttention(problem: "\(availability.reason) Your words are saved. Organize them with rules, or try again later.")
            }
            return .organized(
                await runRules(),
                reason: "\(availability.reason) The rules organizer filed this instead."
            )
        }

        do {
            let session = (prewarmed as? LanguageModelSession) ?? Self.makeSession(listNames: listNames)
            let proposals = try await withDeadline(seconds: 20) {
                try await Self.propose(session: session, transcript: transcript)
            }
            let output = await Task.detached(priority: .utility) {
                OrganizerVerifier(now: now).verify(proposals, transcript: transcript, mode: mode, listNames: listNames)
            }.value
            if output.candidates.isEmpty {
                if preference == .appleIntelligenceOnly {
                    return .needsAttention(problem: "Apple Intelligence didn't find anything it could tie to your words. Your words are saved. Organize them with rules, or keep them as a note.")
                }
                return .organized(await runRules(), reason: "Apple Intelligence's suggestions didn't match your words, so the rules organizer filed this instead.")
            }
            let dropped = output.dropped.isEmpty ? "" : " \(output.dropped.count) suggestion(s) that didn't match your words weren't filed."
            return .organized(output, reason: "Apple Intelligence on this iPhone organized this.\(dropped)")
        } catch {
            let why = Self.describe(error)
            if preference == .appleIntelligenceOnly {
                return .needsAttention(problem: "\(why) Your words are saved. Organize them with rules, or try again.")
            }
            return .organized(
                await runRules(),
                reason: "\(why) The rules organizer filed this instead."
            )
        }
    }

    @available(iOS 26.0, *)
    private static func makeSession(listNames: [String]) -> LanguageModelSession {
        let lists = listNames.isEmpty ? "Inbox" : listNames.joined(separator: ", ")
        let instructions = """
        You file a person's spoken thoughts into their personal organizer. The prompt is a transcript of \
        what they said, sometimes mixing English and Hindi (Hinglish) in Roman or Devanagari script.
        Split it into separate items, one per distinct thing to remember, and choose a kind for each:
        task for something to do; reminder when they ask to be reminded or it must happen at a time; \
        later when they say to add it to their stack or to look at, read, watch or think about it later \
        (for example "baad mein dekhna"); note for an idea, observation or fact.
        Words such as "add this to my stack", "remind me" or "baad mein dekhna" are not items of their own: \
        they give the kind of the item they are about.
        Copy each item's words exactly from the transcript into quote. Never add details that were not said. \
        Put spoken time words in when, exactly as said. Titles are short and use the speaker's words.
        Their lists are: \(lists).
        """
        return LanguageModelSession(instructions: instructions)
    }

    @available(iOS 26.0, *)
    private static func propose(session: LanguageModelSession, transcript: String) async throws -> [ModelProposal] {
        // The iOS 27 SDK renames `sampling:` to `samplingMode:` (back-deployed to iOS 26) and deprecates the
        // old name; Xcode 26's SDK has only the old one.
        #if compiler(>=6.4)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 900)
        #else
        let options = GenerationOptions(sampling: .greedy, maximumResponseTokens: 900)
        #endif
        let response = try await session.respond(
            to: "Transcript: \(transcript)",
            generating: GeneratedCapture.self,
            options: options
        )
        return response.content.items.map { item in
            let kind: OrganizedItemKind
            switch item.kind {
            case .task: kind = .task
            case .reminder: kind = .reminder
            case .later: kind = .later
            case .note: kind = .note
            }
            let when = item.when.trimmingCharacters(in: .whitespacesAndNewlines)
            let list = item.list.trimmingCharacters(in: .whitespacesAndNewlines)
            return ModelProposal(
                kind: kind,
                title: item.title,
                quote: item.quote,
                when: when.isEmpty ? nil : when,
                listName: list.isEmpty ? nil : list
            )
        }
    }

    private static func describe(_ error: Error) -> String {
        if error is OrganizerTimeout { return "Apple Intelligence took too long." }
        if #available(iOS 26.0, *), let generation = error as? LanguageModelSession.GenerationError {
            switch generation {
            case .guardrailViolation:
                return "Apple Intelligence declined this text (safety guardrails)."
            case .unsupportedLanguageOrLocale:
                return "Apple Intelligence doesn't support this language yet."
            case .exceededContextWindowSize:
                return "This was too long for Apple Intelligence."
            case .assetsUnavailable:
                return "Apple Intelligence isn't ready on this iPhone right now."
            case .rateLimited, .concurrentRequests:
                return "Apple Intelligence is busy."
            default:
                return "Apple Intelligence couldn't organize this."
            }
        }
        let ns = error as NSError
        let domain = ns.domain.split(separator: ".").last.map(String.init) ?? ns.domain
        return "Apple Intelligence couldn't organize this (\(domain) \(ns.code))."
    }
}
