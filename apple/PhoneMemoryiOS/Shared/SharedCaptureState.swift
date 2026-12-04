import Foundation

/// What the widgets and the control may know, shared through the App Group.
/// Counts and capture state only: no titles, notes or transcripts are written here, because the
/// App Group container is readable while the iPhone is locked.
struct SharedCaptureSnapshot: Codable, Equatable, Sendable {
    var isCapturing = false
    var captureStartedAt: Date?
    var captureID: UUID?
    var captureIsLaterStack = false
    /// False while the organizer is locked or unreadable; widgets then show no numbers.
    var countsAvailable = false
    var laterOpen = 0
    var tasksOpen = 0
    var dueToday = 0
    var remindersUpcoming = 0
    var updatedAt = Date.distantPast

    /// A crashed or killed capture must not leave the control stuck on "Stop".
    func isCapturingNow(_ now: Date = Date()) -> Bool {
        guard isCapturing, let started = captureStartedAt else { return false }
        return now.timeIntervalSince(started) < SharedCaptureState.maxCaptureSeconds + 60
    }
}

enum SharedCaptureState {
    static let appGroupId = "group.dev.phonememory.ios"
    static let snapshotKey = "pm.shared.snapshot.v1"
    static let controlKind = "dev.phonememory.ios.control.capture"
    static let laterControlKind = "dev.phonememory.ios.control.later"
    static let homeWidgetKind = "dev.phonememory.ios.widget.home"
    static let accessoryWidgetKind = "dev.phonememory.ios.widget.accessory"
    static let captureURL = URL(string: "phonememory://capture")!
    static let laterCaptureURL = URL(string: "phonememory://capture?mode=later")!
    static let laterStackURL = URL(string: "phonememory://later")!
    /// Longest single spoken thought; capture stops itself after this.
    static let maxCaptureSeconds: TimeInterval = 5 * 60
    /// How long the Live Activity keeps showing what was filed.
    static let outcomeVisibleSeconds: TimeInterval = 60

    private static var defaults: UserDefaults? { UserDefaults(suiteName: appGroupId) }

    static func load() -> SharedCaptureSnapshot {
        guard let data = defaults?.data(forKey: snapshotKey),
              let snapshot = try? JSONDecoder().decode(SharedCaptureSnapshot.self, from: data) else {
            return SharedCaptureSnapshot()
        }
        return snapshot
    }

    static func save(_ snapshot: SharedCaptureSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults?.set(data, forKey: snapshotKey)
    }

    static func update(_ change: (inout SharedCaptureSnapshot) -> Void) {
        var snapshot = load()
        change(&snapshot)
        snapshot.updatedAt = Date()
        save(snapshot)
    }
}
