import Foundation
@testable import Ombre
import Testing
import WebKit

/// Extensions from the Chrome Web Store get their store id and
/// `chrome-extension://`, as in Chrome; the others keep theirs. Web pages
/// reach only the files an extension makes accessible.
@MainActor
struct ExtensionIdentityTests {
    private static let storeID = "dhdgffkkebhmkfjojejmpbldmpobfkfo"
    private static let uuid = "0B7C4D1E-2F3A-4B5C-8D9E-0F1A2B3C4D5E"

    private static func record(id: String, source: ExtensionRecord.Source) -> ExtensionRecord {
        ExtensionRecord(id: id, source: source, name: "E", appName: nil)
    }

    private static func manifest(version: Int = 3, dynamic: Bool) -> [String: Any] {
        [
            "manifest_version": version,
            "web_accessible_resources": [[
                "resources": ["open.js"],
                "matches": ["<all_urls>"],
                "use_dynamic_url": dynamic
            ]]
        ]
    }

    @Test func onlyStoreExtensionsWithTheirIDGetChromeAddresses() {
        guard #available(macOS 15.4, *) else { return }
        let store = ExtensionRecord.Source.chromeWebStore(storeID: Self.storeID, packagePath: "/p.zip")
        let sources: [(ExtensionRecord, String?)] = [
            (Self.record(id: Self.storeID, source: store), "chrome-extension://\(Self.storeID)/"),
            // Installed before: unchanged.
            (Self.record(id: Self.uuid, source: store), "safari-web-extension://\(Self.uuid.lowercased())/"),
            (
                Self.record(id: Self.uuid, source: .file(packagePath: "/p")),
                "safari-web-extension://\(Self.uuid.lowercased())/"
            ),
            (
                Self.record(id: Self.uuid, source: .safariApp(appexPath: "/a.appex", bundleIdentifier: "b")),
                "safari-web-extension://\(Self.uuid.lowercased())/"
            )
        ]
        for (record, expected) in sources {
            #expect(record.hasChromeIdentity == expected?.hasPrefix("chrome") ?? false)
            #expect(ExtensionBaseURL.url(for: record, manifest: Self.manifest(dynamic: false))?
                .absoluteString == expected)
        }
    }

    /// `use_dynamic_url` (v3): never the store id, which websites could
    /// test; its own random host instead, none without one.
    @Test func aDynamicAddressHidesTheStoreID() {
        guard #available(macOS 15.4, *) else { return }
        let store = ExtensionRecord.Source.chromeWebStore(storeID: Self.storeID, packagePath: "/p.zip")
        var record = Self.record(id: Self.storeID, source: store)
        #expect(ExtensionBaseURL.url(for: record, manifest: Self.manifest(dynamic: true)) == nil)
        let host = ChromeWebStore.randomExtensionID()
        #expect(ChromeWebStore.isExtensionID(host) && host != Self.storeID)
        record.dynamicHost = host
        #expect(ExtensionBaseURL.url(for: record, manifest: Self.manifest(dynamic: true))?
            .absoluteString == "chrome-extension://\(host)/")
        // Kept even if an update drops the key: its pages' storage is there.
        #expect(ExtensionBaseURL.url(for: record, manifest: Self.manifest(dynamic: false))?
            .absoluteString == "chrome-extension://\(host)/")
        record.dynamicHost = "../x"
        #expect(ExtensionBaseURL.url(for: record, manifest: Self.manifest(dynamic: true)) == nil)
        #expect(ExtensionBaseURL.url(for: record, manifest: Self.manifest(dynamic: false)) == nil)
        // Chrome ignores it in v2.
        #expect(!ExtensionBaseURL.usesDynamicURL(Self.manifest(version: 2, dynamic: true)))
        #expect(!ExtensionBaseURL.usesDynamicURL(Self.manifest(dynamic: false)))
    }

    /// A store id names the extension's folders; nothing else that could
    /// be a path does.
    @Test func storeIDsNameFoldersNeverPaths() throws {
        let library = URL(fileURLWithPath: "/L")
        let store = UUID()
        #expect(ExtensionDataFolder.url(library: library, store: store, extensionID: Self.storeID)?
            .lastPathComponent == Self.storeID)
        for id in ["../x", "dhdgffkkebhmkfjojejmpbldmpobfkfz", "", "a/b"] {
            #expect(ExtensionDataFolder.url(library: library, store: store, extensionID: id) == nil)
        }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ids-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let current = root.appendingPathComponent(store.uuidString)
        for name in [Self.storeID, "pppppppppppppppppppppppppppppppp", "other"] {
            try FileManager.default.createDirectory(
                at: current.appendingPathComponent(name),
                withIntermediateDirectories: true
            )
        }
        let orphans = ExtensionDataFolder.orphans(in: root, keeping: [Self.storeID], currentStore: store)
        #expect(orphans.map(\.lastPathComponent) == ["pppppppppppppppppppppppppppppppp"])
    }

    // MARK: Web accessible resources, in WebKit

    /// What a web page at `page` gets when it loads each of `files` as a
    /// script from an extension whose files `open.js` and `secret.js` are
    /// at `base`, with `manifest`'s accessible resources.
    @available(macOS 15.4, *)
    private func load(
        _ addresses: [String],
        from page: String,
        base: URL,
        resources: String
    ) async throws -> [String] {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("war-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let manifest = #"{"manifest_version":3,"name":"W","version":"1","web_accessible_resources":"#
            + resources + "}"
        for (name, content) in ["manifest.json": manifest, "open.js": "1;", "secret.js": "1;"] {
            try content.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
        }
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        ExtensionBaseURL.registerScheme()
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
        context.uniqueIdentifier = Self.storeID
        ExtensionBaseURL.apply(base, to: context)
        try controller.load(context)
        defer { try? controller.unload(context) }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.webExtensionController = controller
        let web = WKWebView(frame: .zero, configuration: configuration)
        let loaded = LoadWaiter()
        web.navigationDelegate = loaded
        web.loadHTMLString("<html><head></head><body></body></html>", baseURL: URL(string: page))
        try await loaded.wait()
        var results: [String] = []
        for address in addresses {
            let result = try await web.callAsyncJavaScript(
                """
                return await new Promise(done => {
                  const script = document.createElement("script");
                  script.src = address;
                  script.onload = () => done("loaded");
                  script.onerror = () => done("refused");
                  document.head.appendChild(script);
                });
                """,
                arguments: ["address": address],
                contentWorld: .page
            )
            results.append(result as? String ?? "?")
        }
        return results
    }

    /// Only the accessible file, only for the pages it names.
    @Test func webPagesReachOnlyAccessibleFiles() async throws {
        guard #available(macOS 15.4, *) else { return }
        let base = try #require(ExtensionBaseURL.url(for: Self.storeID, scheme: ExtensionBaseURL.chromeScheme))
        let resources = #"[{"resources":["open.js"],"matches":["https://example.com/*"]}]"#
        let addresses = ["open.js", "secret.js", "manifest.json"].map { base.absoluteString + $0 }
        let allowed = try await load(addresses, from: "https://example.com/", base: base, resources: resources)
        #expect(allowed == ["loaded", "refused", "refused"])
        let other = try await load(addresses, from: "https://other.example/", base: base, resources: resources)
        #expect(other == ["refused", "refused", "refused"])
    }

    /// `use_dynamic_url`: the file at the extension's random host only,
    /// never at its store id.
    @Test func aDynamicFileIsNeverAtTheStoreID() async throws {
        guard #available(macOS 15.4, *) else { return }
        let resources = #"[{"resources":["open.js"],"matches":["<all_urls>"],"use_dynamic_url":true}]"#
        let store = ExtensionRecord.Source.chromeWebStore(storeID: Self.storeID, packagePath: "/p.zip")
        var record = Self.record(id: Self.storeID, source: store)
        record.dynamicHost = ChromeWebStore.randomExtensionID()
        let manifest: [String: Any] = [
            "manifest_version": 3,
            "web_accessible_resources": [["resources": ["open.js"], "matches": ["<all_urls>"], "use_dynamic_url": true]]
        ]
        let base = try #require(ExtensionBaseURL.url(for: record, manifest: manifest))
        let addresses = [
            base.absoluteString + "open.js",
            "chrome-extension://\(Self.storeID)/open.js",
            base.absoluteString + "secret.js"
        ]
        let results = try await load(addresses, from: "https://example.com/", base: base, resources: resources)
        #expect(results == ["loaded", "refused", "refused"])
    }
}
