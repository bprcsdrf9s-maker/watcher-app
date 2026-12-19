import SwiftUI
import AVFoundation
import UIKit

@main
struct MatineeApp: App {
    @UIApplicationDelegateAdaptor(WatcherAppDelegate.self) private var appDelegate
    @State private var model = AppModel()

    init() {
        Pref.register()
        NetworkStatus.shared.start()
        URLCache.shared = URLCache(memoryCapacity: 64 * 1024 * 1024, diskCapacity: 400 * 1024 * 1024)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        Self.styleNavigationTitles()
    }

    /// Page titles ("My List", "Profile") in Watcher's typeface, scaling with Dynamic Type.
    private static func styleNavigationTitles() {
        let bar = UINavigationBar.appearance()
        if let large = UIFont(name: WatcherFont.bold, size: 34) {
            bar.largeTitleTextAttributes = [.font: UIFontMetrics(forTextStyle: .largeTitle).scaledFont(for: large)]
        }
        if let inline = UIFont(name: WatcherFont.semibold, size: 17) {
            bar.titleTextAttributes = [.font: UIFontMetrics(forTextStyle: .headline).scaledFont(for: inline)]
        }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onAppear { PlayerPresenter.shared.model = model }
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// The launch logo is shown once per launch.
    @State private var revealed = false

    var body: some View {
        Group {
            if model.choosingProfile {
                ProfilePickerView()
                    .transition(.opacity)
            } else if model.isSignedIn {
                MainTabs()
                    .id(model.activeProfileId)
                    .task { await model.refresh() }
            } else {
                SignInView()
                    .safeAreaInset(edge: .top, spacing: 0) {
                        if model.activeProfile != nil { ProfileSignInHeader() }
                    }
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 6) {
                OfflineBanner()
                NoticeBanner()
            }
        }
        .overlay {
            if !revealed { LaunchReveal { revealed = true } }
        }
        .animation(.default, value: model.isSignedIn)
        .animation(.default, value: model.choosingProfile)
        .animation(.easeInOut(duration: 0.25), value: model.notice)
        .onChange(of: scenePhase) { _, phase in
            // Pick up changes made in Stremio on other devices when coming back to the app.
            if phase == .active && model.isSignedIn {
                Task { await model.refreshIfStale() }
            }
            if phase == .active { EpisodeAlerts.checkIfDue() }
            if phase == .background { EpisodeAlerts.schedule() }
        }
    }
}

/// Four tabs (Home, Search, My List, Profile) under a floating capsule tab bar. Each tab keeps its own navigation history,
/// and a tab is only built the first time it's opened.
struct MainTabs: View {
    @Environment(AppModel.self) private var model
    @State private var selection: MainTab = .board
    @State private var opened: Set<MainTab> = [.board]
    @State private var paths: [MainTab: NavigationPath] = [:]
    @State private var scrollToTop: [MainTab: Int] = [:]
    @State private var showWhatsNew = false
    @State private var otherProfileAlert: NotificationRoute.Destination?

    var body: some View {
        ZStack {
            ForEach(MainTab.allCases) { tab in
                if opened.contains(tab) {
                    NavigationStack(path: path(for: tab)) {
                        root(tab).withMatineeDestinations()
                    }
                    .environment(\.scrollToTopRequest, scrollToTop[tab] ?? 0)
                    .safeAreaInset(edge: .bottom, spacing: 0) {
                        Color.clear.frame(height: barShown(on: tab) ? Theme.tabBarClearance : 0)
                    }
                    .environment(\.watcherTabVisible, selection == tab)
                    .opacity(selection == tab ? 1 : 0)
                    .allowsHitTesting(selection == tab)
                    .accessibilityHidden(selection != tab)
                }
            }
        }
        .overlay(alignment: .bottom) {
            // Shown on each tab's main screens; a title's page (and anything opened from it) has the whole screen.
            if barShown(on: selection) {
                FloatingTabBar(selection: $selection) { tab in
                    // First tap on the current tab goes back to its first screen; on that screen it scrolls to the top.
                    if let path = paths[tab], !path.isEmpty {
                        paths[tab] = NavigationPath()
                    } else {
                        scrollToTop[tab, default: 0] += 1
                    }
                }
                .padding(.bottom, 2)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: barShown(on: selection))
        .ignoresSafeArea(.keyboard, edges: .bottom)
        .background(Theme.background.ignoresSafeArea())
        .sensoryFeedback(.selection, trigger: selection)
        .task {
            // After an update: What's New once, when the launch logo has gone.
            try? await Task.sleep(for: .seconds(1.6))
            if AppInfo.shouldShowWhatsNew { showWhatsNew = true }
        }
        .sheet(isPresented: $showWhatsNew) { WhatsNewView() }
        .sheet(isPresented: Binding(get: { model.showStreamSetup && !showWhatsNew },
                                    set: { model.showStreamSetup = $0 })) {
            StreamSetupView()
        }
        .onChange(of: selection) { _, tab in opened.insert(tab) }
        .onChange(of: model.pendingDetail) { _, item in
            guard let item else { return }
            paths[selection, default: NavigationPath()].append(Route.meta(item, autoplayVideoId: model.takePendingAutoplay()))
            model.pendingDetail = nil
        }
        // A new-episode alert was tapped: open that show.
        .onChange(of: NotificationRoute.shared.pending, initial: true) { _, route in
            guard let route else { return }
            NotificationRoute.shared.pending = nil
            guard model.profiles.contains(where: { $0.id == route.owner }) else { return }
            guard model.activeProfileId == route.owner else {
                otherProfileAlert = route
                return
            }
            model.openDetail(route.item)
        }
        .alert("This alert belongs to another profile",
               isPresented: Binding(get: { otherProfileAlert != nil },
                                    set: { if !$0 { otherProfileAlert = nil } }),
               presenting: otherProfileAlert) { route in
            Button("Switch Profile") {
                guard let owner = model.profiles.first(where: { $0.id == route.owner }) else { return }
                model.select(owner)
                if model.activeProfileId == owner.id && model.isSignedIn {
                    NotificationRoute.shared.pending = route
                }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func barShown(on tab: MainTab) -> Bool { paths[tab]?.isEmpty ?? true }

    private func path(for tab: MainTab) -> Binding<NavigationPath> {
        Binding(get: { paths[tab] ?? NavigationPath() }, set: { paths[tab] = $0 })
    }

    @ViewBuilder
    private func root(_ tab: MainTab) -> some View {
        switch tab {
        case .board: HomeView()
        case .search: SearchView()
        case .library: LibraryView()
        case .settings: SettingsView()
        }
    }
}
