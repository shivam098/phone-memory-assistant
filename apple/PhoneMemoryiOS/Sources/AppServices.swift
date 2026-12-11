import Foundation
import MemoryCore
import SwiftUI
import UIKit
import UserNotifications
import WidgetKit

enum AppTab: Hashable {
    case speak
    case organized
    case notebook
    case ask
    case more
}

enum OrganizedRoute: Hashable {
    case kind(OrganizedItemKind)
    case list(UUID)
    case item(UUID)
}

@MainActor
final class AppRouter: ObservableObject {
    @Published var tab: AppTab = .speak
    @Published var organizedPath: [OrganizedRoute] = []

    func openLaterStack() {
        tab = .organized
        organizedPath = [.kind(.later)]
    }

    func openItem(_ id: UUID) {
        tab = .organized
        organizedPath = [.item(id)]
    }
}

/// Long-lived services shared by the UI, App Intents and notifications. Created at launch by the
/// app delegate (so background tasks are registered before launch finishes) or by the first intent.
@MainActor
final class AppServices: ObservableObject {
    static let shared = AppServices()

    let workspace: MemoryWorkspaceModel?
    let startupError: String?
    let recorder: IOSAudioCaptureController
    let bgCoordinator = IOSBackgroundProcessingCoordinator()
    let organizer: OrganizerStore
    let pendingQueue: PendingQuickCaptureQueue
    let settings = CaptureSettings()
    let router = AppRouter()
    let reminders = ReminderScheduler()
    let speechModel = SpeechModelSetup()
    let liveActivity = CaptureLiveActivityController()
    let filer: CaptureFiler
    let recordingFiler: RecordingNotebookFiler?
    let capture: QuickCaptureCoordinator
    let notificationDelegate = NotificationDelegate()

    @Published private(set) var pendingCount = 0
    @Published private(set) var isOrganizingPending = false

    private var registeredBackgroundTasks = false
    private var snapshotTask: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var backgroundSaveTask: UIBackgroundTaskIdentifier = .invalid

    private init() {
        var appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        #if DEBUG && targetEnvironment(simulator)
        if let fixture = DebugHooks.notebookFixture {
            appSupport = URL.cachesDirectory.appendingPathComponent("NotebookUITest-\(fixture.uuidString)", isDirectory: true)
        }
        #endif
        let keyStore = AppleKeychainStore(service: "dev.phonememory.ios")
        var builtWorkspace: MemoryWorkspaceModel?
        var initError: String?
        do {
            builtWorkspace = try MemoryWorkspaceModel(
                baseDirectoryURL: appSupport.appendingPathComponent("PhoneMemoryVault", isDirectory: true),
                keyStore: keyStore,
                credentialStore: AppleKeychainCredentialStore(service: "dev.phonememory.ios.credentials"),
                quickCaptureAudioRetention: settings.audioRetention
            )
        } catch {
            initError = error.localizedDescription
        }
        let organizerDirectory = appSupport.appendingPathComponent("PhoneMemoryOrganizer", isDirectory: true)
        try? ProtectedFileSystem.prepareDirectory(organizerDirectory)
        let store = OrganizerStore(directory: organizerDirectory, keyStore: keyStore)
        let queue = PendingQuickCaptureQueue(directory: organizerDirectory, fallbackDirectory: builtWorkspace?.vault.directory)
        let recorder = IOSAudioCaptureController(workspace: builtWorkspace)
        let filer = CaptureFiler(
            workspace: builtWorkspace,
            store: store,
            settings: settings,
            pending: queue,
            lockedStage: LockedCaptureStage(organizerDirectory: organizerDirectory),
            reminders: reminders
        )
        let capture = QuickCaptureCoordinator(
            filer: filer,
            settings: settings,
            liveActivity: liveActivity,
            isRecorderBusy: { recorder.phase != .stopped }
        )
        recorder.isExternallyBusy = { [weak capture] in capture?.isBusy ?? false }

        workspace = builtWorkspace
        startupError = initError
        organizer = store
        pendingQueue = queue
        self.recorder = recorder
        self.filer = filer
        self.capture = capture
        if let builtWorkspace {
            recordingFiler = RecordingNotebookFiler(workspace: builtWorkspace, settings: settings)
        } else {
            recordingFiler = nil
        }

        wire()
        organizer.load()
        #if DEBUG && targetEnvironment(simulator)
        if DebugHooks.notebookFixture != nil, let workspace = builtWorkspace, workspace.sources.isEmpty {
            DebugHooks.seedNotebook(workspace: workspace, filer: filer)
        }
        #endif
        #if DEBUG
        DebugHooks.launched()
        if DebugHooks.simulatedLock {
            organizer.lock()
            builtWorkspace?.handleVaultLockTransition(locked: true)
        }
        #endif
        pendingCount = filer.pendingCount
        // A capture can't survive a relaunch: clear any stale "capturing" state and Live Activity.
        liveActivity.endUnfinished()
        refreshSharedSnapshot()
    }

    /// Must run before `application(_:didFinishLaunchingWithOptions:)` returns.
    func registerBackgroundTasks() {
        guard !registeredBackgroundTasks else { return }
        registeredBackgroundTasks = true
        let workspace = workspace
        bgCoordinator.registerTasks { workspace }
        if let workspace {
            workspace.onPendingRoutingChange = { [weak workspace, bgCoordinator] in
                if let workspace { bgCoordinator.scheduleQueue(workspace) }
            }
            bgCoordinator.scheduleQueue(workspace)
        }
    }

    private func wire() {
        workspace?.onSourceForgotten = { [weak self] sourceId in
            guard let self else { return }
            filer.sourceForgotten(sourceId)
            organizer.handleSourceForgotten(sourceId)
            try? pendingQueue.remove(sourceId: sourceId)
            filer.lockedStage.remove(sourceId: sourceId)
            pendingCount = filer.pendingCount
        }
        workspace?.onSourceCorrected = { [weak self] old, new in
            self?.organizer.handleSourceCorrected(old: old, new: new)
        }
        // Playing kept audio would take the session from a capture or recording in progress.
        workspace?.audioPlaybackBlocked = { [weak self] in
            guard let self, capture.isRecording || recorder.phase == .active else { return nil }
            return "Audio can't play while Mera Saathi is listening."
        }
        organizer.onChange = { [weak self] _ in
            self?.organizerDidChange()
        }
        capture.onStateChange = { [weak self] in
            guard let self else { return }
            pendingCount = filer.pendingCount
            refreshSharedSnapshot()
        }
        filer.onPendingProcessingChange = { [weak self] in
            guard let self else { return }
            isOrganizingPending = filer.isOrganizingPending
            pendingCount = filer.pendingCount
        }
        reminders.protectedItemIds = { [weak self] in
            self?.filer.protectedReminderIds ?? []
        }
        reminders.onAuthorizationChange = { [weak self] status in
            switch status {
            case .authorized, .provisional, .ephemeral: self?.capture.reminderAlertsDecided(allowed: true)
            case .denied: self?.capture.reminderAlertsDecided(allowed: false)
            default: break
            }
        }

        let center = NotificationCenter.default
        for name in [UIDevice.batteryStateDidChangeNotification, UIDevice.batteryLevelDidChangeNotification,
                     ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recordingFiler?.enqueueMissing() }
            })
        }
        observers.append(center.addObserver(
            forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.organizer.lock()
                self.refreshSharedSnapshot()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resumeAfterUnlock()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.resumeAfterUnlock()
            }
        })
        observers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.didEnterBackground()
            }
        })
    }

    /// Saves edits and brings reminder notifications up to date before iOS suspends the app, so an
    /// edit made just before leaving never leaves a stale alert.
    private func didEnterBackground() {
        organizer.flush()
        guard organizer.isLoaded, backgroundSaveTask == .invalid else { return }
        let items = organizer.document.items
        backgroundSaveTask = UIApplication.shared.beginBackgroundTask(withName: "pm.reminders.sync") { [weak self] in
            MainActor.assumeIsolated {
                self?.endBackgroundSave()
            }
        }
        Task {
            await reminders.reconcileNow(items: items)
            endBackgroundSave()
        }
    }

    private func endBackgroundSave() {
        guard backgroundSaveTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundSaveTask)
        backgroundSaveTask = .invalid
    }

    /// After unlock or when the app comes to the front: opens the organizer, files what was said
    /// while locked and brings reminder notifications up to date.
    func resumeAfterUnlock() {
        guard ProtectedData.isAvailable else { return }
        organizer.loadIfNeeded()
        workspace?.expireAudioIfDue()
        recordingFiler?.enqueueMissing()
        refreshSharedSnapshot()
        Task {
            // Let the vault merge what was sealed while locked first.
            try? await Task.sleep(for: .milliseconds(300))
            await processPendingCaptures()
            // A reminder filed while the app was off screen couldn't ask for notification permission
            // ("Open Mera Saathi once to allow reminder alerts"), so it is asked now, on screen.
            reconcileReminders()
        }
    }

    private func organizerDidChange() {
        scheduleSnapshotRefresh()
        reconcileReminders()
    }

    private func reconcileReminders() {
        guard organizer.isLoaded else { return }
        reminders.scheduleReconcile(
            items: organizer.document.items,
            canAskPermission: UIApplication.shared.applicationState == .active
        )
    }

    /// Files captures said while the iPhone was locked, or left unfiled when the app was closed (spec: Locked capture).
    func processPendingCaptures() async {
        pendingCount = filer.pendingCount
        await filer.processPending()
    }

    // MARK: - Widgets and controls

    private func scheduleSnapshotRefresh() {
        snapshotTask?.cancel()
        snapshotTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.refreshSharedSnapshot()
        }
    }

    /// Writes counts and capture state (never content) to the App Group and reloads widgets/controls.
    func refreshSharedSnapshot() {
        let counts = organizer.isLoaded ? organizer.counts() : nil
        let capturing = capture.isRecording
        let previous = SharedCaptureState.load()
        SharedCaptureState.update { snapshot in
            snapshot.isCapturing = capturing
            snapshot.captureStartedAt = capturing ? capture.startedAt ?? Date() : nil
            snapshot.captureID = capture.activeCaptureID
            snapshot.captureIsLaterStack = capturing && capture.mode == .laterStack
            if let counts {
                snapshot.countsAvailable = true
                snapshot.laterOpen = counts.laterOpen
                snapshot.tasksOpen = counts.tasksOpen
                snapshot.dueToday = counts.dueToday
                snapshot.remindersUpcoming = counts.remindersUpcoming
            } else if organizer.state != .locked {
                // Unreadable or not loaded: show no numbers rather than stale ones.
                snapshot.countsAvailable = false
            }
        }
        let current = SharedCaptureState.load()
        if current.isCapturing != previous.isCapturing || current.captureID != previous.captureID {
            ControlCenter.shared.reloadControls(ofKind: SharedCaptureState.controlKind)
            ControlCenter.shared.reloadControls(ofKind: SharedCaptureState.laterControlKind)
        }
        if !Self.sameWidgetContent(previous, current) {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private static func sameWidgetContent(_ a: SharedCaptureSnapshot, _ b: SharedCaptureSnapshot) -> Bool {
        a.isCapturing == b.isCapturing && a.captureID == b.captureID
            && a.countsAvailable == b.countsAvailable && a.laterOpen == b.laterOpen
            && a.tasksOpen == b.tasksOpen && a.dueToday == b.dueToday && a.remindersUpcoming == b.remindersUpcoming
    }

    // MARK: - Links

    /// `phonememory://capture[?mode=later]` toggles a capture (the link itself is the explicit gesture),
    /// `phonememory://later` opens the Later stack, `phonememory://item/<id>` opens an item.
    func handle(url: URL) {
        guard url.scheme == "phonememory" else { return }
        let path = ([url.host ?? ""] + url.pathComponents.filter { $0 != "/" }).filter { !$0.isEmpty }
        switch path.first {
        case "capture":
            let later = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.contains { $0.name == "mode" && $0.value == "later" } ?? false
            router.tab = .speak
            Task {
                switch capture.phase {
                case .starting, .listening:
                    await capture.stop()
                case .idle:
                    let result = await capture.start(
                        mode: later ? .laterStack : .organize,
                        trigger: CaptureTriggerLabel.link,
                        canPrompt: true
                    )
                    if case .needsForeground(let why) = result {
                        capture.banner = CaptureBanner(tone: .warning, text: why)
                    }
                case .finishing, .organizing:
                    capture.banner = CaptureBanner(tone: .info, text: CaptureIntentRunner.stillFiling)
                }
            }
        case "later":
            router.openLaterStack()
        case "item":
            if path.count > 1, let id = UUID(uuidString: path[1]) {
                router.openItem(id)
            }
        case "debug":
            #if DEBUG
            if path.count > 1, path[1] == "unlock" {
                DebugHooks.simulatedLock = false
                workspace?.handleVaultLockTransition(locked: false)
                resumeAfterUnlock()
                return
            }
            #endif
            DebugHooks.dumpStore(organizer, workspace: workspace)
            #if DEBUG
            DebugHooks.dumpCaptureState(filer: filer, liveActivity: liveActivity)
            #endif
        default:
            break
        }
    }
}

final class PhoneMemoryAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        MainActor.assumeIsolated {
            let services = AppServices.shared
            services.registerBackgroundTasks()
            UNUserNotificationCenter.current().delegate = services.notificationDelegate
        }
        return true
    }
}
