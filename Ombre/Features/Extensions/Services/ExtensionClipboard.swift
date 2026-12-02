import AppKit

/// The clipboard for a Safari extension from an app. In Safari, Bitwarden
/// doesn't copy by itself: it asks its app (`copyToClipboard`), and reads the
/// clipboard back (`readFromClipboard`) to clear it after a delay, only if it
/// still holds what it copied. Ombre answers both, for these extensions only.
@MainActor
final class ExtensionClipboard {
    static let commands: Set<String> = ["copyToClipboard", "readFromClipboard"]
    /// Tells clipboard managers not to keep it (nspasteboard.org).
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    /// The Mac's clipboard (never in the tests: they use their own).
    static let general = ExtensionClipboard()

    private let pasteboard: NSPasteboard
    /// The clipboard's `changeCount` after each extension's last copy, by
    /// extension.
    private var copies: [String: Int] = [:]

    init(pasteboard: NSPasteboard = .general) {
        self.pasteboard = pasteboard
    }

    /// Only a Safari extension's app takes these messages.
    static func accepts(_ command: String, from record: ExtensionRecord?) -> Bool {
        guard commands.contains(command), case .safariApp = record?.source else { return false }
        return true
    }

    /// What to answer `command` from the extension `id`.
    func answer(_ command: String, data: Any?, from id: String) -> String? {
        switch command {
        case "copyToClipboard":
            guard let text = data as? String else { return nil }
            pasteboard.clearContents()
            pasteboard.setString(text, forType: .string)
            pasteboard.setData(Data(), forType: Self.concealedType)
            copies[id] = pasteboard.changeCount
            return nil
        case "readFromClipboard":
            return read(for: id)
        default:
            return nil
        }
    }

    /// Only what this extension copied, while it is still there: never
    /// what the user copied elsewhere (it then gets nothing, and doesn't
    /// clear the clipboard).
    private func read(for id: String) -> String? {
        guard let count = copies[id], count == pasteboard.changeCount else { return nil }
        return pasteboard.string(forType: .string)
    }
}
