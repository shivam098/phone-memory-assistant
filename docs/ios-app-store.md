# iPhone App Store packaging

**Unsigned Release archive inspected; not ready to submit.** From the repository
root, use an unused output directory outside the checkout:

```sh
out=../phone-memory-assistant-store-prep-artifacts/scoped-consent
mkdir -p "$out"
xcodebuild archive -project apple/PhoneMemoryApple.xcodeproj -scheme PhoneMemoryiOS \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$out/DerivedData" -archivePath "$out/PhoneMemory.xcarchive" \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=
```

Use this archive for **package inspection only**. Exporting an unsigned archive
can produce an Apple Distribution-signed IPA that lacks the requested App Group
and Time Sensitive entitlements. For release, archive with distribution-capable
signing, then inspect the entitlements in the actual IPA's app and extension
against their embedded profiles. Both need the App Group; only the app needs
Time Sensitive notifications. An `EXPORT SUCCEEDED` message does not verify them.

### What was in the archive

- Xcode 27.2, iPhoneOS 27.2 SDK; both executables are arm64, iPhone only,
  minimum iOS 18.0, version **1.0 (1)**. `Products/Applications/PhoneMemoryiOS.app`
  (`dev.phonememory.ios`) embeds only `PlugIns/PhoneMemoryWidgets.appex`
  (`dev.phonememory.ios.widgets`, WidgetKit). Neither is signed or provisioned.
  No test bundles or third-party SDK bundles ship.
- The app's processed Info.plist selects `AppIcon`. `assetutil --info` on its
  `Assets.car` identifies an opaque 1024 × 1024 sRGB icon. It uses the paths
  and colors of the [Android launcher drawable](../app/src/main/res/drawable/ic_notebook.xml)
  with its existing green background extended to the edges. Build 3 replaces
  it with the Folio Wren icon described below.
- Each bundle has its own root `PrivacyInfo.xcprivacy`. For
  `NSPrivacyAccessedAPICategoryUserDefaults`, the app declares `CA92.1`
  ([private capture preferences](../apple/PhoneMemoryiOS/Sources/QuickCapture/CaptureSettings.swift))
  and `1C8F.1` ([App Group capture status and counts](../apple/PhoneMemoryiOS/Shared/SharedCaptureState.swift)).
  The widget declares only `1C8F.1`. These are **required-reason API
  declarations**, not App Privacy labels or a claim that nothing leaves the phone.
- The app declares microphone and speech purposes, Live Activities and
  background `audio` and `processing`. Its two permitted tasks are
  `dev.phonememory.ios.processing.local` and `dev.phonememory.ios.processing.cloud`.
  The speech prompt distinguishes local Apple speech from optional recorder uploads.

### Recorder, provider and privacy behavior

- Start and Resume each require a new participant review. Permission grants
  and permission/model setup do not start capture. The review explains
  bystanders, lock, Pause/Stop, mode retention and the selected local or cloud
  route. Preflight checks the actual local recognizer or the configured HTTPS
  endpoint and available credential without making a network probe.
- A mode grant applies only to sessions started under it, including split
  episodes. Dictaphone can also grant one recording at Start. Imported and
  legacy unscoped audio stays held; Notebook allows an individual cloud
  grant, explicit local processing, revocation or discard. Encrypted queue
  entries retain scope across relaunch, lock and retry. A failed transfer
  never substitutes a local transcript. Locked cloud work needs a separate
  opt-in and locked-accessible credential.
- Provider setup names the actual endpoint, payload, bearer key and
  recipient retention/charges before opt-in. Audio grants are distinct from
  Q&A grants (question, selected snippets, relative times, opaque IDs).
  Cards/digests and Speak run on device in this build. Endpoint changes
  invalidate affected grants. Offline Only and clearing the key cancel
  requests and revoke approvals; toggling back does not revive pending sends.
  Cancellation cannot recall bytes already received. Redirects are refused.
- More → Privacy & data use explains Speak vs Recorder, Speak's kept audio
  (Keep audio), Lock Screen and notification exposure, protected storage,
  retention, Forget and provider transfers. This is factual product help, not
  a publisher’s privacy policy.
- Speak keeps each capture's compressed audio (AAC, about 28 kbps) for the
  user's Keep audio choice: 7 days, 30 days (default), Until I delete or Don't
  keep. It is encrypted with the vault key under Complete Protection, excluded
  from backup, sealed to the vault's public key while the iPhone is locked, and
  never transmitted: no upload, analytics or provider request reads it, and
  Recorder cloud transcription only ever sends Recorder pending audio. Keeping
  it on the device is not collection in the App Privacy sense, so this change
  adds nothing to the App Privacy answers; the current "Data Not Collected"
  label is unaffected by it.
- In Notebook the user can inspect Intentional (Speak/Dictaphone), Companion,
  or Other sources separately. The Recorder organizer reads only the saved
  transcript on device and creates read-only cited mentions, never reminders
  on behalf of recorded participants. Source transcription sharing remains
  independently opt-in; its egress label is separate from organizing `Offline`.

### Release-check evidence

On the isolated `store-prep` checkout based on `d76252a`, using Xcode 27.2:

| Check | Result | Evidence under `../phone-memory-assistant-store-prep-artifacts/scoped-consent/` |
|---|---|---|
| Full MemoryCore suite, including shared fixtures | **108 passed, 0 failed**; synthetic scope, migration, import, lock, revocation and stalled-transport tests | `swift-full.log` |
| Full app-hosted `PhoneMemoryiOSTests` | **36 passed, 0 failed, 0 skipped** (27 filer, 5 intent, 4 recorder); dedicated iPhone 18 Pro Simulator, iOS 27.2 (24B8117) | `PhoneMemoryiOSTests.xcresult`, `simulator-full.log` |
| Shared-code compatibility | Unsigned macOS build passed | `mac-full.log` |
| Release device archive | Unsigned app and actual WidgetKit extension inspected, both arm64 | `PhoneMemory.xcarchive`, `Archive.xcresult`, `archive-inspection.txt` |

These are synthetic tests, not evidence of participant agreement or verified
hardware behavior. No live provider, microphone, UI screenshot tour, signing,
account portal or upload was used.

**Notebook filing and publisher link (worktree based on `54eebd1`).**
Xcode 27.2: 109 MemoryCore tests, 42 app-hosted tests and two installed-app
UI tests passed on their respective host / iPhone 17 Pro Simulator (iOS
27.2, 24B8117). Automatic selected Apple Intelligence and produced a cited
classification on that Simulator. Synthetic Recorder ASR exercised On Stop
and sealed charging/unlock; actual SwiftUI navigation checked section-specific
items, search, transcript access and separation from personal lists. More
opened the approved policy in Safari. The resolved unsigned Release-device
and installed Simulator plists both contained the URL only in the app, not
the widget. The macOS compatibility build passed. These checks do not verify
physical audio, hardware Data Protection, distribution signing or submission.

**Build 3: Companion, kept capture audio and background start (worktree
based on `efcccd9`).** Version 1.0 (3); `CFBundleDisplayName` is **Companion**
in the app and the widget extension. The app icon is the owner-chosen "Folio
Wren" (a plum wren on parchment): one 1024 × 1024 image for each appearance in
`AppIcon.appiconset`. `assetutil --info` on the built `Assets.car` lists the
`AppIcon` renditions `AppIcon-Any.png` (opaque sRGB), `AppIcon-Dark.png`
(`UIAppearanceDark`, opaque sRGB) and `AppIcon-Tinted.png`
(`ISAppearanceTintable`, opaque grayscale). No view or widget draws the icon.
TestFlight build 2 on an iPhone 17 Pro (iOS 27) failed "Capture a thought"
from Shortcuts with "Couldn't start the microphone: Session activation
failed": Speak activated a non-mixable `.record`
session, which iOS refuses to an app that isn't on screen. Speak now uses a
mixable `.playAndRecord` session (`.mixWithOthers`, `.defaultToSpeaker`,
`.allowBluetoothHFP`), still after its Live Activity, and an activation that
fails off screen returns "open the app" so the intent continues in the
foreground instead of failing. Xcode 27.2: **114** MemoryCore tests and **46**
app-hosted tests (31 filer, 5 intent, 4 recorder, 6 notebook) passed, 0 failed,
on a dedicated iPhone 17 Pro Simulator (iOS 27.2, 24B8117); the installed-app
`test01_CaptureFlowAndMainScreens` tour passed with a synthetic WAV and
transcript replay, its card showed **Play** with "Kept until 10 Jan", and the
vault held one encrypted audio chunk for it. The unsigned Release
generic-device build and the macOS compatibility build passed, and the built
`Metadata.appintents` of the app and widget contain no "iPhone" (ITMS-90626).
Evidence is under `../phone-memory-assistant-store-prep-artifacts/companion-build3/`.
None of this shows the background start on a device; check it on the signed
build. App Store Connect rejected build 3 with ITMS-90129 because the name
**Companion** is already taken; build 4 renames the app.

**Build 4: Mera Saathi (worktree based on `d4e0133`).** Version 1.0 (4);
`CFBundleDisplayName` is **Mera Saathi** in the app and the widget extension,
the App Store Connect name the owner reserved. Every string that named the
app (views, widgets and controls, Live Activity, notifications, Now Playing,
help and privacy copy) now says Mera Saathi; **Companion** remains only the
Recorder mode and its Notebook section. Speak's session options are
`[.mixWithOthers, .duckOthers, .allowBluetoothHFP, .defaultToSpeaker]`:
still mixable for the background start, with other audio lowered while it
listens and restored by `.notifyOthersOnDeactivation`. The app's Info.plist
sets `ITSAppUsesNonExemptEncryption` to `NO` (see the export-compliance
decision below). Xcode 27.2: **114** MemoryCore tests and **46** app-hosted tests
passed, 0 failed, the app-hosted tests on a fresh iPhone 17 Pro Simulator
(iOS 27.2); the installed-app `test01_CaptureFlowAndMainScreens` tour passed
on it, with the microphone prompt reading "Allow “Mera Saathi” to access your
microphone?" and the Home Screen label **Mera Saathi**. In the unsigned
Release generic-device build, both bundles report display name Mera Saathi
and version 4, and the app's `Metadata.appintents` (actions, SSU and decoded
NLU phrases) names the app only through `applicationName`, resolved to Mera
Saathi, with no "iPhone", "Companion" or "Phone Memory"; the widget's
metadata has none of them either. The macOS compatibility build passed.
Evidence is under `../phone-memory-assistant-store-prep-artifacts/merasaathi-build4/`.
The ducking, like the background start, needs a check on a device.

### Shortcuts and Spotlight on iPhone 17 Pro Simulator

On a fresh, locally signed iOS 27.2 Simulator build, Shortcuts showed all
three actions in **Library → Apps → Phone Memory** (the installed name before
build 3; from build 4 it is **Mera Saathi**), not in the user's
**All Shortcuts** folder. Tapping **Show Later stack** brought the app to the
foreground and opened the Later stack editor. This test does not run the two
microphone actions or test the physical Action button.

Spotlight results **varied with the observation time**. The original `Later
stack` assertions failed on first launch and again shortly after reboot. In
a subsequent controlled comparison on the same installed binaries, both
Apple Settings and Phone Memory opened from local Spotlight results. The
exact shortcut phrase, shortcut title, and `Later stack` query then returned
native **Add to Later stack** and **Show Later stack** actions, distinct from
web suggestions; the unchanged original assertions passed. The experiment
does not identify the cause or guarantee when a fresh installation becomes
discoverable. Only the Shortcuts Library action was executed. Check cold
discovery and invocation on the signed handset candidate.

A separate serial acceptance campaign at `4f7ca094` ran all 14
`ScreenshotTourTests` methods once with their scenario-specific synthetic
inputs on dedicated, normally signed iPhone 17 Pro simulators. **13 passed,
1 failed, 0 skipped.** The only failure was the cold Spotlight check; it was
not replaced by the later positive comparison. Shortcuts Library, lock-screen
capture and the two timed-reminder scenarios passed. The campaign did not
use a physical microphone or test the hardware Action button.

### Remaining publication gates

1. **Publisher metadata:** the iOS app target's `PhoneMemoryPrivacyPolicyURL`
   points to the [owner-approved privacy policy](https://shivam098.github.io/phone-memory-assistant/privacy/).
   More → Privacy & data use opens it via **Publisher’s privacy policy**.
   The widget does not carry this property. Supply the same URL, a working
   support URL and the confirmed publisher/contact information in App Store
   Connect; bundling the URL does not update the listing.
2. **Device and review evidence:** run the signed candidate on a named iPhone/OS.
   Verify first-use grants, on-device speech/model availability, true lock and
   Data Protection, controls/Live Activity Stop, interrupted recording, charging
   tasks, playback after locked processing, actual cancellation on the
   intended BYOK endpoint, and Time Sensitive reminder delivery through Focus.
   Give Review a
   reproducible offline workflow using synthetic speech (no app account), how
   to exercise the optional routes, and why the background modes and entitlement
   are needed. The [device gates](product-spec.md#locked-capture) remain open.

### Publisher decisions and external prerequisites

- Confirm the paid team, available app and widget IDs, and ownership of
  `group.dev.phonememory.ios`. Provision the group on **both** IDs and Time
  Sensitive notifications on **the app only**. Then distribution-sign and
  validate both bundles; an unsigned archive cannot verify entitlements.
- This candidate **includes optional BYOK**. For this full product determine
  who receives or retains audio, embedded file metadata, user content and
  queries and for how long, purposes,
  linkage and tracking, including provider practices. Complete App Privacy
  accordingly; neither an offline default nor a user-supplied key establishes
  “Data Not Collected.”
- Export compliance: the app uses only encryption built into Apple's
  operating system (HTTPS through URLSession and CryptoKit AES-GCM/P-256/HKDF
  for the vault; no third-party cryptography), and the owner answered "None
  of the algorithms mentioned above". From build 4 the app's Info.plist sets
  `ITSAppUsesNonExemptEncryption` to `NO`, so App Store Connect doesn't ask
  for each build. Revisit this if non-Apple cryptography is ever added.
- The owner's App Store Connect record is named **Mera Saathi** (reserved for
  the owner), and from build 4 so is the installed name (`CFBundleDisplayName`
  of the app and its widget extension). Build 3's **Companion** was rejected
  as already taken (ITMS-90129). Bundle identifiers, targets, the App Group
  and the macOS app keep their Phone Memory names. Confirm SKU,
  version/build eligibility, agreements, seller/contact details, price and
  territories.
  Supply a working support URL, approved policy URL, description, keywords,
  category, age rating/content rights, iPhone screenshots using consented or
  synthetic data, and App Review contact and notes. No account or listing was
  inspected, and no credentials, links or legal declarations were invented.

Apple references: [required-reason APIs](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api),
[App Privacy details](https://developer.apple.com/app-store/app-privacy-details/),
[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) (§§2.5.4, 2.5.14, 5.1.1–2).
