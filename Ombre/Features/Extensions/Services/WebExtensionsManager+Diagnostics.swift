import AppKit
@preconcurrency import WebKit

/// What the journal ("Extensions") says about the extensions: their errors,
/// and the windows they are told about.
@available(macOS 15.4, *)
extension WebExtensionsManager {
    func logErrors(of context: WKWebExtensionContext?) {
        guard let context else { return }
        let name = context.webExtension.displayName ?? context.uniqueIdentifier
        for error in context.errors {
            logger.error("\(name, privacy: .public) error: \(error.localizedDescription, privacy: .public)")
        }
        recoverFromSignatureFailure(of: context, name: name)
    }

    /// Only the context running now (not one already replaced), and later:
    /// never unloaded from inside WebKit's notification, while it still loads
    /// the popup's files; and a moment for an app being updated to finish.
    private func recoverFromSignatureFailure(of context: WKWebExtensionContext, name: String) {
        let id = context.uniqueIdentifier
        guard installed.first(where: { $0.id == id })?.context === context,
              ExtensionSignatureRecovery.shouldReload(id, errors: context.errors)
        else { return }
        Task { @MainActor in
            try? await Task.sleep(for: ExtensionSignatureRecovery.delay)
            guard installed.first(where: { $0.id == id })?.context === context else { return }
            logger.notice("\(name, privacy: .public) reloaded: its files failed their code signature check")
            // Its popup, an empty bubble, goes with it: the next click opens a new one.
            context.action(for: nil)?.closePopup()
            reload(id: id)
        }
    }

    /// A window told to the extensions, or taken back: never its tabs.
    func logWindow(_ window: ExtensionWindow, opened: Bool) {
        let number = window.window?.windowNumber ?? 0
        let kind = window.isPrivateWindow ? "private window" : "window" // not shown
        let change = opened ? "Announced" : "Removed" // not shown
        let direction = opened ? "to" : "from" // not shown
        logger.notice("""
        \(change, privacy: .public) \(kind, privacy: .public) \(number, privacy: .public) \
        \(direction, privacy: .public) the extensions: \(self.windows.count, privacy: .public) known
        """)
    }
}

/// An app's Safari extension whose files fail their code signature check
/// (WebKit refuses them: its popup stays an empty bubble) is loaded again,
/// once per launch, as quitting and opening Ombre again did. Once: a package
/// really changed (its app being updated) isn't reloaded in a loop.
@available(macOS 15.4, *)
@MainActor
enum ExtensionSignatureRecovery {
    private static var reloaded: Set<String> = []
    static let delay: Duration = .seconds(2)

    static func shouldReload(_ id: String, errors: [any Error]) -> Bool {
        guard errors.contains(where: isSignatureFailure), !reloaded.contains(id) else { return false }
        reloaded.insert(id)
        return true
    }

    nonisolated static func isSignatureFailure(_ error: any Error) -> Bool {
        let error = error as NSError
        return error.domain == WKWebExtension.errorDomain
            && error.code == WKWebExtension.Error.Code.invalidResourceCodeSignature.rawValue
    }
}
