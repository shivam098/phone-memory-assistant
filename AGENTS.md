# AGENTS.md

Start here for coding agents and new contributors on any machine.

## Canonical references

- [`docs/product-spec.md`](docs/product-spec.md) (Spec 0.5): the cross-platform
  contract. It wins over code comments and over this file. When behavior or
  status changes, update the spec and [`README.md`](README.md) in the same change.
- [`README.md`](README.md): status, product direction, try and build steps.
- [`docs/handset-check.md`](docs/handset-check.md): handset acceptance, power and
  overnight locked-charging protocols.

## Current state

- **Built in source (not a production release; handset/device gates unverified):**
  - `spec/fixtures/`: shared cross-platform JSON conformance suites (Unicode
    scalar `EvidenceSpan`s, Devanagari/Hinglish cross-script vectors, time-window
    & midnight episode vectors, coverage arithmetic, Episode Cards / Q&A /
    correction / Forget invalidation, and cloud payload minimization).
  - `core/` (`:core`, Kotlin/JVM) and `app/` (`:app`, Compose, `offline` default
    flavor with `INTERNET` stripped + `cloud` BYOK flavor): notes, UTF-8 imports,
    Dictaphone mode (continuous capture, live bookmarks + notes, encrypted
    playable AAC retention with timestamp jump, Process on Stop vs On Charge),
    Companion mode (loudness + Silero VAD, 5-minute episode splitting,
    Off/24h/3d/7d rolling buffer with automatic expiry, locked charging ASR
    sealed for unlock merge), SQLCipher/SQLite FTS5 + Hinglish + local embedding
    hybrid recall, Episode Cards, Daily Digests, 1d/7d Time-Window Q&A with
    verified `EvidenceSpan` citations, `LocalProvider`, and BYOK `CloudProvider`
    (`Offline Only`, egress badges, zero silent fallback).
  - `apple/MemoryCore` (Swift 6 package passing `spec/fixtures/`),
    `apple/PhoneMemoryMac` (menu-bar + Notebook macOS app with `AVAudioEngine`,
    sleep/lock/route pause, `IOKit.ps` charging/thermal monitor, in-memory
    decrypting playback, and sandbox entitlements), and `apple/PhoneMemoryiOS`
    (iOS app with an `AVAudioSession` recording only while active: `.record`
    for the Recorder, a mixable `.playAndRecord` that ducks other audio for
    Speak so intents can start it from the background; lock-screen
    Pause/Stop/Bookmark controls, call/route pause without auto-resume,
    `BGProcessingTask` external-power queue, and Class A/B/C protection).
  - Speak to organize (iOS first tab; [spec](docs/product-spec.md#speak-to-organize)):
    - the iPhone app is installed as **Mera Saathi**, also its App Store name
      ("Companion" was rejected as taken, ITMS-90129, and now names only the
      Recorder mode and its Notebook section), with the Folio Wren icon (Any,
      Dark and Tinted images in
      `apple/PhoneMemoryiOS/Resources/Assets.xcassets/AppIcon.appiconset`);
      bundle IDs, targets, the App Group and the Mac app keep their Phone
      Memory names;
    - on-device speech, then the Apple Intelligence or rules organizer, files
      Tasks, Notes, Later items and Reminders into lists;
    - each capture's compressed audio is kept encrypted on the device for the
      Keep audio choice (7 days, 30 days default, Until I delete, Don't keep)
      and plays from its card and Notebook entry;
    - the organizer core (`RulesOrganizer`, `SpokenDateParser`,
      `OrganizerVerifier`, `OrganizerStore`, locked staging) lives in
      `apple/MemoryCore/Sources/MemoryCore/Organizer`;
    - the app side is in `apple/PhoneMemoryiOS/Sources/QuickCapture` and
      `Views`, plus `Shared` (compiled into the app and the widget);
    - the `PhoneMemoryWidgets` extension holds the controls, widgets and Live
      Activity;
    - `PhoneMemoryiOSTests` runs the production capture filer in the app on a
      Simulator, with test folders and no microphone; `PhoneMemoryiOSUITests`
      is a Simulator screenshot tour.
  - Also present: `docs/` and `tools/fetch-models.mjs`.
- **Planned layout:** `windows/` (Step 5: .NET 10 / WinUI 3 passing
  `spec/fixtures/`). Keep `:core` and `:app` at their paths.
- **Verification status:** No R1 hardware gate is verified yet — neither the
  OnePlus 8T (Step 1) nor a physical iPhone has been attached. Mark a gate
  verified only with a passing run on a named build, device and OS.

## Delivery order

Follow [the delivery sequence](docs/product-spec.md#delivery-sequence) unless told otherwise:

1. Android reality check on the OnePlus 8T (local ASR candidates, overnight charging).
2. Android capture modes: Dictaphone and Companion episodes with the rolling buffer.
3. Android recall and providers: `spec/fixtures/`, encrypted SQLite with FTS5,
   cross-script keys and embeddings, cards, digests, time-window questions,
   `LocalProvider` and BYOK `CloudProvider`.
4. Apple: `apple/MemoryCore` passing the fixtures, then macOS, then iOS.
5. Windows: `windows/` passing the fixtures, then the WinUI 3 app.

## Invariants

- **Always local:** capture, the speech gate, encryption and keys, the vault and
  coverage ledger, audio retention and expiry, the indexes, time-window
  filtering, retrieval, `EvidenceSpan` citation checks, correction and Forget.
- **Providers:** each capability (Companion ASR, Dictaphone ASR, Episode/Digest
  and Q&A) is set separately to `LocalProvider` (fresh-install default) or an
  opt-in BYOK `CloudProvider`. They are behind `SpeechTranscriber`,
  `EpisodeExtractor` and `MemorySynthesizer`. Text requests carry only the
  snippets they need, never the vault, index or embeddings. Cloud ASR requires
  an opt-in for that mode or recording. Responses are untrusted data.
- **Egress:** show `Offline`, `Cloud · N snippets` or `Cloud · audio` on every
  result. **Offline Only** disables all cloud use and cancels in-flight
  requests. **No silent fallback** in either direction.
- **Capture:** start and Resume require an explicit user gesture. Never resume on
  unlock, wake, charge, call end, route recovery, service recreation, boot or
  relaunch. Granting permissions never starts the mic.
- **Locked overnight:** pending audio and saved memories use separate key
  classes. Locked workers seal new output to the vault public key and never
  write plaintext or indexes. The merge happens on unlock and rechecks
  revisions and Forget.
- **Evidence:** every claim resolves to a local `EvidenceSpan`; abstain rather
  than guess. Correction and Forget invalidate dependent cards, digests and
  indexes, and background work must not recreate them.
- **Speak to organize:**
  - Every organized item cites its transcript.
  - Every result names its organizer and shows `Offline`. "Apple Intelligence
    only" never substitutes the rules without the user's tap.
  - Model output is verified (`OrganizerVerifier`); dates come only from
    `SpokenDateParser`.
  - A locked capture is organized in memory, schedules its reminders at once
    and is sealed for unlock. It writes no plaintext to the app's files; only
    the Live Activity and a reminder's notification show its words.
  - The store never overwrites or reseeds a file it can't read.
- **iOS signing (paid Apple Developer Program team):**
  - The app's entitlements are the App Group `group.dev.phonememory.ios` and
    Time Sensitive notifications
    (`com.apple.developer.usernotifications.time-sensitive`), which a free
    Personal Team can't sign. The widget extension has only the App Group.
  - Only reminder notifications are Time Sensitive.
  - The only extension is `PhoneMemoryWidgets` (each extension costs an App
    ID).
  - No Siri, push, iCloud or network-extension entitlements; App Intents need
    none.

## Commands

Android needs JDK 17, SDK Platform 35 and Build Tools 35.0.0, with
`ANDROID_HOME` or `sdk.dir` set in the ignored `local.properties`. On Windows,
use `gradlew.bat`. `:core:test` needs no Android SDK and is the quickest check.

```shell
./gradlew :core:test :app:lintOfflineDebug :app:assembleOfflineDebug :app:assembleOfflineDebugAndroidTest
./gradlew :app:lintCloudDebug :app:assembleCloudDebug
./gradlew :app:connectedOfflineDebugAndroidTest   # with a test phone attached
node tools/fetch-models.mjs speech                # Node.js 20+; also: text
```

- **Apple (macOS with Xcode):** `(cd apple/MemoryCore && swift test)` and
  `xcodebuild -project apple/PhoneMemoryApple.xcodeproj -scheme PhoneMemoryMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build`
  (plus `-scheme PhoneMemoryiOS -destination 'generic/platform=iOS'`, and the
  Simulator `xcodebuild test ... -only-testing:PhoneMemoryiOSTests` in the
  README); regenerate the project from `apple/project.yml` with `xcodegen` if
  target files change.
- **Windows (once `windows/` exists):** `dotnet test` with the .NET 10 SDK;
  use Visual Studio for WinUI 3.
- Every port's unit tests run the shared `spec/fixtures/` vectors.

## Repository hygiene

- Use synthetic or explicitly consented test data only.
- Never commit recordings, transcripts, model weights, APKs, databases, API,
  signing or OAuth keys, `.env` files, or private paths and account details.
  Do not weaken `.gitignore`.
- Commit as `shivam098 <39924466+shivam098@users.noreply.github.com>`. Check
  `git config user.name` and `user.email` before committing, and check the
  author and committer before pushing.
