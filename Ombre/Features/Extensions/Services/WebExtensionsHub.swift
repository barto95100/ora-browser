import AppKit
@preconcurrency import WebKit
import Foundation

/// What the rest of Ombre tells the extensions, on any macOS: the calls do
/// nothing before macOS 15.4, where WebKit has no extensions. Called on the
/// main thread only (tabs, windows and pages live there).
@MainActor
enum WebExtensionsHub {
    static var isSupported: Bool {
        if #available(macOS 15.4, *) { return true }
        return false
    }

    /// The password manager extensions installed and enabled: their id and short name.
    static var passwordManagerExtensions: [(id: String, name: String)] {
        guard #available(macOS 15.4, *) else { return [] }
        return WebExtensionsManager.shared.installed
            // Not one that failed to load (its app removed, another signature).
            .filter {
                $0.record.isEnabled && $0.loadError == nil && PasswordManagerExtensionOffer
                    .isPasswordManager($0.record.name)
            }
            .map { ($0.record.id, $0.record.displayShortName) }
    }

    /// At launch, before the first page: pages get the extension controller.
    static func start() {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.start()
        }
    }

    /// A browser window; a private one shows only to the extensions allowed
    /// in private browsing.
    static func registerWindow(_ window: NSWindow, tabManager: TabManager, isPrivate: Bool) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.registerWindow(window, tabManager: tabManager, isPrivate: isPrivate)
        }
    }

    static func activeTabChanged(in tabManager: TabManager) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.activeTabChanged(in: tabManager)
        }
    }

    /// A tab got its page.
    static func tabOpened(_ tab: Tab) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.tabOpened(tab)
        }
    }

    /// A tab's page went away (closed, or unloaded).
    static func tabClosed(_ tab: Tab) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.tabClosed(tab)
        }
    }

    /// Peek's page shows (a tab of its window for the extensions).
    static func peekOpened(
        _ page: BrowserPage,
        in tabManager: TabManager,
        isPrivate: Bool,
        close: @escaping () -> Void
    ) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.peekOpened(page, in: tabManager, isPrivate: isPrivate, close: close)
        }
    }

    /// A popup window's page shows (its only tab).
    static func popupOpened(_ page: BrowserPage, window: NSWindow, isPrivate: Bool, close: @escaping () -> Void) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.popupOpened(page, window: window, isPrivate: isPrivate, close: close)
        }
    }

    /// Peek or a popup went (or Peek became a tab).
    static func pageClosed(_ page: BrowserPage) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.pageClosed(page)
        }
    }

    /// A page for one of the extensions' own URLs (made with its
    /// configuration, see `WebExtensionsManager.pageConfiguration`); nil
    /// for any other URL, or an extension not loaded.
    static func extensionPage(
        for url: URL,
        spaceID: UUID,
        isPrivate: Bool,
        privateSession: UUID?
    ) -> BrowserPage? {
        guard #available(macOS 15.4, *), ExtensionBaseURL.isExtensionScheme(url.scheme),
              let configuration = WebExtensionsManager.shared.pageConfiguration(for: url)
        else { return nil }
        return WebExtensionsManager.makeExtensionPage(
            configuration: configuration,
            spaceID: spaceID,
            isPrivate: isPrivate,
            privateSession: privateSession
        )
    }

    /// A page an extension's page (at `openerURL`) opens (`window.open`) for
    /// one of that extension's own URLs, with the opener's configuration
    /// (WebKit's, to stay linked to it); nil for any other URL.
    static func linkedExtensionPage(
        for url: URL?,
        from openerURL: URL?,
        configuration: WKWebViewConfiguration,
        spaceID: UUID,
        isPrivate: Bool,
        privateSession: UUID?
    ) -> BrowserPage? {
        guard #available(macOS 15.4, *), let url, let openerURL, ExtensionBaseURL.isExtensionScheme(url.scheme)
        else { return nil }
        let controller = WebExtensionsManager.shared.controller
        guard let context = controller.extensionContext(for: url),
              controller.extensionContext(for: openerURL) === context
        else { return nil }
        return WebExtensionsManager.makeExtensionPage(
            configuration: configuration,
            spaceID: spaceID,
            isPrivate: isPrivate,
            privateSession: privateSession
        )
    }

    static func pageChanged(_ page: BrowserPage, url: Bool = false, title: Bool = false, loading: Bool = false) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.pageChanged(page, url: url, title: title, loading: loading)
        }
    }

    static func tabChanged(_ tab: Tab, url: Bool = false, title: Bool = false, loading: Bool = false) {
        if #available(macOS 15.4, *) {
            WebExtensionsManager.shared.tabChanged(tab, url: url, title: title, loading: loading)
        }
    }
}
