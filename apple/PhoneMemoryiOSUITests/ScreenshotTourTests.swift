import XCTest

/// Simulator screenshot tour for validation. Not part of the shipped app.
///
/// Environment (pass with the `TEST_RUNNER_` prefix to xcodebuild):
/// - `PM_SCREENSHOT_DIR`: where PNGs are written (also attached to the result bundle).
/// - `PM_AUDIO_FILES`: `|`-separated WAV paths fed to captures instead of the microphone.
/// - `PM_ORGANIZER`: optional `organizerPreference` override (`automatic`, `rulesOnly`, …).
/// - `PM_LANGUAGE`: optional `captureLanguage` override (`en-IN`, `hi-IN`).
/// - `PM_MORE_AUDIO_FILES`: WAVs for `test05` (button capture, then a Later-stack deep link, then a list).
/// - `PM_TRANSCRIPT_REPLAY=1`: replay `<wav>.host-asr.json` transcripts (the Simulator can't run Apple's
///   on-device speech models; see `DebugHooks`).
/// - `PM_LONG_AUDIO_FILES`: a long WAV for `test08`, so the app can be killed mid-capture.
/// - `PM_LATE_ENGINE_AUDIO_FILES`: WAVs of at least 5 seconds for the second half of `test11`.
/// - `test12` takes two reminders due in a minute in `PM_AUDIO_FILES` ("Remind me to stretch …", then
///   "Remind me to drink water …") with `PM_ORGANIZER=rulesOnly`, and switches Time Sensitive off and back on
///   in Settings.
@MainActor
final class ScreenshotTourTests: XCTestCase {
    private var env: [String: String] { ProcessInfo.processInfo.environment }

    nonisolated override func setUp() {
        continueAfterFailure = true
    }

    private func makeApp(
        audioKey: String = "PM_AUDIO_FILES",
        simulateLock: Bool = false,
        extraArguments: [String] = []
    ) -> XCUIApplication {
        let app = XCUIApplication()
        if let audio = env[audioKey], !audio.isEmpty {
            app.launchArguments += ["-PMDebugAudioFile", audio]
        }
        if simulateLock {
            app.launchArguments += ["-PMDebugSimulateLock", "YES"]
        }
        if let language = env["PM_LANGUAGE"], !language.isEmpty {
            app.launchArguments += ["-captureLanguage", language]
        }
        app.launchArguments += ["-PMDebugDumpState", "YES", "-silenceAutoStop", "0"]
        if let organizer = env["PM_ORGANIZER"], !organizer.isEmpty {
            app.launchArguments += ["-organizerPreference", organizer]
        }
        if env["PM_TRANSCRIPT_REPLAY"] == "1" {
            app.launchArguments += ["-PMDebugTranscriptReplay", "YES"]
        }
        app.launchArguments += extraArguments
        return app
    }

    /// Taps "Download speech model" (the explicit one-time setup) when the language has no on-device model.
    func test00_SpeechModelSetup() {
        let app = makeApp()
        launchSettled(app)
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        sleep(3)
        let language = env["PM_LANGUAGE"] ?? "en-IN"
        let download = app.buttons["downloadSpeechModel"].firstMatch
        guard download.waitForExistence(timeout: 10) else {
            snap("00-speech-ready-\(language)")
            return
        }

        snap("00-speech-setup-\(language)")
        download.tap()
        let card = app.descendants(matching: .any)["speechModelSetupCard"].firstMatch
        let gone = NSPredicate(format: "exists == false")
        let result = XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: gone, object: card)], timeout: 900)
        XCTAssertEqual(result, .completed, "The speech model didn't install")
        snap("00-speech-ready-\(language)")
    }

    func testNotebookRecordingSections() {
        let app = XCUIApplication()
        app.launchEnvironment["PM_NOTEBOOK_FIXTURE"] = UUID().uuidString
        app.launchArguments = ["-organizerPreference", "rulesOnly"]
        app.launch()
        let notebook = app.tabBars.buttons["Notebook"]
        XCTAssertTrue(notebook.waitForExistence(timeout: 20))
        notebook.tap()
        func row(_ words: String) -> XCUIElement {
            app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS[c] %@", words)).firstMatch
        }
        XCTAssertTrue(row("To-do: Pack the amber compass").waitForExistence(timeout: 15))
        XCTAssertTrue(row("Note / idea: Mint postcards").exists)
        XCTAssertFalse(row("violet lanterns").exists)
        XCTAssertFalse(row("cobalt notebook").exists)
        snap("notebook-intentional")

        app.segmentedControls.buttons["Companion"].tap()
        if app.buttons["Organize now"].exists { app.buttons["Organize now"].tap() }
        XCTAssertTrue(row("Note / idea: Violet lanterns").waitForExistence(timeout: 5))
        XCTAssertTrue(row("Reminder mentioned: Inspect the violet lamps").exists)
        XCTAssertTrue(row("Rules (on-device) · Offline").exists)
        XCTAssertFalse(row("mint postcards").exists)
        XCTAssertFalse(row("amber compass").exists)
        snap("notebook-companion")
        app.buttons["Transcript & playback"].tap()
        XCTAssertTrue(app.buttons["Correct"].exists)

        let query = app.textFields.firstMatch
        query.tap()
        query.typeText("violet\n")
        XCTAssertTrue(row("Provenance:").waitForExistence(timeout: 5))
        app.segmentedControls.buttons["Intentional"].tap()
        XCTAssertFalse(row("violet").exists, "Neither the old search text nor its results may follow the section switch.")

        app.segmentedControls.buttons["Other"].tap()
        XCTAssertTrue(row("cobalt notebook").waitForExistence(timeout: 5))
        XCTAssertFalse(row("violet lanterns").exists)
        XCTAssertFalse(row("mint postcards").exists)
        snap("notebook-other")

        app.tabBars.buttons["Organized"].tap()
        app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "Notes & ideas")).firstMatch.tap()
        XCTAssertTrue(row("mint postcards").waitForExistence(timeout: 5))
        XCTAssertFalse(row("violet lanterns").exists, "Companion classifications must not create personal items.")
    }

    func testPublisherPrivacyPolicyLink() {
        let app = XCUIApplication()
        app.launch()
        app.tabBars.buttons["More"].tap()
        app.buttons["Privacy & data use"].tap()
        let link = app.descendants(matching: .any)["publisherPrivacyPolicy"].firstMatch
        for _ in 0..<5 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.isHittable)
        XCTAssertEqual(link.value as? String, "https://shivam098.github.io/phone-memory-assistant/privacy/")
        snap("more-publisher-privacy-policy")

        // The default tour stays offline. A release check can explicitly open the public URL.
        if env["PM_OPEN_PUBLIC_POLICY"] == "1" {
            link.tap()
            let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
            XCTAssertTrue(safari.wait(for: .runningForeground, timeout: 15))
            let heading = safari.webViews.descendants(matching: .any)
                .matching(NSPredicate(format: "label == %@", "Privacy policy")).firstMatch
            XCTAssertTrue(heading.waitForExistence(timeout: 20))
            snap("publisher-privacy-policy-open")
        }
    }

    func test01_CaptureFlowAndMainScreens() {
        let app = makeApp()
        launchSettled(app)

        let button = app.buttons["captureButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        snap("01-speak-idle")

        button.tap()
        // A fresh install asks for the microphone (and speech recognition) on the first capture.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        var askedForPermission = false
        for index in 0..<2 where springboard.alerts.firstMatch.waitForExistence(timeout: 3) {
            askedForPermission = true
            snap(index == 0 ? "01b-first-capture-permission" : "01c-first-capture-permission")
            allowSystemAlert(timeout: 1)
        }
        let listening = app.descendants(matching: .any)["captureStatusListening"]
        if askedForPermission {
            // Allowing never starts the microphone: the app asks for another press.
            let pressAgain = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "again to start")).firstMatch
            XCTAssertTrue(pressAgain.waitForExistence(timeout: 10), "No 'tap again' after allowing")
            XCTAssertFalse(listening.exists, "Allowing a permission started listening")
            snap("01d-permission-allowed-press-again")
            button.tap()
        }
        XCTAssertTrue(listening.waitForExistence(timeout: 15))
        sleep(4)
        snap("02-listening-live-transcript")

        // Live Activity in the Dynamic Island, then on the Lock Screen.
        XCUIDevice.shared.press(.home)
        sleep(2)
        snap("03-dynamic-island-live-activity")
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)
        snap("04-lock-screen-live-activity")
        // The first Live Activity on the Lock Screen asks once whether to allow them.
        let allowActivities = springboard.buttons["Allow"].firstMatch
        if allowActivities.waitForExistence(timeout: 2) {
            allowActivities.tap()
            sleep(2)
            snap("04b-lock-screen-live-activity-allowed")
        }
        unlock()

        app.activate()
        let card = app.descendants(matching: .any)["justCapturedCard"].firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 90), "No Just captured card appeared")
        // The first reminder asks for notification permission.
        allowSystemAlert(timeout: 5)
        sleep(2)
        snap("05-just-captured")

        let transcriptToggle = app.buttons["You said"].firstMatch
        if transcriptToggle.exists {
            transcriptToggle.tap()
            sleep(1)
            app.swipeUp()
            snap("06-just-captured-transcript")
            app.swipeDown()
        }

        let item = app.buttons["capturedItem"].firstMatch
        if item.waitForExistence(timeout: 5) {
            item.tap()
            sleep(2)
            snap("07-item-editor")
            if app.buttons["editorDone"].exists { app.buttons["editorDone"].tap() }
            sleep(1)
        }

        let refile = app.buttons["refileMenu"].firstMatch
        if refile.exists {
            refile.tap()
            sleep(1)
            snap("08-refile-menu")
            // Dismiss by tapping the empty strip right of the menu: a tap in the middle would pick
            // one of its lists, and a status-bar tap doesn't reach the menu.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
            if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap() }
            sleep(1)
        }

        app.tabBars.buttons["Organized"].tap()
        let later = app.buttons["laterStackRow"].firstMatch
        if !later.waitForExistence(timeout: 3) {
            // The first tap only closed a menu that was still open.
            app.tabBars.buttons["Organized"].tap()
        }
        sleep(2)
        snap("09-organized")
        XCTAssertTrue(later.waitForExistence(timeout: 5), "The Organized tab didn't open")
        if later.exists {
            later.tap()
            sleep(2)
            snap("10-later-stack")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            sleep(1)
        }
        let inbox = app.staticTexts["Inbox"].firstMatch
        if inbox.exists {
            inbox.tap()
            sleep(2)
            snap("11-list-detail")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            sleep(1)
        }

        app.tabBars.buttons["More"].tap()
        sleep(1)
        snap("12-more")
        let help = app.buttons["accessHelpLink"].firstMatch
        if help.waitForExistence(timeout: 5) {
            help.tap()
            sleep(2)
            snap("13-quick-access-help")
            app.navigationBars.buttons.element(boundBy: 0).tap()
            sleep(1)
        }
        let settings = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Capture settings'")).firstMatch
        if settings.exists {
            settings.tap()
            sleep(3)
            snap("14-capture-settings")
        }
    }

    /// The Home Screen widget is offered in the widget gallery (small and medium).
    func test02_WidgetGallery() {
        // iOS lists an app's widgets only after the app has run once.
        let app = makeApp()
        launchSettled(app)
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        sleep(2)
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)).press(forDuration: 2.0)
        sleep(2)
        let edit = springboard.buttons["Edit"].firstMatch
        if edit.waitForExistence(timeout: 5) {
            edit.tap()
            sleep(1)
            let add = springboard.buttons["Add Widget"].firstMatch
            if add.waitForExistence(timeout: 5) { add.tap() }
        } else {
            let add = springboard.buttons["Add Widget"].firstMatch
            if add.waitForExistence(timeout: 3) { add.tap() }
        }
        sleep(2)
        let search = springboard.searchFields.firstMatch
        if search.waitForExistence(timeout: 5) {
            search.tap()
            search.typeText("Phone Memory")
            sleep(2)
            snap("20-widget-search")
            let result = springboard.cells.containing(NSPredicate(format: "label CONTAINS 'Phone Memory'")).firstMatch
            let fallback = springboard.staticTexts["Phone Memory"].firstMatch
            XCTAssertTrue(result.exists || fallback.exists, "Phone Memory isn't in the widget gallery")
            if result.exists {
                result.tap()
            } else if fallback.exists {
                fallback.tap()
            }
            sleep(2)
        }
        snap("21-widget-gallery")
        springboard.swipeLeft()
        sleep(2)
        snap("22-widget-gallery-medium")
        XCUIDevice.shared.press(.home)
        sleep(1)
        XCUIDevice.shared.press(.home)
    }

    /// The controls (the same gallery feeds Control Center, the Lock Screen and the Action button) are offered,
    /// and "Capture thought" can be added to Control Center.
    func test03_ControlGallery() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        sleep(2)
        closeControlCenter(springboard)
        openControlCenter(springboard)
        snap("30-control-center")
        let plus = springboard.buttons["Add Controls"].firstMatch
        XCTAssertTrue(plus.waitForExistence(timeout: 5), "No 'Add Controls' button in Control Center")
        plus.tap()
        sleep(2)
        let addControl = springboard.buttons["Add a Control"].firstMatch
        XCTAssertTrue(addControl.waitForExistence(timeout: 5), "Control Center didn't enter edit mode")
        addControl.tap()
        sleep(2)
        let search = springboard.searchFields["Search Controls"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 5), "The controls gallery didn't open")
        search.tap()
        search.typeText("Phone Memory")
        sleep(2)
        let capture = springboard.buttons["dev.phonememory.ios.control.capture"].firstMatch
        XCTAssertTrue(capture.waitForExistence(timeout: 5), "'Capture thought' isn't in the controls gallery")
        XCTAssertTrue(springboard.buttons["dev.phonememory.ios.control.later"].exists, "'Add to Later stack' isn't in the controls gallery")
        snap("31-control-gallery")
        // Adds the control to Control Center (as a user would), then leaves edit mode without running it.
        capture.tap()
        sleep(2)
        if springboard.buttons["Add a Control"].exists {
            XCUIDevice.shared.press(.home)
            sleep(2)
        }
        snap("32-control-center-capture-control")
        closeControlCenter(springboard)
    }

    func test04_ShortcutsLibraryAndOpenLaterStack() {
        let app = makeApp()
        app.launch()
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        let shortcuts = XCUIApplication(bundleIdentifier: "com.apple.shortcuts")
        shortcuts.activate()
        let welcome = shortcuts.staticTexts.matching(NSPredicate(format: "label ENDSWITH %@", "New in Shortcuts")).firstMatch
        if welcome.waitForExistence(timeout: 3) {
            let next = shortcuts.buttons["Continue"]
            guard next.exists else { return XCTFail("Shortcuts onboarding has no Continue button") }
            next.tap()
        }
        let capture = shortcuts.staticTexts["Capture a thought"].firstMatch
        if !capture.waitForExistence(timeout: 3) {
            // On first use, Library opens inside the user's empty "All Shortcuts" folder.
            let library = shortcuts.navigationBars.buttons["Library"].firstMatch
            if library.exists && library.isHittable { library.tap() }
            saveHierarchy(shortcuts, "42a-shortcuts-library")
            let collection = shortcuts.buttons["Phone Memory"]
            guard collection.waitForExistence(timeout: 10) else { return XCTFail("Phone Memory is missing from Library > Apps") }
            collection.tap()
        }
        for title in ["Capture a thought", "Add to Later stack", "Show Later stack"] {
            XCTAssertTrue(shortcuts.staticTexts[title].firstMatch.waitForExistence(timeout: 10),
                          "The Shortcuts app doesn't list '\(title)'")
        }
        snap("42-shortcuts-app")
        let show = shortcuts.otherElements["Show Later stack"].buttons.firstMatch
        guard show.exists else { return XCTFail("The Show Later stack action has no run button") }
        show.tap()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 15), "The shortcut didn't open Phone Memory")
        XCTAssertTrue(app.textFields["Add to Later stack"].waitForExistence(timeout: 10),
                      "The shortcut didn't navigate to the Later stack")
    }

    func test04_SpotlightAppShortcuts() {
        let app = makeApp()
        app.launch()
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let spotlight = XCUIApplication(bundleIdentifier: "com.apple.Spotlight")
        for (query, name) in [("Phone Memory", "40-spotlight-app-shortcuts"), ("Later stack", "41-spotlight-later-stack")] {
            XCUIDevice.shared.press(.home)
            sleep(2)
            let from = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.45))
            let to = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            from.press(forDuration: 0.05, thenDragTo: to)
            let field = spotlight.textFields["SpotlightSearchField"]
            XCTAssertTrue(field.waitForExistence(timeout: 5), "Spotlight didn't open")
            let clear = field.buttons["Clear text"].firstMatch
            if clear.exists && clear.isHittable { clear.tap() }
            field.typeText(query)
            if query == "Later stack" {
                for title in ["Show Later stack", "Add to Later stack"] {
                    XCTAssertTrue(spotlight.descendants(matching: .any)[title].firstMatch.waitForExistence(timeout: 20),
                                  "Spotlight doesn't offer '\(title)'")
                }
            } else {
                sleep(3)
            }
            saveHierarchy(spotlight, name)
            snap(name)
        }
        XCUIDevice.shared.press(.home)
    }

    /// More captures: the in-app button, a Later-stack deep link (as the Lock Screen widget opens it)
    /// and a list capture; then the organized screens again.
    func test05_MoreCapturesAndDeepLink() {
        let app = makeApp(audioKey: "PM_MORE_AUDIO_FILES")
        launchSettled(app)
        let button = app.buttons["captureButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        let cards = app.descendants(matching: .any).matching(identifier: "justCapturedCard")
        let before = cards.count

        button.tap()
        XCTAssertTrue(waitForCount(cards, atLeast: before + 1, timeout: 120), "First capture didn't produce a card")
        // Its reminder asks for notification permission if no earlier test answered it.
        allowSystemAlert(timeout: 3)
        sleep(2)
        snap("50-capture-button-result")

        XCUIDevice.shared.system.open(URL(string: "phonememory://capture?mode=later")!)
        // iOS may confirm "Open in Phone Memory?" first; the clip is short, so poll for either.
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let open = springboard.buttons["Open"].firstMatch
        let listening = app.descendants(matching: .any)["captureStatusListening"]
        var sawListening = false
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, cards.count < before + 2 {
            if open.exists { open.tap() }
            if listening.exists {
                sawListening = true
                snap("51-deep-link-listening-later")
                break
            }
        }
        XCTAssertTrue(waitForCount(cards, atLeast: before + 2, timeout: 120), "Deep-link capture didn't produce a card")
        XCTAssertTrue(sawListening || cards.count >= before + 2, "The deep link didn't start a capture")
        sleep(2)
        snap("52-deep-link-later-result")
        // A deep link's mode applies to that capture only.
        XCTAssertEqual(app.segmentedControls["captureModePicker"].buttons["Organize"].isSelected, true)

        app.swipeDown()
        button.tap()
        XCTAssertTrue(waitForCount(cards, atLeast: before + 3, timeout: 120), "Third capture didn't produce a card")
        sleep(2)
        snap("53-list-capture-result")

        app.tabBars.buttons["Organized"].tap()
        sleep(2)
        snap("54-organized-after-captures")
        let groceries = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Groceries'")).firstMatch
        if groceries.exists {
            groceries.tap()
            sleep(2)
            snap("55-groceries-list")
        }
    }

    /// One Hindi + English capture per file in PM_AUDIO_FILES (run with PM_LANGUAGE=hi-IN).
    func test06_HinglishCapture() {
        let app = makeApp()
        launchSettled(app)
        let button = app.buttons["captureButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        let cards = app.descendants(matching: .any).matching(identifier: "justCapturedCard")
        let files = max(1, (env["PM_AUDIO_FILES"] ?? "").split(separator: "|").count)
        for index in 0..<files {
            let before = cards.count
            app.swipeDown()
            button.tap()
            XCTAssertTrue(waitForCount(cards, atLeast: before + 1, timeout: 120), "Hinglish capture \(index + 1) didn't produce a card")
            sleep(2)
            snap("6\(index)-hinglish-result")
            // The newest card is first; open what was said on it.
            let transcriptToggle = app.buttons["You said"].firstMatch
            if transcriptToggle.exists {
                transcriptToggle.tap()
                sleep(1)
                app.swipeUp()
                snap("6\(index)-hinglish-transcript")
            }
        }
    }

    /// Capture with protected data unavailable, as on a locked iPhone (spec: Locked capture): it is
    /// organized at once, its reminder scheduled and the Live Activity shows what was heard and where it
    /// went; the items move into the lists at the next unlocked launch.
    func test07_LockedCapture() {
        var app = makeApp()
        launchSettled(app)
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        allowReminderNotifications(app)
        app.terminate()

        app = makeApp(simulateLock: true)
        app.launch()
        let button = app.buttons["captureButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        sleep(1)
        snap("70-locked-speak")
        button.tap()
        let filed = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Filed while locked'")).firstMatch
        XCTAssertTrue(filed.waitForExistence(timeout: 120), "No 'Filed while locked' result")
        sleep(1)
        snap("71-locked-filed-banner")

        XCUIDevice.shared.press(.home)
        sleep(2)
        snap("72-filed-dynamic-island")
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)
        snap("73-lock-screen-filed-live-activity")
        unlock()

        app.terminate()
        app = makeApp()
        app.launch()
        let mark = app.descendants(matching: .any)["organizedWhileLocked"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 30), "The locked capture wasn't filed after unlock")
        sleep(1)
        snap("74-filed-after-unlock")
    }

    /// The app is killed mid-capture while locked: what it had heard is kept and filed at the next launch.
    func test08_KilledMidCaptureWhileLocked() {
        let audioKey = env["PM_LONG_AUDIO_FILES"]?.isEmpty == false ? "PM_LONG_AUDIO_FILES" : "PM_AUDIO_FILES"
        var app = makeApp(audioKey: audioKey, simulateLock: true)
        launchSettled(app)
        let button = app.buttons["captureButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        button.tap()
        XCTAssertTrue(app.descendants(matching: .any)["captureStatusListening"].waitForExistence(timeout: 15))
        // Checkpoints are sealed every 4 seconds.
        sleep(10)
        snap("80-locked-capture-before-kill")
        app.terminate()

        app = makeApp()
        app.launch()
        let mark = app.descendants(matching: .any)["recoveredAfterInterruption"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 30), "The interrupted capture wasn't recovered")
        sleep(1)
        snap("81-recovered-after-kill")
    }

    /// "Apple Intelligence only" (run with PM_ORGANIZER=appleIntelligenceOnly): when Apple Intelligence can't
    /// organize a capture (in the Simulator it can't run), the capture waits on its card with the reason until
    /// "Organize with rules" is tapped (spec: Speech and organizers).
    func test09_AppleIntelligenceOnlyWaitsForADecision() {
        let app = makeApp()
        launchSettled(app)
        let button = app.buttons["captureButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        let cards = app.descendants(matching: .any).matching(identifier: "justCapturedCard")
        let before = cards.count
        button.tap()
        XCTAssertTrue(waitForCount(cards, atLeast: before + 1, timeout: 120), "The capture didn't produce a card")
        sleep(2)
        let rules = app.buttons["organizeWithRules"].firstMatch
        guard rules.waitForExistence(timeout: 5) else {
            snap("90-apple-intelligence-organized")
            return
        }
        let newest = cards.element(boundBy: 0)
        XCTAssertFalse(newest.buttons["capturedItem"].exists, "Nothing should be filed before a decision")
        app.swipeUp()
        sleep(1)
        snap("90-apple-intelligence-only-needs-a-look")
        rules.tap()
        allowSystemAlert(timeout: 3)
        XCTAssertTrue(newest.buttons["capturedItem"].firstMatch.waitForExistence(timeout: 20), "Organize with rules filed nothing")
        sleep(1)
        snap("91-organized-with-rules")
    }

    /// The main path as far as the Simulator can go: on the Lock Screen, the "Capture thought" control (the
    /// one the Action button runs) starts listening with the app in the background, and a second press
    /// stops it. A second capture is stopped from the Live Activity. The Lock Screen says what was filed;
    /// the items move into the lists after unlock. Run after `test03` with PM_AUDIO_FILES=<long wav>|<long wav>.
    func test10_ControlCaptureOnLockScreen() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        var app = makeApp(simulateLock: true)
        launchSettled(app)
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        XCUIDevice.shared.press(.home)
        sleep(2)
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)

        // First capture: press the control, then press it again to stop.
        openControlCenter(springboard)
        let control = captureControl(springboard)
        guard control.waitForExistence(timeout: 5) else {
            saveHierarchy(springboard, "100-control-not-found")
            XCTFail("No 'Capture thought' control in Control Center (run test03 first)")
            return
        }
        snap("100-lock-screen-control-center")
        control.tap()
        sleep(2)
        closeControlCenterOnLockScreen(springboard)
        let stop = springboard.buttons["Stop and organize"].firstMatch
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "The control didn't start a capture with a Live Activity")
        snap("101-lock-screen-control-listening")
        openControlCenter(springboard)
        let stopControl = springboard.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Stop & organize'")).firstMatch
        XCTAssertTrue(stopControl.waitForExistence(timeout: 5), "The control doesn't show 'Stop & organize' while listening")
        snap("102-lock-screen-control-stop")
        stopControl.tap()
        sleep(2)
        closeControlCenterOnLockScreen(springboard)
        let filed = springboard.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'when you unlock'"))
        XCTAssertTrue(waitForCount(filed, atLeast: 1, timeout: 60), "The Lock Screen didn't confirm the first capture")
        sleep(1)
        snap("103-lock-screen-filed-after-control-stop")
        saveHierarchy(springboard, "103-lock-screen-filed-after-control-stop")

        // Second capture: press the control, then tap Stop in the Live Activity.
        openControlCenter(springboard)
        captureControl(springboard).tap()
        sleep(8)
        closeControlCenterOnLockScreen(springboard)
        XCTAssertTrue(stop.waitForExistence(timeout: 10), "No Stop button in the Live Activity")
        snap("104-lock-screen-live-activity-stop")
        stop.tap()
        let stopGone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: stop)
        XCTAssertEqual(XCTWaiter().wait(for: [stopGone], timeout: 30), .completed, "Stop in the Live Activity didn't stop listening")
        sleep(4)
        snap("105-lock-screen-filed-after-live-activity-stop")

        unlock()
        app.terminate()
        app = makeApp()
        app.launch()
        let mark = app.descendants(matching: .any)["organizedWhileLocked"].firstMatch
        XCTAssertTrue(mark.waitForExistence(timeout: 30), "The control captures weren't filed after unlock")
        sleep(1)
        snap("106-control-capture-filed-after-unlock")
        // The newest card is first; what was said, and how the capture started, are under "You said".
        let transcriptToggle = app.buttons["You said"].firstMatch
        if transcriptToggle.exists {
            transcriptToggle.tap()
            sleep(1)
        }
        let trigger = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Control or widget'")).firstMatch
        if !trigger.exists {
            app.swipeUp()
            sleep(1)
        }
        XCTAssertTrue(trigger.waitForExistence(timeout: 5), "The capture isn't marked as started from the control")
        snap("107-control-capture-transcript")
    }

    /// The microphone dies mid-capture (iOS stops the audio engine when the input changes): the capture
    /// stops at once and files what was heard rather than showing Listening. Then a speech engine that
    /// started too late (its capture gave up on it after 15 seconds) fails while the next capture is
    /// listening, and that capture goes on. Run after `test01`, with
    /// PM_AUDIO_FILES=<wav of 10 s> and PM_LATE_ENGINE_AUDIO_FILES=<wav of 10 s>.
    func test11_DeadMicrophoneAndLateEngine() {
        var app = makeApp(extraArguments: ["-PMDebugInputChangeAfter", "4"])
        launchSettled(app)
        var button = app.buttons["captureButton"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        let cards = app.descendants(matching: .any).matching(identifier: "justCapturedCard")
        var before = cards.count
        button.tap()
        var listening = app.descendants(matching: .any)["captureStatusListening"]
        XCTAssertTrue(listening.waitForExistence(timeout: 15))
        let changed = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "The microphone changed")).firstMatch
        XCTAssertTrue(changed.waitForExistence(timeout: 15), "The capture didn't stop when the microphone did")
        let stopped = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: listening)
        XCTAssertEqual(XCTWaiter().wait(for: [stopped], timeout: 5), .completed, "Still Listening with a dead microphone")
        XCTAssertTrue(waitForCount(cards, atLeast: before + 1, timeout: 60), "What was heard before the change wasn't filed")
        allowSystemAlert(timeout: 2)
        sleep(1)
        snap("110-microphone-changed-partial-filed")
        app.terminate()

        app = makeApp(audioKey: "PM_LATE_ENGINE_AUDIO_FILES", extraArguments: ["-PMDebugLateEngineFailure", "YES"])
        launchSettled(app)
        button = app.buttons["captureButton"]
        listening = app.descendants(matching: .any)["captureStatusListening"]
        XCTAssertTrue(button.waitForExistence(timeout: 20))
        button.tap()
        XCTAssertTrue(listening.waitForExistence(timeout: 15))
        // The audio ends; the capture waits 15 seconds for its speech engine, then gives up on it.
        let gaveUp = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "didn't start in time")).firstMatch
        XCTAssertTrue(gaveUp.waitForExistence(timeout: 60), "The capture didn't give up on its speech engine")
        snap("111-speech-engine-too-late")
        before = cards.count
        button.tap()
        XCTAssertTrue(listening.waitForExistence(timeout: 15))
        // The stale engine fails a second after this capture starts listening.
        sleep(3)
        let stale = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "started too late")).firstMatch
        XCTAssertTrue(listening.exists, "A stale engine's failure stopped the next capture")
        XCTAssertFalse(stale.exists, "A stale engine's failure reached the next capture")
        snap("112-next-capture-still-listening")
        XCTAssertTrue(waitForCount(cards, atLeast: before + 1, timeout: 90), "The next capture wasn't filed")
        XCTAssertFalse(stale.exists, "A stale engine's failure reached the next capture")
        sleep(1)
        snap("113-next-capture-filed")
    }

    /// Reminders are Time Sensitive (spec: Items and reminders). One that comes due on the Lock Screen is shown
    /// as Time Sensitive. After Time Sensitive is switched off for Phone Memory in Settings, Capture settings
    /// says so and the next reminder is shown as an ordinary notification; the switch is turned back on at the
    /// end. This is how the Simulator presents them; a Focus, the scheduled summary and a really locked iPhone
    /// need a device. Run with PM_ORGANIZER=rulesOnly and two "in 1 minute" reminders in PM_AUDIO_FILES.
    func test12_TimeSensitiveReminder() {
        let app = makeApp()
        launchSettled(app)
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        allowReminderNotifications(app)
        XCTAssertTrue(
            captureSettingsShow(app, "Reminders are Time Sensitive", snapName: "120-capture-settings-time-sensitive"),
            "Capture settings don't say reminders are Time Sensitive"
        )

        captureReminder(app, titled: "Stretch")
        snap("121-stretch-reminder-filed")
        if let alert = reminderOnLockScreen(titled: "Stretch", snapName: "122-lock-screen-time-sensitive") {
            XCTAssertTrue(alert.label.contains("TIME SENSITIVE"), "The reminder isn't Time Sensitive: \(alert.label)")
        }
        unlock()

        XCTAssertTrue(setTimeSensitive(false, snapName: "123-settings-time-sensitive-off"), "Couldn't switch Time Sensitive off")
        app.activate()
        XCTAssertTrue(app.buttons["captureButton"].waitForExistence(timeout: 20))
        XCTAssertTrue(
            captureSettingsShow(app, "Time Sensitive is off in Settings", snapName: "124-capture-settings-time-sensitive-off"),
            "Capture settings don't say Time Sensitive is off"
        )

        captureReminder(app, titled: "Drink water")
        if let alert = reminderOnLockScreen(titled: "Drink water", snapName: "125-lock-screen-ordinary") {
            XCTAssertFalse(alert.label.contains("TIME SENSITIVE"), "Still Time Sensitive with it off in Settings: \(alert.label)")
        }
        unlock()
        XCTAssertTrue(setTimeSensitive(true, snapName: "126-settings-time-sensitive-on"), "Couldn't switch Time Sensitive back on")
    }

    // MARK: - Helpers

    /// Taps the microphone and waits until a reminder titled `title` is filed.
    private func captureReminder(_ app: XCUIApplication, titled title: String) {
        let button = app.buttons["captureButton"]
        let cards = app.descendants(matching: .any).matching(identifier: "justCapturedCard")
        let before = cards.count
        button.tap()
        // A first capture asks for speech recognition; after Allow, a fresh press starts listening.
        if XCUIApplication(bundleIdentifier: "com.apple.springboard").alerts.firstMatch.waitForExistence(timeout: 3) {
            allowSystemAlert(timeout: 1)
            allowSystemAlert(timeout: 3)
            sleep(1)
            button.tap()
        }
        XCTAssertTrue(waitForCount(cards, atLeast: before + 1, timeout: 90), "The '\(title)' capture wasn't filed")
        let item = app.buttons.matching(NSPredicate(
            format: "identifier == 'capturedItem' AND label BEGINSWITH %@", title
        )).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 10), "No reminder '\(title)' was filed")
    }

    /// Locks the iPhone, shows the Lock Screen and waits for the reminder titled `title` to come due there.
    private func reminderOnLockScreen(titled title: String, snapName: String) -> XCUIElement? {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        sleep(2)
        XCUIDevice.shared.perform(NSSelectorFromString("pressLockButton"))
        sleep(2)
        XCUIDevice.shared.press(.home)
        sleep(2)
        // The Live Activity shows the title too, but not after "Reminder, ".
        let alert = springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Reminder, \(title)")).firstMatch
        let arrived = alert.waitForExistence(timeout: 150)
        snap(snapName)
        saveHierarchy(springboard, snapName)
        XCTAssertTrue(arrived, "The '\(title)' reminder didn't show on the Lock Screen")
        return arrived ? alert : nil
    }

    /// Settings › Apps › Phone Memory › Notifications › Time Sensitive Notifications. Returns whether the switch
    /// ended up `on`.
    private func setTimeSensitive(_ on: Bool, snapName: String) -> Bool {
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.launch()
        defer { settings.terminate() }
        let timeSensitive = settings.switches["TIME_SENSITIVE_NOTIFICATIONS_ID"].firstMatch
        if !timeSensitive.waitForExistence(timeout: 3) {
            let apps = settings.buttons["com.apple.settings.apps"].firstMatch
            _ = settings.buttons["com.apple.settings.general"].firstMatch.waitForExistence(timeout: 10)
            // Settings' list loads lazily, so Apps only exists once it's scrolled near.
            for _ in 0..<6 where !(apps.exists && apps.isHittable) {
                settings.swipeUp()
                sleep(1)
            }
            guard apps.exists else {
                saveHierarchy(settings, "\(snapName)-no-apps")
                return false
            }
            apps.tap()
            let phoneMemory = settings.buttons.matching(NSPredicate(format: "label CONTAINS 'Phone Memory'")).firstMatch
            _ = phoneMemory.waitForExistence(timeout: 5)
            for _ in 0..<8 where !(phoneMemory.exists && phoneMemory.isHittable) {
                settings.swipeUp()
                sleep(1)
            }
            guard phoneMemory.exists else {
                saveHierarchy(settings, "\(snapName)-no-phone-memory")
                return false
            }
            phoneMemory.tap()
            let notifications = settings.buttons["NOTIFICATIONS"].firstMatch
            guard notifications.waitForExistence(timeout: 5) else {
                saveHierarchy(settings, "\(snapName)-no-notifications")
                return false
            }
            notifications.tap()
            guard timeSensitive.waitForExistence(timeout: 5) else {
                saveHierarchy(settings, "\(snapName)-no-switch")
                return false
            }
        }
        let wanted = on ? "1" : "0"
        if timeSensitive.value as? String != wanted {
            let toggle = timeSensitive.switches.firstMatch
            (toggle.exists ? toggle : timeSensitive).tap()
            sleep(1)
        }
        snap(snapName)
        return timeSensitive.value as? String == wanted
    }

    /// Opens Capture settings, looks for a line beginning with `text`, then goes back.
    private func captureSettingsShow(_ app: XCUIApplication, _ text: String, snapName: String) -> Bool {
        let settings = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Capture settings'")).firstMatch
        guard settings.waitForExistence(timeout: 5) else { return false }
        settings.tap()
        sleep(1)
        let line = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", text)).firstMatch
        for _ in 0..<5 where !(line.exists && line.isHittable) {
            app.swipeUp()
            sleep(1)
        }
        let shown = line.waitForExistence(timeout: 5)
        snap(snapName)
        if !shown { saveHierarchy(app, snapName) }
        app.navigationBars.buttons.element(boundBy: 0).tap()
        sleep(1)
        return shown
    }

    private func openControlCenter(_ springboard: XCUIApplication) {
        let start = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.005))
        let end = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.6))
        start.press(forDuration: 0.1, thenDragTo: end)
        sleep(2)
    }

    private func captureControl(_ springboard: XCUIApplication) -> XCUIElement {
        let predicate = NSPredicate(
            format: "identifier == %@ OR label BEGINSWITH %@",
            "dev.phonememory.ios.control.capture", "Capture thought"
        )
        return springboard.buttons.matching(predicate).firstMatch
    }

    private func closeControlCenterOnLockScreen(_ springboard: XCUIApplication) {
        let from = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
        let to = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
        from.press(forDuration: 0.05, thenDragTo: to)
        sleep(2)
    }

    /// Writes the accessibility tree next to the screenshots, to diagnose a missing element.
    private func saveHierarchy(_ app: XCUIApplication, _ name: String) {
        let text = app.debugDescription
        let attachment = XCTAttachment(string: text)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = env["PM_SCREENSHOT_DIR"], !dir.isEmpty {
            try? text.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).txt"), atomically: true, encoding: .utf8)
        }
    }

    /// Leaves the controls gallery and Control Center edit mode, then closes Control Center.
    private func closeControlCenter(_ springboard: XCUIApplication) {
        for _ in 0..<5 {
            let close = springboard.buttons["Close"].firstMatch
            if springboard.searchFields["Search Controls"].exists, close.exists {
                close.tap()
            } else if springboard.buttons["Add a Control"].exists {
                XCUIDevice.shared.press(.home)
            } else if springboard.buttons["Add Controls"].exists {
                let from = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.995))
                let to = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.4))
                from.press(forDuration: 0.05, thenDragTo: to)
            } else {
                return
            }
            sleep(2)
        }
        XCTAssertFalse(springboard.buttons["Add Controls"].exists, "Control Center is still open")
    }

    /// Launches the app twice. Xcode reinstalls the app as a test starts; when an ended Live Activity is
    /// still on screen, iOS launches the app in the background for it at that moment, and the test's launch
    /// then just activates that process, without the test's launch arguments.
    private func launchSettled(_ app: XCUIApplication) {
        app.launch()
        _ = app.buttons["captureButton"].waitForExistence(timeout: 20)
        app.terminate()
        app.launch()
    }

    /// Capture settings > "Allow reminder notifications" > Allow (no-op once decided).
    private func allowSystemAlert(timeout: TimeInterval) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.alerts.buttons["Allow"].firstMatch
        if allow.waitForExistence(timeout: timeout) {
            allow.tap()
            sleep(1)
        }
    }

    private func allowReminderNotifications(_ app: XCUIApplication) {
        let settings = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Capture settings'")).firstMatch
        guard settings.waitForExistence(timeout: 5) else { return }
        settings.tap()
        sleep(1)
        let allow = app.buttons["Allow reminder notifications"].firstMatch
        let decided = app.descendants(matching: .any).containing(NSPredicate(format: "label BEGINSWITH 'Notifications are'")).firstMatch
        for _ in 0..<5 where !(allow.exists && allow.isHittable) && !decided.exists {
            app.swipeUp()
            sleep(1)
        }
        if allow.exists {
            allow.tap()
            let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
            let alertAllow = springboard.alerts.buttons["Allow"].firstMatch
            if alertAllow.waitForExistence(timeout: 5) { alertAllow.tap() }
            sleep(1)
        }
        snap("75-notifications-allowed")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        sleep(1)
    }

    private func waitForCount(_ query: XCUIElementQuery, atLeast count: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if query.count >= count { return true }
            sleep(1)
        }
        return query.count >= count
    }

    private func unlock() {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        XCUIDevice.shared.press(.home)
        sleep(1)
        let start = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98))
        let end = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.3))
        start.press(forDuration: 0.05, thenDragTo: end)
        sleep(2)
    }

    private func snap(_ name: String) {
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        if let dir = env["PM_SCREENSHOT_DIR"], !dir.isEmpty {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? shot.pngRepresentation.write(to: url)
        }
    }
}
