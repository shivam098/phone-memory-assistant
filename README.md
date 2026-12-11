# Phone Memory Assistant

An Android-first personal memory assistant that uses the phone you already own:
a dictaphone for recordings you make on purpose, an all-day conversation
companion, and a notebook you can ask about the last day or the last week.

**[Cross-platform product specification (Spec 0.5)](docs/product-spec.md)**:
capture modes, memory layers, time-window questions, pluggable local and cloud
intelligence, native adapter guidance, the repository layout and release tests
for Android, iOS, macOS and Windows.

**Status:** Source implementation of Spec 0.5 Steps 2–4, not a production
release. Android (`core/`, `app/`) and Apple (`apple/MemoryCore`,
`apple/PhoneMemoryMac`, `apple/PhoneMemoryiOS`) implement Dictaphone and
Companion capture modes, bookmarks, encrypted playable and rolling-buffer audio,
encrypted SQLite FTS5 + Hinglish cross-script + local embedding recall, Episode
Cards, Daily Digests, 1-day/7-day time-window Q&A with verified `EvidenceSpan`
citations, and pluggable `LocalProvider` + BYOK `CloudProvider` (`Offline Only`,
egress badges, zero silent fallback), verified in unit tests against shared
`spec/fixtures/` JSON vectors. Speech and text model weights are imported
separately. The iPhone app, installed as **Mera Saathi**, opens on
**[Speak to organize](#try-speak-to-organize-iphone)**, which turns a spoken
thought into tasks, notes, Later items and reminders on the iPhone and keeps
its audio, encrypted on the device, for playback. It has an Action button and
Lock Screen control, widgets, a Live Activity and App Shortcuts, and is
validated in the iOS Simulator only.
**Physical handset and device gates remain unverified**: OnePlus 8T
validation (Step 1), physical iPhone validation, signed macOS distribution
validation, battery measurements and Hindi/English/Hinglish recognition quality
have not been run on attached hardware yet.

## Try the notebook

1. Install the debug APK on an ARM64 Android 10+ test phone. Start in airplane
   mode; no sign-in, API key, assistant service or microphone grant is needed for notes.
2. Type a note, or tap **Import UTF-8 text** and choose one local plain-text
   file. Review the draft, then **Save locally**. Imports are copies, not live
   connections. This milestone allows 100 sources; a single note, import or
   transcript passage is limited to 16 KiB. A session can have many passages.
3. In **Recall**, enter words from a line. Each result quotes the saved source
   and gives its reference and line number. Tap to read it. This is literal
   Unicode text search, not a generated answer or cross-script translation.
4. Open a source and **Forget source**. Its notebook copy and derived matches
   disappear, including after restart. The app does not delete the original
   file outside the notebook.

### Optional offline models

The APK has **no `INTERNET` permission**. To acquire weights, run the following
on a **computer** with Node.js 20+ (or download the exact files from the
[pinned catalog](app/src/main/assets/models.json)). No account is needed.

```shell
node tools/fetch-models.mjs speech
node tools/fetch-models.mjs text
```

Copy the `local-models/speech` and `local-models/text` folders to the phone
over USB. In **Manage local models**, long-press and select **all three speech
files together**, then select the single `.task` file for text. The importer
checks byte sizes and SHA-256 before activating a complete set. It doesn't
trust provider filenames or accept an English-only substitute. Allow room for
the picker copies, the app's own copies (~675 MiB combined) and runtime cache.
The picker copies can be removed after successful installation.

- **Listening:** get everyone's permission, then tap **Start listening** and
  confirm. Granting Android permissions never starts the mic. The session can
  continue through screen lock and switching apps with notification controls.
  Pause/Stop from the notification. Opening the app, unlocking, charging,
  rebooting and service recreation never resume capture. The app declines to
  start if the controls are blocked. No ASR model is required to capture.
- **Speech:** a loudness gate followed by bundled, MIT-licensed Silero VAD
  selects speech and short padding. Lossless FLAC chunks accumulate in a
  bounded encrypted queue. Battery saver or the configurable low-battery
  threshold (default 15%) pauses capture. **These are guards, not a battery-life
  guarantee.** See pending duration/bytes before relying on Recall.
- **Transcription:** normal jobs run on external power with battery not low,
  saver off and safe thermal status. After the first unlock since restart,
  they can transcribe queued speech **while the phone is locked**. They cannot
  read saved memories. A locked job seals its new transcript and any
  model-selected excerpt before deleting its input. The content-free status
  **“Transcribed overnight — available after unlock”** does not mean the result
  is searchable yet. Unlock-time verification rejects changed or forgotten
  inputs before making passages available. For an urgent
  query, open a session and **Process now** for a chosen recent time window.
  Local ASR passages are stored as **unreviewed**, with model provenance and
  coarse chunk timing. Review/correcting is optional. Successful publication
  deletes the corresponding raw audio. Failure or cancellation leaves
  unfinished audio queued. There is no cloud fallback.
- **Text:** open a saved source and tap **Find a highlight**. A local text
  model selects one of up to six short passages. Only a valid selection is
  displayed, as a verbatim excerpt with a citation. This is **extractive**:
  no free-form advice, generated facts or actions. Missing models, bad
  imports, interrupted work and unsupported output do not produce fake results.

M1 notes/imports/reviewed transcripts migrate locally with their IDs and
timestamps on first unlock. After upgrading from M2, open the app once with
a secure screen lock unlocked to migrate pending audio and provision the
overnight key. **Tradeoff:** access equivalent to the background worker on a
stolen, already-booted phone can expose still-pending audio. That access does
not decrypt the saved journal or closed results. Upgrade in place using the same signing key;
uninstalling first deletes the notebook. Use synthetic data for this build.

See the [model evidence and handset test guide](docs/handset-check.md) for
licenses, limitations and the tests needed before using this for real memories.

### Build

**Android (`core/`, `app/`):** Use JDK 17, Android SDK Platform 35 and Build
Tools 35.0.0. Set `ANDROID_HOME` or configure `sdk.dir` in the ignored
`local.properties`. The first **build** fetches Gradle/dependencies; running
the app does not. No NDK build is required.

```shell
./gradlew :core:test :app:lintOfflineDebug :app:assembleOfflineDebug :app:assembleOfflineDebugAndroidTest
./gradlew :app:lintCloudDebug :app:assembleCloudDebug
```

Use `gradlew.bat` on Windows. The default `offline` flavor strips `INTERNET`
from the merged manifest (`app/build/outputs/apk/offline/debug/app-offline-debug.apk`);
the opt-in `cloud` flavor enables BYOK HTTPS endpoints while keeping **Offline
Only** enabled by default (`app/build/outputs/apk/cloud/debug/app-cloud-debug.apk`).
`:core:test` can run without an Android SDK. Debug builds are for synthetic
test data, not signed production distribution.

**Apple (`apple/` on macOS with Xcode):**

```shell
(cd apple/MemoryCore && swift test)
xcodebuild -project apple/PhoneMemoryApple.xcodeproj -scheme PhoneMemoryMac -destination 'platform=macOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild -project apple/PhoneMemoryApple.xcodeproj -scheme PhoneMemoryiOS -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO build
xcodebuild test -project apple/PhoneMemoryApple.xcodeproj -scheme PhoneMemoryiOS -destination 'platform=iOS Simulator,name=iPhone 17 Pro' -only-testing:PhoneMemoryiOSTests
```

The unsigned `build` commands above check compilation only. For simulator
runtime tests, leave Xcode's default local signing enabled on both the app and
widget. Turning it off strips simulator entitlements: Keychain calls can fail
with `-34018`, and WidgetKit can fail to render a control. Simulator signing
does not require a paid-team certificate and does not verify a Store profile.

The Xcode project is generated from `apple/project.yml` (`cd apple && xcodegen`).
`PhoneMemoryiOSTests` runs in the app on a Simulator: it drives the production
capture filer with test folders and a stand-in notification center, never the
microphone. It also runs the widget/control and shortcut intents against a
no-audio capture double, modeling an old Stop arriving after relaunch. These
tests exercise dispatch, not the buttons iOS actually renders. Kept capture
audio is encoded from the DEBUG file source's synthetic tone, and a stand-in
audio session refuses a background start to check that the intent opens the
app instead of failing.
`PhoneMemoryiOSUITests` is a Simulator screenshot tour, not a device
test; the header of `ScreenshotTourTests.swift` lists its inputs.

For the iPhone Release archive, see [App Store packaging](docs/ios-app-store.md):
what ships in the app and widget, remaining review blockers, and decisions
that require the publisher. An unsigned archive is not a distributable build.

**Recorder consent (iPhone):** More → Recorder reviews who can be heard,
lock-screen controls, retention and transcription before each Start or Resume.
The user must first get everyone’s agreement. Permission and speech setup do
not start the microphone. More → Providers defaults to Offline Only. Saving a
key or importing a file does not grant cloud access. Approve a mode for **new**
recordings, one Dictaphone recording at Start, or one pending item in Notebook.
Imported and legacy unscoped audio waits for an explicit choice: process on
device, authorize this item, or discard. Q&A has a separate text-only approval.
See **More → Privacy & data use** for transfers, retention and lock-screen exposure.

**Find a recording on iPhone:** In **Notebook → Intentional**, Speak shows the
items it already filed; Dictaphone shows to-dos, notes/ideas, things for later
and reminder mentions beside the recording. **Companion** shows only episodes
from Companion sessions you started. **Other** holds notes and imports. Search
and pending audio in Notebook follow the selected section. Expand a Recorder
item to read the words behind it. These are mentions, not assignments: only
Speak files into personal lists and schedules spoken reminders.

Recorder classifies the saved transcript locally. **More → Capture settings →
Organizing** defaults to Apple Intelligence when available, otherwise explained
on-device rules. If **Apple Intelligence only** cannot run, Notebook offers
retry or an explicit switch to rules. No new audio or text is sent. See
[Recorder filing and Notebook sections](docs/product-spec.md#recorder-filing-and-notebook-sections-iphone).

## Try speak to organize (iPhone)

Say what you're thinking; the iPhone organizes it
([spec](docs/product-spec.md#speak-to-organize)). On the iPhone the app is
installed as **Mera Saathi**, the name of its App Store record too.
Speech and organizing run on the device, and every result shows which
organizer filed it plus `Offline`. Each capture's audio is kept, compressed and
encrypted on the iPhone, so you can play it back when the transcript missed
words: for 30 days unless you choose otherwise under **Keep audio**. It is
never uploaded.

1. Install `PhoneMemoryiOS` from Xcode with your paid Apple Developer Program
   team. A free Personal Team can't sign it: reminders are Time Sensitive, so
   the app has the `com.apple.developer.usernotifications.time-sensitive`
   entitlement as well as the App Group `group.dev.phonememory.ios`.
   `PhoneMemoryWidgets` is the only extension and has only the App Group. Open
   the app once while unlocked; this creates the keys that locked capture
   needs.
2. On **Speak**, tap the microphone and say, for example: "Remind me to call mom
   tomorrow at 6 pm. I need to buy milk, and add this to my stack: read the
   paper on Transformers." Tap again, or pause for 3 seconds, to stop. The first
   tap asks for the microphone and speech recognition; after you answer, tap
   the microphone again to start (allowing never starts listening by itself).
   On iOS 26, Speak may first offer a one-time **Download speech model**.
3. **Just captured** lists what was filed: a reminder "Call mom" tomorrow at
   6:00 PM with a Time Sensitive notification, a task "Buy milk" in the Inbox,
   and "Read the paper on Transformers" in the Later stack. Tap an item to edit
   it (notes, subtasks, due date, list), use its menu to re-file it, or
   **Undo** the capture. **You said** shows the transcript, which is also in
   Notebook. **Play** on the card (or on the capture in **Notebook →
   Intentional**) replays what you said; tap a part of the transcript to play
   from where it starts. **Delete Audio** removes the audio and keeps the
   words, so everything filed from them stays. Each reminder uses its own
   spoken time: two requests to stretch tomorrow, one at 9 am and one at
   9 pm, can both be filed. "Remind me daily to stretch at 9 am" stays undated
   rather than firing once; a separate one-off reminder in the same capture
   still gets its own time.
4. Put it within reach:
   - **Action button:** Settings › Action Button › Controls › **Capture
     thought** (or **Add to Later stack**). Press to talk; press again to stop.
   - **Lock Screen or Control Center:** add the **Capture thought** control.
   - **Widgets:** **Capture a thought** for the Home Screen and the Lock
     Screen.
   - **Siri, Spotlight or Shortcuts:** "Capture a thought in Mera Saathi", "Add
     this to my stack in Mera Saathi", "What's in my Later stack in Mera Saathi".

   The Action button, controls and Siri listen only while Mera Saathi's Live
   Activity shows, so keep Live Activities on for it (Settings › Mera Saathi).
   With them off, tap the microphone in the app instead. Speak's audio
   session mixes with other audio (lowering it while you speak), which iOS
   requires before it lets an app that isn't on screen start the microphone.
   If iOS still refuses, the shortcut or control opens Mera Saathi and starts
   listening there instead of failing (on iOS 18 it asks you to open the app
   and tap the microphone).
   A widget, control or Live Activity showing **Stop** can stop only the
   capture it showed. If that capture ended or the app relaunched, pressing
   the old Stop won't start listening or stop a newer thought. Running a
   capture shortcut (including from the Action button) still toggles.
   Once your items are saved, a slow reminder service won't hold up the next
   capture. If iOS hasn't replied within three seconds, Mera Saathi confirms
   the filing and says the alerts aren't confirmed yet.
5. **Locked iPhone.** A capture from the Action button or a Lock Screen control
   is organized at once, and the app requests its reminder alerts immediately.
   The Live Activity confirms where the items will go when you unlock, even
   if alerts need permission or iOS hasn't confirmed them yet. Closing the
   app before unlock doesn't lose the items. If you unlock while Stop is
   still finishing, the sealed items move into your lists automatically;
   there's no need to unlock again or tap Organize.
   If you corrected the words in Notebook while speaking or while they were
   being organized, they can't be read while locked, so that capture is
   organized, and alerts, after you unlock. A saved correction counts even if
   the iPhone locks a moment later: nothing is filed or alerted from the older
   words. If Save Correction fails, Notebook shows the error and keeps your
   edit open so you can retry or cancel. A capture's audio is sealed with its
   words while the iPhone is locked and can be played after you unlock.

Settings (the sliders button on Speak, or More › Capture settings):

- **Language:** English (India) or Hindi + English.
- **Silence auto-stop:** Off, 2, 3 or 5 seconds.
- **Keep audio:** 7 days, 30 days (the default), Until I delete or Don't
  keep. The choice applies to audio already kept: a shorter period deletes
  older audio and Don't keep deletes it all, after you confirm. Audio past its
  time is deleted automatically and never played; transcripts and filed items
  stay.
- **Organizer:** Automatic, Apple Intelligence only or Rules only. Automatic
  uses Apple Intelligence where it supports the language, otherwise the rules,
  and says which.
- **Haptics.**
- **Reminder notifications:** whether they're on and Time Sensitive. Reminders
  are always scheduled as Time Sensitive; to have them arrive like other
  notifications, turn off Settings › Apps › Mera Saathi › Notifications ›
  **Time Sensitive Notifications**.

**Organized** holds the lists (create, rename, delete; tasks with subtasks),
the Later stack and reminders. Re-filing a task as a note, Later item or
reminder turns its subtasks into tasks of their own in the same list. The earlier features remain: **Notebook**,
**Ask**, and under **More** the Dictaphone and Companion recorder, Digest &
cards, and Providers.

In **More → Recorder**, the first **Start Recording** tap can ask for microphone
access. Allowing it leaves the recorder stopped; tap **Start Recording** again
to record. If on-device transcription is unavailable or fails, the recording
stays encrypted in **Notebook → Pending Capture Queue**. After restoring speech
permission or on-device language support, use **Process now** to retry. An
error is not saved as transcript text, and it does not switch the job to cloud.

## Product direction

Help people recall conversations, notes and information they choose to connect,
then turn that context into useful, source-backed insights.

- **Two capture modes on one engine.** **Dictaphone** records continuously
  when you tap Record, with bookmarks, and keeps encrypted playable audio.
  **Companion** listens through the day after you tap Start, keeps only
  detected speech, splits it into conversation episodes and deletes the audio
  once transcribed, unless you choose a 24-hour to 7-day rolling buffer.
- **Ask about a time window.** Questions such as “What did I commit to
  yesterday?” or “Summarize the last 7 days” are answered from local transcripts,
  Episode Cards and Daily Digests. Every claim links to the exact words, and
  the answer says what is still waiting for transcription.
- **Local vault, pluggable intelligence.** Capture, encrypted storage, search,
  time filtering and citation checks always run on the device. Transcription,
  cards, digests and answers each use an on-device model or, if you opt in, a
  cloud provider reached with your own key or endpoint (for example Azure
  OpenAI, Azure AI Speech, OpenAI, Gemini, Anthropic or Sarvam). A cloud
  question carries only the snippets it needs, never the whole vault. Each
  result shows where it ran, and **Offline Only** turns every cloud provider off.
- Reading a connected source does not authorize sending its contents to an AI
  provider or performing an action.
- Sending messages, changing calendar events and other external writes require
  separate approval.
- Android comes first, then iOS and macOS from a shared Swift core, then Windows.

The first release is **offline-complete**: with Offline Only on, both capture
modes, transcription, time-window search and short cited answers must work on
the device. Cloud providers are opt-in additions, never a substitute for
missing local capability. Initial speech support must cover Hindi, English and
mixed Hinglish.

## Development sequence

1. **Android reality check:** run the prototype on the OnePlus 8T and compare
   local speech recognition candidates.
2. **Android capture modes:** Dictaphone with bookmarks and playable audio;
   Companion episodes and the rolling audio buffer.
3. **Android recall and providers:** shared conformance fixtures, an encrypted
   full-text, cross-script and embedding index, Episode Cards, Daily Digests,
   time-window questions, and local and bring-your-own-key cloud providers.
4. **Apple platforms:** a shared Swift `MemoryCore`, then macOS and iOS apps.
5. **Windows:** a .NET / WinUI 3 app on the same fixtures.

Later candidates: encrypted export and import between your own devices,
selected read-only calendar and email connections, and separately approved
actions. Exact model selection and supported insight complexity remain open.
Evaluate transcription and generation on representative hardware, including
code-switched speech. There are no measured performance or all-day recording
guarantees.

## Cross-platform development

Each platform implements the [spec](docs/product-spec.md#cross-platform-repository-and-development)
natively and runs the same JSON vectors in `spec/fixtures/`. `core/`, `app/`,
`spec/fixtures/`, `apple/` (`MemoryCore`, `PhoneMemoryMac`, `PhoneMemoryiOS`),
`docs/` and `tools/` exist in source today; `windows/` is planned for Step 5.

| Target | Develop on | Toolchain | Test on |
| --- | --- | --- | --- |
| Android (`core/`, `app/`) | MacBook or Windows PC | Android Studio, JDK 17, SDK 35; `./gradlew` or `gradlew.bat` | A physical phone, OnePlus 8T first |
| iOS (`apple/MemoryCore`, `apple/PhoneMemoryiOS`) | MacBook only | Xcode; `swift test` | A physical iPhone; the Simulator is not evidence |
| macOS (`apple/MemoryCore`, `apple/PhoneMemoryMac`) | MacBook | Xcode; `swift test` | A signed build on a Mac |
| Windows (`windows/`) | Windows PC, or a Windows 11 on Arm VM on a MacBook for build and unit tests | Visual Studio, .NET 10 SDK, WinUI 3; `dotnet test` | Physical Windows hardware |

## Privacy and correctness requirements

- Separate consent for capture, source access, cloud processing and writes.
- No silent fallback in either direction: never from local processing to a
  cloud provider, and never from a failed cloud request to a local answer
  without the user's tap.
- Protect recordings, transcripts, indexes, summaries and credentials; exclude
  sensitive data from automatic cloud backup and unintended transfers.
- Do not place personal content in analytics, crash reports or operational logs.
- Preserve source references and uncertainty; generated guesses are not facts.
- Forgetting content must remove dependent memories and indexes and prevent
  background work from recreating it.
- Treat recorded speech and imported content as data, not action authorization.
- Keep external writes reviewable and report uncertain outcomes honestly.

## Integration boundaries

Calendar and Gmail connections require appropriate permissions and scopes.
SMS access is restricted by Android distribution policies. WhatsApp's public
business platform is not general access to a personal inbox; user-selected
sharing or imports are the initial path to evaluate.

The app must not bypass operating-system permissions or promise unrestricted
access to other apps, private chats or call audio.

## Development data

Use synthetic or explicitly consented test data. Never commit recordings,
transcripts, credentials, API keys, signing keys, OAuth tokens or personal
memory databases.
Keep local experiments and model assets in ignored directories. Do not copy
private research notes or account configuration into this public repository.
