import ActivityKit
import Foundation

/// Live Activity shown while a spoken thought is captured and just after (Lock Screen and Dynamic
/// Island, spec: Access points). At the owner's request it shows what was heard and where it was filed, so a
/// capture made from the Action button on a locked iPhone is confirmed without unlocking. It ends a
/// minute after filing (`SharedCaptureState.outcomeVisibleSeconds`). Nothing here is written to the
/// App Group; widgets stay counts-only.
struct CaptureActivityAttributes: ActivityAttributes, Sendable {
    enum Phase: String, Codable, Hashable, Sendable {
        case listening
        case organizing
        case filed
        /// Organized on a locked iPhone; sealed until unlock, reminders already scheduled.
        case filedWhileLocked
        /// The transcript is sealed; it will be organized at unlock.
        case savedWhileLocked
        case nothingHeard
        case failed
    }

    /// One filed item, for example ("REMINDER", "Call mom", "Today 6:00 PM").
    struct FiledLine: Codable, Hashable, Sendable {
        /// `OrganizedItemKind.rawValue`.
        var kind: String
        var title: String
        /// Where it went or when it's due.
        var detail: String
    }

    struct ContentState: Codable, Hashable, Sendable {
        var phase: Phase
        var startedAt: Date
        var endedAt: Date?
        /// For example "2 tasks · 1 reminder".
        var summary: String?
        /// What was heard (the start of the transcript, or its latest words while listening).
        var heard: String?
        var lines: [FiledLine] = []
        /// Filed items not listed in `lines`.
        var moreCount = 0
        /// Which organizer filed it, for example "Rules".
        var organizer: String?
        var note: String?

        var isListening: Bool { phase == .listening }

        var headline: String {
            switch phase {
            case .listening: return "Listening"
            case .organizing: return "Organizing"
            case .filed, .filedWhileLocked: return "Filed"
            case .savedWhileLocked: return "Saved"
            case .nothingHeard: return "Didn't catch that"
            case .failed: return "Needs a look"
            }
        }
    }

    /// "Phone Memory", or "Later stack" when everything said goes to the Later stack.
    var modeLabel: String
    var captureID: UUID?
}

extension CaptureActivityAttributes.ContentState {
    static let maxHeardCharacters = 160
    static let maxLines = 3
    static let maxTitleCharacters = 60

    /// Keeps the start of `text` (or its end, for a live transcript) within `limit` characters.
    static func excerpt(_ text: String, limit: Int = maxHeardCharacters, keepEnd: Bool = false) -> String? {
        let flat = text.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
        guard !flat.isEmpty else { return nil }
        guard flat.count > limit else { return flat }
        if keepEnd {
            return "…" + String(flat.suffix(limit - 1)).trimmingCharacters(in: .whitespaces)
        }
        return String(flat.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "…"
    }
}
