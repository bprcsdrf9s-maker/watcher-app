import SwiftUI

// MARK: - Cast & Crew row

/// A title's cast and directors as round photos; each opens that person's page.
struct CastRow: View {
    let people: [Person]
    @Environment(\.sizing) private var sizing

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            RowHeader(title: "Cast & Crew").padding(.horizontal, sizing.hPad)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: sizing.regular ? 18 : 12) {
                    ForEach(people) { person in
                        NavigationLink(value: Route.person(person)) {
                            PersonBubble(person: person, size: sizing.regular ? 96 : 76)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, sizing.hPad)
            }
            .scrollClipDisabled()
        }
    }
}

struct PersonBubble: View {
    let person: Person
    let size: CGFloat

    var body: some View {
        VStack(spacing: 6) {
            PersonPhoto(url: person.photo, initials: person.initials)
                .frame(width: size, height: size)
            Text(person.name)
                .font(.caption.weight(.semibold))
                .lineLimit(2)
                .multilineTextAlignment(.center)
            if let role = person.role, !role.isEmpty {
                Text(role)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(width: size + 14)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// A round headshot, or initials when there's no photo.
struct PersonPhoto: View {
    let url: URL?
    let initials: String

    var body: some View {
        Circle()
            .fill(LinearGradient(colors: [Color(white: 0.22), Color(white: 0.12)], startPoint: .top, endPoint: .bottom))
            .overlay {
                Text(initials)
                    .font(.watcher(.title3, .semibold))
                    .foregroundStyle(.secondary)
            }
            .overlay {
                if let url {
                    // Headshots are framed from the top so faces aren't cut off.
                    CachedImage(url: url, maxPixel: 480) {
                        $0.resizable().aspectRatio(contentMode: .fill)
                    } placeholder: {
                        Color.clear
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                }
            }
            .clipShape(Circle())
            .overlay(Circle().strokeBorder(.white.opacity(0.08), lineWidth: 1))
    }
}

// MARK: - Person page

/// Someone's photo and bio, then everything they've starred in or directed.
struct PersonView: View {
    let person: Person

    @Environment(\.sizing) private var sizing
    @Environment(AppModel.self) private var model

    @State private var film: Filmography?
    @State private var loaded = false
    /// It couldn't be looked up just now.
    @State private var failed = false
    @State private var showFullBio = false
    @State private var section: CreditTab = .acting

    enum CreditTab: String, CaseIterable { case acting = "Acting", directing = "Directing" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                header
                if let film {
                    if !film.knownFor.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            RowHeader(title: "Known For").padding(.horizontal, sizing.hPad)
                            PosterRow(items: film.knownFor.map(\.meta))
                        }
                    }
                    credits(film)
                } else if failed {
                    EmptyStateView(symbol: "wifi.exclamationmark", title: "Couldn't load",
                                   message: "Check your connection and try again.",
                                   actionTitle: "Try Again") { Task { await load() } }
                } else if loaded {
                    Label("Couldn't find this person's movies and shows.", systemImage: "person.crop.circle.badge.questionmark")
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, sizing.hPad)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity)
                        .padding(.top, 30)
                }
            }
            .padding(.top, 16)
            .padding(.bottom, 40)
        }
        .background(Theme.background)
        .navigationTitle(film?.bio.name.isEmpty == false ? film!.bio.name : person.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Connectivity.shared.offline) { await load() }
    }

    private func load() async {
        guard !loaded else { return }
        failed = false
        do {
            film = try await People.shared.filmography(for: person)
            if let film, film.acting.isEmpty, !film.directing.isEmpty { section = .directing }
            if person.isDirector, let film, !film.directing.isEmpty { section = .directing }
            loaded = true
        } catch {
            // (Left mid-load: it loads when the page is back.)
            if !Task.isCancelled { failed = true }
        }
    }

    // MARK: Header

    private var bio: PersonBio? { film?.bio }

    private var header: some View {
        HStack(alignment: .top, spacing: sizing.regular ? 24 : 16) {
            PersonPhoto(url: bio?.photo ?? person.photo, initials: person.initials)
                .frame(width: sizing.regular ? 160 : 110, height: sizing.regular ? 160 : 110)

            VStack(alignment: .leading, spacing: 8) {
                Text(bio.map { $0.name.isEmpty ? person.name : $0.name } ?? person.name)
                    .font(sizing.regular ? .largeTitle.weight(.heavy) : .title.weight(.heavy))
                    .lineLimit(2)
                if let tagline = bio?.tagline {
                    Text(tagline).font(.subheadline).foregroundStyle(.secondary)
                }
                if let life = bio?.lifeLine {
                    Text(life).font(.footnote).foregroundStyle(.secondary)
                }
                if let text = bio?.biography {
                    Text(text)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(showFullBio ? nil : 4)
                        .onTapGesture { withAnimation { showFullBio.toggle() } }
                        .padding(.top, 4)
                    if text.count > 220 {
                        Button(showFullBio ? "Less" : "More") { withAnimation { showFullBio.toggle() } }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: 900, alignment: .leading)
        .padding(.horizontal, sizing.hPad)
    }

    // MARK: Credits

    @ViewBuilder
    private func credits(_ film: Filmography) -> some View {
        let hasBoth = !film.acting.isEmpty && !film.directing.isEmpty
        let list = section == .acting ? film.acting : film.directing
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(hasBoth ? "Filmography" : (film.directing.isEmpty ? "Acting" : "Directing"))
                    .font(.watcher(.title3, .semibold))
                Spacer()
                Text("\(list.count) titles").font(.subheadline).foregroundStyle(.secondary)
            }
            if hasBoth {
                Picker("Credits", selection: $section) {
                    ForEach(CreditTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 320)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10, alignment: .top),
                                     count: sizing.gridColumns),
                      alignment: .leading, spacing: 18) {
                ForEach(list) { credit in
                    NavigationLink(value: Route.poster(credit.meta)) {
                        VStack(alignment: .leading, spacing: 5) {
                            PosterCard(meta: credit.meta)
                            Text(credit.meta.name)
                                .font(.caption.weight(.semibold))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Text(caption(credit))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .titlePreviewMenu(credit.meta, model: model)
                }
            }
        }
        .padding(.horizontal, sizing.hPad)
    }

    private func caption(_ c: Credit) -> String {
        var parts: [String] = []
        if let y = c.year { parts.append(String(y)) }
        if c.meta.type == "series" { parts.append("TV") }
        if c.acted && c.directed { parts.append("Actor & Director") }
        return parts.joined(separator: " · ")
    }
}
