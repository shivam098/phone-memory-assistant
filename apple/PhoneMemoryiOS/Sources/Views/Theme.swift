import MemoryCore
import SwiftUI

enum Theme {
    static let background = Color(red: 0x0E / 255, green: 0x0F / 255, blue: 0x1A / 255)
    static let surface = Color(red: 0x1A / 255, green: 0x1B / 255, blue: 0x29 / 255)
    static let surfaceRaised = Color(red: 0x24 / 255, green: 0x25 / 255, blue: 0x38 / 255)
    static let primary = Color(red: 0x7C / 255, green: 0x6F / 255, blue: 0xF0 / 255)
    static let primaryDeep = Color(red: 0x55 / 255, green: 0x48 / 255, blue: 0xD8 / 255)
    static let recording = Color(red: 0xFF / 255, green: 0x45 / 255, blue: 0x5F / 255)

    static func color(for kind: OrganizedItemKind) -> Color {
        switch kind {
        case .task: return Color(red: 0x34 / 255, green: 0xC7 / 255, blue: 0x59 / 255)
        case .reminder: return Color(red: 0xFF / 255, green: 0x37 / 255, blue: 0x5F / 255)
        case .later: return Color(red: 0xFF / 255, green: 0x9F / 255, blue: 0x0A / 255)
        case .note: return Color(red: 0x64 / 255, green: 0xD2 / 255, blue: 0xFF / 255)
        }
    }

    static func color(hex: String) -> Color {
        let digits = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return primary }
        return Color(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }
}

struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

extension View {
    func card() -> some View { modifier(CardBackground()) }
}

/// Which organizer produced a result (spec: Speech and organizers). Shown on every card and item.
struct OrganizerBadge: View {
    let engine: OrganizerEngineKind?

    var body: some View {
        Label(text, systemImage: icon)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.18), in: Capsule())
            .foregroundStyle(tint)
            .accessibilityLabel("Organized by \(text)")
    }

    private var text: String { engine?.shortLabel ?? "Not organized" }

    private var icon: String {
        switch engine {
        case .appleIntelligence: return "sparkles"
        case .rules: return "list.bullet.rectangle"
        case .manual: return "hand.point.up.left"
        case nil: return "exclamationmark.circle"
        }
    }

    private var tint: Color {
        switch engine {
        case .appleIntelligence: return Theme.primary
        case .rules: return Color(red: 0x64 / 255, green: 0xD2 / 255, blue: 0xFF / 255)
        case .manual: return .secondary
        case nil: return .orange
        }
    }
}

/// Where the data went (spec §0.2). Speak-to-organize results are always "Offline".
struct EgressBadge: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "iphone")
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.green.opacity(0.15), in: Capsule())
            .foregroundStyle(Color.green)
            .accessibilityLabel("Egress: \(text). Nothing left this iPhone.")
    }
}

struct KindChip: View {
    let kind: OrganizedItemKind

    var body: some View {
        Label(kind.label, systemImage: kind.systemImage)
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Theme.color(for: kind).opacity(0.18), in: Capsule())
            .foregroundStyle(Theme.color(for: kind))
    }
}

enum DueText {
    /// "Today, 5:00 PM", "Tomorrow", "Mon 8 Dec", with "Overdue" when in the past.
    static func format(_ date: Date, hasTime: Bool, now: Date = Date(), calendar: Calendar = .current) -> String {
        var day: String
        if calendar.isDateInToday(date) {
            day = "Today"
        } else if calendar.isDateInTomorrow(date) {
            day = "Tomorrow"
        } else if calendar.isDateInYesterday(date) {
            day = "Yesterday"
        } else {
            day = date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        }
        if hasTime {
            day += ", " + date.formatted(date: .omitted, time: .shortened)
        }
        let overdue = hasTime ? date < now : calendar.startOfDay(for: date) < calendar.startOfDay(for: now)
        return overdue ? "Overdue · \(day)" : day
    }

    static func isOverdue(_ date: Date, hasTime: Bool, now: Date = Date(), calendar: Calendar = .current) -> Bool {
        hasTime ? date < now : calendar.startOfDay(for: date) < calendar.startOfDay(for: now)
    }
}

/// A short "what was this filed from" line resolved against the vault (spec: Speech and organizers).
enum EvidenceText {
    @MainActor
    static func quote(for item: OrganizedItem, in workspace: MemoryWorkspaceModel?) -> String? {
        guard let span = item.evidence, let workspace,
              let source = workspace.sources.first(where: { $0.id == span.source }) else { return nil }
        return span.resolve(in: source)
    }

    @MainActor
    static func transcript(sourceId: UUID, in workspace: MemoryWorkspaceModel?) -> String? {
        guard let source = workspace?.sources.first(where: { $0.id == sourceId }) else { return nil }
        let text = source.segments.map(\.text).joined(separator: "\n")
        return text.isEmpty ? nil : text
    }
}
