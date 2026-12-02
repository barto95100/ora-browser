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
        if ExtensionSignatureRecovery.shouldReload(context.uniqueIdentifier, errors: context.errors) {
            logger.notice("\(name, privacy: .public) reloaded: its files failed their code signature check")
            reload(id: context.uniqueIdentifier)
        }
    }

    /// A window told to the extensions, or taken back: never its tabs.
    func logWindow(_ window: ExtensionWindow, opened: Bool) {
        let number = window.window?.windowNumber ?? 0
        let kind = window.isPrivateWindow ? "private window" : "window"
        logger.notice("""
        \(opened ? "Announced" : "Removed", privacy: .public) \(kind, privacy: .public) \(number, privacy: .public) \
        to the extensions: \(self.windows.count, privacy: .public) known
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
