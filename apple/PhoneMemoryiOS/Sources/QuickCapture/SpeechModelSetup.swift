import Foundation

/// Whether the capture language can be transcribed on this iPhone, and the one-time download of
/// Apple's on-device model when it can't yet. The download only starts when the user taps it: it is
/// a system asset from Apple and never includes audio (spec: Speech and organizers).
@MainActor
final class SpeechModelSetup: ObservableObject {
    @Published private(set) var status: LiveSpeechEngineFactory.Status?
    @Published private(set) var language: CaptureLanguage?
    @Published private(set) var downloading: CaptureLanguage?
    @Published var downloadError: String?

    var needsDownload: Bool {
        guard let status else { return false }
        return !status.isReady && status.canDownloadBetterModel
    }

    func refresh(for language: CaptureLanguage) async {
        if self.language != language {
            status = nil
            downloadError = nil
        }
        self.language = language
        let fresh = await LiveSpeechEngineFactory.status(for: language)
        if self.language == language {
            status = fresh
        }
    }

    func download(_ language: CaptureLanguage) async {
        guard downloading == nil else { return }
        downloading = language
        downloadError = nil
        do {
            try await LiveSpeechEngineFactory.downloadModel(for: language)
        } catch {
            downloadError = "Couldn't download the speech model: \(error.localizedDescription)"
        }
        downloading = nil
        await refresh(for: language)
        if downloadError == nil, status?.isReady == false, status?.canDownloadBetterModel == true {
            downloadError = "The speech model didn't finish installing. Check your connection and try again."
        }
    }
}
