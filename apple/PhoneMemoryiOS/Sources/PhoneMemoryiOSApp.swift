import MemoryCore
import SwiftUI

@main
struct PhoneMemoryiOSApp: App {
    @UIApplicationDelegateAdaptor(PhoneMemoryAppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            IOSRootView(services: AppServices.shared, router: AppServices.shared.router)
                .onOpenURL { url in
                    AppServices.shared.handle(url: url)
                }
                .preferredColorScheme(.dark)
                .tint(Theme.primary)
        }
        .onChange(of: scenePhase) { _, phase in
            let services = AppServices.shared
            switch phase {
            case .active:
                services.resumeAfterUnlock()
                // The user may have added a dictation language in Settings meanwhile.
                Task { await services.speechModel.refresh(for: services.settings.language) }
            case .background:
                services.organizer.flush()
            default:
                break
            }
        }
    }
}

struct IOSRootView: View {
    @ObservedObject var services: AppServices
    @ObservedObject var router: AppRouter

    var body: some View {
        if let workspace = services.workspace, let recordingFiler = services.recordingFiler {
            TabView(selection: $router.tab) {
                NavigationStack {
                    SpeakView(
                        services: services,
                        capture: services.capture,
                        store: services.organizer,
                        settings: services.settings,
                        workspace: workspace
                    )
                }
                .tabItem { Label("Speak", systemImage: "mic.fill") }
                .tag(AppTab.speak)

                OrganizedView(store: services.organizer, workspace: workspace, router: router)
                    .tabItem { Label("Organized", systemImage: "checklist") }
                    .tag(AppTab.organized)
                    .badge(laterBadge)

                NavigationStack {
                    RecordingNotebookView(workspace: workspace, store: services.organizer, filer: recordingFiler)
                }
                .tabItem { Label("Notebook", systemImage: "book.closed.fill") }
                .tag(AppTab.notebook)

                NavigationStack {
                    TimeWindowAskView(workspace: workspace)
                        .navigationTitle("Ask")
                }
                .tabItem { Label("Ask", systemImage: "bubble.left.and.bubble.right.fill") }
                .tag(AppTab.ask)

                NavigationStack {
                    MoreView(services: services, workspace: workspace)
                }
                .tabItem { Label("More", systemImage: "ellipsis.circle.fill") }
                .tag(AppTab.more)
            }
        } else {
            VStack(spacing: 12) {
                Image(systemName: "lock.trianglebadge.exclamationmark")
                    .font(.largeTitle)
                Text("Keychain Initialization Required")
                    .font(.headline)
                Text(services.startupError ?? "")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal)
            }
        }
    }

    private var laterBadge: Int {
        services.organizer.isLoaded ? services.organizer.counts().laterOpen : 0
    }
}
