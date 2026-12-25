import SwiftUI

struct SignInView: View {
    @Environment(AppModel.self) private var model
    @State private var mode: Mode = .create
    @State private var email = ""
    @State private var password = ""
    @State private var working = false
    @State private var error: String?
    @State private var showCode = false
    @FocusState private var focus: Field?

    private enum Field { case email, password }

    typealias Mode = SignInMode

    private var title: String {
        switch mode {
        case .create: return "Create your Watcher account"
        case .signIn: return "Sign in to Watcher"
        case .stremio: return "Sign in with Stremio"
        }
    }

    private var subtitle: String {
        if let old = model.signedOutProfile, mode == old.signInMode { return old.sessionEnded }
        switch mode {
        case .create: return "Just an email and a password. My List, Continue Watching and your progress follow you to every device."
        case .signIn: return "Welcome back. Your lists and progress are waiting."
        case .stremio: return "Already use Stremio? Your addons, library and progress come with you."
        }
    }

    private var buttonTitle: String { mode == .create ? "Create Account" : "Sign In" }

    private var canSubmit: Bool {
        !working && !email.isEmpty && (mode == .create ? password.count >= 8 : !password.isEmpty)
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.13, green: 0.09, blue: 0.27), Theme.background],
                           startPoint: .top, endPoint: .center)
                .ignoresSafeArea()

            ScrollView {
                VStack(spacing: 28) {
                    VStack(spacing: 10) {
                        Image(systemName: "play.tv.fill")
                            .font(.system(size: 54))
                            .foregroundStyle(Theme.accent)
                        Text("Watcher").font(.system(size: 40, weight: .heavy))
                        Text(title).font(.watcher(.title3, .semibold))
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.top, 60)

                    VStack(spacing: 12) {
                        TextField("Email", text: $email)
                            .textContentType(.username)
                            .keyboardType(.emailAddress)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focus, equals: .email)
                            .submitLabel(.next)
                            .onSubmit { focus = .password }
                            .padding(14)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                        SecureField(mode == .create ? "Password (at least 8 characters)" : "Password", text: $password)
                            .textContentType(mode == .create ? .newPassword : .password)
                            .focused($focus, equals: .password)
                            .submitLabel(.go)
                            .onSubmit { Task { await submit() } }
                            .padding(14)
                            .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))

                        if let error {
                            Text(error).font(.footnote).foregroundStyle(.red).frame(maxWidth: .infinity, alignment: .leading)
                        }

                        Button {
                            Task { await submit() }
                        } label: {
                            Group {
                                if working { ProgressView().tint(Theme.onAccent) } else { Text(buttonTitle).font(.headline) }
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(Theme.onAccent)
                        .controlSize(.large)
                        .disabled(!canSubmit)
                    }

                    VStack(spacing: 14) {
                        switch mode {
                        case .create:
                            Button("Already have a Watcher account? Sign in") { switchTo(.signIn) }
                        case .signIn:
                            Button("New to Watcher? Create an account") { switchTo(.create) }
                        case .stremio:
                            Button("Sign in with a code instead") { showCode = true }
                            Button("Use a Watcher account instead") { switchTo(.create) }
                        }
                        if mode != .stremio {
                            Button("Have a Stremio account? Sign in with Stremio") { switchTo(.stremio) }
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }
                .frame(maxWidth: 420)
                .padding(.horizontal, 24)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .sheet(isPresented: $showCode) {
            LinkCodeView()
                .presentationDetents([.medium])
        }
        .onAppear {
            // Signed in before: straight to signing in again, with the email filled in.
            guard let old = model.signedOutProfile else { return }
            mode = old.signInMode
            if email.isEmpty { email = old.email ?? "" }
        }
    }

    private func switchTo(_ next: Mode) {
        mode = next
        error = nil
    }

    private func submit() async {
        guard canSubmit else { return }
        working = true
        error = nil
        let address = email.trimmingCharacters(in: .whitespaces)
        do {
            switch mode {
            case .create: try await model.signInWatcher(email: address, password: password, create: true)
            case .signIn: try await model.signInWatcher(email: address, password: password, create: false)
            case .stremio: try await model.signIn(email: address, password: password)
            }
        } catch {
            self.error = error.localizedDescription
        }
        working = false
    }
}

/// Stremio's link-code sign-in: show a code, the person approves it on a device where they're signed in.
struct LinkCodeView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var code: StremioAPI.LinkCode?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 18) {
            Text("Sign in with a code").font(.watcher(.title3)).padding(.top, 24)
            if let code {
                Text(code.code)
                    .font(.system(size: 44, weight: .heavy, design: .monospaced))
                    .kerning(6)
                    .textSelection(.enabled)
                Text("Open the link below on a device where you're signed in to Stremio and enter this code. This screen continues by itself once you approve it.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if let link = code.link {
                    Button {
                        openURL(link)
                    } label: {
                        Label(link.host() ?? "Open link", systemImage: "safari")
                    }
                    .buttonStyle(.bordered)
                    ShareLink(item: link) { Label("Send link to another device", systemImage: "square.and.arrow.up") }
                        .font(.footnote)
                }
                ProgressView().padding(.top, 4)
            } else if let error {
                Text(error).foregroundStyle(.red)
            } else {
                ProgressView()
            }
            Spacer()
        }
        .padding(.horizontal, 24)
        .task { await run() }
    }

    /// Shows a code and waits for it to be approved. Codes expire, so a new one replaces it after 5 minutes.
    private func run() async {
        // The profile this sign-in is for, fixed now in case another one becomes active meanwhile.
        let ticket = model.beginSignIn()
        while !Task.isCancelled {
            do {
                let created = try await StremioAPI.createLinkCode()
                code = created
                error = nil
                guard let key = try await StremioAPI.approval(of: created) else { continue }
                try await model.signIn(linkAuthKey: key, ticket: ticket)
                dismiss()
                return
            } catch is CancellationError {
                return
            } catch {
                code = nil
                self.error = error.localizedDescription
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

/// The Profile tab: who's watching, a few playback choices, and everything else under Advanced.
struct SettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmSignOut = false
    @AppStorage(TrailerSource.enabledKey) private var previews = true

    var body: some View {
        Form {
            Section {
                if let profile = model.activeProfile {
                    VStack(spacing: 6) {
                        ProfileAvatar(avatar: profile.avatar, size: 92)
                            .padding(.bottom, 4)
                        Text(profile.name).font(.watcher(.title2))
                        Text(model.email ?? (model.usesWatcherAccount ? "Watcher account" : "Stremio account"))
                            .font(.footnote).foregroundStyle(.secondary)
                        Button("Switch Profile") { model.choosingProfile = true }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.bordered).buttonBorderShape(.capsule)
                            .padding(.top, 6)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                } else {
                    Button("Switch Profile") { model.choosingProfile = true }
                }
            }

            Section {
                NavigationLink(value: Route.downloads) {
                    LabeledContent {
                        let count = Downloads.shared.visibleItems(for: model.activeProfileId).filter { $0.state == .done }.count
                        if count > 0 { Text("\(count)") }
                    } label: {
                        Label("Downloads", systemImage: "arrow.down.circle")
                    }
                }
                EpisodeAlertsToggle()
                Toggle(isOn: $previews) {
                    Label("Autoplay Previews", systemImage: "play.rectangle.on.rectangle")
                }
            } footer: {
                Text("New Episode Alerts check the shows in My List a few times a day; iOS decides when, so an alert can come a few hours after release. Previews play trailers silently on title pages and the Home banner.")
            }

            BasicWatchOptions()

            if model.usesWatcherAccount && !model.hasStreamSources && !model.addons.isEmpty {
                Section {
                    Button {
                        model.showStreamSetup = true
                    } label: {
                        Label("Set Up Streaming", systemImage: "play.tv")
                    }
                } footer: {
                    Text("Add a source so Play can start movies and shows.")
                }
            }

            Section {
                NavigationLink("Watch History") { WatchHistory() }
                NavigationLink("Advanced") { AdvancedSettingsView() }
            }

            Section {
                Button("Sign Out", role: .destructive) { confirmSignOut = true }
            }

            Section {
                NavigationLink {
                    AboutView()
                } label: {
                    LabeledContent("About Watcher", value: "\(AppInfo.version) (\(AppInfo.build))")
                }
            } footer: {
                Text("Recommendations use TMDB. Long-press a title and choose Not Interested to stop seeing it.")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Profile")
        .confirmationDialog("Sign out and remove \(model.activeProfile?.name ?? "this profile")?",
                            isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { model.signOut() }
        } message: {
            Text((model.usesWatcherAccount
                  ? "Your Watcher account keeps your lists and progress; sign in again any time."
                  : "The profile's Stremio library stays in its account; sign in again any time.")
                 + Downloads.shared.removalNote(for: model.activeProfileId))
        }
    }
}

/// Player, stream and account details most people never need.
struct AdvancedSettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Pref.engine) private var engine = PlayerEngine.automatic.rawValue
    @AppStorage(Pref.hardwareDecoding) private var hwdec = true
    @AppStorage(Pref.hdrOutput) private var hdr = true
    @AppStorage(Pref.skipSeconds) private var skip = 10
    @AppStorage(Pref.audioLanguages) private var alang = "en,eng"
    @AppStorage(Pref.subtitleLanguages) private var slang = "en,eng"
    @AppStorage(Pref.syncProgress) private var sync = true
    @AppStorage(Pref.resumeAutomatically) private var resume = true
    @AppStorage(Pref.onlyWorkingStreams) private var onlyWorking = true
    @State private var confirmDeleteAccount = false
    @State private var deleteError: String?
    @State private var confirmSignOutOthers = false
    @State private var signOutError: String?
    @State private var badCount = BadStreams.count

    var body: some View {
        Form {
            AdvancedWatchOptions()

            Section {
                Picker("Player", selection: $engine) {
                    ForEach(PlayerEngine.allCases) { Text($0.label).tag($0.rawValue) }
                }
                Toggle("Resume Where I Left Off", isOn: $resume)
                Picker("Skip Buttons", selection: $skip) {
                    Text("10 seconds").tag(10)
                    Text("15 seconds").tag(15)
                    Text("30 seconds").tag(30)
                }
                Toggle("Hardware Decoding", isOn: $hwdec)
                Toggle("HDR in the Universal Engine", isOn: $hdr)
            } header: {
                Text("Player")
            } footer: {
                Text((PlayerEngine(rawValue: engine) ?? .automatic).detail + " Leave hardware decoding on unless a video stutters or shows green frames, and HDR on unless its colors look wrong.")
            }

            Section {
                LabeledContent("Audio") {
                    TextField("en,eng", text: $alang).multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
                LabeledContent("Subtitles") {
                    TextField("en,eng", text: $slang).multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                }
            } header: {
                Text("Languages")
            } footer: {
                Text("Comma-separated language codes, in order of preference.")
            }

            Section {
                Toggle("Only Show Working Streams", isOn: $onlyWorking)
                if badCount > 0 {
                    Button("Unhide \(badCount) Stream\(badCount == 1 ? "" : "s") That Failed to Play") {
                        BadStreams.clear()
                        badCount = 0
                    }
                }
                Toggle("Save Progress to Your Account", isOn: $sync)
            } header: {
                Text("Streams and Sync")
            }

            Section {
                NavigationLink("Add-ons") { AddonsView() }
                NavigationLink("Browse All Catalogs", value: Route.discover(type: nil))
            } header: {
                Text("Sources")
            }

            if model.usesWatcherAccount {
                Section {
                    Button("Sign Out of Other Devices…") { confirmSignOutOthers = true }
                    Button("Delete Watcher Account…", role: .destructive) { confirmDeleteAccount = true }
                } footer: {
                    Text("Signing out of other devices ends this account's sessions everywhere but here. Watcher also signs out a device that hasn't been used for 6 months.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Advanced")
        .onAppear { badCount = BadStreams.count }
        .confirmationDialog("Sign out of other devices?", isPresented: $confirmSignOutOthers, titleVisibility: .visible) {
            Button("Sign Out Other Devices", role: .destructive) {
                Task {
                    do {
                        try await model.signOutOtherDevices()
                        model.notice = "Signed out of your other devices."
                    } catch {
                        signOutError = error.localizedDescription
                    }
                }
            }
        } message: {
            Text("Every other phone, tablet, TV and browser signed in to this Watcher account will have to sign in again. This device stays signed in.")
        }
        .confirmationDialog("Delete your Watcher account?", isPresented: $confirmDeleteAccount, titleVisibility: .visible) {
            Button("Delete Account", role: .destructive) {
                Task {
                    do { try await model.deleteWatcherAccount() } catch { deleteError = error.localizedDescription }
                }
            }
        } message: {
            Text("This permanently deletes the account, its My List, Continue Watching, progress and addons on every device. It can't be undone."
                 + Downloads.shared.removalNote(for: model.activeProfileId))
        }
        .alert("Couldn't sign out other devices", isPresented: Binding(get: { signOutError != nil }, set: { if !$0 { signOutError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(signOutError ?? "")
        }
        .alert("Couldn't delete the account", isPresented: Binding(get: { deleteError != nil }, set: { if !$0 { deleteError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(deleteError ?? "")
        }
    }
}

/// Installed addons, in the order Stremio uses them.
struct AddonsView: View {
    @Environment(AppModel.self) private var model
    @State private var adding = false
    @State private var link = ""
    @State private var working = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                ForEach(model.addons) { addon in
                    HStack(spacing: 14) {
                        RemoteImage(url: addon.manifest.logo, contentMode: .fit, placeholderText: nil)
                            .frame(width: 44, height: 44)
                            .background(Theme.pill)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(addon.manifest.name).font(.headline)
                                if !addon.manifest.version.isEmpty {
                                    Text("v\(addon.manifest.version)").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            if let d = addon.manifest.description, !d.isEmpty {
                                Text(d).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                            Text(capabilities(addon))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Theme.accent)
                        }
                    }
                    .padding(.vertical, 4)
                    .swipeActions {
                        if model.usesWatcherAccount && addon.manifest.id != "com.linvo.cinemeta" {
                            Button("Remove", role: .destructive) { remove(addon) }
                        }
                    }
                }
            } footer: {
                if model.usesWatcherAccount {
                    Text("Tap + and paste an addon's link (it ends in manifest.json) to add movies, shows or streams. Swipe left to remove one. Addons follow your account to every device.")
                } else {
                    Text("Install or remove addons in any Stremio app or at web.stremio.com, then pull down here to reload.")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Addons")
        .toolbar {
            if model.usesWatcherAccount {
                ToolbarItem(placement: .primaryAction) {
                    if working { ProgressView() } else {
                        Button { link = ""; adding = true } label: { Image(systemName: "plus") }
                            .accessibilityLabel("Add an addon")
                    }
                }
            }
        }
        .alert("Add an Addon", isPresented: $adding) {
            TextField("https://…/manifest.json", text: $link)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
            Button("Add") { install() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Paste the addon's install link.")
        }
        .alert("Addons", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
        .refreshable { await model.refresh() }
        .overlay {
            if model.addons.isEmpty {
                if model.isRefreshing { ProgressView() } else {
                    EmptyStateView(symbol: "puzzlepiece.extension", title: "No addons",
                                   message: model.usesWatcherAccount ? "Tap + to add one." : "Your Stremio account has no addons yet.")
                }
            }
        }
    }

    private func install() {
        let text = link
        guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        working = true
        Task {
            do { try await model.installAddon(from: text) } catch { self.error = error.localizedDescription }
            working = false
        }
    }

    private func remove(_ addon: AddonDescriptor) {
        working = true
        Task {
            do { try await model.removeAddon(addon) } catch { self.error = error.localizedDescription }
            working = false
        }
    }

    private func capabilities(_ addon: AddonDescriptor) -> String {
        let names = addon.manifest.resources.map(\.name)
        var parts: [String] = []
        if !addon.manifest.catalogs.isEmpty { parts.append("Catalogs") }
        if names.contains("meta") { parts.append("Details") }
        if names.contains("stream") { parts.append("Streams") }
        if names.contains("subtitles") { parts.append("Subtitles") }
        return parts.joined(separator: " · ")
    }
}
