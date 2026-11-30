import AppKit

/// Keeps an extension's popup whole on its screen. WebKit sizes the popup
/// once its page laid out, after it showed: AppKit then grows it around its
/// button without moving it back on screen (Tampermonkey's, under a button
/// of the sidebar on the left, was cut in half). Each time it changes size
/// and leaves the screen, it is shown again at its button, once per size:
/// AppKit then places it whole, its arrow still on the button. One larger
/// than the screen is left as AppKit placed it.
@MainActor
final class PopoverScreenFit {
    private static var active: [ObjectIdentifier: PopoverScreenFit] = [:]

    private let key: ObjectIdentifier
    private weak var popover: NSPopover?
    private var placedSize: NSSize?
    private weak var anchor: NSView?
    private let rect: NSRect
    private let edge: NSRectEdge
    private var observers: [NSObjectProtocol] = []

    /// From now until it closes.
    static func keep(_ popover: NSPopover, relativeTo rect: NSRect, of anchor: NSView, edge: NSRectEdge) {
        active[ObjectIdentifier(popover)]?.stop()
        let fit = PopoverScreenFit(popover: popover, anchor: anchor, rect: rect, edge: edge)
        active[fit.key] = fit
        fit.start()
    }

    private init(popover: NSPopover, anchor: NSView, rect: NSRect, edge: NSRectEdge) {
        key = ObjectIdentifier(popover)
        self.popover = popover
        self.anchor = anchor
        self.rect = rect
        self.edge = edge
    }

    /// Whether `frame` (the popup's window) is whole inside `visible` (its
    /// screen, without the menu bar and Dock); a point of rounding is allowed.
    nonisolated static func isWhole(_ frame: NSRect, in visible: NSRect) -> Bool {
        visible.insetBy(dx: -1, dy: -1).contains(frame)
    }

    /// Whether to show it again: it leaves the screen, could fit on it, and
    /// wasn't placed again at this size already.
    nonisolated static func needsPlacing(_ frame: NSRect, in visible: NSRect, placedSize: NSSize?) -> Bool {
        !isWhole(frame, in: visible) && frame.width <= visible.width && frame.height <= visible.height
            && placedSize != frame.size
    }

    private func start() {
        guard let popover, let view = popover.contentViewController?.view else { return stop() }
        view.postsFrameChangedNotifications = true
        let center = NotificationCenter.default
        observers.append(center.addObserver(
            forName: NSView.frameDidChangeNotification, object: view, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        })
        observers.append(center.addObserver(
            forName: NSPopover.didCloseNotification, object: popover, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop() }
        })
        check()
    }

    private func check() {
        guard let popover, popover.isShown, let anchor, anchor.window != nil,
              let window = popover.contentViewController?.view.window,
              let visible = (window.screen ?? anchor.window?.screen)?.visibleFrame,
              Self.needsPlacing(window.frame, in: visible, placedSize: placedSize)
        else { return }
        placedSize = window.frame.size
        popover.show(relativeTo: rect, of: anchor, preferredEdge: edge)
    }

    private func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        if Self.active[key] === self { Self.active[key] = nil }
    }
}
