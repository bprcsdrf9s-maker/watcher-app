import SwiftUI

/// The card shown when you press and hold a poster: art, the year and genres, and the summary.
struct TitlePreview: View {
    let meta: MetaItem
    let addons: [AddonDescriptor]

    private let details = TitleDetails.shared

    var body: some View {
        let m = details.enriched(meta)
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: 176)
                .overlay { RemoteImage(url: m.backdrop ?? m.poster, fallback: m.poster) }
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    if case .art(let logo) = TitleArt.shared.choice(for: m) {
                        RemoteImage(url: logo, contentMode: .fit)
                            .frame(maxWidth: 200, maxHeight: 60, alignment: .leading)
                            .shadow(color: .black.opacity(0.6), radius: 6)
                            .padding(12)
                    }
                }

            VStack(alignment: .leading, spacing: 8) {
                Text(m.name)
                    .font(.headline)
                    .lineLimit(2)
                let line = HeroArt.metaLine(m)
                if !line.isEmpty {
                    Text(line).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                }
                if let summary = details.summary(for: m) {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(10)
                        .fixedSize(horizontal: false, vertical: true)
                } else if details.isLookingUp(meta) {
                    ProgressView().frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4)
                } else {
                    Text("No summary available.")
                        .font(.subheadline).foregroundStyle(.tertiary)
                }
            }
            .padding(14)
        }
        .frame(width: 320, alignment: .leading)
        .background(Theme.background)
        .task { await details.ensure(meta, addons: addons) }
        .task(id: "\(m.logo?.absoluteString ?? "")|\(m.shownName)") { await TitleArt.shared.check(m) }
    }
}

extension View {
    /// Press and hold for the title's summary, with Details and Add to Library. `extra` adds more actions.
    func titlePreviewMenu<Extra: View>(_ meta: MetaItem, model: AppModel, showsLibraryToggle: Bool = true,
                                       @ViewBuilder extra: () -> Extra) -> some View {
        let extraItems = extra()
        return contextMenu {
            NavigationLink(value: Route.meta(meta)) {
                Label("Details", systemImage: "info.circle")
            }
            if showsLibraryToggle {
                let saved = model.entry(for: meta.id)?.isInLibrary == true
                Button {
                    model.toggleLibrary(LibrarySeed(meta))
                } label: {
                    Label(saved ? "Remove from My List" : "Add to My List", systemImage: saved ? "checkmark" : "plus")
                }
            }
            extraItems
        } preview: {
            TitlePreview(meta: meta, addons: model.addons)
        }
    }

    func titlePreviewMenu(_ meta: MetaItem, model: AppModel) -> some View {
        titlePreviewMenu(meta, model: model) { EmptyView() }
    }
}
