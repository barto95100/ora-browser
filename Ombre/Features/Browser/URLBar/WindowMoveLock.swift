import AppKit
import SwiftUI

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

/// The area where the window is kept from moving: locked while the pointer
/// is over it, freed when it leaves, when the view goes and when the window
/// is no longer key (the pointer may then leave unseen: another app,
/// Mission Control). Locked again when the window is key again with the
/// pointer still over it (no new hover comes then).
struct WindowMoveLockArea: ViewModifier {
    let lock: WindowMoveLock
    let window: NSWindow?
    @State private var isOver = false

    func body(content: Content) -> some View {
        content
            .onHover { isOver in
                self.isOver = isOver
                if isOver { lock.lock(window) } else { lock.unlock() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                if let window, note.object as? NSWindow === window { lock.unlock() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                if let window, note.object as? NSWindow === window, isOver { lock.lock(window) }
            }
            .onDisappear {
                isOver = false
                lock.unlock()
            }
    }
}
