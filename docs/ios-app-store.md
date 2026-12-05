# iPhone App Store packaging

**Unsigned Release archive inspected; not ready to submit.** From the repository
root, use an unused output directory outside the checkout:

```sh
out=../phone-memory-assistant-store-prep-artifacts/recorder-fixes
mkdir -p "$out"
xcodebuild archive -project apple/PhoneMemoryApple.xcodeproj -scheme PhoneMemoryiOS \
  -configuration Release -destination 'generic/platform=iOS' \
  -derivedDataPath "$out/DerivedData" -archivePath "$out/PhoneMemory.xcarchive" \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY= DEVELOPMENT_TEAM=
```

### What was in the archive

- Xcode 27.2, iPhoneOS 27.2 SDK; both executables are arm64, iPhone only,
  minimum iOS 18.0, version **1.0 (1)**. `Products/Applications/PhoneMemoryiOS.app`
  (`dev.phonememory.ios`) embeds only `PlugIns/PhoneMemoryWidgets.appex`
  (`dev.phonememory.ios.widgets`, WidgetKit). Neither is signed or provisioned.
  No test bundles or third-party SDK bundles ship.
- The app's processed Info.plist selects `AppIcon`. `assetutil --info` on its
  `Assets.car` identifies an opaque 1024 × 1024 sRGB icon. It uses the paths
  and colors of the [Android launcher drawable](../app/src/main/res/drawable/ic_notebook.xml)
  with its existing green background extended to the edges.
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

### Recorder fixes checked

- **First microphone grant:** More → Recorder now stays stopped and asks for a
  fresh **Start Recording** press. The app-hosted Simulator regression exercises
  the recorder with a stand-in permission prompt and audio-start callback:
  neither allowing, denying nor a press during the prompt activates audio; a
  later authorized press activates it once. It does not test the physical mic.
- **Unavailable local transcription:** missing authorization/model, decode and
  recognition failures, and empty final results no longer become transcript text.
  A `MemoryCore` regression runs the queue with synthetic audio: a locked pass
  with no recognizer and an unlocked pass with a recognizer error produce no
  source. The test decodes the recorder's own AAC in memory before delivering
  the recognition error. The same pending record and audio survive reopening;
  a successful local retry files its source and drains the queue. No provider
  setting changes.

Verification: three focused `MemoryCore` tests (including BYOK/no fallback),
and six app-hosted recorder/intent tests on an iPhone 18 Pro Simulator, iOS
27.2, passed. The unsigned device archive above was rebuilt and inspected.

### Remaining store, privacy and review blockers

1. **Privacy policy:** supply a published policy URL in App Store Connect and
   an easily accessible link inside the app; the latter is absent. Explain
   local storage, audio retention/Forget, Lock Screen transcript previews and
   reminder text, optional provider transfers, retention/deletion and contact.
   The manifest and the text on **More** do not substitute for this.
2. **Consent:** Speak stays on-device; the rest of the app is not local-only.
   **More → Providers** defaults to Offline Only but supports user-configured
   HTTPS endpoints and a BYOK bearer key. Q&A sends the question and selected
   snippets; cloud transcription sends recording/import audio and format,
   duration and language metadata. The provider screen does not explain all
   these payloads before enabling sharing. `drainPendingQueue` in `WorkspaceModel`
   uses one speech route for both modes and pending imports, not consent tied to
   the mode or recording. Resolve this before offering cloud processing publicly.
3. **Recording:** a second Start press is not confirmation from participants.
   The recorder still lacks separate participant-consent confirmation and does
   not preflight the selected transcription provider before starting audio.
   Meet the [capture contract](product-spec.md#capture-lifecycle) or exclude
   this path from the public release.
4. **Device and review evidence:** run the signed candidate on a named iPhone/OS.
   Verify first-use grants, on-device speech/model availability, true lock and
   Data Protection, controls/Live Activity Stop, interrupted recording, charging
   tasks and Time Sensitive reminder delivery through Focus. Give Review a
   reproducible offline workflow using synthetic speech (no app account), how
   to exercise the optional routes, and why the background modes and entitlement
   are needed. The [device gates](product-spec.md#locked-capture) remain open.

### Publisher decisions and external prerequisites

- Confirm the paid team, available app and widget IDs, and ownership of
  `group.dev.phonememory.ios`. Provision the group on **both** IDs and Time
  Sensitive notifications on **the app only**. Then distribution-sign and
  validate both bundles; an unsigned archive cannot verify entitlements.
- Choose whether to ship BYOK or an offline-only edition. For what actually
  ships, determine who receives or retains data and for how long, purposes,
  linkage and tracking, including provider practices. Complete App Privacy
  accordingly; neither an offline default nor a user-supplied key establishes
  “Data Not Collected.”
- Complete the export-compliance determination for HTTPS and Apple's CryptoKit
  AES-GCM/P-256/HKDF vault encryption in the intended territories. No
  `ITSAppUsesNonExemptEncryption` answer has been assumed.
- Confirm App Store Connect record, SKU, available name, version/build
  eligibility, agreements, seller/contact details, price and territories.
  Supply a working support URL, approved policy URL, description, keywords,
  category, age rating/content rights, iPhone screenshots using consented or
  synthetic data, and App Review contact and notes. No account or listing was
  inspected, and no credentials, links or legal declarations were invented.

Apple references: [required-reason APIs](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api),
[App Privacy details](https://developer.apple.com/app-store/app-privacy-details/),
[App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/) (§§2.5.4, 2.5.14, 5.1.1–2).
