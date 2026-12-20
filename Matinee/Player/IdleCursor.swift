import UIKit

/// On the Mac, the mouse pointer goes away when it's left still over the video for 8 seconds, and comes back
/// as soon as the mouse moves. It's the Mac's own "hidden until the mouse moves" (NSCursor), so it reappears
/// by itself on the first movement, even outside Watcher's window. Does nothing on iPhone, iPad and Apple TV.
@MainActor
final class IdleCursor: NSObject {
    static let delay: TimeInterval = 8

    #if targetEnvironment(macCatalyst)
    private weak var view: UIView?
    private var hover: UIHoverGestureRecognizer?
    private var timer: Timer?
    private var lastMove = Date()
    private var hidden = false
    #endif

    /// Starts watching the pointer over this view (the player's).
    func attach(to view: UIView) {
        #if targetEnvironment(macCatalyst)
        self.view = view
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(moved))
        hover.delegate = self
        view.addGestureRecognizer(hover)
        self.hover = hover
        lastMove = Date()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        #endif
    }

    /// The player is closing: the pointer is shown again and nothing more is watched.
    func detach() {
        #if targetEnvironment(macCatalyst)
        timer?.invalidate()
        timer = nil
        if let hover { hover.view?.removeGestureRecognizer(hover) }
        hover = nil
        if hidden { Self.setHiddenUntilMouseMoves(false) }
        hidden = false
        #endif
    }

    #if targetEnvironment(macCatalyst)
    @objc private func moved(_ recognizer: UIHoverGestureRecognizer) {
        // Any movement (or the pointer coming back into the window) starts the 8 seconds over. The Mac has
        // already shown the pointer again by then.
        lastMove = Date()
        hidden = false
    }

    private func check() {
        guard !hidden, let view, view.window?.isKeyWindow == true, UIApplication.shared.applicationState == .active,
              let hover, hover.state == .began || hover.state == .changed,   // the pointer is over the video
              Date().timeIntervalSince(lastMove) >= Self.delay else { return }
        hidden = true
        Self.setHiddenUntilMouseMoves(true)
    }

    /// +[NSCursor setHiddenUntilMouseMoves:]. AppKit isn't importable from a Catalyst app, so it's called
    /// through the Objective-C runtime; if it's ever missing, the pointer simply stays.
    private static func setHiddenUntilMouseMoves(_ hide: Bool) {
        let selector = NSSelectorFromString("setHiddenUntilMouseMoves:")
        guard let cursor = NSClassFromString("NSCursor"), let method = class_getClassMethod(cursor, selector) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, ObjCBool) -> Void
        let set = unsafeBitCast(method_getImplementation(method), to: Setter.self)
        set(cursor as AnyObject, selector, ObjCBool(hide))
    }
    #endif
}

#if targetEnvironment(macCatalyst)
extension IdleCursor: UIGestureRecognizerDelegate {
    /// Only watches: never gets in the way of the controls' own pointer handling.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
}
#endif
