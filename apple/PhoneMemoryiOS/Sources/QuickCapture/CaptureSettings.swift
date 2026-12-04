import Foundation
import MemoryCore

enum CaptureLanguage: String, CaseIterable, Identifiable, Sendable {
    case englishIndia = "en-IN"
    case hindiEnglish = "hi-IN"

    var id: String { rawValue }
    var locale: Locale { Locale(identifier: rawValue) }

    var label: String {
        switch self {
        case .englishIndia: return "English (India)"
        case .hindiEnglish: return "Hindi + English"
        }
    }
}

enum SilenceAutoStop: Int, CaseIterable, Identifiable, Sendable {
    case off = 0
    case twoSeconds = 2
    case threeSeconds = 3
    case fiveSeconds = 5

    var id: Int { rawValue }
    var seconds: TimeInterval? { self == .off ? nil : TimeInterval(rawValue) }

    var label: String {
        self == .off ? "Off: stop it yourself" : "After \(rawValue) s of silence"
    }
}

enum OrganizerPreference: String, CaseIterable, Identifiable, Sendable {
    case automatic
    case appleIntelligenceOnly
    case rulesOnly

    var id: String { rawValue }

    var label: String {
        switch self {
        case .automatic: return "Automatic"
        case .appleIntelligenceOnly: return "Apple Intelligence only"
        case .rulesOnly: return "Rules only"
        }
    }

    var explanation: String {
        switch self {
        case .automatic:
            return "Apple Intelligence on this iPhone when it's available, otherwise the built-in rules. Every card says which one ran and why."
        case .appleIntelligenceOnly:
            return "Only Apple Intelligence. If it can't run, the capture waits on its card until you choose rules."
        case .rulesOnly:
            return "Only the built-in English and Hinglish rules. Fast and predictable."
        }
    }
}

/// Capture preferences. Stored in standard UserDefaults (no content), so DEBUG launch arguments such
/// as `-organizerPreference rulesOnly` override them.
@MainActor
final class CaptureSettings: ObservableObject {
    private enum Keys {
        static let language = "captureLanguage"
        static let silence = "silenceAutoStop"
        static let organizer = "organizerPreference"
        static let haptics = "captureHaptics"
    }

    private let defaults: UserDefaults

    @Published var language: CaptureLanguage {
        didSet { defaults.set(language.rawValue, forKey: Keys.language) }
    }

    @Published var silenceAutoStop: SilenceAutoStop {
        didSet { defaults.set(silenceAutoStop.rawValue, forKey: Keys.silence) }
    }

    @Published var organizer: OrganizerPreference {
        didSet { defaults.set(organizer.rawValue, forKey: Keys.organizer) }
    }

    @Published var haptics: Bool {
        didSet { defaults.set(haptics, forKey: Keys.haptics) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        language = defaults.string(forKey: Keys.language).flatMap(CaptureLanguage.init(rawValue:)) ?? .englishIndia
        // integer(forKey:)/bool(forKey:) also read string values passed as launch arguments.
        silenceAutoStop = defaults.object(forKey: Keys.silence) == nil
            ? .threeSeconds
            : SilenceAutoStop(rawValue: defaults.integer(forKey: Keys.silence)) ?? .threeSeconds
        organizer = defaults.string(forKey: Keys.organizer).flatMap(OrganizerPreference.init(rawValue:)) ?? .automatic
        haptics = defaults.object(forKey: Keys.haptics) == nil ? true : defaults.bool(forKey: Keys.haptics)
    }
}
