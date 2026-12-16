import SwiftUI

/// What's New: shown once after an update, and any time from About.
struct WhatsNewView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 26) {
                VStack(alignment: .leading, spacing: 8) {
                    WatcherMark(size: 34)
                    Text("What's New in Watcher \(AppInfo.notesVersion)")
                        .font(.watcher(.largeTitle))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.top, 36)

                ForEach(AppInfo.notes) { note in
                    HStack(alignment: .top, spacing: 16) {
                        Image(systemName: note.symbol)
                            .font(.title2)
                            .foregroundStyle(Theme.accent)
                            .frame(width: 40)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(note.title).font(.headline)
                            Text(note.detail).font(.subheadline).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 24)
            .frame(maxWidth: 560, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .safeAreaInset(edge: .bottom) {
            Button {
                Haptics.tap()
                dismiss()
            } label: {
                Text("Continue")
                    .font(.headline)
                    .frame(maxWidth: 420, minHeight: 52)
                    .foregroundStyle(Theme.onAccent)
                    .background(Theme.accent, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 12)
            .background(Theme.background.opacity(0.95))
        }
        .background(Theme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .onDisappear { AppInfo.markWhatsNewSeen() }
    }
}

/// Profile → About Watcher: the icon, version, What's New, credits and privacy.
struct AboutView: View {
    @State private var showingNotes = false

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Image("AboutIcon")
                        .resizable()
                        .scaledToFit()
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .shadow(color: .black.opacity(0.4), radius: 10, y: 4)
                        .accessibilityHidden(true)
                    Text("Watcher").font(.watcher(.title))
                    Text(AppInfo.versionLine).font(.subheadline).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .listRowBackground(Color.clear)
            }

            Section {
                Button("What's New in \(AppInfo.notesVersion)") { showingNotes = true }
            }

            Section("Credits") {
                ForEach(AppInfo.credits, id: \.title) { credit in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(credit.title).font(.subheadline.weight(.semibold))
                        Text(credit.detail).font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }
                TMDBAttribution()
            }

            Section("Privacy") {
                Text(AppInfo.privacy).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showingNotes) { WhatsNewView() }
    }
}
