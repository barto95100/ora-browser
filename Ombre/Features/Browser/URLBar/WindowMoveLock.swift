import AppKit

/// Keeps a window from being moved while the pointer is over the address
/// field, so that a drag there selects its text, like in Safari.
///
/// The address bar sits in the hidden title bar, where macOS moves the window
/// on a drag, even one starting on the field's text. It asks the window
/// before the press, so the lock is taken on hover. Around the field, the
/// window can be moved (and zoomed with a double click) as before.
@MainActor
final class WindowMoveLock {
    private weak var window: NSWindow?
    /// Whether the window could be moved before the lock, put back on unlock.
    private var wasMovable: Bool?

    var isLocked: Bool {
        wasMovable != nil
    }

    func lock(_ window: NSWindow?) {
        guard let window, self.window !== window || !isLocked else { return }
        unlock()
        self.window = window
        wasMovable = window.isMovable
        window.isMovable = false
    }

    func unlock() {
        if let wasMovable, let window {
            window.isMovable = wasMovable
        }
        wasMovable = nil
        window = nil
    }
}
