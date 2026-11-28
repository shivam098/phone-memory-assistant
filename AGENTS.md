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

- **Built (Android prototype, not a release):** `core/` (`:core`, Kotlin/JVM,
  unit tests in `core/src/test`) and `app/` (`:app`, Compose). It covers notes,
  UTF-8 imports, literal search and Forget, plus user-started Companion-style
  listening with loudness and Silero VAD gating into encrypted FLAC chunks.
  Charging-time local ASR also runs while locked after first unlock, sealing
  results for an unlock-time merge. Also present: `docs/` and `tools/fetch-models.mjs`.
- **Specified, not built:** Dictaphone mode, bookmarks, retained playback audio,
  the rolling buffer, episodes, Episode Cards, Daily Digests, time-window
  questions, the FTS5, cross-script and embedding index, and cloud providers.
- **Planned layout:** `spec/fixtures/`, `apple/MemoryCore`,
  `apple/PhoneMemoryiOS`, `apple/PhoneMemoryMac` and `windows/`. Create each only
  when its delivery step starts. Keep `:core` and `:app` at their paths.
- No R1 gate is verified and nothing has been validated on a handset. Mark a gate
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

## Commands

Android needs JDK 17, SDK Platform 35 and Build Tools 35.0.0, with
`ANDROID_HOME` or `sdk.dir` set in the ignored `local.properties`. On Windows,
use `gradlew.bat`. `:core:test` needs no Android SDK and is the quickest check.

```shell
./gradlew :core:test :app:lintDebug :app:assembleDebug :app:assembleDebugAndroidTest
./gradlew :app:connectedDebugAndroidTest   # with a test phone attached
node tools/fetch-models.mjs speech         # Node.js 20+; also: text
```

- **Apple (macOS only, once `apple/` exists):** `swift test` in
  `apple/MemoryCore`; use Xcode for the apps.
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
