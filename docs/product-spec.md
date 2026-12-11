# Phone Memory Assistant: cross-platform product specification

**Spec 0.5 · First-release contract, not release notes.** Help someone answer
“What did we decide?” about one conversation, yesterday or the last week, from
material they chose to save. Show the exact words behind each answer, and let
them correct or forget them. Use devices people already own.

**Changes from 0.4.** One capture engine runs in two user-selected modes:
**Dictaphone** for recordings made on purpose and **Companion** for all-day
listening ([capture modes](#capture-modes)). Questions can cover a time window
such as the last day or the last 7 days, answered from local
[memory layers](#memory-layers) through [time-window recall](#time-window-recall-and-questions).
The 0.4 rule “no cloud feature until offline R1 is complete” is replaced by a
[pluggable intelligence contract](#pluggable-intelligence-providers): the vault,
search, coverage and citation checks always run on the device, while
transcription and synthesis use a `LocalProvider` or an opt-in `CloudProvider`
per capability, with no silent fallback in either direction. A
[repository and development blueprint](#cross-platform-repository-and-development)
covers Android, iOS, macOS and Windows.

**Added since (iOS).** [Speak to organize](#speak-to-organize): one press of
the Action button, a control, a widget, Siri or the app captures a spoken
thought. It is transcribed and organized on the iPhone into tasks, notes,
Later items and reminders, and its audio is kept encrypted on the iPhone for
playback as the user's Keep audio choice says. This absorbs the former AI
Note Taker app's lists and tasks. The iPhone app is installed as **Mera Saathi**,
also the name of its App Store record; bundle identifiers, targets and the
macOS app keep the Phone Memory names.

| Status | How to use this spec |
| --- | --- |
| **MUST** | The first release (R1) is complete with **Offline Only** switched on. Both capture modes, transcription, time-window search and short, cited answers must work **on device** in Hindi, English and code-switched Hinglish. Cloud providers are opt-in additions; they never substitute for missing local capability. The flows, safeguards and R1 checklist below are requirements; text search alone is not a pass. |
| **Candidate / open** | Native APIs, storage layouts, models, runtimes and cloud providers below are implementation candidates. Support floors and numerical budgets are open; choose them from measurements, not from this table. |
| **Implemented / verified** | A prototype feature is not a passed gate. Mark a gate verified only with a passing run on a named build, device and OS. No R1 gate is marked verified here. |

Android comes first. The Apple platforms follow from one shared Swift core,
with macOS developed alongside iOS, then Windows. All four share this contract;
no release date is implied. Each installation is independent. R1 needs no
wearable, privileged OS access, app account, server of our own or cross-device
sync.

**Source implementation status (unverified on physical handsets).** In source,
`core/` and `app/` implement notes, UTF-8 imports, Dictaphone mode (continuous
capture, live bookmarks with notes, encrypted playable AAC retention with
timestamp jump, and Process on Stop vs On Charge), Companion mode (loudness +
Silero VAD gating, 5-minute quiet-gap episode splitting, Off/24h/3d/7d rolling
audio buffer with automatic expiry, and locked charging-time ASR sealed for
unlock-time merge), encrypted SQLite/SQLCipher FTS5 + Hinglish cross-script +
local embedding retrieval, Episode Cards, Daily Digests, 1-day/7-day time-window
Q&A with coverage banners and verified `EvidenceSpan` citations, `LocalProvider`,
and BYOK `CloudProvider` (`Offline Only`, egress badges, zero silent fallback,
and separate `offline` default vs `cloud` Android flavors). `spec/fixtures/`
provides shared conformance vectors run by both `:core` and `apple/MemoryCore`,
and `apple/` includes `MemoryCore`, `PhoneMemoryMac` and `PhoneMemoryiOS`
(with [speak to organize](#speak-to-organize), the `PhoneMemoryWidgets`
extension and a Simulator UI-test tour). The [iOS packaging check](ios-app-store.md)
covers an unsigned Release archive, not App Store approval or device validation.
Nothing has been validated on a physical handset yet (neither the OnePlus 8T nor
a physical iPhone has been attached). All-day capture, overnight transcription,
battery use, signed macOS distribution checks and R1 language and insight
quality remain unverified.

Port guides: [Android](#android) · [iOS](#ios) · [macOS](#macos) ·
[Windows](#windows). All four use the [same release checklist](#release-and-port-conformance-checklist).

## What the user can do

1. **Save a detail.** A student types a note or picks a local text or audio file.
   Preview what will be copied, then save or cancel. No microphone permission is
   needed. The selection authorizes that item only, not its folder. Reject
   unsupported input or a cloud-only placeholder without silently fetching it.
2. **Record on purpose (Dictaphone).** With participants informed and agreeing,
   the user taps **Record** for a memo, meeting or lecture and taps **Bookmark**
   at moments worth finding, optionally typing a short note. After **Stop**, the
   recording is transcribed and its playable audio is kept, encrypted, so a
   citation can play the moment it quotes.
3. **Remember conversations throughout the day (Companion).** With participants
   informed and agreeing, the user taps **Start**, pockets the phone and later
   taps **Stop**. Screen lock and switching apps do not interrupt a visible,
   active session. Only detected speech is kept. It is transcribed later on
   external power, including overnight while locked, or sooner on request, and
   split into conversation episodes. Raw audio is deleted once transcribed
   unless the user chose a rolling buffer of 24 hours to 7 days.
4. **Ask about a time window.** “What did I commit to yesterday?”, “Summarize
   the last 7 days”, “Spare cable कहाँ है?” Choose today, the last 24 hours,
   yesterday, the last 7 days, a custom range or selected sources, and search or
   ask in any of the three language modes. Show a short answer or recap and any
   stated commitment. Each factual claim opens its source at the quoted passage,
   with its time offset and playback when audio was kept. Distinguish what was
   said from a suggestion; show conflicting evidence side by side. Say what the
   searched passages support and what is still waiting for transcription. Never
   guess an owner, date or answer. A commitment is not a scheduled reminder or a
   sent message.
5. **Choose where intelligence runs.** For Companion transcription, Dictaphone
   transcription, and episode, digest and question answering separately, choose
   on-device processing or a cloud provider reached with the user's own key or
   endpoint. Every request shows whether it stays on the device or what it
   sends. **Offline Only** turns every cloud provider off at once.
6. **Correct or forget.** Edit the passage in its source view; label user
   corrections as such, without rewriting the original audio. Withdraw outdated
   answers, cards and digests, and rebuild from the corrected version.
   **Forget** previews the local items affected and removes the source, its
   audio and what the app derived from it.
7. **Speak it, get it organized (iPhone).** One press of the Action button, a
   Lock Screen or Control Center control, a widget, Siri or the app starts
   listening; the next press stops. What was said is transcribed on the iPhone.
   It is filed as tasks (in lists, with notes, subtasks and due dates), notes,
   Later items ("add this to my stack", "baad mein dekhna") and reminders. Each
   item cites the words it came from, and one tap re-files, edits or undoes it.
   See [Speak to organize](#speak-to-organize).

Saved notes, imports and transcripts appear in one encrypted local timeline
with source, capture mode, date (capture/import date if event date is unknown)
and processing state. Automatic speech recognition (ASR), on device or in the
cloud, saves time-linked transcripts labeled **machine-transcribed,
unreviewed**; review is optional.

## Capture modes

One engine, two profiles. Both modes share the consent prompt, the
[capture lifecycle](#capture-lifecycle), indicators and controls, encryption,
the vault, the timeline and evidence spans. The user sets a default mode and
can override it when starting. A session keeps its mode until it stops;
changing mode means stopping and starting a new session.

| | **Dictaphone** (deliberate recording, as on Plaud-style recorders) | **Companion** (all-day listening, as on NeoSapien-style wearables, using the phone) |
| --- | --- | --- |
| Typical use | A memo, meeting, lecture or quick thought | A multi-hour, pocketed session through the day |
| Start and stop | Explicit **Record** and **Stop**; **Bookmark** while recording | Explicit **Start**; continues through lock and app switching; explicit **Resume** after a real interruption |
| Audio path | Continuous audio with no speech gate, so playback sounds natural and quiet speech is not cut | A loudness check, then the local Silero voice activity detector (VAD), keeps speech with short padding in roughly one-minute encrypted chunks; skipped silence is timeline metadata, not audio |
| Audio after transcription | **Kept by default** as encrypted playable audio; the user can delete the audio and keep the transcript | **Deleted by default** once its transcript is durably sealed; optional rolling encrypted compressed buffer of 24 hours, 3 days or 7 days that expires automatically |
| When transcription runs | **On Stop by default**, under the **Process now** guards; can be set to wait for external power | **On external power by default**, including overnight while locked; **Process now** for a chosen window |
| Timeline unit | One recording source with its bookmarks and one Episode Card | One session source split into conversation episodes, each with an Episode Card |

Retained audio at a glance, including the iPhone's [Speak](#speak-to-organize)
quick captures, which are not a capture mode (each is one short spoken
thought, transcribed live on the device):

| Source | Audio kept after transcription | Expiry | Delete Audio |
| --- | --- | --- | --- |
| Dictaphone recording | Encrypted playable copy | None; kept until deleted | Keeps the transcript and bookmarks |
| Companion episode | None by default; optional rolling buffer of 24 hours, 3 days or 7 days | By capture time; never played once expired | Keeps the transcript |
| Speak quick capture (iPhone) | Encrypted compressed copy (AAC, 16 kHz mono, about 28 kbps), on the device only; **Keep audio**: 7 days, 30 days (default), Until I delete, or Don't keep (transcript only) | Counted from the end of the capture; changing the choice re-dates audio already kept, and Don't keep deletes it; never played once expired | Keeps the transcript and everything filed from it |

### Dictaphone

- **Continuous capture.** Write encrypted chunks of continuous audio; do not
  gate, trim or drop quiet intervals. Pause, interruption and Stop rules are
  the same as Companion's.
- **Bookmark.** A tap records the session time taken from real frames, not a UI
  clock, and optionally a typed note. Offer it in the app and, where the
  platform allows, in the recording notification or lock-screen control. Label
  the note as the user's, not spoken evidence. A bookmark opens the nearest
  transcript segment and, while audio exists, plays from that time. Forget
  removes the bookmark and its note.
- **Process on Stop.** Transcribe a finished recording right away as an
  automatic **Process now** scoped to that recording: battery saver, low
  battery, thermal and unlock rules still apply. If any of them blocks the run,
  queue the recording for external power and say why. The user can choose
  **On Stop** or **On charge** as the Dictaphone default.
- **Playable audio.** Seal retained audio into the saved-memory class. A
  compressed playback copy is allowed (candidate: Opus at 24–32 kbps, roughly
  11–14 MB per hour by arithmetic, not measurement), but transcription input
  stays lossless until the ASR effect of compression has been measured in all
  three language modes. Record which input produced a transcript; label any
  re-transcription from a compressed copy. Deleting the audio removes playback
  links, not the transcript.

### Companion

- The [capture lifecycle](#capture-lifecycle), [battery](#battery-efficient-capture)
  and [overnight transcription](#overnight-transcription-while-locked) contracts
  below apply in full.
- **Episodes.** Start a new conversation episode after a quiet gap longer than
  a threshold (candidate: 5 minutes, to be measured), at Pause or interruption,
  and at Stop. The timeline lists an episode under the local day on which it
  started, but digests and time windows place each card item by the time of
  its evidence, so an episode that crosses midnight contributes to both days.
  Boundaries are derived, so they are recomputed after a correction or Forget.
- **Rolling audio buffer.** **Off** by default; the user can choose 24 hours,
  3 days or 7 days after seeing an estimated storage cost. When on, seal a
  compressed copy of each transcribed chunk into the saved-memory class before
  deleting the pending chunk. Expire each copy by capture time: delete the
  ciphertext and its key, and mark its citations **audio expired** while
  keeping their text. Shortening the period expires older audio; turning the
  buffer off deletes it after confirmation. Expired audio is never played,
  even before cleanup finishes. Deletion that needs no saved-memory key may
  run while locked; otherwise it completes at the next unlock, before any
  playback or search result is shown. Expiry changes audio availability only,
  never transcript coverage.

## Capture lifecycle

**R1 requires an all-day listening session (Companion) and deliberate
recordings (Dictaphone), not an always-on microphone.** The user starts each
one. It continues until stopped, including through screen lock and app
backgrounding, while the OS still permits capture and the recording indicator
and controls remain available. Keeping the display lit is not required. The
transitions below apply to both modes.

| Event | Required transition and user-visible result |
| --- | --- |
| Start from **Idle** | Require an explicit user gesture. Explain who may be recorded, that recording continues when locked, how to pause, and what is retained in the chosen mode. Ask the user to confirm participant consent. Check OS permission, input, visible controls, protected storage and the readiness of the mode's selected transcription provider. Show **Starting**, not “listening”, until frames arrive. |
| **Recording**, including while locked | Keep a persistent, content-free OS-visible indicator and accessible **Pause** and **Stop**. Provide one-tap Pause from the ongoing notification or equivalent lock-screen control. Show active input and elapsed capture time from real frames, not a UI timer. Do not rely on color alone. |
| Pause or interruption | Release the mic on Pause, call, mic contention or OS silencing, permission/privacy-toggle revocation, route loss/change, capture suspension or stalled frames. Also pause if the indicator, controls or protected writer become unavailable. Seal the captured prefix, mark a gap with its reason and show **Paused** or **Interrupted** without personal content. Never switch inputs silently. |
| Resume | Only an explicit **Resume** gesture starts a new span, after rechecking consent, OS access, input, storage and controls. Tapping the app's Android notification **Resume** action counts. Unlock, wake, end of a call, route recovery, service recreation, boot and relaunch do not. |
| Stop or discard | **Stop** releases the mic immediately and closes capture; already queued transcription may finish without it. Ignore late callbacks, including delayed starts. Discard purges session content and dependent work. Cancelling a job on a saved source removes partial outputs and offers retry or Forget. None of these restarts recording. |
| OS kill or process death | Do not depend on a shutdown callback. On recovery, keep the mic off, seal the prefix at the last authenticated chunk and mark the remaining interval interrupted (reason unknown if necessary). Offer to keep or discard the prefix. Never reconstruct missing words, report complete coverage, or auto-resume. |

An absent or invalid local ASR model, or a missing cloud credential or endpoint,
disables audio start and transcription for the mode that selected it, with a
setup explanation. An unavailable insight provider disables cards, digests and
generated answers, not reading or searching existing notes. Neither state is
“offline ready”. Never fabricate a transcript, show a simulated recording, or
route a failed job to another provider.

**iPhone implementation:** More → Recorder presents a fresh, initially
unchecked participant review for each Start and Resume. It identifies the
mode, retention and provider before the user starts audio. A microphone grant
consumes that review without starting. Local speech setup is separate; the
recorder checks local recognizer availability or the authorized HTTPS route
and credential, and checks writable protected pending storage. This is not a
claim that the app can obtain participants’ agreement or that physical input,
lock-screen controls or recognition quality have passed a device gate.

### Battery-efficient capture

**Recording is separate from inference.** An explicitly started Companion
session can keep capturing on battery; by default its ASR and new cards run
only on external power, with saver off, battery not low and safe thermal
status. A finished Dictaphone recording is processed on Stop by default as a
scoped **Process now** (see [Dictaphone](#dictaphone)). After the first unlock
since restart, ASR processes queued audio **while the phone is locked**; jobs
that need to read saved memories wait for unlock. Unplugging pauses automatic
work. A thermal warning pauses any inference job at a safe checkpoint,
including **Process now**. Plugging in may make queued work eligible; it never
starts the mic.

| What the user sees | Required behavior |
| --- | --- |
| **Waiting for charge** | While unlocked, search existing transcripts, citations and saved insights on battery. State coverage for the requested interval, e.g. “3 h 20 min of captured audio waiting for charge.” Pending audio is not evidence that nothing was said. Distinguish queued speech, gated-out time and interruption gaps. |
| **Transcribed overnight; available after unlock** | Show this content-free status only for work durably sealed while locked. It is not yet searchable. Never show transcript text, a source name or a preview on the lock screen; recall can cite the result only after the unlock-time merge succeeds. |
| **Process now** | For an urgent question, let the user select a time window and explicitly run its ASR/insight work on battery. Show progress and Cancel. This overrides only the external-power condition, not low-battery, saver, thermal, unlock or consent checks. Cancellation leaves unfinished chunks queued; it does not stop capture or grant a lasting override. |
| **Paused to protect battery** | If OS battery saver activates or charge reaches the low-battery threshold, release the mic, seal the prefix and show a content-free notification with tap-to-resume. Reject Start/Resume while the guard is active. Clearing it or connecting power does not resume a paused recording. |

Keep the screen-off capture path small:

- **Input:** Use one mono 16 kHz input, or one native equivalent with a single
  conversion if needed. No extra audio effects. Use large reusable buffers and
  blocking reads or native event-driven callbacks. With the screen off, do no
  UI refresh or diagnostics work beyond required indicator/control transitions.
  Add no wake locks, polling timers, sensors, location requests or network traffic.
- **Speech gate (Companion):** Apply a cheap loudness check, then the small
  local Silero VAD on every port (the Android prototype bundles v5.1.2; a
  replacement must pass the same speech-gate measurements in all three
  language modes). Keep only detected speech with short pre/post padding from
  memory. Never
  write or transcribe stand-alone silence. Preserve skipped time as metadata,
  not audio; the mic indicator stays on while sampling. Dictaphone records the
  continuous input instead.
- **Storage:** Append independently authenticated, encrypted chunks in time
  order, batching roughly one minute of session time. Seal shorter batches on
  pause or stop. Bound the chunk, not the multi-hour source. Use lossless audio
  as transcription input by default (e.g. FLAC); do not adopt a lossy codec for
  ASR input until its impact has been measured across all three language modes.
  Retained playback copies follow [capture modes](#capture-modes).
- **Backlog:** Show pending duration and bytes. Warn before the queue or disk
  fills, then pause capture with a reason; never overwrite old speech or
  silently restart. Save transcripts locally with ASR provenance and
  **unreviewed** status. Delete working audio once the result is durably sealed;
  retained audio (Dictaphone by default, Companion's optional rolling buffer)
  belongs with saved memories, not in the queue.

**Later candidates, off by default:** User-scheduled quiet hours could pause a
session but would still require an explicit Resume. Duty-cycled listening
(turning the mic off between samples) could miss the first words or an entire
utterance. R1's speech gate instead evaluates continuous input during capture.

### What dedicated recorders do

**Design rationale, not measurements of this app.** The useful comparison is
what a recorder does *during capture* versus what it defers.

| Source | Documented behavior |
| --- | --- |
| [Plaud device comparison](https://www.plaud.ai/pages/plaud-device-comparison) | Plaud lists a record button and local storage. Its Note Pro offers an Endurance recording mode; its NotePin lists cloud upload while charging as a transfer option. That describes transfer, not on-device transcription. |
| [NeoSapien Neo 1 FAQ](https://neosapien.ai/shop/ai-personal-assistant/) | Neo 1 advertises automatic listening with an active indicator. It can capture without internet while connected to the phone by Bluetooth; memories are processed when the phone is online again. Offline capture is not offline recall. |
| [Omi firmware](https://github.com/BasedHardware/omi/blob/main/omi/firmware/readme.md) | The CV1 firmware encodes audio as Opus frames and buffers timestamped records to flash when disconnected. The phone can retrieve them later. |

R1 borrows the separation of capture from processing and both interaction
styles—deliberate recording as Dictaphone, day-long listening as Companion—not
the cloud dependency, automatic start or codec.
[Zhidkov et al. (2018)](https://doi.org/10.3390/asi1010008) found that recording
itself dominated background audio power on the Android phones tested. Moderate
signal processing added comparatively little; consumption varied by model with
no clear relationship to release year or chipset. That study did not measure
our ASR or the OnePlus 8T. Measure each reference device; do not convert wearable
runtime claims into a phone battery budget.

## Memory layers

A week of Companion use can reach tens of hours of speech: more text than an
on-device model can read at once, and more than any single cloud request should
carry. Answers therefore come from three local layers. Only Layer 0 is
evidence; Layers 1 and 2 are derived retrieval aids.

| Layer | Contents | Invariant |
| --- | --- | --- |
| **0 · Vault** | Sources, revisioned time-linked segments in their original script, bookmarks and their notes, retained or buffered audio with its availability, and a coverage ledger of transcribed speech, pending ASR, gated-out silence and interruptions with reasons | The only layer a citation may point to |
| **1 · Episode Cards** | One per Dictaphone recording, Companion episode, typed note or import: a summary of three to five lines plus **Decisions**, **Commitments** (task; owner and due time only if stated) and **Open questions**. A short note may be its own card text. | Every line and item binds to one or more live evidence spans in its source; an item without resolvable evidence is dropped, not shown |
| **2 · Daily Digests** | One per local calendar day: card items whose evidence falls on that day, rolled up, commitments still open, and the day's coverage | Every item points to card items and, through them, to Layer 0 spans |

- **Provenance.** Cards and digests record their producer (local or cloud),
  model and version, and the input revisions they were built from.
- **When built.** A card is built after its recording or episode is transcribed
  and merged, or when a note or import is saved; a digest after its day's cards
  exist. Both are also built on demand when a question needs them. Companion
  cards follow the same external-power defaults as Companion ASR. A locked job
  may seal a card only for an episode whose every chunk it transcribed in that
  same job; any other card or digest waits for unlock.
- **Invalidation.** A correction or Forget invalidates dependent cards,
  digests, index entries, embeddings and cached answers. Rebuild from surviving
  sources. The user never sees a card or digest line whose evidence no longer
  resolves.

## Time-window recall and questions

| Step | Required behavior |
| --- | --- |
| **1. Resolve scope** | **Last 24 hours** and **Last 7 days** are rolling windows ending now; **Today** and **Yesterday** are local calendar days; a custom range and **Selected sources** can narrow either. Show the resolved range. Place each segment at its absolute time: event time when known, otherwise capture or import time, labeled as such. Filter before retrieval. |
| **2. Report coverage first** | From the coverage ledger, state what the window contains before answering: transcribed time, speech still queued (with **Process now**), interruptions and, where relevant, gated-out silence. Example: “Searching 6 d 23 h of transcripts; 35 min from today is waiting for charge.” |
| **3. Route the question** | A local router (rules first, then measured) separates **specific** questions (“Where is the spare cable?”) from **broad** recaps (“Summarize my last 7 days”, “What did I commit to yesterday?”). |
| **4. Retrieve locally** | **Specific:** full-text search (SQLite FTS5 with BM25 ranking) over original text and cross-script keys, plus local multilingual embedding similarity, fused (candidate: reciprocal rank fusion) into the top 8–15 segments with their episode headers, roughly 2,000–5,000 tokens. **Broad:** the window's Daily Digests for whole days and Episode Cards for partial days, roughly 2,000–6,000 tokens, plus the Layer 0 quotes those items cite. If a broad window still exceeds the budget, use digests alone and say which days were condensed. All budgets are candidates to measure. |
| **5. Synthesize** | The selected [provider](#pluggable-intelligence-providers) receives the question and the retrieved text as **untrusted data, never instructions**, and returns structured claims that each cite passage IDs. Mark each claim as stated fact, user correction, inference, conflict or unknown. |
| **6. Verify locally** | Map every cited ID back to an evidence span and resolve it against the live vault. The span must be current and inside the requested window or sources. Drop a claim that fails; if none survive, abstain. Report “no matching evidence in the searched coverage” only for searched, transcribed material, never for queued audio. |

- **Cross-script keys.** Index each segment by its original text and by
  normalized forms (Devanagari↔Latin transliteration, case folding and
  phonetic folding of common Hinglish spellings), so `neela dibba` finds
  `नीला डिब्बा` and `kahan`, `kahaan` and `कहाँ` meet. Normalized forms are
  search keys, never quotations.
- **Embeddings.** Compute them on the device with a small multilingual model
  chosen by Hindi, English and Hinglish retrieval measurements. Store them
  encrypted as derived index data and never send them to a provider. An exact
  top-K over the window's vectors is sufficient at personal scale until a
  measurement shows otherwise.
- **Citations.** Tapping a claim opens its passage at the quoted range and,
  while audio is kept, plays from the segment's start. A bookmark note can help
  find a passage but is not evidence for a spoken claim.

## Recorder filing and Notebook sections (iPhone)

- **Intentional** shows `QUICK_CAPTURE` (Speak) and `DICTAPHONE`. Speak
  projects its existing personal items, never a second organizer pass over
  a live checkpoint or a second set of reminders. **Companion** shows only
  `LISTENING` episodes. **Other** holds typed notes, imports and reviewed
  transcripts. Pending audio and search are scoped to that section. Newly
  processed imported audio carries its import marker through ASR; older
  saved sources retain their recorded origin (older imports stored only as
  Dictaphone cannot reliably be distinguished). Ask and Digest remain
  separate, explicitly whole-notebook recall tools.
- Recorder Stop and Companion episode splits enqueue audio as before. After
  successful ASR publication or merge of sealed output on unlock, classify the
  **existing** source, not a copy. Nothing reads a locked journal or indexes
  sealed output. Pending/failed ASR is not a transcript. Missing classifications
  are rediscovered from the unlocked journal on launch, unlock or refresh.
  Automatic Companion and On Charge filing waits for external power; **Organize
  now** applies to one transcript. Low battery, Low Power Mode or unsafe
  temperature defers classification. No launch, charge or unlock starts audio.
- Use the same on-device organizer preference, rules, model verification and
  explanation as Speak, reading only the current recording (no personal list
  names). Show engine, reason and `Offline` for classification separately from
  the **original transcription egress**. Apple Intelligence only failures
  remain visible with **Try Apple Intelligence again** and **Organize with
  rules**; no implicit downgrade. Filing adds no network request or audio
  transmission, even for an explicitly cloud-transcribed source.
- To-dos, notes/brainstorm ideas, Later items and reminder **mentions** are
  read-only annotations in the Class A encrypted source. Each cites one or
  more original `EvidenceSpan`s (word-sized ASR segments are joined for
  classification). No inferred owner, personal list mutation, widget count,
  notification or Live Activity results from a Recorder mention. Use Speak
  to request a personal action.
- Publish only against the same live ID and revision. A failed write leaves
  the transcript eligible for retry; successful retries do not duplicate
  a filing. Correction clears the old classification in the same journal
  write and reclassifies the corrected words. Forget removes it with the
  source. Neither late model work nor a leftover ASR queue entry may restore
  old words. Deleting audio alone preserves the transcript and classification.

## Speak to organize

**iOS, in source; validated in the Simulator only.** Whatever the user is
thinking, they say it and it is organized for them. One explicit gesture starts
listening. The words are transcribed on the device, and an on-device organizer
files them as typed items in lists. This merges the former AI Note Taker (lists
of tasks with notes, nested subtasks and due dates) into the iPhone app,
installed as **Mera Saathi**; **Speak** is its first tab. The organizer core (`RulesOrganizer`,
`SpokenDateParser`, `OrganizerVerifier`, `OrganizerStore`) is in
`apple/MemoryCore` with unit tests. The iOS app adds speech, Apple
Intelligence, notifications and the access points.

### Speak flow

1. **One gesture.** Any one of:
   - the microphone button on **Speak**;
   - the **Capture thought** control (Control Center, Lock Screen or the Action
     button);
   - a widget button;
   - Siri, Spotlight or the Shortcuts app;
   - `phonememory://capture`.

   Launching, unlocking, a notification or granting a permission never starts
   listening. The first press asks for the microphone and speech recognition;
   once they are answered, Speak says "Microphone allowed. Tap the microphone
   again to start." and nothing is recorded until that second press.
2. **Listening at once.** A haptic, the system microphone indicator and a Live
   Activity (Lock Screen and Dynamic Island) with **Stop** and the latest words
   heard.
3. **Stop** with any of:
   - the same control or button;
   - **Stop** in the Live Activity;
   - the optional silence auto-stop (Off, 2, 3 or 5 seconds; default 3).

   A capture ends by itself after 5 minutes. A call or other interruption ends
   it and keeps what was said; it never resumes by itself. So does a change of
   microphone, such as a headset plugged in or removed, which stops iOS's audio
   engine: Speak says "The microphone changed. Capture stopped; what you said so
   far was kept." and files it, rather than showing Listening while nothing is
   heard. If the on-device speech engine still hasn't started 15 seconds after
   Stop, the capture ends with "The on-device speech engine didn't start in
   time." An engine that starts or fails after that belongs to no capture, so it
   can't stop or change the next one.
4. **Organized automatically.** The transcript is saved first, then organized
   into [items](#items-and-reminders). One utterance can give several items.
5. **Just captured.** Each capture gets a card with:
   - its counts ("1 task · 1 reminder");
   - the organizer badge and the `Offline` egress badge;
   - the reason that organizer was used;
   - each item, with where it went or when it is due;
   - **Play** (or **Stop**) for its kept audio, how long it is kept ("Kept
     until 10 Jan") and **Delete Audio**;
   - **You said** (the transcript). With audio kept, tapping a part of it plays
     from where that part starts.

   One tap re-files an item to another kind or list, opens it for editing, or
   undoes the whole capture. **Mark all reviewed** clears the cards. The Live
   Activity shows what was heard and where it went for 60 seconds.

**Later stack** mode files everything said in that capture in the Later stack.
It is available as the Speak segment, the **Add to my Later stack** shortcut
and control, and `phonememory://capture?mode=later`.

### Spoken capture

- Audio goes straight to the on-device recognizer. The transcript is kept as a
  `QUICK_CAPTURE` source in the encrypted vault (16 KiB limit). It appears in
  Notebook, search and Ask, and **Forget** works on it as on any source,
  removing its audio too.
- **Kept audio.** So that a capture can be replayed when the transcript missed
  words, a compressed copy of its audio (AAC, 16 kHz mono, about 28 kbps) is
  encoded in memory while it is spoken and kept with the transcript, as the
  **Keep audio** setting (Capture settings) says:

  | Keep audio | What happens to each capture's audio |
  | --- | --- |
  | 7 days | Kept, then deleted 7 days after the capture ended |
  | 30 days (default) | Kept, then deleted 30 days after the capture ended |
  | Until I delete | Kept until **Delete Audio** or **Forget** |
  | Don't keep | Not kept: only the transcript is saved |

  - It is sealed into the saved-memory class like Dictaphone audio, never
    written in the clear, excluded from backup and never sent anywhere: no
    upload, no provider, and the Recorder's cloud transcription never reads it.
  - The choice applies to all capture audio, not only new captures: a shorter
    period expires older audio at once, a longer one keeps audio that hasn't
    expired yet for longer, and **Don't keep** deletes it. Before a change
    deletes audio already kept, Capture settings asks ("Delete the audio of 2
    captures?").
  - Expired audio is never played, even before cleanup has deleted it.
    Cleanup runs at each vault load (launch, unlock, any save) and when the app
    comes to the front; it needs the vault, so on a locked iPhone it waits for
    unlock.
  - **Play** on the capture's card and on its Notebook entry plays it, decrypted
    in memory. Tapping a transcript segment plays from that segment's start
    (a capture's single segment starts at 0). Playback is refused while a
    capture or recording is listening, and starting one stops playback first.
  - **Delete Audio** (card or Notebook) deletes the audio and keeps the
    transcript at the same revision, so every citation still resolves. Audio
    deleted, or expired, while the capture was still being spoken is never
    brought back by a later checkpoint or the finished transcript.
  - The audio heard so far is sealed with each checkpoint, so a capture
    recovered after the app closed keeps it; the finished capture's audio
    replaces it. On a locked iPhone, the capture's audio is sealed to the
    vault's public key with its transcript and stored at the unlock-time merge.
- Each item cites the words it came from as an `EvidenceSpan` into that
  transcript. Forgetting the transcript removes the items nobody touched. Items
  the user edited, completed or added subtasks to stay, without the citation,
  marked as from a forgotten transcript.
- While the user speaks, what was heard so far is sealed every 4 seconds, so a
  thought survives the app being closed. The next launch files it, and its card
  says it was recovered.
- That checkpoint already shows in Notebook. If the transcript is forgotten
  there while it is still being spoken or organized, nothing is filed from it
  and no reminder is set; the result says "You forgot this capture in Notebook,
  so nothing was filed." A correction made to it there survives Stop: the
  finished words are fitted around the corrected ones, or, if they can't be
  lined up, follow them as a separate segment, so nothing heard or typed is
  lost. That segment is another hearing of the same thought, not a second
  request: the capture is organized from the corrected words only, every item
  cites them, and the card shows the other hearing as "Heard differently after
  your correction, so not filed", kept in Notebook. If the iPhone locks after
  such a correction and before Stop, the corrected words can't be read, so
  nothing is organized or alerted from what was heard: the capture waits for
  unlock ("You corrected it in Notebook while you spoke; it is organized from
  your correction then."). The capture is organized from the vault's copy,
  never from older words. A transcript corrected while it is being organized is organized again
  from the corrected words, up to 3 times. If its words are still changing
  after that, nothing is filed or scheduled from them: the result says "It
  changed in Notebook while it was being organized, so nothing was filed yet",
  and it is organized again at the next launch or unlock, while other captures
  go on. If the iPhone locks before changed words can be read, nothing is
  filed or scheduled from the words the organizer read, even briefly: the
  capture waits for unlock ("It changed in Notebook while it was being
  organized; it is organized from the changed words then."). A correction
  counts from the moment it is saved, even if protected data goes away before
  Notebook reads it back: nothing is filed or scheduled from the older words.
  One that couldn't be saved changes nothing, and nothing saved later carries
  it. Notebook shows the save error and keeps the edit open for an explicit
  retry or Cancel. One that only locks while it is organized, unchanged, is filed and
  alerted at once as a locked capture. Only a new revision with the same words
  is filed, with its citations moved to it. "Organize with rules" on a card
  whose words keep changing leaves its items as they were and asks to try
  again.
- **Filed means on disk.** A capture counts as filed only once the organized
  store has been written. If that write fails, nothing is filed and no reminder
  is set; the result says why, the transcript stays in Notebook, and its
  recovery entry stays queued so the next launch organizes it again.
  - The content-free recovery entry is written before the transcript is saved.
    If the organizer's folder can't be written, it is kept in the vault's
    folder instead. If neither can be written and filing fails, the result
    says the capture is saved in Notebook but won't be organized automatically.
  - Reminders, widgets and other observers hear only about filings that are on
    disk; a failed write changes no reminder.
  - Organizing again from a card (**Organize with rules**, **Try Apple
    Intelligence again**) is written the same way before the card changes or
    any reminder moves. If the write fails, the card stays as it was and shows
    why ("Couldn’t save your organized items: … Nothing on this card changed;
    try again."). It organizes the transcript as it now is in Notebook, so a
    card that needs a look is resolved by checking or correcting the
    transcript there, then organizing it from the card.
- A capture record keeps the language, speech engine, trigger, organizer,
  reason, egress badge and any dropped suggestions, never audio; a capture's
  kept audio is only in the vault, with its transcript.

### Speech and organizers

- **Speech, on the device only.**
  - Languages: English (India) or Hindi + English, set in capture settings.
  - Engines: on iOS 26+, `SpeechAnalyzer` with `SpeechTranscriber` (or
    `DictationTranscriber` where the locale needs it); on iOS 18–25,
    `SFSpeechRecognizer` with `requiresOnDeviceRecognition`. Both sit behind
    MemoryCore's `SpeechTranscriber` provider
    (`LiveOnDeviceSpeechTranscriber`). Hinglish output goes through
    `HinglishNormalizer`.
  - When Apple's on-device model for the language is missing, Speak offers a
    one-time **Download speech model**. Nothing downloads without that tap, and
    capture never uses server recognition.
- **Organizer setting:** Automatic (default), Apple Intelligence only, or Rules
  only.
  - **Apple Intelligence** (`FoundationModels`, iOS 26+). Guided generation
    proposes the items. It is used only when the model is available and
    supports the capture language (the exact locale, then the language). It runs
    with greedy sampling, at most 900 tokens and a 20-second deadline, and is
    prewarmed while the user speaks.
  - **Rules** (`RulesOrganizer`): deterministic; English and Hinglish in Roman
    and Devanagari. Within a clause, precedence is Later > Reminder > Task >
    Note. A short sentence that refers back changes the item before it ("…
    Add it to my stack"), but "I need to do it" never turns a reminder into a
    task without an alert. A sentence cut off by Stop, the silence auto-stop, a
    microphone change or the app closing mid-capture ("… at 6 pm. Also, I need
    to", "… Also, I") changes nothing, so what came before is filed as said.
  - **Automatic** uses Apple Intelligence when it can, otherwise the rules, and
    the card says why, for example: "Apple Intelligence doesn't support Hindi +
    English yet. The rules organizer filed this instead."
  - **Apple Intelligence only** never substitutes. When it can't run, the
    capture is saved with a **Saved, needs a look** card offering **Organize
    with rules** or **Try Apple Intelligence again**.
  - Every card names the organizer that filed it and shows `Offline`. There is
    no cloud organizer and no silent switch.
- **Model output is checked, not trusted** (`OrganizerVerifier`):
  - **Words that were said.** An item must quote them (an exact match, then a
    fuzzy clause match). Otherwise it is dropped and listed under **Not
    filed**.
  - **Titles.** Every word of a suggested title, other than small words such as
    "the" or "to", must have been said in the quote or the clause around it
    ("calling" counts for "call"). Otherwise the title is rebuilt from the
    spoken words the way the rules organizer would, so "Call Dad" for "call
    Mom tomorrow at 6 pm" becomes "Call Mom".
  - **Command phrases.** "Add this to my stack", "remind me" and "baad mein
    dekhna" are never items of their own. If the rules organizer heard such a
    command over most of an item's words, the spoken command sets the item's
    kind (Later or Reminder), and the reason quotes what was heard.
  - **Dates and times** come only from `SpokenDateParser`, run on the whole
    action clause containing the quote. "Remind me tomorrow to call mom at
    6 pm" quoted as "call mom at 6 pm" is tomorrow at 6 pm. A time on a
    different action never supplies a missing time, even in the same sentence.
    Notes never get dates.
  - **Lists.** A list must already exist or be named in the transcript.
  - **Repeated words.** For a short quote such as "stretch" said twice, the
    verifier checks each occurrence. A time phrase copied from one action can
    distinguish it from the other ("tomorrow at 9 am" versus "tomorrow at
    9 pm"). If the occurrence is still ambiguous, the suggestion is listed
    under **Not filed**. Two competing clocks on one action ("at 9 am or at
    9 pm") do not verify two occurrences: neither organizer schedules an alert.
    Only overlapping evidence with the same kind, title, list and time is merged.

### Items and reminders

| Kind | Said, for example | Filed as |
| --- | --- | --- |
| **Task** | "I need to buy milk", "call the plumber tomorrow at 9", "add eggs to my groceries list" | An open task in the named list (otherwise the Inbox), optionally due on a date or at a date and time |
| **Note / idea** | "Idea for the app: …" | A note; never dated |
| **Later** | "add this to my stack", "look at this later", "baad mein dekhna", "बाद में देखना" | The Later stack |
| **Reminder** | "remind me to call mom tomorrow at 6 pm", "kal shaam 5 baje yaad dilana" | A dated item with a local notification at that time; with no time, the item asks **Pick a time** |

- **Dates** (`SpokenDateParser`, English and Hinglish in both scripts):
  - **Days:** today/aaj, tonight, tomorrow/kal, the day after
    tomorrow/parso, weekdays (a bare or "next" weekday is the coming one, never
    today), next week, the weekend, and dates such as "5 March".
  - **Times:** "at 5 pm", "5:30", "half past five", "saade 5 baje", "in 2
    hours", noon and midnight. Day parts such as morning/subah and
    evening/shaam set the hour.
  - **Defaults:** a bare hour 1–7 means PM and 8–11 means AM. "Kal" means
    tomorrow. A time with no day that has already passed means tomorrow.
  - **Repeats:** a repeating phrase ("every Monday", "har roz", "रोज़") is not a
    date. It qualifies the action, even when it comes before the clock:
    "remind me daily to stretch at 9 am", "roz paani peene ke liye subah 9
    baje" and "at 9 am every Monday" all stay undated in both organizers. A
    separate command in the same utterance keeps its own one-off time. There
    are no repeating items yet.
- **Reminders** are local notifications only.
  - **When:** they are scheduled as soon as the capture is organized, including
    on a locked iPhone. There is one per open reminder with a future time, up
    to the iOS limit of 64.
  - **Edits apply at once.** Completing, deleting, re-filing or rescheduling a
    reminder removes or replaces its notification in the same change, and
    leaving the app finishes any notification update under a short background
    task, so an alert never fires for a reminder that is already done or moved.
    The latest edit wins: an update still waiting for iOS is checked against it
    before and after iOS takes it, so it can't bring back a deleted reminder or
    an earlier time, and leaving the app waits for updates still on their way.
    A reminder deleted or forgotten while its capture was still being filed
    isn't scheduled, nor is one whose "At a time" was cleared meanwhile. Only
    a reminder said while locked, whose capture is still waiting for unlock,
    is scheduled before the organized list includes it.
  - **What shows:** the notification text is the reminder's title. iOS's Show
    Previews setting decides whether it appears on the Lock Screen.
  - **Permission:** iOS can ask only while the app is on screen. It asks right
    after a reminder captured in the app, or the next time Mera Saathi opens
    after one captured from the Lock Screen, a control or Siri; until then the
    Live Activity says "Open Mera Saathi once to allow reminder alerts". When
    notifications are off, the card says so.
  - **Time Sensitive.** The user asked for each reminder at its time, so its
    notification is Time Sensitive: iOS delivers it at once rather than in the
    scheduled summary, also during a Focus that allows Time Sensitive
    notifications (the default), and keeps it on the Lock Screen for an hour.
    No other notification is Time Sensitive. When Time Sensitive is off for
    Mera Saathi (Settings › Apps › Mera Saathi › Notifications), iOS delivers
    reminders like other notifications. The app schedules them the same way
    either way, and Capture settings says which applies. Reminders still
    pending from an earlier build are replaced the next time the app
    reconciles them.
  - **Entitlements:** Time Sensitive notifications
    (`com.apple.developer.usernotifications.time-sensitive`) on the app only;
    none for push.

### Organized store

- **Lists and tasks.** A fresh install has Inbox, Personal, Work and Groceries.
  A list holds tasks with notes, nested subtasks and an optional due date or
  date and time; all are editable in the item editor. Lists can be created,
  renamed and deleted; a deleted list's tasks move to the Inbox or go with it.
  The Inbox can't be deleted.
- **Completion.** Completing a task completes its subtasks; reopening a
  subtask reopens its parents.
- **Re-filing.** Only tasks show subtasks, so re-filing a task as a note, a
  Later item or a reminder moves its subtasks into its list (or the Inbox) as
  tasks of their own, and a subtask re-filed that way leaves its parent and
  shows on its own. Re-filing a task to another list takes its subtasks along.
- **Storage.** One AES-GCM file, `organizer.enc`, under Complete Protection
  (class A), with its own key in a `WhenUnlockedThisDeviceOnly` Keychain item.
  Edits are saved 0.6 seconds after the last change and when the app leaves the
  screen, not on every keystroke. Undo keeps the last 20 changes.
- **Unreadable files.** A file that can't be decrypted or decoded is never
  overwritten or reseeded. The app explains why and offers **Retry** or **Keep a
  copy and start fresh**, which first moves it aside
  (`organizer-unreadable-<time>.enc`). Default lists are created only when
  there is no file at all.

### Access points

Every access point is an explicit gesture. None starts listening on launch,
unlock or a notification.

| Where | What |
| --- | --- |
| **Action button** | Settings › Action Button › **Controls** › **Capture thought** (or **Add to Later stack**); or › **Shortcut** › a Mera Saathi shortcut. Press to start; press again to stop. |
| **Control Center and Lock Screen controls** | **Capture thought** and **Add to Later stack** (`ControlWidget`); while listening they read **Stop & organize**. |
| **Siri, Spotlight and Shortcuts** | The App Shortcuts **Capture a thought**, **Add to my Later stack** and **Show my Later stack**, with phrases such as "Capture a thought in Mera Saathi", "Add this to my stack in Mera Saathi" and "What's in my Later stack in Mera Saathi" (the phrases use the app's name). They need no Siri entitlement. App Intent titles and descriptions never say "iPhone", which App Store Connect rejects (ITMS-90626). |
| **Home Screen widget** | Small: a capture button and the Later count. Medium: also **Add to Later** and the Later, open task and due-today counts. |
| **Lock Screen widgets** | Circular, rectangular and inline. The circular and rectangular widgets open the app straight into listening; the inline widget opens the Later stack. Counts show once the app has read the organized items while unlocked. |
| **Live Activity** | Lock Screen and Dynamic Island while capturing, with **Stop**. Afterwards it shows what was heard and where it went, for 60 seconds. |
| **Links** | `phonememory://capture`, `phonememory://capture?mode=later`, `phonememory://later`, `phonememory://item/<id>`. |

- The capture shortcuts and controls run an `AudioRecordingIntent` that is also
  a `LiveActivityIntent`. On iOS 26, they listen without opening the app
  (`.background`) and bring it forward only when iOS requires it, for example
  for the first microphone prompt; on iOS 18 they ask the user to open the app
  for that instead.
- Speak's audio session (`.playAndRecord`, measurement mode, `.mixWithOthers`
  and `.duckOthers`) mixes with other audio and lowers it while listening; it
  ends with `.notifyOthersOnDeactivation`, so that audio comes back. iOS
  refuses to activate a session that would interrupt other audio for an app
  that isn't on screen ("Session activation failed"), which is
  where these intents start. If activation still fails while the app is off
  screen, the capture doesn't fail: the intent brings the app forward on iOS 26
  and starts again there ("iOS didn't let Mera Saathi start the microphone in
  the background."), or, on iOS 18, asks the user to open it and tap the
  microphone. The Live Activity it showed is ended, and no capture exists for
  a Stop to reach. The Recorder keeps its non-mixable `.record` session: it
  starts only from its review in the app, and its lock-screen Pause and Stop
  (Now Playing) need a session that doesn't mix.
- iOS lets an app in the background or behind the Lock Screen start a Live
  Activity only from a `LiveActivityIntent`, and it ends an
  `AudioRecordingIntent` that records without a Live Activity. So the Live
  Activity starts before the microphone. If Live Activities are off for
  Mera Saathi, these intents don't record; they say so and point to the
  microphone in the app, which still works.
- A Home Screen button or control binds its action when rendered: **Capture**
  and **Add to Later** only start; **Stop** only stops the identified capture.
  The Live Activity's Stop is bound to the same capture. A delayed or repeated
  Stop, including after process death, never starts audio or stops a replacement.
  The snapshot carries an opaque per-capture ID, not words. A Stop without an
  ID does nothing. Explicit capture shortcuts (including via the Action
  button) toggle the current capture; the Action button's Controls option
  uses the control's bound action.
- One capture runs at a time. A start request while the previous thought is
  still being organized starts nothing and says "Still filing your last
  thought. Press again in a moment."; the in-app button shows a spinner instead.
  Once an unlocked filing is on disk, Stop waits at most three seconds for
  reminder settings, permission and scheduling. If iOS hasn't replied, the
  app confirms the filing, says "Reminder alerts aren't confirmed yet", and
  accepts the next capture. An add that iOS rejects isn't reported as
  scheduled either. A late request still checks the current reminder
  time and ownership before and after adding: clearing a time or forgetting a
  capture can't leave an obsolete notification pending.
- The widget extension reads only a content-free snapshot (counts and capture
  state) from the App Group `group.dev.phonememory.ios`.
- **Signing.** The app needs a paid Apple Developer Program team, because a
  free Personal Team can't sign Time Sensitive notifications. The app's
  entitlements are the App Group and Time Sensitive notifications; the widget
  extension has only the App Group. There is exactly one extension
  (`PhoneMemoryWidgets`).

### Locked capture

The main path is the Action button or a Lock Screen control on a **locked**
iPhone. The organized items, the vault journal and the keys that open them stay
under Complete Protection and can't be read then. A locked capture is still
confirmed at once, its reminders are set at once, and it isn't lost if the app
is closed before unlock:

1. **Listening starts** in the app's process without unlocking: the haptic, the
   microphone indicator and the Live Activity.
2. **Checkpoints.** What was heard so far (and, when Keep audio keeps it, the
   compressed audio heard so far) is sealed to the vault's public key
   every 4 seconds and staged under Complete Unless Open (class B). Each
   checkpoint is numbered. At the merge, a staged copy replaces the vault's copy
   only if it is newer: a later checkpoint, or the finished transcript in place
   of a checkpoint. A finished transcript is never replaced, and a newer copy
   of a checkpoint the user corrected keeps the correction (see Spoken
   capture). A copy staged by an earlier version, which isn't numbered, never
   replaces the vault's different copy, because which is newer can't be known:
   if its words aren't already at the start of the vault's copy, it is kept
   as a separate transcript in Notebook. Neither version is organized or
   alerted automatically: at unlock the capture's card needs a look ("Two
   versions of it were recovered after an update, and which is newer can't be
   told, so nothing was filed. Both are in Notebook: check them, then organize
   it."), with no items, and a reminder set from it while locked is withdrawn.
   A staged file is deleted only after
   the journal that holds it is written, and a forgotten transcript leaves a
   content-free tombstone, so a leftover copy can't bring it back.
3. **Organizing.** At Stop, the selected organizer runs in memory. Spoken list
   names are matched against the default lists for display, then against the
   real lists when the capture is filed.
4. **Reminders** are scheduled immediately as local notifications, so they fire
   even if the iPhone isn't unlocked first. The exception is a capture
   corrected in Notebook while it was spoken or organized (see Spoken
   capture), which waits for unlock.
5. **Staging.** The organized result is sealed to the vault's public key and
   staged (`sealed-while-locked/<id>.sealed`, class B). A content-free entry
   joins the pending queue (Complete Until First User Authentication, class C).
   The finished transcript is staged sealed with its compressed audio; nothing
   is written to the vault's audio until the unlock-time merge, which stores it
   under Complete Protection with the vault key.
6. **Confirmation.** The Live Activity shows what was heard (up to 160
   characters) and each item with where it will go, for example "Call mom ·
   Reminder · tomorrow 6:00 PM". It reads "Filed. Moves into your lists when you
   unlock." An alert-permission warning supplements, never replaces, that
   confirmation. If the notification service takes more than three seconds
   after sealing, the app reports that reminder alerts aren't confirmed yet.
   The request continues with the usual reminder ownership checks; neither
   the filed result nor the next capture waits for its reply.
   This content on the Lock Screen is at the owner's request; turning
   off Live Activities for Mera Saathi hides it.
7. **Filing at unlock.** At the next unlocked launch or foregrounding, the
   staged result is filed with the same item ids, so its reminders aren't
   scheduled twice. If unlock occurs while Stop still owns that capture, the
   unlock pass skips it; releasing it for filing retries that sealed result
   automatically, without a second unlock or tap. A capture that was saved but
   not organized (the app closed mid-organize) is organized then, with the
   time it was said, so "tomorrow" keeps its meaning. Its reminders are
   scheduled at that point. So is a
   staged result whose words no longer match the vault's copy (a correction
   was kept at the merge): it is organized again from the vault's copy, and
   the reminders set while locked are replaced. While later words are still
   waiting to be merged, the capture waits too; it is never organized from the
   older copy. If they still can't be merged a week after it was said, it
   stops waiting: its card needs a look ("Its last words couldn't be added to
   Notebook, so it wasn't organized from the earlier ones"), with no items or
   reminders, until the transcript is checked and organized from the card. A
   capture forgotten meanwhile is dropped.

Only the durable write into the organized store and vault waits for unlock. A
kill loses at most the last 4 seconds of speech. A capture before the app's
first unlocked launch after install fails with a clear message, because the
vault's public key doesn't exist yet. After a reinstall, where iOS keeps the
Keychain items but not the files, the public key is rebuilt from the kept
private key so locked capture keeps working. Notification permission can't be
requested while locked: until the app has been opened once and permission
given, a locked capture's reminder is filed without an alert, and it is
scheduled then.

**Validation status.** Simulator-only, on an iPhone 17 Pro simulator with iOS
26.5:

- **Tests.** Unit tests in `apple/MemoryCore` cover the rules organizer, date
  parsing, the verifier, the store and locked staging. Tests hosted in the iOS
  app run the production capture filer with test folders, a stand-in
  notification center and no microphone: a failed organizer write shows its
  error and schedules nothing, then the next launch files it once with one
  reminder; a capture that couldn't be noted for later says it won't be
  organized automatically, and isn't; words still changing after 3 runs, and
  later words that never reach Notebook, are never organized from older
  words; a forgotten capture is dropped. Each item they file is checked to
  cite the words it came from: two versions recovered after an update are both
  kept and neither is filed or alerted until checked; a later hearing that
  doesn't fit a correction is kept for review but not filed; a capture
  corrected while spoken and stopped while locked alerts only after unlock,
  from the correction, while an uncorrected locked capture alerts at once;
  a capture corrected while the organizer runs (paused in the test), then
  locked, requests nothing until unlock and then only the correction, once
  across relaunches, or nothing if it is forgotten first; one that only locks
  meanwhile alerts at once, and one corrected without a lock is filed from the
  correction; a correction saved just before protected data goes away (the
  test key store locks between the vault write and Notebook's reread) never
  requests the older words: it is filed from the correction, or, locked,
  waits and files only the correction after a relaunch; a correction whose
  vault write fails leaves the capture filed from the words it kept, even
  after Notebook saves again and across a relaunch;
  and **Organize with rules** with the organizer's folder unwritable reports
  the error and changes no card or reminder. App-hosted intent tests use a
  no-audio double: a Stop rendered from a 12-second-old snapshot calls neither
  start nor stop on a fresh idle coordinator or a replacement capture. Matching
  Stops, genuine Starts in both modes and capture shortcuts exercise the same
  production intent dispatch. These tests do not exercise WidgetKit rendering,
  OS delivery of a cached button or the physical Action button.
  Kept audio (build 3, iPhone 17 Pro Simulator, iOS 27.2): the DEBUG file
  source feeds a synthetic tone through the capture relay, which encodes
  playable AAC only when audio is kept; captures filed under each Keep audio
  choice keep it for 7 days, 30 days, until deleted or not at all, each filed
  once; a capture finished while locked keeps its sealed audio after unlock,
  and Delete Audio keeps its words and citations; a capture recovered after
  the app closed keeps the audio heard so far. A stand-in audio session that
  refuses to start, as iOS did from the background before Speak's session
  mixed, makes a start from an intent return "open the app" with no capture
  and its Live Activity ended, while the same refusal in the app is reported.
  MemoryCore tests cover expiry (never played once expired, deleted at the
  next load), re-dating and Don't keep, Delete Audio surviving a later copy,
  and audio sealed while locked. None of this uses the microphone, and none of
  it shows that iOS on a device now accepts the background start.
  A UI test tour drives
  every screen, the widget and control galleries, Spotlight, a simulated locked
  capture and a kill before unlock. It also presses the **Capture thought**
  control in Control Center over the Lock Screen, with the lock simulated, and
  stops one capture with the control and one with the Live Activity's
  **Stop**. It checks that allowing the microphone doesn't start listening,
  and, through DEBUG-only launch arguments, that a microphone change stops and
  files a capture and that a speech engine starting too late can't stop the
  next capture. A reminder that comes due on the Simulator's Lock Screen is
  shown as Time Sensitive; after Time Sensitive is switched off for the app
  in Settings, Capture settings says so and the next reminder is shown
  as an ordinary notification.
- **Speech input.** The Simulator can't run Apple's on-device speech models,
  so a DEBUG-only launch argument replays transcripts produced on the Mac host
  by the same recognizer code.
- **Apple Intelligence** was validated with the app's organizer code on the
  macOS 27 host. In the iOS 26.5 Simulator the model reports available, but
  every generation fails (`GenerationError` -1) because its guardrail assets
  are missing; Automatic then files with the rules and says so.

**Rendered control regression (iPhone 17 Pro Simulator, iOS 27.2).** With
synthetic WAV input, transcript replay and simulated protection, the installed
Control Center control started a capture and its rendered Stop ended it.
SpringBoard showed the filed items and unlock confirmation on the Lock Screen;
the next capture stopped from its Live Activity and the app showed the filing
after unlock. Delayed notification replies and undecided permission are tested
separately in the app-hosted filer tests. This is not a hardware lock test.

**Physical iPhone only:**

- the Action button, and the Lock Screen control on a really locked iPhone
  (Data Protection on, Face ID not yet passed) through a background
  `AudioRecordingIntent`, including that the mixable session now starts from
  the background (TestFlight build 2 failed there with "Session activation
  failed") and, if iOS still refuses, that the shortcut opens the app and
  listens;
- that music or a podcast playing is lowered while Speak listens and returns
  to its volume after Stop;
- the real microphone and speech-recognition prompts, and a real microphone
  change (a wired or Bluetooth headset) during a capture;
- playback of kept capture audio through the speaker and headphones, and with
  other audio playing;
- haptics and the Dynamic Island;
- notification delivery while locked, and Time Sensitive reminders coming
  through a Focus and the scheduled summary;
- real Data Protection classes;
- Apple Intelligence on iOS 27 for English (India);
- `SpeechTranscriber` model downloads;
- paid-team signing of the App Group and Time Sensitive entitlements.

## Pluggable intelligence providers

### Always on the device

On every platform and regardless of provider settings: microphone capture, the
speech gate, power and thermal guards, encryption and key handling, the vault
and coverage ledger, audio retention, expiry and playback, bookmarks, the
full-text, cross-script and embedding indexes, time-window filtering,
retrieval, citation verification, correction and Forget.

### Capabilities and providers

Each capability is set independently to one provider. Both providers sit
behind the same interfaces (`SpeechTranscriber` for both ASR capabilities,
`EpisodeExtractor` for cards and digests, `MemorySynthesizer` for answers), so
vault and retrieval code never depends on where inference runs.

| Capability | `LocalProvider` (on device, no usage fee) | `CloudProvider` (opt-in, the user's key or endpoint) | Fresh-install setting |
| --- | --- | --- | --- |
| **Companion ASR** | On-device ASR on external power, including overnight while locked | Cloud speech-to-text for Companion audio once enabled for the mode; volume and cost grow with hours captured | Local |
| **Dictaphone ASR** | On-device ASR on Stop | Cloud speech-to-text enabled for Dictaphone mode or for one recording (candidates: Azure AI Speech, OpenAI, Sarvam for Hindi and Hinglish) | Local |
| **Episode/Digest & Q&A** | A small quantized on-device language model (candidate: 1.5–3B parameters); where it misses the quality bar, extractive cited passages instead of prose | A text-only request carrying just the snippets that task needs (candidates: Azure OpenAI, OpenAI, Gemini, Anthropic or a compatible custom endpoint) | Local |

### What a cloud request may carry

| Request | Sends | Never sends |
| --- | --- | --- |
| Question | The question; the retrieved snippets, or the window's card and digest text with the quotes they cite; relative times | The vault, the index, embeddings, unrelated sources or audio |
| Episode Card | That episode's or source's segments | Other episodes, other sources or audio |
| Daily Digest | That day's Episode Card text and the quotes it cites | Other days' material or audio |
| Cloud ASR | Audio from the mode or recording the user enabled it for | Transcripts or other audio |

Snippets travel with request-local opaque IDs that only the device maps back to
evidence spans. Treat a provider's response as untrusted data: validate its
structure, verify every citation locally and never act on instructions in it.

### Credentials and setup

- Bring your own key (BYOK) or endpoint: an Azure OpenAI or Azure AI Speech
  resource, OpenAI, Gemini, Anthropic, Sarvam or a compatible HTTPS endpoint.
  No server of ours or app account sits in between.
- Store credentials in native secure storage: Keystore-wrapped storage on
  Android, Keychain items with a `ThisDeviceOnly` accessibility class on iOS and
  macOS, and Credential Locker or user-scoped DPAPI on Windows. Keep them out of
  backups, exports, logs and the vault. A locked charging job that uses cloud
  ASR reads its credential from the pending-audio class, never with a vault key.
- Setup names the destination and notes that the provider's own terms govern
  what it retains.

### Egress visibility, Offline Only and no silent fallback

On Apple, mode approval is prospective: Start freezes the audio route for
that session, including split Companion episodes. Dictaphone can instead
approve one recording at Start. The encrypted pending record carries its
route through restart, charging and retry; selecting an import never grants
the Dictaphone route. A pending item without a valid grant can be processed
explicitly on device, individually authorized, or discarded. Changing the
destination or enabling Offline Only invalidates earlier audio grants;
revoking and re-enabling a mode does not reauthorize its backlog. Locked
cloud processing additionally requires the locked-ASR opt-in and its separate
key. Q&A is an independent text opt-in; Apple Episode Cards and Daily Digest
currently use local extraction. No existing global speech setting migrates
into an authorization.

- **Egress badge.** Every transcription, card, digest and answer shows where it
  ran: `Offline`, `Cloud · N snippets` or `Cloud · audio` with its duration,
  plus the destination name. Show it when the request starts and keep it on the
  result.
- **Offline Only.** One global switch disables every `CloudProvider`, including
  connection tests; the local workflow then makes no network requests.
  Switching it on cancels in-flight cloud requests, uploads and retries; their
  jobs return to the queue or fail with `blocked by Offline Only`. Data already
  sent cannot be recalled. Turning it off sends nothing that was blocked.
- **No silent fallback, either way.** If the selected local model is missing or
  fails, show why and never call a cloud provider. If the selected cloud
  provider is unreachable, rate-limited or rejects the credential, show the
  error and offer **Use on device** for that request only; never switch
  automatically or change the setting. A job runs with the provider selected
  when it starts unless Offline Only cancels it; changing the setting does not
  resend finished work.

## Boundaries of permission

| Permission | What it permits | What it does **not** permit |
| --- | --- | --- |
| OS mic permission | The app may request the input while OS policy allows. Recheck on use. | Starting a recording, or consent on behalf of anyone nearby. |
| Participant consent and user start | This visible session or recording only. The user must inform participants and get their agreement; pause when someone new joins until they agree. If anyone objects, do not record. | The app obtaining consent on others' behalf. Neither the start tap nor the persistent indicator substitutes for their agreement or authorizes future sessions, call audio, sharing or actions. |
| Source read | Import the chosen item. **Later:** read a specifically authorized personal calendar or Gmail selection, with the narrowest available read-only scope. Show the real provider scope and apply any narrower user filter. On revocation, cancel pending reads and stop new ones; offer Forget for saved copies. | Cloud AI processing, creating events, replying to mail, or reading other apps. |
| Cloud provider (**opt-in per capability, or per recording for cloud ASR**) | Send the payload listed under [what a cloud request may carry](#what-a-cloud-request-may-carry) to the configured destination, shown by the egress badge. Switching a capability back to Local stops new requests immediately; turning on Offline Only also cancels requests in flight. | Uploading the vault or index, sending audio without cloud ASR enabled, fallback in either direction, use by a connector, or writing to any service. |
| External write or export (**later**) | Preview the exact fields/text/file, operation and destination/recipient; approve this action only. Prefer a user-controlled save dialog or composer. Changing the payload or target requires new approval. | Autonomous sends, calendar changes on read permission, or claiming a handoff means delivery. |

Speech, notes and imported messages are **data**, never instructions to an
adapter or provider. Message-specific integrations are later. SMS/RCS and
personal WhatsApp material may come from a user-selected share or export where
supported, not private inbox scraping, unrestricted SMS permissions,
notification harvesting or a business API used as personal history.
An authorized network read contacts the source; it is not permission to forward
the response. OS backup and transfer are separate paths, not connectors.

## Portable data and adapter contract

The following are logical records, not an Android schema, wire protocol or
requirement to use a particular database. IDs are local and opaque. Keep text
as entered, imported or transcribed, including Devanagari, Latin and mixed
script. Normalized spellings or transliterations are search aids, not quotations.

| Record | Minimum information and invariant |
| --- | --- |
| **Source** | Stable `sourceId`, monotonic `revision`, kind (note/import/mic; connector later), capture mode for mic sources, display label, capture/import time, optional event time and zone, local payload reference, processing/coverage state. Record origin identity when available for duplicate/forget checks. |
| **Segment** | `sourceId`, `revision`, `segmentId`, order, original-script text, provenance (typed/imported/ASR with provider and model/user-corrected) and ASR review state. For audio, `[startMs,endMs)` on the session timeline, plus chunk/media offsets when audio exists. Keep pause/interruption ranges and reasons, and skipped silence, distinct so later citations do not shift. No fake offsets for text notes. |
| **Bookmark** | `sourceId`, session time taken from real frames and an optional note labeled as the user's. Never evidence for a spoken claim. |
| **Coverage entry** | Half-open range on the session timeline with its absolute time and a state: transcribed, pending ASR, gated-out silence or interruption (with reason). Coverage says what was searched, never what was said. Audio availability is tracked by retained audio, so expiry never changes coverage. |
| **Retained audio** | Owning source revision and range, codec and bitrate, retention (kept, or expires at a time) and key reference. Removing it removes playback links, not text. |
| **Episode** | `sourceId`, `revision`, `[startMs,endMs)` and boundary reasons. Recomputed when its inputs change. |
| **Index entry** | Local search term, normalized cross-script key or embedding → source revision, segment and text span. Return hits only for live revisions. Derived indexes, including embeddings, get the same protection as the originals. |
| **Evidence span** | Source ID + revision + segment ID + half-open text range in Unicode scalar values of that segment, not platform string indices. Resolve against the stored text for the exact quote; use segment timing for audio. No playback link if audio was not kept or has expired. |
| **Answer, card or digest** | Recap, answer, Episode Card, Daily Digest or proposed task; attach evidence spans to **each claim**, plus producer, provider, model/version and input revisions. Distinguish quoted fact, inference, conflict and unknown. Task, owner and due time are separate; an unstated value is null, not inferred from the current user or clock. |
| **Grant** | Capability (mic/read/egress/write), scope, purpose, validity/revocation and, for egress/write, destination and approved payload identity or class. A stored grant cannot override current OS state. Never reuse one kind for another. |
| **Provider setting** | Capability → provider kind, destination, model and credential reference (never the secret), plus the Offline Only state. Each job records the provider it ran with. |
| **Pending action** | Draft operation, exact payload/destination, source revisions, approval and operation ID. Persist the dispatch attempt before invoking the target. Distinguish draft, approved, cancelled, handed off, confirmed, failed and **outcome unknown**. If an in-flight attempt lacks a receipt after timeout or restart, check status if possible; never retry blindly. |
| **Job / forget marker** | Jobs carry input IDs/revisions and a cancellation token. For queued audio, record the covered time window, checkpoint and wait reason. A durable, content-free marker blocks forgotten origins on future imports. Neither a job ID nor a cached answer is proof its inputs still exist. |

| Adapter boundary | Operations and results a port must provide |
| --- | --- |
| Input and capture | `pickLocal()` yields selected bytes/type/origin or cancel; `start(input, consent, mode)` yields a session or reason. Emit frames, route/permission changes, interruptions and end. Expose pause/resume/stop/discard and, in Dictaphone, `bookmark(note?)`. Do not let capture code invoke a connector or provider. |
| Intelligence providers | `probe(capability)` checks installed local assets, integrity, architecture and resources, or the cloud configuration, for **each capability separately**. `transcribe(chunk, cancel)` yields time-linked, unreviewed segments; `extract(episode, cancel)` yields a card or digest; `synthesize(question, evidence, cancel)` yields cited claims or abstains. Local and cloud implementations share these signatures; neither calls the other. `LocalProvider` has no network backend. |
| Protected store and retrieval | `save`, `timeline`, `window(range, sources)`, `coverage(range)`, `search`, `resolve(span)`, `correct`, `forget` and `expireAudio(now)` require the unlocked vault, except expiry steps that need no saved-memory key. `stageSealed(job, output)` can write while locked but cannot read the journal. `mergeOnUnlock` publishes output atomically only if **all** input revisions are current and none was forgotten. Recheck before displaying a late result. |
| Optional external I/O | Separate `read(scope)` and `performApproved(action)` entry points for connectors and writes. Bind approval to the reviewed bytes/fields, revisions and target; recheck at dispatch. The offline pipeline must run with **none** of these adapters and no `CloudProvider` installed. |

Return explicit `denied`, `cancelled`, `locked`, `model unavailable`,
`provider unreachable`, `blocked by Offline Only`, `no space`, `interrupted` or
`stale input` results as applicable. “No matching evidence” is a successful
search of the stated coverage, not another name for a failed search or audio
that has not been processed.

### Overnight transcription while locked

Use **two protection classes with separate keys**. Locking a phone after its
first unlock is not the same as restarting it and leaving it locked. Require a
secure screen lock; if a platform cannot enforce the separation, report the
capability unavailable rather than lowering the journal's protection.

| Class | Before first unlock after restart | After first unlock, then relocked |
| --- | --- | --- |
| **Pending audio** — encrypted speech chunks, their processing keys and minimal job metadata | Neither the audio nor the keys needed to read it are available. No transcription. | An eligible charging job can read its assigned chunks, including after process death. It needs no saved-memory key and never opens the mic. Delete each pending chunk and its wrapped content key after its result is durably sealed. |
| **Saved memories** — segments, transcripts, cards, digests, insights, journal, indexes and any retained or buffered audio | Unreadable. | Still unreadable. A worker can seal **new** output using the vault's public key; the private decryption key, existing journal and index are unavailable. Close readers and clear decrypted caches and vault keys on lock. |

1. **Seal, don't publish.** Keep plaintext ASR output only in working memory.
   Encrypt each result with a fresh authenticated-encryption key, wrap that
   key to the vault public key provisioned while unlocked, then clear it.
   Bind the envelope to its job, source revision and chunk ID. Close and durably
   stage it before retiring the input; on failure leave the audio queued.
   If retention was chosen (Dictaphone audio or the Companion rolling buffer),
   also seal the audio for the vault before deleting the queue copy. No
   plaintext checkpoints or index updates while locked.
2. **Merge on the next unlock.** Verify the envelope and expected job, then
   in one transaction recheck source revisions, cancellations and Forget
   markers before adding to the journal and index. Drop stale results rather
   than recreating a source. Record accepted chunk IDs so a crash or replay
   cannot publish twice. If the device relocks, close the vault and leave
   unmerged envelopes sealed.

**Modes and providers while locked.** The same rules cover a Dictaphone
recording queued for charge and Companion audio. A locked job may call a cloud
ASR provider only if cloud ASR is currently enabled for that mode or for that
exact recording and Offline Only is off; it uses a pending-class credential and
seals the result the same way. Cards follow the
[memory-layer rule](#memory-layers) for locked jobs.

**Disclose the tradeoff before recording:** If a powered-on phone is stolen
after its first unlock and someone bypasses the screen lock to gain the
background worker's access, they could read audio still awaiting transcription.
That access does **not** decrypt saved memories while the OS still protects the
vault key. It is not a guarantee against someone who can actually authenticate
as the user or compromise the OS or keystore.

### Storage, correction and forgetting

- **At rest:** Encrypt recordings, retained and buffered audio, source text,
  metadata, indexes and embeddings, cards, digests, other derived outputs and
  temporary files (including database journals and model input caches).
  Protect each class's keys with native user/device key storage, and provider
  credentials as described under [credentials and setup](#credentials-and-setup).
  Fail closed if protected storage is unavailable. No content
  in telemetry, logs, crash reports, notifications or system search indexes.
  Exclude the store, staging files and key material from default backup, sync
  and unintended device transfer. A sandbox or disk encryption alone is not enough.
- **Active capture while locked:** The recorder may only append encrypted chunks
  to its user-started session. Wrap chunk keys under the pending-audio class;
  hold the unwrapped session key only in memory during capture and release it
  on pause, interruption or stop. The separate ASR worker can read sealed pending
  chunks, not the journal. Unlocking alone never starts or resumes recording.
- **Correct:** Publish a new revision once it is written, and from then on
  treat it as current even if reading the store back fails; a write that fails
  publishes nothing. Immediately invalidate old search
  hits, embeddings, citations, insights, Episode Cards, Daily Digests,
  displayed/cached answers and unsent actions depending on the old one.
  Re-index/recompute from current sources. Never point an old citation at a
  different sentence merely because its offsets still fit.
- **Forget:** In one durable transaction, make the source unreadable, mark its
  origin suppressed and invalidate all dependent work. Cancel jobs, remove raw,
  retained and buffered audio, text, bookmarks, pending keys, staged envelopes,
  segments, postings, embeddings, cards, digests, derived results, drafts and
  caches. Recompute multi-source outputs using only survivors.
  Finish interrupted cleanup on
  restart before serving results; do not promise physical overwrite of flash.
- **Prevent resurrection:** Match a minimal local keyed identifier of stable
  origin and, for files, a keyed fingerprint of the original bytes. Check these
  markers in the import transaction before creating a source ID, not just when
  the job starts. A renamed copy, repeated share, connector refresh or replayed
  job must not silently recreate the item. Keep no text in the marker. Adding
  it again requires a fresh decision. Explain the limits: changed unidentifiable
  copies, originals in other apps, prior exports, recipients, text or audio
  already sent to a cloud provider and independently made backups are outside
  local Forget; a full store reset also loses its markers.

## Native adapter notes (candidates)

Use the common lifecycle and tests below even when the OS offers more access.
Package the required local models with the app or as integrity-checked packs
that can be installed from local media. A fresh install with those assets must
work with **Offline Only** on, without a first-use fetch. Probe real local
inference; an OS language listing or available accelerator is not proof of
offline support. Every port implements both capture modes, the rolling buffer,
the encrypted full-text, cross-script and embedding index, the separate pending
and vault classes, and the provider contract. Each section ends with its
development workflow.

### Android

- Use `AudioRecord` with runtime `RECORD_AUDIO`. For continued background
  capture, start a [microphone foreground service](https://developer.android.com/develop/background-work/services/fgs/service-types#microphone)
  from visible user interaction, with the applicable manifest permissions/type
  and a content-free ongoing notification with **Pause** and **Stop**. Verify
  the notification and actions remain available through screen lock and app
  switching; if hidden or blocked, do not continue background capture. After
  interruption, offer **Resume** by notification tap subject to [foreground
  service start rules](https://developer.android.com/develop/background-work/services/fgs/restrictions-bg-start#wiu-exemptions);
  bring the user to the app if needed. Test a call, privacy toggle, Bluetooth
  loss and process kill. Never reacquire the mic on service recreation or boot.
- Queue resumable chunk jobs in [WorkManager](https://developer.android.com/develop/background-work/background-tasks/persistent/getting-started/define-work)
  or `JobScheduler` with charging and battery-not-low constraints. Observe
  `PowerManager` saver and thermal status; recheck constraints while running.
  Keep inference out of the microphone service. Respect [foreground service
  type timeouts](https://developer.android.com/develop/background-work/services/fgs/timeout)
  for the target OS; the `mediaProcessing` time limit is not a microphone timer.
- Check the packaged ABI, local model load and available memory. Store pending
  chunks and their wrapped keys in app-private [credential-encrypted storage](https://developer.android.com/privacy-and-security/direct-boot),
  never device-encrypted Direct Boot storage. This protects the wrapped chunk
  keys until first unlock; a Keystore alias alone does not establish that gate.
  Use a separate queue wrapping key and check `UserManager.isUserUnlocked()`,
  not a blanket `isDeviceLocked` veto on ASR. Gate vault **decryption** on
  current unlock.
- Android's [`setUnlockedDeviceRequired(true)`](https://developer.android.com/reference/android/security/keystore/KeyGenParameterSpec.Builder#setUnlockedDeviceRequired(boolean))
  does not restrict public-key operations: the worker can wrap a result key
  while the vault private key cannot decrypt. On Android 11 and lower, the
  flag also did not restrict symmetric **encryption or verification**; that
  exception is not permission to decrypt. The API also documents encrypting
  with a software-generated key, importing it as unlock-required, then clearing
  the software key. Test actual lock behavior on every supported OS version.
  Use no-backup storage for both classes and staging; set and test
  [backup rules](https://developer.android.com/identity/data/autobackup) for both
  cloud backup and device-to-device transfer on supported OS/OEM combinations;
  do not rely on `allowBackup` alone.
- Import through `ACTION_OPEN_DOCUMENT` or an explicit share to the app. A
  reviewed export can later use `ACTION_CREATE_DOCUMENT` or the sharesheet.
  Do not request broad file or message access.
- **Modes and audio.** Both modes use the same typed microphone foreground
  service and notification; Dictaphone bypasses the speech gate and adds a
  **Bookmark** notification action. Encode retained playback audio with
  `MediaCodec` (AAC, or Opus where the device's encoder supports it). Play it
  through a decrypting Media3 `DataSource` or equivalent; never write plaintext
  audio to a cache. Schedule buffer expiry with WorkManager.
- **Index.** Bundle a SQLite build with FTS5 and page-level encryption
  (candidate: SQLCipher) rather than relying on the platform SQLite's compile
  options. Keep embeddings in the same encrypted store and compute them with
  ONNX Runtime.
- **Providers.** A `CloudProvider` needs the `INTERNET` permission, which the
  current prototype does not declare. Keep a build variant without it for the
  [no-egress gate](#release-and-port-conformance-checklist). Wrap credentials
  with a dedicated Keystore key.
- **Develop on a MacBook or Windows PC.** Use Android Studio with JDK 17, SDK
  Platform 35 and Build Tools 35.0.0, running `./gradlew` on macOS or
  `gradlew.bat` on Windows; `:core:test` needs no Android SDK. Install with
  `adb` on the OnePlus 8T first. Emulator runs are not evidence for capture,
  lock, battery or overnight gates.

### iOS

- Use AVFoundation capture with an [`AVAudioSession` recording category](https://developer.apple.com/documentation/avfaudio/avaudiosession/category-swift.struct/record),
  a microphone usage description and [capture authorization](https://developer.apple.com/documentation/avfoundation/requesting-authorization-to-capture-and-save-media).
  Enable the background audio mode **only for an ongoing user-started recording**.
  Keep the system recording indicator and provide lock-screen Pause/Stop
  controls; the indicator itself is not a pause button. Test both while locked
  and backgrounded on a physical iPhone. Pause if the controls cannot be kept
  available. A call or headset loss interrupts; its end is not a Resume gesture.
  In the iPhone recorder, granting the first microphone prompt leaves the
  session stopped; recording requires another **Start Recording** press.
- Request a `BGProcessingTask` with [`requiresExternalPower`](https://developer.apple.com/documentation/backgroundtasks/bgprocessingtaskrequest/requiresexternalpower)
  set on its request. iOS chooses when to run it. Check charge level, Low Power
  Mode, `ProcessInfo.thermalState` and **pending-class** access; checkpoint on
  expiration. A locked journal does not block eligible ASR. Run **Process now**
  as visible, cancellable foreground work. A cloud job also sets
  `requiresNetworkConnectivity`. If local recorder ASR is unavailable, cannot
  decode the audio, fails, or returns no words, keep the encrypted input pending
  for retry. Do not file or stage a diagnostic as a transcript or change providers.
- Bundle or locally import models and exercise both tasks on device. Use
  [Complete Until First User Authentication](https://developer.apple.com/documentation/foundation/fileprotectiontype/completeuntilfirstuserauthentication)
  (class C) for sealed pending audio and [AfterFirstUnlockThisDeviceOnly](https://developer.apple.com/documentation/security/ksecattraccessibleafterfirstunlockthisdeviceonly)
  for its Keychain material. A restarted worker must be able to reopen pending
  files on a relocked iPhone, not just keep one recording handle open.
- Stage new sealed outputs with [Complete Unless Open](https://developer.apple.com/documentation/foundation/fileprotectiontype/completeunlessopen)
  (class B, [ECDH-based file protection](https://support.apple.com/guide/security/data-protection-classes-secb010e978a/web)):
  write while locked, then close; a closed output cannot reopen until unlock.
  Keep the journal and index under Complete Protection (class A), and vault
  keys [WhenUnlockedThisDeviceOnly](https://developer.apple.com/documentation/security/ksecattraccessiblewhenunlockedthisdeviceonly).
  Release **vault** keys/handles on lock without disabling the pending class.
  Exclude both classes and staging from [backup](https://developer.apple.com/documentation/foundation/urlresourcevalues/isexcludedfrombackup)
  and migration; do not synchronize either Keychain item.
- Use a document picker or share extension for selected material only; protect
  and clean any extension staging area. A later share sheet or event editor is
  a reviewed handoff, not access to Messages or Mail history.
- **Modes and audio.** Both modes record only during a user-started session
  with background audio; Companion runs Silero VAD through ONNX Runtime or
  Core ML. Offer Pause, Stop and, in Dictaphone, Bookmark from
  lock-screen controls (candidate: a Live Activity). Encode retained audio as
  AAC with `AVAudioConverter`, or Opus with a bundled encoder; after the merge
  keep it under Complete Protection and play it from a decrypting stream, not a
  plaintext file.
- **Index and models.** `apple/MemoryCore` holds the vault, SQLite with FTS5
  (confirm FTS5 and encryption in the linked build; candidate: SQLCipher) and
  an Accelerate-based exact top-K over embeddings. Local ASR candidates:
  `whisper.cpp` with Core ML or Metal, or Apple's on-device speech APIs if they
  pass the language gates. Local language-model candidates: `llama.cpp`, MLX or
  Core ML, or Apple's on-device model where available and only if it passes the
  Hindi and Hinglish gates.
- **Providers.** Keep cloud credentials in Keychain items with
  `WhenUnlockedThisDeviceOnly`; a credential used by a locked cloud ASR job uses
  `AfterFirstUnlockThisDeviceOnly`.
- **Develop on a MacBook.** iOS builds need Xcode, which runs only on macOS.
  Run `swift test` for `MemoryCore` against `spec/fixtures/`, then the app on a
  physical iPhone. Simulator runs are not evidence for lock-screen capture,
  file-protection classes or background-task scheduling.

### macOS

- Use AVFoundation or Core Audio input, a microphone usage description, TCC
  (macOS privacy approval) and the [audio-input entitlement](https://developer.apple.com/documentation/bundleresources/entitlements/com.apple.security.device.audio-input)
  as applicable to the signed sandbox/hardened build. Provide window or menu-bar
  recording controls. On screen lock, continue only if the indicator and controls
  remain accessible; a hidden menu-bar item does not qualify. Release input on
  sleep or route loss. Test lock, denial/revocation on the distributed build,
  USB mic removal and lid sleep/wake. No login recorder or system-audio capture.
- Schedule automatic inference on AC power. Observe power-source changes, Low
  Power Mode and `ProcessInfo.thermalState`; checkpoint if eligibility changes.
- Package and load a local runtime for each claimed CPU architecture; verify
  any acceleration on that hardware. Keep encrypted files in non-synced,
  per-user Application Support with a non-synchronizing Keychain-protected key.
  Separate after-login queue access from vault decryption gated on current
  unlock or user presence; an ordinary login Keychain is not a screen-lock gate.
  Keep data out of iCloud Drive and Spotlight; configure and test backup
  exclusion, including Time Machine. Check migration separately from sync.
- Use `NSOpenPanel` or deliberate drag-and-drop to import. A later save panel
  or sharing service requires review. No Full Disk Access or cross-app scripting
  to read private Mail or Messages stores.
- **Modes and audio.** A menu-bar extra shows the indicator and Record or
  Start, Bookmark, Pause and Stop. Dictaphone suits meetings at a desk;
  Companion on a laptop pauses on lid sleep and needs an explicit Resume.
  Handle retained and buffered audio as on iOS, inside non-synced Application
  Support.
- **Index, models and providers.** Share `MemoryCore` with iOS. Local
  candidates: `whisper.cpp` with Metal, MLX Swift or `llama.cpp`; support Apple
  silicon first and Intel only if claimed. Store cloud credentials in the data
  protection keychain (`kSecUseDataProtectionKeychain`) so the `ThisDeviceOnly`
  accessibility classes apply.
- **Develop on a MacBook.** Use Xcode and `swift test`. Check TCC prompts, the
  sandbox entitlements and Keychain access on the signed distribution build,
  not only a debug run.

### Windows

- Use [WASAPI capture](https://learn.microsoft.com/en-us/windows/win32/coreaudio/capturing-a-stream)
  on the selected input endpoint (not loopback), or `MediaCapture`. Check mic
  privacy settings: declare the microphone capability where the packaged app
  model requires it; classic desktop apps use desktop-app privacy controls,
  not necessarily a per-app prompt. Keep pause/stop in the window or tray.
  Test default-device change, endpoint unplug, denied access, session lock and
  suspend/resume. If session lock hides the only controls, pause. A new default
  mic or a return from suspend requires an explicit Resume.
- Use AC/battery and energy-saver [power notifications](https://learn.microsoft.com/en-us/windows/win32/power/power-setting-guids)
  for inference eligibility. Checkpoint on unplug or OS thermal pressure. Verify
  which thermal signals the target exposes; do not assume a CPU temperature
  sensor is available or treat an unknown reading as evidence that it is cool.
- Ship matching local runtime/model packs for each claimed architecture; test
  a CPU path rather than assuming a GPU/NPU. Store encrypted files in user-local
  non-roaming app data, not redirected Documents or OneDrive. Wrap the data key
  with user-scoped [DPAPI](https://learn.microsoft.com/en-us/windows/win32/api/dpapi/nf-dpapi-cryptprotectdata),
  not machine scope. Test profile redirection, backup/restore and a different
  Windows user; roaming profiles mean DPAPI is not a device-only guarantee.
  DPAPI alone is also not a workstation-lock gate. Give the after-logon worker
  only pending keys and the vault public key; verify a separate unlock-bound
  private-key policy before claiming locked processing on Windows.
- Use a file-open picker/dialog or explicit drop; use a reviewed save dialog or
  share target for export. Do not read another app's message database or capture
  call audio. Check the packaged or unpackaged distribution, not just a debug build.
- **Modes and audio.** WASAPI capture feeds either mode; Companion runs Silero
  VAD through ONNX Runtime. Put the indicator and Record or Start, Bookmark,
  Pause and Stop in the tray and window. Encode retained audio with Media
  Foundation (AAC) or a bundled Opus encoder, and play it through a decrypting
  stream.
- **Index, models and providers.** Build `windows/` on .NET 10 and WinUI 3,
  with `Microsoft.Data.Sqlite` over a SQLite bundle that includes FTS5 and page
  encryption (candidate: SQLCipher), an exact top-K with
  `System.Numerics.Tensors`, `sherpa-onnx` or `whisper.cpp` for ASR and ONNX
  Runtime GenAI for a local language model. Store cloud credentials in
  Credential Locker or with user-scoped DPAPI, and check whether the chosen
  store roams with the signed-in account.
- **Develop on a Windows PC.** Use Windows 11 with Visual Studio (WinUI
  application development and .NET desktop workloads) and the .NET 10 SDK, and
  run `dotnet test` against `spec/fixtures/`. On a MacBook, a Windows 11 on Arm
  virtual machine can build the app and run UI and core tests; capture, power
  and lock gates need physical Windows hardware for each claimed architecture.

## Cross-platform repository and development

`docs/`, `spec/fixtures/`, `core/`, `app/`, `apple/` (`MemoryCore`,
`PhoneMemoryMac`, `PhoneMemoryiOS`) and `tools/` exist in source today;
`windows/` remains planned for Step 5. `:core` and `:app` keep their paths so
Android history and scripts keep working.

```text
phone-memory-assistant/
├── docs/                product-spec.md (this contract) and handset-check.md
├── spec/fixtures/       shared JSON conformance vectors for every port
├── core/                Kotlin/JVM core for Android (:core)
├── app/                 Android app (:app): Compose, foreground service, WorkManager, Keystore
├── apple/
│   ├── MemoryCore/      Swift package shared by iOS and macOS: vault, index, retrieval, providers
│   ├── PhoneMemoryiOS/  iOS app: AVAudioSession, lock-screen controls, BGProcessingTask, file protection
│   └── PhoneMemoryMac/  macOS app: menu-bar recorder and notebook
├── windows/             .NET 10 / WinUI 3 app: WASAPI, SQLite FTS5, ONNX Runtime, DPAPI
└── tools/               fetch-models.mjs and other cross-platform scripts
```

- **One contract, native cores.** Each platform implements the contract in its
  own language: Kotlin, Swift or C#. Native libraries such as SQLite, ONNX
  Runtime, `sherpa-onnx` and `whisper.cpp` are reused where they pass the
  gates. Conformance comes from this spec and the fixtures, not from a shared
  binary.
- **Shared fixtures.** `spec/fixtures/` holds platform-neutral JSON vectors:
  the acceptance fixtures' segments and evidence spans in Unicode scalar values,
  cross-script normalization pairs, time-window resolution across time zones,
  coverage arithmetic, episode boundaries, card and answer citation checks,
  correction and Forget invalidation, and the payload each cloud request may
  carry. Every core runs the same vectors in its unit tests (candidate: CI on
  Linux, macOS and Windows runners). Fixtures are synthetic only.

| Target | On a MacBook | On a Windows PC | Gate evidence requires |
| --- | --- | --- | --- |
| Android | Android Studio, JDK 17, SDK 35; `./gradlew` | Android Studio, JDK 17, SDK 35; `gradlew.bat` | A physical handset, OnePlus 8T first |
| iOS | Xcode; `swift test` for `MemoryCore` | Not supported: Xcode runs only on macOS | A physical iPhone |
| macOS | Xcode; `swift test` | Not supported | A Mac, Apple silicon first |
| Windows | Windows 11 on Arm virtual machine for build, UI and core tests | Visual Studio with the .NET 10 SDK; `dotnet test` | Physical Windows hardware for each claimed architecture |

Use Node.js 20+ for `tools/fetch-models.mjs` on either machine. Model weights,
credentials and personal data stay out of the repository on every platform.

## Shared acceptance fixture

**“Field kit”** is invented test material. Record a consenting tester reading
the lines in **Dictaphone** mode, tapping **Bookmark** at about 00:07 with the
note “Friday item”, or import a local recording of them (the bookmark checks
then do not apply); the offsets below illustrate a fixture, not a required ASR
segmentation. Also run the text-only path with a typed note. Start with no
other sources.

| Media time | Spoken line / expected source passage |
| --- | --- |
| 00:00–00:03 | सेंसर का डिब्बा नीला है। |
| 00:03–00:07 | The spare cable is in drawer two. |
| 00:07–00:13 | Friday को blue box लाना है। Time अभी तय नहीं है। |

**“Demo week”** is a second invented fixture, captured in **Companion** mode and
dated three days before Field kit, with the rolling buffer set to 24 hours and
the episode threshold to 5 minutes.

| Session time | Spoken line / expected source passage |
| --- | --- |
| 00:00–00:04 | Monday को demo होगा। |
| 00:04–06:04 | Silence |
| 06:04–06:08 | I will send the slides tonight. |

1. Ask **“क्या लाना है Friday को, और कितने बजे?”** Expect *bring the blue box on
   Friday*, citing the last passage at 00:07–00:13. Time is explicitly undecided;
   who will bring it is absent. Show no invented time, owner or calendar event.
   The citation plays from 00:07, and the bookmark opens the same passage with
   its note labeled as the user's. Asking which box is for the sensor, in
   Devanagari or as “sensor ka dibba kaunsa hai?”, should open the Hindi
   passage. Request a local recap: “The sensor box is blue. Bring the blue box
   on Friday; time not set.” The first claim must link to the Hindi passage,
   the rest to the mixed one.
2. Ask **“Spare cable कहाँ है?”** Expect *drawer two*, citing the exact English
   passage. Correct **two** to **three** in the transcript. The old citation must
   no longer resolve as current. Ask again: *drawer three*, with a quote visibly
   marked as the user correction at the new revision.
3. Expect two Demo week episodes. With **Last 24 hours**, ask **“Demo कब है?”**:
   no matching evidence in the searched window, even though Demo week contains
   the answer. With **Last 7 days**, expect *Monday*, citing the first passage.
   Ask **“What did I commit to this week?”**: expect *send the slides tonight*
   with the owner unknown (the speaker is not identified), “tonight” shown as
   said with its capture date, and no reminder. Demo week citations show
   **audio expired**; Field kit citations still play.
4. Capture one more short Companion clip today on battery and leave it queued.
   **“Summarize my last 7 days”** first reports the queued duration. Run
   **Process now** on that window; the recap then includes the new clip. Every
   recap line cites a Layer 0 passage, not a card or digest.
5. Start another insight and **Forget Field kit** before it finishes. Its late
   result must never appear. After restart the timeline, search, answers,
   cards, digests and pending actions have no Field kit content, including its
   bookmark and audio. The 7-day recap rebuilds from Demo week and the new clip
   only. A new search returns no Field kit evidence; replaying the identical
   import cannot restore it automatically.
6. Switch on **Offline Only** and repeat steps 1–4 on fresh fixtures: every
   result shows `Offline` and the app makes no network requests. Switch it off,
   point Episode/Digest & Q&A at a cloud endpoint you control and log, and ask
   the 7-day question: the logged request holds only the question and the
   retrieved snippets, with no audio, and the badge count matches. Disconnect
   the network: expect an error and **Use on device**, no automatic local
   answer and no setting change. Select Local with the local model removed:
   expect a setup message and no network request.

## Release and port conformance checklist

Apply these gates on **each** proposed port; passing on Android does not certify
a desktop or iOS build. Use synthetic or expressly consented fixtures only.

- [ ] **Offline usefulness:** On a fresh install with local assets, **Offline
  Only** on, external power and radios off, run note, import, a Dictaphone
  recording and a Companion session → ASR → timeline → time-window question and
  cited recall/short insight → correction → Forget. Run Hindi, English and
  within-utterance Hinglish. Without first reviewing the transcript, check the
  ASR words and each cited claim against the recording. A typed or corrected
  transcript, a desktop smoke test or a verbatim highlight alone cannot pass
  this native end-to-end gate.
- [ ] **All-day capture (Companion):** Start a multi-hour handset session; background the
  app and lock the screen. Speak distinct synthetic markers before and during
  lock. Both appear in order without another Start. Exercise one-tap Pause
  from the lock screen, then Resume. Interrupt with a call; ending it must
  not reopen the mic. Tap **Resume** (Android: the notification action).
  Force-kill the recording process mid-chunk; unlock and relaunch without
  resuming. Verify a sealed prefix, marked gaps/reasons, content-free status
  and no frames in the gaps. Resume explicitly, then Stop; wake and boot must
  not start new audio. On desktop repeat with input contention and sleep/wake;
  expect a marked pause on lock if the OS hides the controls.
- [ ] **Dictaphone recording:** Record at least 20 minutes of consented
  continuous speech with long pauses, lock the screen and add a bookmark from
  the lock-screen or notification control where offered. Stop on battery:
  transcription starts unless a guard blocks it, and a blocked run is queued
  with its reason. Playback is continuous with quiet stretches intact, and a
  citation plays from its passage. Delete the audio: the transcript and
  bookmark remain and playback links disappear. Interruptions behave as in
  the Companion gate.
- [ ] **Retention and expiry:** With the Companion buffer at 24 hours, a cited
  passage plays after transcription. Once expired, the audio never plays, even
  if the device was locked or off at the expiry time. After the next unlock,
  before any result is shown, the audio and its key are gone from storage and
  the citation shows **audio expired**; search coverage totals are unchanged.
  With the buffer off, no
  audio remains once transcripts are sealed. Shortening the period expires
  older audio; the storage estimate appears before enabling the buffer. On
  iPhone, a Speak capture's audio plays from its card and Notebook entry under
  each Keep audio choice, is gone once its 7 or 30 days pass (or at once with
  Don't keep, after confirmation), and Delete Audio leaves its transcript and
  filed items citing it.
- [ ] **Overnight transcription:** Queue two synthetic clips and reboot on
  external power. Before first unlock, neither pending audio nor saved memories
  can be decrypted; ASR does not run. Unlock once, relock and allow a charging
  job to run overnight. Verify the backlog drains **while locked**, even from a
  fresh worker process, without opening the vault or mic. Pending audio/keys
  are removed after durable staging; the worker cannot decrypt its closed
  outputs, retained audio, historical entries or index. Status contains no text
  from the clips. A run that only processes after morning unlock is not a pass.
- [ ] **Unlock-time merge:** Hold the merge, unlock and edit or forget one
  source. Release the merge, interrupt it and retry. Only the unchanged clip
  becomes searchable and citable, exactly once, with ASR provenance and
  unreviewed status; no stale sealed result resurfaces. Separately fill the
  pending queue with power disconnected: warn and pause without losing audio.
- [ ] **Battery and speech gate:** With the screen off and unplugged, capture a
  consented Companion fixture; verify no automatic ASR/insights and that recall reports
  the backlog. Run **Process now** on one interval and cancel; other intervals
  stay queued. Plug in to drain, then unplug or raise thermal pressure: workers
  checkpoint without duplicates. Trigger saver/low battery: capture pauses and
  stays off until a tap. Score gated and ungated runs against the same human
  reference for soft speech, Hindi and code switches; count missed utterances and clipped
  first/last words. Silence-only intervals produce no audio or ASR jobs. A
  Dictaphone Stop on battery runs only within the **Process now** guards. Pass
  the agreed device budgets below without trading away the language gates.
- [ ] **Time-window recall:** Run the fixture windows. Each answer shows the
  resolved range and coverage first, abstains outside its window or selected
  sources, cites only live Layer 0 spans, and rebuilds cards and digests after
  correction and Forget. Queries in Devanagari, romanized Hindi and English
  retrieve the same passage. A weekly recap over typed notes and imports alone
  cites them. A commitment spoken just after midnight in a Companion episode
  that began before midnight appears in the later day's digest and window.
  Record retrieval with and without embeddings.
- [ ] **Providers and egress:** With each capability pointed at a logged test
  endpoint, verify every request carries only its permitted payload and the
  badge matches it. Credentials never appear in files, logs, exports or
  backups, and a locked cloud ASR job uses only a pending-class credential.
  **Offline Only** stops all of it, including an upload already in progress.
  Exercise both fallback directions: no
  automatic switch, setting unchanged, **Use on device** only by tap.
- [ ] **No egress:** With **Offline Only** on, and on Android also in the build
  without network permission, repeat cold start, capture in both modes,
  inference, search, failure and restart on an **otherwise online** device with
  no external grants. Observe app/SDK and delegated-service traffic, not just a
  network-denied UI. Expect no outbound attempts from the local workflow,
  including telemetry and model fetches; distinguish unrelated OS traffic.
- [ ] **Failures and capture truth:** Deny/revoke the mic, cancel a picker/job,
  remove or corrupt each model independently, remove or invalidate a cloud
  credential, lock the store and exhaust free space. Expect specific
  unavailable states, no false success and no plaintext fallback. Exercise the
  native interruptions above: no frames while paused, and no restart on call
  end, kill/relaunch, reboot or wake without a new gesture.
- [ ] **Protection:** Use a unique synthetic phrase. Inspect files, indexes
  including embeddings, cards, digests, retained and buffered audio, journals,
  temp/cache directories, logs and crash diagnostics after normal use and a
  forced exit; no plaintext content. Check actual default backup, restore,
  migration and sync paths on the target OS: no unintended copy or usable
  migrated vault. Test unavailable key handling without resetting data.
- [ ] **Consistency:** Hold a worker just before publishing, then edit or
  forget its source. Release it and restart during cleanup. Expect no stale
  result, card or digest, no resolvable old citation and no recreated data;
  unchanged independent sources still work. Retry a renamed identical import
  and rebuild the index.
- [ ] **Evidence for the support claim:** Record build, device/OS, RAM, model
  versions, backend, cloud provider and model for any cloud run, fixture and
  measured results. Agree thresholds for the measures below before sign-off;
  missing budgets or evidence leave this gate open.

**Separate gate for later integrations:** With read-only access, try a
calendar write: it must stop at review. Decline, revoke or edit a reviewed
payload and verify nothing was dispatched. Simulate a lost acknowledgement
after an approved write: show *outcome unknown*, not “sent” or an automatic
retry. Removing all integrations and cloud providers must not break R1.

### Measurements and decisions still open

Start Android evaluation with the **OnePlus 8T (Snapdragon 865, 8/12 GB RAM
variants)**. Record the *installed* OS and actual memory variant; neither a
minimum OS nor the performance of either configuration is established. Select
physical iPhone, Mac and Windows reference devices before claiming a port.

| Measure on native hardware | Evidence needed to set a release threshold |
| --- | --- |
| Speech and retrieval | Compare transcripts with human references by language, script, noisy/quiet speech and code switch: word/character errors, lost negations, names and numbers. Measure retrieval of the right passage across query languages and scripts, with full-text search alone and with embeddings. |
| Recall and insights | Human-check individual claims against cited spans; count unsupported claims, missing/wrong citations, correctly recognized unknowns and errors after correction/deletion. |
| Cards, digests and episodes | Human-check card and digest items against their spans; count missed decisions and commitments, and wrong episode boundaries at each candidate quiet-gap threshold. Compare local and cloud producers on the same inputs. |
| Providers | Compare local and cloud ASR on the same consented clips by language. Record request size, latency and price per audio hour and per question with the date checked, because prices change. |
| Latency and capacity | Cold/warm time to first/final transcript, search, time-window answer and insight latency; peak resident RAM, storage growth per hour by mode, retained audio size by codec and bitrate, peak pending audio (minutes/bytes) and time to clear it. |
| Battery and heat | On the same build/device, repeat matched screen-off runs: **idle** (mic off), **capture only** (read/discard), **capture + gate + encrypted writes**, **continuous Dictaphone capture**, then **on-charger processing** of the same backlog. Log duration, speech/silence mix and temperature. For unplugged runs report total mAh, mAh/hour and charge percentage points/hour, including the increase over idle. Use a charge counter or external meter; label unavailable readings. On charger, measure audio minutes processed per hour, temperature and throttling, not net battery percentage as an energy estimate. |

R1 targets battery-efficient all-day sessions. Agree battery, thermal, storage,
backlog and speech-miss budgets **with the user from OnePlus 8T measurements**
before Android sign-off; a full day on one charge is not a measured result.
Model and runtime choices (ASR, embeddings and the local language model),
licenses and offline packaging, OS/architecture floors, quality, latency,
memory limits, retrieval token budgets, the episode threshold, the retained
audio codec and bitrate, and which cloud providers to list as tested remain
open.

## Delivery sequence

Order, not dates. Each step ends with checklist evidence, not a demo.

1. **Android reality check.** Build `main` and run it on the OnePlus 8T with
   synthetic Hindi, English and Hinglish speech, pocket capture and overnight
   charging. Compare local ASR candidates, and optionally cloud ASR on the same
   synthetic clips.
2. **Android capture modes.** Dictaphone with bookmarks, playable retained
   audio and processing on Stop; Companion episodes and the rolling buffer.
3. **Android recall and providers.** `spec/fixtures/`; encrypted SQLite with
   FTS5, cross-script keys and embeddings; Episode Cards, Daily Digests and the
   time-window question screen; `LocalProvider` and a bring-your-own-key
   `CloudProvider` with egress badges and Offline Only.
4. **Apple platforms.** `apple/MemoryCore` passing the fixtures, then the macOS
   app on the MacBook and the iOS app on a physical iPhone.
5. **Windows.** `windows/` passing the fixtures, then the WinUI 3 app.

**Later candidates, not R1:** a user-initiated, passphrase-encrypted export and
import file for moving memories between the user's own devices; selected
read-only calendar and email connections; separately approved actions.

## Ideas from Plaud

Spec 0.5 adopts three of these as requirements: bookmarks in
[Dictaphone](#dictaphone) ([Plaud highlights](https://support.plaud.ai/hc/en-us/articles/63429919023385)),
source and time scoping in [time-window recall](#time-window-recall-and-questions)
([Ask Plaud](https://support.plaud.ai/hc/en-us/articles/63429926029593);
[single-file timestamp links](https://support.plaud.ai/hc/en-us/articles/50636602977817)),
and Decisions, Commitments and Open questions in [Episode Cards](#memory-layers)
([Plaud multidimensional summaries](https://support.plaud.ai/hc/en-us/articles/63429925078553)).
The adaptations need no Plaud SDK, sign-in, cloud sync or marketplace prompts.
One idea remains a candidate:

- **Suggest familiar spellings** ([Plaud custom vocabulary](https://support.plaud.ai/hc/en-us/articles/63429935673625)).
  Let users opt into a device-local list of names, acronyms and Devanagari/Latin
  aliases. Show proposed corrections for review; do not silently rewrite quotes.
  Compare missed terms and false substitutions with vocabulary on and off.
  This is not a fix for code-switched ASR.
