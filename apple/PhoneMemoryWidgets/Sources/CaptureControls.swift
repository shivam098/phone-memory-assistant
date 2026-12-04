import AppIntents
import SwiftUI
import WidgetKit

/// "Capture thought" for Control Center, the Lock Screen and the Action button (Settings › Action
/// Button › Controls). One press starts listening; pressing again stops and organizes.
struct CaptureControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: SharedCaptureState.controlKind, provider: CaptureStateValueProvider()) { snapshot in
            let intent = RenderedCaptureIntent(snapshot: snapshot)
            ControlWidgetButton(action: intent) {
                Label(
                    intent.isStop ? "Stop & organize" : "Capture thought",
                    systemImage: intent.isStop ? "stop.circle.fill" : "mic.circle.fill"
                )
            }
            .tint(intent.isStop ? WidgetTheme.recording : WidgetTheme.primary)
        }
        .displayName("Capture thought")
        .description("Starts listening with one press. Press again to stop; Phone Memory organizes what you said.")
    }
}

/// Same gesture, but everything said goes to the Later stack.
struct LaterCaptureControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: SharedCaptureState.laterControlKind, provider: CaptureStateValueProvider()) { snapshot in
            let intent = RenderedCaptureIntent(snapshot: snapshot, laterStack: true)
            ControlWidgetButton(action: intent) {
                Label(
                    intent.isStop ? "Stop & organize" : "Add to Later",
                    systemImage: intent.isStop ? "stop.circle.fill" : "tray.and.arrow.down.fill"
                )
            }
            .tint(intent.isStop ? WidgetTheme.recording : WidgetTheme.later)
        }
        .displayName("Add to Later stack")
        .description("Starts listening and files what you say in your Later stack.")
    }
}

struct CaptureStateValueProvider: ControlValueProvider {
    var previewValue: SharedCaptureSnapshot { SharedCaptureSnapshot() }

    func currentValue() async throws -> SharedCaptureSnapshot {
        SharedCaptureState.load()
    }
}
