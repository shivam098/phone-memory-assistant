import AppIntents
import Foundation

/// How a capture was started; shown on its "Just captured" card.
enum CaptureTriggerLabel {
    static let shortcut = "Siri, Shortcuts or Action button"
    static let control = "Control or widget"
    static let app = "In the app"
    static let link = "Link"
}

// These intents are compiled into the app and the widget extension. Audio-recording and
// Live Activity intents always run in the app's process, so the extension's copies only
// describe the action; their bodies are compiled out there.
//
// The capture intents are also `LiveActivityIntent`s: iOS only lets an app in the background (or
// behind the Lock Screen) start a Live Activity from one, and it stops an `AudioRecordingIntent`
// that records without a Live Activity.

/// "Capture a thought": starts listening at once; running it again stops and organizes.
struct CaptureThoughtIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Capture a thought"
    static let description = IntentDescription(
        "Starts listening right away. Speak, then run it again or tap Stop. Phone Memory transcribes on this iPhone and files what you said as tasks, notes, reminders or Later items.",
        categoryName: "Capture"
    )

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        try await CaptureIntentRunner.toggle(laterStack: false, trigger: CaptureTriggerLabel.shortcut, intent: self)
        #endif
        return .result()
    }
}

/// "Add to my Later stack": same gesture, but everything said is filed in the Later stack.
struct AddToLaterStackIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Add to my Later stack"
    static let description = IntentDescription(
        "Starts listening right away and files what you say in your Later stack, to look at later.",
        categoryName: "Capture"
    )

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        try await CaptureIntentRunner.toggle(laterStack: true, trigger: CaptureTriggerLabel.shortcut, intent: self)
        #endif
        return .result()
    }
}

/// The button's label and intent are formed from the same snapshot, not from state at tap time.
struct RenderedCaptureIntent: AudioRecordingIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Capture thought"
    static let description = IntentDescription("Starts or stops capturing a spoken thought.")
    static let isDiscoverable = false

    @available(iOS 26.0, *)
    static var supportedModes: IntentModes { [.background, .foreground(.dynamic)] }

    @Parameter(title: "Later stack", default: false)
    var laterStack: Bool

    @Parameter(title: "Stop", default: true)
    var isStop: Bool

    @Parameter(title: "Capture to stop")
    var captureID: String?

    init() {}

    init(snapshot: SharedCaptureSnapshot, at date: Date = Date(), laterStack: Bool = false) {
        isStop = snapshot.isCapturingNow(date)
        captureID = isStop ? snapshot.captureID?.uuidString : nil
        self.laterStack = laterStack
    }

    init(startInLaterStack: Bool) {
        isStop = false
        laterStack = startInLaterStack
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        if isStop {
            await CaptureIntentRunner.stop(captureID: captureID)
        } else {
            try await CaptureIntentRunner.start(laterStack: laterStack, trigger: CaptureTriggerLabel.control, intent: self)
        }
        #endif
        return .result()
    }
}

/// The Stop button in the Live Activity and Dynamic Island.
struct StopCaptureIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop capturing"
    static let description = IntentDescription("Stops listening and organizes what you said.")
    static let isDiscoverable = false

    @Parameter(title: "Capture to stop")
    var captureID: String?

    init() {}

    init(captureID: UUID?) {
        self.captureID = captureID?.uuidString
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        #if !WIDGET_EXTENSION
        await CaptureIntentRunner.stop(captureID: captureID)
        #endif
        return .result()
    }
}
