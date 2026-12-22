import SwiftUI
import UIKit
import CoreImage.CIFilterBuiltins

// MARK: - Sign in

/// Sign in by scanning a code with your phone (no typing with the remote), or with email and password.
struct TVSignInView: View {
    @Environment(AppModel.self) private var model
    @State private var code: StremioAPI.LinkCode?
    @State private var codeError: String?
    @State private var email = ""
    @State private var password = ""
    @State private var working = false
    @State private var error: String?
    @State private var mode: SignInMode = .create

    var body: some View {
        HStack(alignment: .center, spacing: 140) {
            VStack(spacing: 28) {
                HStack(spacing: 18) {
                    Image(systemName: "play.circle.fill").font(.system(size: 64)).foregroundStyle(Theme.accent)
                    Text("Watcher").font(.system(size: 72, weight: .heavy))
                }
                let old = model.signedOutProfile.flatMap { mode == $0.signInMode ? $0 : nil }
                if mode == .stremio {
                    if let old { Text(old.sessionEnded).font(.callout).multilineTextAlignment(.center) }
                    stremioCode
                } else {
                    Text(old?.sessionEnded ?? (mode == .create ? "All you need is an email and a password." : "Welcome back."))
                        .font(.watcher(.title3, .semibold))
                        .multilineTextAlignment(.center)
                    Text("My List, Continue Watching and your progress follow your Watcher account to every device. Tip: type with your iPhone when the keyboard appears.")
                        .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                }
            }
            .frame(width: 640)

            VStack(alignment: .leading, spacing: 24) {
                Picker("Account", selection: $mode) {
                    Text("Create Account").tag(SignInMode.create)
                    Text("Sign In").tag(SignInMode.signIn)
                    Text("Stremio").tag(SignInMode.stremio)
                }
                .pickerStyle(.segmented)
                .onChange(of: mode) { error = nil }
                Text(mode == .stremio ? "Or sign in to Stremio with email" : mode == .create ? "Create your Watcher account" : "Sign in to Watcher")
                    .font(.watcher(.title3, .semibold))
                TextField("Email", text: $email)
                    .textContentType(.username)
                    .keyboardType(.emailAddress)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                SecureField(mode == .create ? "Password (at least 8 characters)" : "Password", text: $password)
                    .textContentType(mode == .create ? .newPassword : .password)
                if let error {
                    Text(error).font(.callout).foregroundStyle(.red)
                }
                Button {
                    Task { await signIn() }
                } label: {
                    Group {
                        if working { ProgressView() } else { Text(mode == .create ? "Create Account" : "Sign In") }
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(working || email.isEmpty || (mode == .create ? password.count < 8 : password.isEmpty))
                Text(mode == .stremio ? "Your addons, library and Continue Watching come with you."
                                      : "No Stremio account needed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(width: 620)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            LinearGradient(colors: [Color(red: 0.13, green: 0.09, blue: 0.27), Theme.background],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
        .onAppear {
            // Signed in before: straight to signing in again, with the email filled in.
            guard let old = model.signedOutProfile else { return }
            mode = old.signInMode
            if email.isEmpty { email = old.email ?? "" }
        }
        .task(id: mode == .stremio) {
            if mode == .stremio { await runLinkCode() }
        }
    }

    @ViewBuilder private var stremioCode: some View {
                Text("Scan with your phone to sign in")
                    .font(.watcher(.title3, .semibold))

                Group {
                    if let code {
                        let target = code.link?.absoluteString ?? "https://link.stremio.com"
                        if let qr = QRCode.image(for: target) {
                            Image(uiImage: qr)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 340, height: 340)
                                .padding(22)
                                .background(.white, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
                        }
                    } else if let codeError {
                        Text(codeError).foregroundStyle(.red).frame(width: 384, height: 384)
                    } else {
                        ProgressView().frame(width: 384, height: 384)
                    }
                }

                if let code {
                    VStack(spacing: 8) {
                        Text("or go to \(code.link?.host() ?? "link.stremio.com") and enter")
                            .font(.callout).foregroundStyle(.secondary)
                        Text(code.code)
                            .font(.system(size: 56, weight: .heavy, design: .monospaced))
                            .kerning(8)
                    }
                }
    }

    private func signIn() async {
        guard !working, !email.isEmpty, !password.isEmpty, mode != .create || password.count >= 8 else { return }
        working = true
        error = nil
        do {
            let address = email.trimmingCharacters(in: .whitespaces)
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

    /// Shows a link code and waits for it to be approved on another device. Codes expire, so a new one replaces it after 5 minutes.
    private func runLinkCode() async {
        // The profile this sign-in is for, fixed now in case another one becomes active meanwhile.
        let ticket = model.beginSignIn()
        while !Task.isCancelled && !model.isSignedIn {
            do {
                let created = try await StremioAPI.createLinkCode()
                code = created
                codeError = nil
                guard let key = try await StremioAPI.approval(of: created) else { continue }
                try await model.signIn(linkAuthKey: key, ticket: ticket)
                return
            } catch is CancellationError {
                return
            } catch {
                code = nil
                codeError = "Couldn't get a sign-in code. Check the Apple TV's internet connection."
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }
}

enum QRCode {
    static func image(for string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 12, y: 12)),
              let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}

// MARK: - Settings

struct TVSettingsView: View {
    @Environment(AppModel.self) private var model
    @State private var confirmSignOut = false

    var body: some View {
        HStack(alignment: .top, spacing: 80) {
            VStack(alignment: .leading, spacing: 20) {
                if let profile = model.activeProfile {
                    ProfileAvatar(avatar: profile.avatar, size: 160)
                    Text(profile.name).font(.watcher(.title))
                }
                Text(model.email ?? (model.usesWatcherAccount ? "Watcher account" : "Stremio account"))
                    .font(.callout).foregroundStyle(.secondary)
                Text(AppInfo.versionLine)
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .frame(width: 520)
            .padding(.top, 60)

            Form {
                Section {
                    Button("Switch Profile") { model.choosingProfile = true }
                }
                BasicWatchOptions()
                Section {
                    NavigationLink("Advanced", value: TVRoute.advancedSettings)
                }
                Section {
                    Button("Sign Out", role: .destructive) { confirmSignOut = true }
                }
                Section {
                    NavigationLink("About Watcher", value: TVRoute.about)
                } footer: {
                    Text("Recommendations use TMDB. Press and hold a title and choose Not Interested to stop seeing it.")
                }
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .confirmationDialog("Sign out and remove \(model.activeProfile?.name ?? "this profile")?",
                            isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button("Sign Out", role: .destructive) { model.signOut() }
        }
    }
}

/// Player, stream and addon details most people never need.
struct TVAdvancedSettingsView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Pref.engine) private var engine = PlayerEngine.automatic.rawValue
    @AppStorage(Pref.hardwareDecoding) private var hwdec = true
    @AppStorage(Pref.skipSeconds) private var skip = 10
    @AppStorage(Pref.audioLanguages) private var alang = "en,eng"
    @AppStorage(Pref.subtitleLanguages) private var slang = "en,eng"
    @AppStorage(Pref.syncProgress) private var sync = true
    @AppStorage(Pref.resumeAutomatically) private var resume = true
    @AppStorage(Pref.onlyWorkingStreams) private var onlyWorking = true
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
            } header: {
                Text("Player")
            } footer: {
                Text((PlayerEngine(rawValue: engine) ?? .automatic).detail)
            }

            Section {
                LabeledContent("Audio Languages") {
                    TextField("en,eng", text: $alang)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                }
                LabeledContent("Subtitle Languages") {
                    TextField("en,eng", text: $slang)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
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
                ForEach(model.addons) { addon in
                    LabeledContent(addon.manifest.name, value: addon.manifest.version.isEmpty ? "" : "v\(addon.manifest.version)")
                }
                Button("Reload Addons and Library") {
                    Task { await model.refresh() }
                }
            } header: {
                Text("Addons")
            } footer: {
                Text(model.usesWatcherAccount ? "Add or remove addons from Watcher on your phone or the web; they follow your account here." : "Install or remove addons in any Stremio app or at web.stremio.com.")
            }

            Section {
                NavigationLink("Browse All Catalogs", value: TVRoute.discover(type: nil))
            }
        }
        .background(Theme.background.ignoresSafeArea())
        .onAppear { badCount = BadStreams.count }
    }
}

