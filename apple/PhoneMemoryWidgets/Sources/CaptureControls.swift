import AppIntents
import SwiftUI
import WidgetKit

/// "Capture thought" for Control Center, the Lock Screen and the Action button (Settings › Action
/// Button › Controls). One press starts listening; pressing again stops and organizes.
struct CaptureControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: SharedCaptureState.controlKind, provider: CaptureStateValueProvider()) { isCapturing in
            ControlWidgetButton(action: ToggleCaptureIntent()) {
                Label(
                    isCapturing ? "Stop & organize" : "Capture thought",
                    systemImage: isCapturing ? "stop.circle.fill" : "mic.circle.fill"
                )
            }
            .tint(isCapturing ? WidgetTheme.recording : WidgetTheme.primary)
        }
        .displayName("Capture thought")
        .description("Starts listening with one press. Press again to stop; Phone Memory organizes what you said.")
    }
}

/// Same gesture, but everything said goes to the Later stack.
struct LaterCaptureControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: SharedCaptureState.laterControlKind, provider: CaptureStateValueProvider()) { isCapturing in
            ControlWidgetButton(action: ToggleCaptureIntent(laterStack: true)) {
                Label(
                    isCapturing ? "Stop & organize" : "Add to Later",
                    systemImage: isCapturing ? "stop.circle.fill" : "tray.and.arrow.down.fill"
                )
            }
            .tint(isCapturing ? WidgetTheme.recording : WidgetTheme.later)
        }
        .displayName("Add to Later stack")
        .description("Starts listening and files what you say in your Later stack.")
    }
}

struct CaptureStateValueProvider: ControlValueProvider {
    var previewValue: Bool { false }

    func currentValue() async throws -> Bool {
        SharedCaptureState.load().isCapturingNow()
    }
}
