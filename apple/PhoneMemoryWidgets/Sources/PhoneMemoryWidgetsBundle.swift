import SwiftUI
import WidgetKit

/// Phone Memory's only extension: the capture controls, the Home Screen and Lock Screen widgets,
/// and the Live Activity shown while listening (spec: Access points).
@main
struct PhoneMemoryWidgetsBundle: WidgetBundle {
    var body: some Widget {
        CaptureControl()
        LaterCaptureControl()
        HomeCaptureWidget()
        AccessoryCaptureWidget()
        CaptureLiveActivityWidget()
    }
}

enum WidgetTheme {
    static let background = Color(red: 0x0E / 255, green: 0x0F / 255, blue: 0x1A / 255)
    static let surface = Color(red: 0x1A / 255, green: 0x1B / 255, blue: 0x29 / 255)
    static let primary = Color(red: 0x7C / 255, green: 0x6F / 255, blue: 0xF0 / 255)
    static let primaryDeep = Color(red: 0x55 / 255, green: 0x48 / 255, blue: 0xD8 / 255)
    static let recording = Color(red: 0xFF / 255, green: 0x45 / 255, blue: 0x5F / 255)
    static let later = Color(red: 0xFF / 255, green: 0x9F / 255, blue: 0x0A / 255)
    static let task = Color(red: 0x34 / 255, green: 0xC7 / 255, blue: 0x59 / 255)
}
