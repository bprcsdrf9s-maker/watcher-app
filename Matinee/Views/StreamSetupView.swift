import SwiftUI

/// Set Up Streaming: the one place a Watcher account gets its stream sources, shown after sign-up and
/// when Play has nothing to play from. Bring sources from a Stremio account, or add one by its link.
struct StreamSetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var email = ""
    @State private var password = ""
    @State private var link = ""
    @State private var importing = false
    @State private var adding = false
    @State private var error: String?
    @State private var addedMessage: String?

    private var busy: Bool { importing || adding }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 10) {
                        Image(systemName: model.hasStreamSources ? "checkmark.circle.fill" : "play.tv.fill")
                            .font(.system(size: 44))
                            .foregroundStyle(Theme.accent)
                            .contentTransition(.symbolEffect(.replace))
                        Text(model.hasStreamSources ? "You're Ready to Watch" : "Set Up Streaming")
                            .font(.watcher(.title2))
                        Text(model.hasStreamSources
                             ? (addedMessage ?? "Press Play on any movie or episode and Watcher picks the best stream for you.")
                             : "Watcher plays from the sources on your account. Add them once and every title starts with one tap, on all your devices.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                    .listRowBackground(Color.clear)
                }

                if model.hasStreamSources {
                    Section {
                        Button {
                            dismiss()
                        } label: {
                            Text("Start Watching").font(.headline).frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .listRowBackground(Color.clear)
                    }
                }

                Section {
                    TextField("Stremio email", text: $email)
                        .textContentType(.username)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Stremio password", text: $password)
                        .textContentType(.password)
                    Button {
                        importFromStremio()
                    } label: {
                        HStack {
                            Text("Copy My Add-ons")
                            Spacer()
                            if importing { ProgressView() }
                        }
                    }
                    .disabled(busy || email.trimmingCharacters(in: .whitespaces).isEmpty || password.isEmpty)
                } header: {
                    Text("Already Use Stremio?")
                } footer: {
                    Text("Watcher signs in once to copy your add-ons, then signs out of Stremio. Your password isn't saved. If you sign in to Stremio with Apple or Facebook, add each source by its link below.")
                }

                Section {
                    HStack {
                        TextField("https://…/manifest.json", text: $link)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        PasteButton(payloadType: String.self) { strings in
                            if let first = strings.first { link = first.trimmingCharacters(in: .whitespacesAndNewlines) }
                        }
                        .labelStyle(.iconOnly)
                        .buttonBorderShape(.capsule)
                    }
                    Button {
                        addLink()
                    } label: {
                        HStack {
                            Text("Add Source")
                            Spacer()
                            if adding { ProgressView() }
                        }
                    }
                    .disabled(busy || link.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text("Have a Source Link?")
                } footer: {
                    Text("Copy the install link from the source's website (it ends in manifest.json or starts with stremio://), then tap Paste.")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(model.hasStreamSources ? "Done" : "Not Now") { dismiss() }
                }
            }
            .alert("Couldn't Add Sources", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
            .animation(.default, value: model.hasStreamSources)
        }
        .interactiveDismissDisabled(busy)
    }

    private func importFromStremio() {
        let mail = email.trimmingCharacters(in: .whitespaces), pass = password
        importing = true
        Task {
            defer { importing = false }
            do {
                let added = try await model.importAddonsFromStremio(email: mail, password: pass)
                password = ""
                if added == 0 {
                    error = "Your Stremio account didn't have any add-ons that aren't already here."
                } else {
                    addedMessage = "Copied \(added) add-on\(added == 1 ? "" : "s") from Stremio. Press Play on anything and Watcher picks the best stream."
                    if !model.hasStreamSources {
                        error = "Copied \(added) add-on\(added == 1 ? "" : "s"), but none of them provide streams. Add a source by its link below."
                    }
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func addLink() {
        let text = link
        adding = true
        Task {
            defer { adding = false }
            do {
                try await model.installAddon(from: text)
                link = ""
                if model.hasStreamSources {
                    addedMessage = "Source added. Press Play on anything and Watcher picks the best stream."
                } else {
                    error = "That add-on was added, but it doesn't provide streams. It may add catalogs or subtitles instead."
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}
