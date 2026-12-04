import AppIntents
import Foundation
import MemoryCore
import UIKit

@MainActor
protocol IntentCapture: Sendable {
    var phase: QuickCaptureCoordinator.Phase { get }
    var activeCaptureID: UUID? { get }
    func start(mode: QuickCaptureMode, trigger: String, canPrompt: Bool, requiresLiveActivity: Bool) async -> CaptureStartResult
    func stop(ifCurrent expectedID: UUID?) async
}

/// A message Siri, Shortcuts or the control shows when a capture can't start.
struct CaptureIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String

    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

/// Runs the capture intents inside the app (spec: Access points). Starting needs an explicit gesture: these
/// are only reached from a press of the in-app button, a control, a widget button, Siri/Shortcuts or
/// the Action button, never from launch or unlock.
@MainActor
enum CaptureIntentRunner {
    @TaskLocal static var captureOverride: (any IntentCapture)?
    private static var capture: any IntentCapture { captureOverride ?? AppServices.shared.capture }

    /// Said when a press arrives while the previous thought is still being organized.
    static let stillFiling = "Still filing your last thought. Press again in a moment."

    static func toggle(laterStack: Bool, trigger: String, intent: any AppIntent) async throws {
        let capture = Self.capture
        if capture.phase == .starting || capture.phase == .listening {
            await capture.stop(ifCurrent: nil)
        } else {
            try await start(laterStack: laterStack, trigger: trigger, intent: intent)
        }
    }

    static func start(laterStack: Bool, trigger: String, intent: any AppIntent) async throws {
        let capture = Self.capture
        switch capture.phase {
        case .starting, .listening:
            return
        case .finishing, .organizing:
            // Only one capture runs at a time; say so rather than letting the user speak to nothing.
            throw CaptureIntentError(message: stillFiling)
        case .idle:
            break
        }
        let mode: QuickCaptureMode = laterStack ? .laterStack : .organize
        let onScreen = UIApplication.shared.applicationState == .active
        var result = await capture.start(mode: mode, trigger: trigger, canPrompt: onScreen, requiresLiveActivity: true)
        if case .needsForeground(let why) = result {
            if #available(iOS 26.0, *) {
                try await intent.continueInForeground(IntentDialog("\(why)"), alwaysConfirm: false)
                result = await capture.start(mode: mode, trigger: trigger, canPrompt: true, requiresLiveActivity: true)
            } else {
                AppServices.shared.router.tab = .speak
                throw CaptureIntentError(message: "\(why) Open Phone Memory once and tap the microphone to allow it.")
            }
        }
        switch result {
        case .started, .alreadyRunning:
            return
        case .permissionGranted:
            // Allowing the microphone doesn't start it: the app is on screen and asks for another press.
            AppServices.shared.router.tab = .speak
            return
        case .needsForeground(let why), .failed(let why):
            throw CaptureIntentError(message: why)
        }
    }

    static func stop(captureID: String?) async {
        guard let captureID, let id = UUID(uuidString: captureID) else { return }
        let capture = Self.capture
        guard capture.activeCaptureID == id else { return }
        await capture.stop(ifCurrent: id)
    }
}

/// "Show my Later stack": opens the app on the Later stack. The spoken reply is a count only.
struct ShowLaterStackIntent: AppIntent {
    static let title: LocalizedStringResource = "Show my Later stack"
    static let description = IntentDescription("Opens your Later stack: things you said you'd look at later.", categoryName: "Browse")
    static let openAppWhenRun = true

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let services = AppServices.shared
        services.router.openLaterStack()
        services.organizer.loadIfNeeded()
        guard services.organizer.isLoaded else {
            return .result(dialog: "Here's your Later stack.")
        }
        let count = services.organizer.counts().laterOpen
        switch count {
        case 0: return .result(dialog: "Your Later stack is empty.")
        case 1: return .result(dialog: "You have 1 thing in your Later stack.")
        default: return .result(dialog: "You have \(count) things in your Later stack.")
        }
    }
}

/// Siri phrases, Spotlight and the Shortcuts app (the Action button can run any of these).
struct PhoneMemoryShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: CaptureThoughtIntent(),
            phrases: [
                "Capture a thought in \(.applicationName)",
                "Capture a thought with \(.applicationName)",
                "\(.applicationName) capture a thought",
                "Note a thought in \(.applicationName)"
            ],
            shortTitle: "Capture a thought",
            systemImageName: "mic.circle.fill"
        )
        AppShortcut(
            intent: AddToLaterStackIntent(),
            phrases: [
                "Add to my Later stack in \(.applicationName)",
                "Add this to my stack in \(.applicationName)",
                "\(.applicationName) add to my Later stack"
            ],
            shortTitle: "Add to Later stack",
            systemImageName: "tray.and.arrow.down.fill"
        )
        AppShortcut(
            intent: ShowLaterStackIntent(),
            phrases: [
                "Show my Later stack in \(.applicationName)",
                "What's in my Later stack in \(.applicationName)",
                "\(.applicationName) show my Later stack"
            ],
            shortTitle: "Show Later stack",
            systemImageName: "tray.full.fill"
        )
    }

    static let shortcutTileColor: ShortcutTileColor = .purple
}
