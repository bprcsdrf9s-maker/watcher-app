import SwiftUI
import AVFoundation

@main
struct MatineeTVApp: App {
    @State private var model = AppModel()

    init() {
        Pref.register()
        URLCache.shared = URLCache(memoryCapacity: 96 * 1024 * 1024, diskCapacity: 300 * 1024 * 1024)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            TVRootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
                .onAppear { PlayerPresenter.shared.model = model }
        }
    }
}

struct TVRootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// The launch logo is shown once per launch.
    @State private var revealed = false

    var body: some View {
        Group {
            if model.choosingProfile {
                TVProfilePickerView()
            } else if model.isSignedIn {
                TVTabs()
                    .id(model.activeProfileId)
                    .task { await model.refresh() }
            } else {
                TVSignInView()
                    .overlay(alignment: .top) {
                        if model.activeProfile != nil { TVProfileSignInHeader().padding(.top, 20) }
                    }
            }
        }
        .overlay(alignment: .top) {
            VStack(spacing: 10) {
                OfflineBanner()
                NoticeBanner()
            }
            .padding(.top, 30)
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
        }
    }
}

enum TVTab: Hashable {
    case home, library, search, settings
}

/// The tab bar along the top of the screen, like the Apple TV app.
struct TVTabs: View {
    @Environment(AppModel.self) private var model
    @State private var selection: TVTab = .home
    @State private var paths: [TVTab: NavigationPath] = [:]
    @State private var showWhatsNew = false

    var body: some View {
        TabView(selection: $selection) {
            Tab("Home", systemImage: "house", value: TVTab.home) {
                NavigationStack(path: path(.home)) { TVHomeView().tvDestinations() }
                    .environment(\.watcherTabVisible, selection == .home)
            }
            Tab(value: TVTab.search, role: .search) {
                NavigationStack(path: path(.search)) { TVSearchView().tvDestinations() }
                    .environment(\.watcherTabVisible, selection == .search)
            }
            Tab("My List", systemImage: "square.stack", value: TVTab.library) {
                NavigationStack(path: path(.library)) { TVLibraryView().tvDestinations() }
                    .environment(\.watcherTabVisible, selection == .library)
            }
            Tab("Profile", systemImage: "person.crop.circle", value: TVTab.settings) {
                NavigationStack(path: path(.settings)) { TVSettingsView().tvDestinations() }
                    .environment(\.watcherTabVisible, selection == .settings)
            }
        }
        .task {
            // After an update: What's New once, when the launch logo has gone.
            try? await Task.sleep(for: .seconds(1.6))
            if AppInfo.shouldShowWhatsNew { showWhatsNew = true }
        }
        .fullScreenCover(isPresented: $showWhatsNew) { TVWhatsNewView() }
        .onChange(of: model.remotePlay) { _, item in
            guard let item else { return }
            // A game that hasn't started opens its details (with the start time) instead of playing.
            let vid: String? = item.startsLater ? nil
                : model.entry(for: item.id)?.videoId ?? (item.type == "series" ? "first" : item.playableVideoId)
            paths[selection, default: NavigationPath()].append(TVRoute.meta(item, autoplayVideoId: vid))
            model.remotePlay = nil
        }
        .onChange(of: model.pendingDetail) { _, item in
            guard let item else { return }
            paths[selection, default: NavigationPath()].append(TVRoute.meta(item))
            model.pendingDetail = nil
        }
    }

    private func path(_ tab: TVTab) -> Binding<NavigationPath> {
        Binding(get: { paths[tab] ?? NavigationPath() }, set: { paths[tab] = $0 })
    }
}

/// Places the Apple TV app navigates to from any tab.
enum TVRoute: Hashable {
    case poster(MetaItem)
    case restart(MetaItem, videoId: String)
    case meta(MetaItem, autoplayVideoId: String? = nil)
    case catalog(addonUrl: String, type: String, id: String, title: String)
    case person(Person)
    case liveSports
    /// Discover, opened on a type or on the first one: pushed by value so it keeps its grid.
    case discover(type: String?)
    case advancedSettings
    case about
}

extension View {
    func tvDestinations() -> some View {
        navigationDestination(for: TVRoute.self) { route in
            switch route {
            case let .restart(meta, videoId):
                TVDetailView(preview: meta, autoplayVideoId: videoId, startAtBeginning: true)
            case let .poster(meta):
                TVDetailView(preview: meta, autoplayVideoId: Pref.playID(meta))
            case let .meta(meta, videoId):
                TVDetailView(preview: meta, autoplayVideoId: videoId)
            case let .catalog(addonUrl, type, id, title):
                TVCatalogGridView(addonUrl: addonUrl, type: type, catalogId: id, title: title)
            case let .person(person):
                TVPersonView(person: person)
            case .liveSports:
                TVLiveSportsView()
            case let .discover(type):
                TVDiscoverView(initialType: type)
            case .advancedSettings:
                TVAdvancedSettingsView()
            case .about:
                TVAboutView()
            }
        }
    }
}
