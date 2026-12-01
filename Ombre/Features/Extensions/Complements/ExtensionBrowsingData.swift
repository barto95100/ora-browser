import Foundation
import os.log
@preconcurrency import WebKit

private let logger = Logger(category: "ExtensionComplements")

/// `chrome.browsingData` for extensions (`ExtensionComplements`).
///
/// The websites' data goes through WebKit, in every space (and the private
/// windows, for an extension allowed there); history and the downloads list
/// are Ombre's (the downloaded files stay). Passwords and form data are
/// never removed by an extension: asked alone, an error as for an API Ombre
/// doesn't have; with other data, ignored and logged.
///
/// The first time an extension removes cookies, history or the websites'
/// data, the user is asked ("Allow Once", "Always Allow", "Don't Allow");
/// "Always Allow" is kept by extension (its record), undone in its details.
/// The cache alone is never asked. Each removal is told in the window, and
/// logged without any address.
@MainActor
final class ExtensionBrowsingData {
    /// Chrome's data types (`DataTypeSet`).
    enum Kind: String, CaseIterable, Sendable {
        case appcache, cache, cacheStorage, cookies, downloads, fileSystems, formData, history, indexedDB,
             localStorage, passwords, pluginData, serviceWorkers, webSQL

        /// What WebKit removes for it: none, Ombre's own data or nothing.
        var webKitTypes: Set<String> {
            switch self {
            case .appcache: [WKWebsiteDataTypeOfflineWebApplicationCache]
            case .cache: [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]
            case .cacheStorage: [WKWebsiteDataTypeFetchCache]
            case .cookies: [WKWebsiteDataTypeCookies]
            case .fileSystems: [WKWebsiteDataTypeFileSystem]
            case .indexedDB: [WKWebsiteDataTypeIndexedDBDatabases]
            case .localStorage: [WKWebsiteDataTypeLocalStorage]
            case .serviceWorkers: [WKWebsiteDataTypeServiceWorkerRegistrations]
            case .webSQL: [WKWebsiteDataTypeWebSQLDatabases]
            case .downloads, .formData, .history, .passwords, .pluginData: []
            }
        }

        /// Never removed by an extension.
        var isRefused: Bool {
            self == .passwords || self == .formData
        }

        /// Can be limited to some websites (`origins`), as in Chrome.
        var isFilterable: Bool {
            !webKitTypes.isEmpty && self != .appcache
        }

        /// What the user is asked about the first time, if anything.
        var consent: Consent? {
            switch self {
            case .cookies: .cookies
            case .history: .history
            case .appcache, .cacheStorage, .fileSystems, .indexedDB, .localStorage, .serviceWorkers, .webSQL:
                .siteData
            case .cache, .downloads, .formData, .passwords, .pluginData: nil
            }
        }

        /// In the message after a removal ("cache, cookies").
        var title: String {
            switch self {
            case .appcache: String(localized: "application cache")
            case .cache: String(localized: "browsingData.cache", defaultValue: "cache")
            case .cacheStorage: String(localized: "cache storage")
            case .cookies: String(localized: "browsingData.cookies", defaultValue: "cookies")
            case .downloads: String(localized: "downloads list")
            case .fileSystems: String(localized: "file systems")
            case .formData: String(localized: "form data")
            case .history: String(localized: "browsingData.history", defaultValue: "history")
            case .indexedDB: "IndexedDB" // not shown (a name: in messages, not translated)
            case .localStorage: String(localized: "local storage")
            case .passwords: String(localized: "browsingData.passwords", defaultValue: "passwords")
            case .pluginData: String(localized: "plug-in data")
            case .serviceWorkers: String(localized: "service workers")
            case .webSQL: "Web SQL" // not shown (a name: in messages, not translated)
            }
        }
    }

    /// What the user allows once or always, by extension.
    enum Consent: String, CaseIterable, Sendable {
        case cookies, history, siteData

        /// In the question ("your cookies").
        var phrase: String {
            switch self {
            case .cookies: String(localized: "your cookies")
            case .history: String(localized: "your history")
            case .siteData: String(localized: "the data websites keep (local storage, IndexedDB…)")
            }
        }

        /// In the extension's details ("Cookies").
        var title: String {
            switch self {
            case .cookies: String(localized: "browsingData.consent.cookies", defaultValue: "Cookies")
            case .history: String(localized: "browsingData.consent.history", defaultValue: "History")
            case .siteData: String(localized: "Website data")
            }
        }
    }

    /// Which websites: all, only some, or all but some (hosts).
    enum Sites: Equatable, Sendable {
        case all
        case only(Set<String>)
        case except(Set<String>)
    }

    /// One removal, checked.
    struct Removal: Sendable {
        var kinds: Set<Kind>
        /// Nil: everything, whenever it was kept.
        var since: Date?
        var sites: Sites
        /// Asked for and ignored (passwords, form data).
        var ignored: Set<Kind>
    }

    /// Who asks.
    struct Caller: Sendable {
        let id: String
        let name: String
        /// Allowed in private windows: their data goes too.
        let includesPrivate: Bool
    }

    enum Answer: Sendable {
        case once, always, refuse
    }

    /// Where the data is, and the user (the manager's; none in the tests).
    struct Target {
        /// The websites' data stores: every space's, and the private
        /// windows' if asked.
        var stores: (_ includesPrivate: Bool) async -> [WKWebsiteDataStore] = { _ in [] }
        /// History visited since then, in every space.
        var removeHistory: (_ since: Date, _ includesPrivate: Bool) -> Void = { _, _ in }
        /// Finished downloads of the list, started since then.
        var removeDownloads: (_ since: Date, _ includesPrivate: Bool) -> Void = { _, _ in }
        var alwaysAllowed: (_ id: String) -> Set<Consent> = { _ in [] }
        var allowAlways: (_ consents: Set<Consent>, _ id: String) -> Void = { _, _ in }
        /// The question, on screen: refused without one.
        var ask: (_ caller: Caller, _ consents: Set<Consent>, _ removal: Removal) async -> Answer = { _, _, _ in
            .refuse
        }
        /// The message in the window after a removal.
        var announce: (_ message: String) -> Void = { _ in }
    }

    var target = Target()

    func handle(_ method: String, _ details: [String: Any], caller: Caller) async throws -> Any? {
        switch method {
        case "settings":
            return Self.settings
        case "remove":
            let removal = try Self.removal(from: details)
            try await remove(removal, caller: caller)
            return nil
        default:
            throw ExtensionComplementFailure.unknownCall("browsingData.\(method)")
        }
    }

    /// `browsingData.settings()`: nothing chosen by the user in Ombre, and
    /// what an extension can't remove.
    static var settings: [String: Any] {
        var toRemove: [String: Any] = [:]
        var permitted: [String: Any] = [:]
        for kind in Kind.allCases {
            toRemove[kind.rawValue] = false
            permitted[kind.rawValue] = !kind.isRefused
        }
        return [
            "options": ["since": 0, "originTypes": ["unprotectedWeb": true, "protectedWeb": false, "extension": false]],
            "dataToRemove": toRemove,
            "dataRemovalPermitted": permitted
        ]
    }

    /// The call as Chrome checks it: `{method, options, dataToRemove}`.
    static func removal(from details: [String: Any]) throws -> Removal {
        let method = details["method"] as? String ?? "remove"
        let options = details["options"] as? [String: Any] ?? [:]
        let asked = (details["dataToRemove"] as? [String: Any] ?? [:])
            .filter { $0.value as? Bool == true }
            .compactMap { Kind(rawValue: $0.key) }
        let ignored = Set(asked.filter(\.isRefused))
        // Ombre has no plug-ins: nothing to remove.
        let kinds = Set(asked).subtracting(ignored).subtracting([.pluginData])
        if kinds.isEmpty, !ignored.isEmpty {
            throw ExtensionComplementFailure.unknownCall("browsingData.\(method)")
        }
        let origins = try hosts(options["origins"])
        let excluded = try hosts(options["excludeOrigins"])
        let sites: Sites
        switch (origins, excluded) {
        case let (origins?, nil):
            sites = .only(origins)
        case let (nil, excluded?):
            sites = .except(excluded)
        case (nil, nil):
            sites = .all
        case (.some, .some):
            throw ExtensionComplementFailure.invalid(
                "Don't set both 'origins' and 'excludeOrigins' at the same time." // not shown
            )
        }
        if sites != .all, !kinds.allSatisfy(\.isFilterable) {
            throw ExtensionComplementFailure.invalid(
                "At least one data-type doesn't support filtering by origin." // not shown
            )
        }
        let milliseconds = (options["since"] as? NSNumber)?.doubleValue ?? 0
        let since = milliseconds > 0 ? Date(timeIntervalSince1970: milliseconds / 1000) : nil
        // WebKit keeps no date by website: its whole data would go.
        if since != nil, sites != .all {
            throw ExtensionComplementFailure.invalid(
                "Ombre can't remove a website's data since a date: set 'since' or 'origins', not both." // not shown
            )
        }
        return Removal(kinds: kinds, since: since, sites: sites, ignored: ignored)
    }

    /// The hosts of `origins` ("https://mail.example.com" → "mail.example.com").
    private static func hosts(_ value: Any?) throws -> Set<String>? {
        guard let value else { return nil }
        guard let list = value as? [Any], !list.isEmpty else {
            throw ExtensionComplementFailure.invalid("'origins' must be a non-empty list.") // not shown
        }
        return try Set(list.map { item in
            guard let text = item as? String, let url = URL(string: text), let scheme = url.scheme,
                  ["http", "https"].contains(scheme.lowercased()), let host = url.host(), !host.isEmpty
            else { throw ExtensionComplementFailure.invalid("'\(item)' is not a valid origin.") } // not shown
            return host.lowercased()
        })
    }

    func remove(_ removal: Removal, caller: Caller) async throws {
        if !removal.ignored.isEmpty {
            let names = removal.ignored.map(\.rawValue).sorted().joined(separator: ", ")
            logger.notice("\(caller.name, privacy: .public): browsingData ignored \(names, privacy: .public)")
        }
        guard !removal.kinds.isEmpty else { return }
        let consents = Set(removal.kinds.compactMap(\.consent)).subtracting(target.alwaysAllowed(caller.id))
        if !consents.isEmpty {
            switch await target.ask(caller, consents, removal) {
            case .once:
                break
            case .always:
                target.allowAlways(consents, caller.id)
            case .refuse:
                logger.notice("\(caller.name, privacy: .public): browsingData refused by the user")
                throw ExtensionComplementFailure.invalid("The user didn't allow removing this data.") // not shown
            }
        }
        let since = removal.since ?? .distantPast
        let types = removal.kinds.reduce(into: Set<String>()) { $0.formUnion($1.webKitTypes) }
        if !types.isEmpty {
            for store in await target.stores(caller.includesPrivate) {
                await Self.remove(types, since: since, sites: removal.sites, from: store)
            }
        }
        if removal.kinds.contains(.history) { target.removeHistory(since, caller.includesPrivate) }
        if removal.kinds.contains(.downloads) { target.removeDownloads(since, caller.includesPrivate) }
        log(removal, caller: caller)
        target.announce(Self.announcement(removal, by: caller.name))
    }

    /// WebKit keeps data by website ("example.com"): a host given removes
    /// its whole website's (hence never with a date, see `removal(from:)`).
    static func remove(_ types: Set<String>, since: Date, sites: Sites, from store: WKWebsiteDataStore) async {
        if sites == .all {
            await store.removeData(ofTypes: types, modifiedSince: since)
            return
        }
        let records = await store.dataRecords(ofTypes: types).filter { record in
            switch sites {
            case .all: true
            case let .only(hosts): hosts.contains { BrowserEngineProfile.isRecord(named: record.displayName, of: $0) }
            case let .except(hosts): !hosts
                .contains { BrowserEngineProfile.isRecord(named: record.displayName, of: $0) }
            }
        }
        guard !records.isEmpty else { return }
        await BrowserEngineProfile.removeData(ofTypes: types, for: records, from: store)
    }

    private func log(_ removal: Removal, caller: Caller) {
        let names = removal.kinds.map(\.rawValue).sorted().joined(separator: ", ")
        let period = removal.since.map { "since \($0.formatted(.iso8601))" } ?? "all time" // not shown
        let sites = switch removal.sites {
        case .all: "all sites" // not shown
        case let .only(hosts): "\(hosts.count) sites" // not shown
        case let .except(hosts): "all sites but \(hosts.count)" // not shown
        }
        let scope = caller.includesPrivate ? ", private windows too" : "" // not shown
        let what = "\(names), \(period), \(sites)\(scope)" // not shown
        logger.notice("\(caller.name, privacy: .public) removed \(what, privacy: .public)")
    }

    /// "Clear Cache removed: cache, cookies (all websites)".
    static func announcement(_ removal: Removal, by name: String) -> String {
        let kinds = Kind.allCases.filter(removal.kinds.contains).map(\.title).formatted(.list(type: .and))
        // History and downloads aren't by website.
        guard removal.kinds.contains(where: { !$0.webKitTypes.isEmpty }) else {
            return String(localized: "\(name) removed: \(kinds)")
        }
        let sites = sitesText(removal.sites)
        return String(localized: "\(name) removed: \(kinds) (\(sites))")
    }

    static func sitesText(_ sites: Sites) -> String {
        switch sites {
        case .all:
            String(localized: "all websites")
        case let .only(hosts):
            hosts.count == 1
                ? String(localized: "1 website")
                : String(localized: "\(hosts.count) websites")
        case let .except(hosts):
            String(localized: "all websites but \(hosts.count)")
        }
    }

    /// The question: "Clear Cache would like to remove your cookies from
    /// all websites." and what it means.
    static func question(name: String, consents: Set<Consent>, removal: Removal) -> (title: String, message: String) {
        let what = Consent.allCases.filter(consents.contains).map(\.phrase).formatted(.list(type: .and))
        let title = switch removal.sites {
        case .all:
            String(localized: "\(name) would like to remove \(what) from all websites.")
        case .only, .except:
            String(localized: "\(name) would like to remove \(what) (\(sitesText(removal.sites))).")
        }
        var lines: [String] = []
        if let since = removal.since {
            lines
                .append(
                    String(
                        localized: "Only what was kept since \(since.formatted(date: .abbreviated, time: .shortened))."
                    )
                )
        }
        if consents.contains(.cookies) {
            lines.append(String(localized: "You will be signed out of your websites."))
        }
        if consents.contains(.history) {
            lines.append(String(localized: "The pages you visited will no longer be in your history."))
        }
        return (title, lines.joined(separator: " "))
    }
}
