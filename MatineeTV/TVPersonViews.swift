import SwiftUI

// MARK: - Cast & Crew row

/// A title's cast and directors as round photos, like the Apple TV app.
struct TVCastRow: View {
    let people: [Person]

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Cast & Crew")
                .font(.watcher(.title3, .semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 40) {
                    ForEach(people) { person in
                        NavigationLink(value: TVRoute.person(person)) {
                            TVPersonBubble(person: person)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 36)
            }
            .scrollClipDisabled()
        }
        .focusSection()
    }
}

struct TVPersonBubble: View {
    let person: Person
    var size: CGFloat = 190

    @Environment(\.isFocused) private var focused

    var body: some View {
        VStack(spacing: 14) {
            TVPersonPhoto(url: person.photo, initials: person.initials)
                .frame(width: size, height: size)
                .overlay(Circle().strokeBorder(.white.opacity(focused ? 0.9 : 0), lineWidth: 4))
                .shadow(color: .black.opacity(focused ? 0.5 : 0), radius: 18, y: 10)
                .scaleEffect(focused ? 1.12 : 1)
            VStack(spacing: 4) {
                Text(person.name)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(focused ? .primary : .secondary)
                    .lineLimit(2)
                if let role = person.role, !role.isEmpty {
                    Text(role)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .multilineTextAlignment(.center)
            .offset(y: focused ? 10 : 0)
        }
        .frame(width: size + 30)
        .animation(.easeOut(duration: 0.18), value: focused)
        .accessibilityElement(children: .combine)
    }
}

/// A round headshot, or initials when there's no photo.
struct TVPersonPhoto: View {
    let url: URL?
    let initials: String

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(white: 0.24), Color(white: 0.12)], startPoint: .top, endPoint: .bottom))
            .overlay {
                Text(initials)
                    .font(.watcher(.title, .semibold))
                    .foregroundStyle(.secondary)
            }
            .overlay {
                if let url {
                    CachedImage(url: url, maxPixel: 320) {
                        $0.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        Color.clear
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .clipShape(Circle())
    }
}

// MARK: - Person page

/// Someone's photo and bio, then rows of what they're known for, acted in and directed.
struct TVPersonView: View {
    let person: Person

    @State private var film: Filmography?
    @State private var loaded = false
    /// It couldn't be looked up just now.
    @State private var failed = false
    @State private var showBio = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                header
                if let film {
                    if !film.knownFor.isEmpty {
                        TVPosterRow(title: "Known For", items: film.knownFor.map(\.meta))
                    }
                    if !film.acting.isEmpty {
                        TVPosterRow(title: "Acting · \(film.acting.count)", items: film.acting.map(\.meta))
                    }
                    if !film.directing.isEmpty {
                        TVPosterRow(title: "Directing · \(film.directing.count)", items: film.directing.map(\.meta))
                    }
                } else if failed {
                    EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load",
                                   message: "Check your connection and try again.",
                                   actionTitle: "Try Again") { Task { await load() } }
                        .focusSection()
                } else if loaded {
                    Label("Couldn't find this person's movies and shows.", systemImage: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            }
            .padding(.bottom, 80)
        }
        .background { TVBackdrop(meta: film?.knownFor.first?.meta, dim: 0.75) }
        .task(id: Connectivity.shared.offline) { await load() }
    }

    private func load() async {
        guard !loaded else { return }
        failed = false
        do {
            film = try await People.shared.filmography(for: person)
            loaded = true
        } catch {
            // (Left mid-load: it loads when the page is back.)
            if !Task.isCancelled { failed = true }
        }
    }

    private var bio: PersonBio? { film?.bio }

    private var header: some View {
        HStack(alignment: .top, spacing: 50) {
            TVPersonPhoto(url: bio?.photo ?? person.photo, initials: person.initials)
                .frame(width: 300, height: 300)

            VStack(alignment: .leading, spacing: 14) {
                Text(bio.map { $0.name.isEmpty ? person.name : $0.name } ?? person.name)
                    .font(.system(size: 64, weight: .heavy))
                    .lineLimit(2)
                if let tagline = bio?.tagline {
                    Text(tagline).font(.callout.weight(.medium)).foregroundStyle(.secondary)
                }
                if let life = bio?.lifeLine {
                    Text(life).font(.callout).foregroundStyle(.secondary)
                }
                if let text = bio?.biography {
                    // Select the bio to read all of it.
                    Button { showBio = true } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(text)
                                .font(.callout)
                                .lineLimit(4)
                                .multilineTextAlignment(.leading)
                            if text.count > 260 {
                                Text("MORE").font(.caption.weight(.bold)).foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: 1100, alignment: .leading)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .sheet(isPresented: $showBio) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 24) {
                                Text(bio?.name ?? person.name).font(.watcher(.title2))
                                Text(text).font(.body)
                            }
                            .frame(maxWidth: 1200, alignment: .leading)
                            .padding(60)
                            .focusable()
                        }
                    }
                }
            }
        }
        .padding(.top, 40)
        .focusSection()
    }
}
