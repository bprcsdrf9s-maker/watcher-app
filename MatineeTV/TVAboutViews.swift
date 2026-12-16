import SwiftUI

/// What's New on Apple TV: shown once after an update, and any time from About.
struct TVWhatsNewView: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        HStack(alignment: .top, spacing: 100) {
            VStack(alignment: .leading, spacing: 24) {
                WatcherMark(size: 90)
                Text("What's New in Watcher \(AppInfo.notesVersion)")
                    .font(.watcher(.title))
                Button("Continue") { dismiss() }
                    .padding(.top, 30)
            }
            .frame(width: 560, alignment: .leading)

            VStack(alignment: .leading, spacing: 40) {
                ForEach(AppInfo.notes) { note in
                    HStack(alignment: .top, spacing: 28) {
                        Image(systemName: note.symbol)
                            .font(.system(size: 44))
                            .foregroundStyle(Theme.accent)
                            .frame(width: 70)
                        VStack(alignment: .leading, spacing: 8) {
                            Text(note.title).font(.headline)
                            Text(note.detail).font(.callout).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, 120)
        .padding(.vertical, 90)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.background.ignoresSafeArea())
        .onDisappear { AppInfo.markWhatsNewSeen() }
    }
}

/// Profile → About Watcher on Apple TV.
struct TVAboutView: View {
    @State private var showingNotes = false

    var body: some View {
        HStack(alignment: .top, spacing: 90) {
            VStack(alignment: .leading, spacing: 22) {
                Image("AboutIcon")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 400, height: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                    .shadow(color: .black.opacity(0.4), radius: 16, y: 8)
                    .accessibilityHidden(true)
                Text("Watcher").font(.watcher(.title))
                Text(AppInfo.versionLine).font(.callout).foregroundStyle(.secondary)
            }
            .frame(width: 480, alignment: .leading)
            .padding(.top, 40)

            Form {
                Section {
                    Button("What's New in \(AppInfo.notesVersion)") { showingNotes = true }
                }
                Section("Credits") {
                    ForEach(AppInfo.credits, id: \.title) { credit in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(credit.title).font(.headline)
                            Text(credit.detail).font(.callout).foregroundStyle(.secondary)
                        }
                        .focusable()
                    }
                    TMDBAttribution().focusable()
                }
                Section("Privacy") {
                    Text(AppInfo.privacy).font(.callout).foregroundStyle(.secondary).focusable()
                }
            }
        }
        .padding(.horizontal, 90)
        .background(Theme.background.ignoresSafeArea())
        .fullScreenCover(isPresented: $showingNotes) { TVWhatsNewView() }
    }
}
