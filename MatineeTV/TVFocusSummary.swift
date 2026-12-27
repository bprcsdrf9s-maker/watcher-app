import SwiftUI
import UIKit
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

// MARK: - Keeping the highlight on screen

extension View {
    /// For Search's scroll view. The grid builds its rows as they come near the screen, and the keyboard above
    /// it can't take the highlight while the page is moving. So pressing up quickly found nothing to land on but
    /// the tab bar, which had scrolled off the top, and the highlight was lost. This keeps the tab bar from
    /// taking it until the page stops or is back at the top: the highlight waits on the row it reached. Back
    /// still goes to the tab bar. (Pages with buttons above their grid don't need this.)
    func tvKeepsHighlightOnScreen() -> some View { modifier(TVKeepsHighlight()) }
}

private struct TVKeepsHighlight: ViewModifier {
    @State private var moving = false
    /// Scrolled far enough that the tab bar has left the screen.
    @State private var away = false

    func body(content: Content) -> some View {
        content
            .onScrollPhaseChange { _, phase in moving = phase.isScrolling }
            .onScrollGeometryChange(for: Bool.self, of: { $0.contentOffset.y + $0.contentInsets.top > 60 }) { _, now in
                away = now
            }
            .background { TVTabBarLock(locked: moving && away) }
    }
}

/// While `locked`, the tab bar can't be moved to. It's always given back when the page goes away.
private struct TVTabBarLock: UIViewRepresentable {
    let locked: Bool

    func makeUIView(context: Context) -> LockView { LockView() }
    func updateUIView(_ view: LockView, context: Context) { view.locked = locked }
    static func dismantleUIView(_ view: LockView, coordinator: ()) { view.locked = false }

    final class LockView: UIView {
        private weak var bar: UITabBar?

        var locked = false {
            didSet {
                guard locked != oldValue else { return }
                if locked { lock() } else { unlock() }
            }
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil { unlock() }
        }

        private func lock() {
            guard let window, let bar = Self.tabBar(in: window) else { return }
            // Already there (Back was pressed, and the page is on its way to the top): leave it be.
            let focused = UIFocusSystem.focusSystem(for: window)?.focusedItem as? UIView
            if let focused, focused.isDescendant(of: bar) { return }
            bar.isUserInteractionEnabled = false
            self.bar = bar
        }

        private func unlock() {
            bar?.isUserInteractionEnabled = true
            bar = nil
        }

        private static func tabBar(in view: UIView) -> UITabBar? {
            if let bar = view as? UITabBar { return bar }
            for child in view.subviews {
                if let bar = tabBar(in: child) { return bar }
            }
            return nil
        }
    }
}
