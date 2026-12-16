import SwiftUI
import Observation

/// The poster that has focus right now, so a page can show its summary.
@MainActor
@Observable
final class TVFocus {
    static let shared = TVFocus()
    var meta: MetaItem?
}

/// A bar along the bottom of grid pages with the focused title's name, year, genres and summary,
/// like the Apple TV app's info line.
struct TVFocusSummaryBar: View {
    @Environment(AppModel.self) private var model
    private let focus = TVFocus.shared
    private let details = TitleDetails.shared

    var body: some View {
        if let base = focus.meta {
            let meta = details.enriched(base)
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline, spacing: 24) {
                    Text(meta.name)
                        .font(.watcher(.title3))
                        .lineLimit(1)
                    let line = TVText.metaLine(meta)
                    if !line.isEmpty {
                        Text(line).font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                    }
                    // The meta line already names the first genre.
                    if meta.genres.count > 1 {
                        Text(meta.genres.dropFirst().prefix(2).joined(separator: "  ·  "))
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Group {
                    if let summary = details.summary(for: meta) {
                        Text(summary)
                    } else if details.isLookingUp(base) {
                        Text("Loading summary…")
                    } else {
                        Text("No summary available.")
                    }
                }
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2, reservesSpace: true)
                .frame(maxWidth: 1500, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 40)
            .padding(.vertical, 22)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
            .padding(.bottom, 10)
            .animation(.easeInOut(duration: 0.2), value: meta.id)
            .task(id: base.id) {
                // Let focus settle so fast scrolling doesn't look up every poster it passes.
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await details.ensure(base, addons: model.addons)
            }
        }
    }
}

extension View {
    /// Shows the focused poster's summary in a bar along the bottom.
    func tvFocusSummary() -> some View {
        safeAreaInset(edge: .bottom, spacing: 0) { TVFocusSummaryBar() }
            .onDisappear { TVFocus.shared.meta = nil }
    }
}
