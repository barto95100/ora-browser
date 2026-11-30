import Foundation
@preconcurrency import WebKit

/// Where an extension's own pages and files live: `safari-web-extension://`,
/// as in Safari, not WebKit's default `webkit-extension://`. Extensions made
/// for Safari check it: Bitwarden's menu under login fields accepts only the
/// `chrome-extension:`, `moz-extension:` and `safari-web-extension:` schemes,
/// and stays empty (a dark line under the field) on any other.
///
/// Extensions installed from the Chrome Web Store since they get their store
/// id get `chrome-extension://<id>/`, as in Chrome: Tampermonkey answers its
/// popup only from `chrome-extension://<its id>/` (an empty popup otherwise).
@available(macOS 15.4, *)
@MainActor
enum ExtensionBaseURL {
    nonisolated static let scheme = "safari-web-extension"
    nonisolated static let chromeScheme = "chrome-extension"

    /// An extension's page or file, whatever its scheme.
    nonisolated static func isExtensionScheme(_ value: String?) -> Bool {
        guard let value = value?.lowercased() else { return false }
        return value == scheme || value == chromeScheme
    }

    /// Before any extension loads: WebKit refuses a base URL whose scheme
    /// the match patterns don't know (an exception).
    static func registerScheme() {
        WKWebExtension.MatchPattern.registerCustomURLScheme(scheme)
        WKWebExtension.MatchPattern.registerCustomURLScheme(chromeScheme)
    }

    /// The extension's base URL: its id as host, in lowercase like WebKit's
    /// own (`location.origin` is lowercased, and extensions compare it with
    /// their URLs), so the host is the one it had under `webkit-extension`.
    static func url(for id: String, scheme: String = scheme) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = id.lowercased()
        components.path = "/"
        return components.url
    }

    /// The base URL of an installed extension. One with its Chrome Web Store
    /// id: `chrome-extension://<id>/`, except when its manifest (v3) asks
    /// for files web pages reach only at a dynamic address
    /// (`use_dynamic_url`): WebKit knows one address per extension and
    /// ignores that key, so the whole extension gets its own random host
    /// (`dynamicHost`), never its store id, which websites could test. Once
    /// it has one, it keeps it, even if an update drops the key: its pages'
    /// storage lives at that address.
    /// Any other extension: unchanged, `safari-web-extension://<id>/`.
    static func url(for record: ExtensionRecord, manifest: [String: Any]) -> URL? {
        guard record.hasChromeIdentity else { return url(for: record.id) }
        if let host = record.dynamicHost {
            return ChromeWebStore.isExtensionID(host) ? url(for: host, scheme: chromeScheme) : nil
        }
        return usesDynamicURL(manifest) ? nil : url(for: record.id, scheme: chromeScheme)
    }

    /// Whether a v3 manifest makes files reachable by web pages only at a
    /// dynamic address. In v2, Chrome ignores the key.
    nonisolated static func usesDynamicURL(_ manifest: [String: Any]) -> Bool {
        guard (manifest["manifest_version"] as? NSNumber)?.intValue == 3,
              let entries = manifest["web_accessible_resources"] as? [Any]
        else { return false }
        return entries.contains { (($0 as? [String: Any])?["use_dynamic_url"] as? NSNumber)?.boolValue == true }
    }

    /// Only before the context loads (WebKit's rule).
    static func apply(to context: WKWebExtensionContext, id: String) {
        apply(url(for: id), to: context)
    }

    static func apply(_ url: URL?, to context: WKWebExtensionContext) {
        guard !context.isLoaded, let url else { return }
        context.baseURL = url
    }
}
