import Foundation
@testable import Ombre
import Testing
import WebKit

/// `i18n.getMessage` as in Chrome where WebKit loses what comes before a
/// substitution written right after a character (Tampermonkey showed
/// "v0version0" for its version).
@MainActor
struct ExtensionMessagesFixTests {
    private static let english = #"""
    {"plain":{"message":"A"},
     "version":{"message":"v$version$","placeholders":{"version":{"content":"$1"}}},
     "direct":{"message":"v$1"},
     "spaced":{"message":"$count$ x","placeholders":{"count":{"content":"$1"}}},
     "dollars":{"message":"a$$b$1","placeholders":{}},
     "Mixed":{"message":"[$A$]","placeholders":{"a":{"content":"!"}}}}
    """#
    private static let french = #"{"version":{"message":"version $v$","placeholders":{"v":{"content":"$1"}}}}"#

    private static let calls = """
    [["plain"], ["version", ["5.5.1"]], ["direct", "7"], ["spaced", ["3"]], ["dollars", ["c"]], ["mixed"],
     ["missing"]].map(args => chrome.i18n.getMessage(...args)).join("|")
    """
    private static let expected = "A|v5.5.1|v7|3 x|a$bc|[!]|"

    private func extensionFolder(worker: String? = nil) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("messages-\(UUID().uuidString)")
        let locales = folder.appendingPathComponent("_locales")
        try FileManager.default.createDirectory(
            at: locales.appendingPathComponent("en"),
            withIntermediateDirectories: true
        )
        let background = worker == nil ? "" : #","permissions":["idle"],"background":{"service_worker":"sw.js"}"#
        let manifest = #"{"manifest_version":3,"name":"M","version":"1","default_locale":"en""# + background + "}"
        var files = [
            "manifest.json": manifest,
            "_locales/en/messages.json": Self.english,
            "page.html": "<html></html>"
        ]
        if let worker { files["sw.js"] = worker }
        for (path, content) in files {
            try content.write(to: folder.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        return folder
    }

    /// In an extension's page: rebuilt from its files; the others are WebKit's.
    @Test func inAPage() async throws {
        guard #available(macOS 15.4, *) else { return }
        let folder = try extensionFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let configuration = WKWebExtensionController.Configuration.nonPersistent()
        let pages = configuration.webViewConfiguration ?? WKWebViewConfiguration()
        let handler = ExtensionComplementHandler()
        ExtensionComplements.configure(pages, handler: handler)
        configuration.webViewConfiguration = pages
        let controller = WKWebExtensionController(configuration: configuration)
        let (complements, store) = try ExtensionUserScriptsTests().complements()
        defer { try? FileManager.default.removeItem(at: store) }
        handler.target = { (complements, controller) }
        ExtensionBaseURL.registerScheme()
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
        let id = UUID().uuidString
        context.uniqueIdentifier = id
        ExtensionBaseURL.apply(to: context, id: id)
        try controller.load(context)
        defer { try? controller.unload(context) }
        let web = try WKWebView(frame: .zero, configuration: #require(context.webViewConfiguration))
        let loaded = LoadWaiter()
        web.navigationDelegate = loaded
        web.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        try await loaded.wait()
        #expect(try await web.evaluateJavaScript(Self.calls) as? String == Self.expected)
        // WebKit makes `chrome.i18n` again later (once its object is
        // collected): the fix stays, from the page's own scripts.
        let later = try await web.callAsyncJavaScript(
            """
            for (let round = 0; round < 12; round++) {
                let garbage = [];
                for (let i = 0; i < 1000; i++) garbage.push({ i, list: new Array(200).fill(i) });
                garbage = null;
                await new Promise(done => setTimeout(done, 25));
            }
            return \(Self.calls);
            """,
            contentWorld: .page
        )
        #expect(later as? String == Self.expected)
    }

    /// In the service worker of Ombre's copy: from the messages it carries.
    @Test func inAServiceWorker() async throws {
        guard #available(macOS 15.4, *) else { return }
        let folder = try extensionFolder(worker: "chrome.runtime.sendNativeMessage(\"probe\", \(Self.calls));")
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(ExtensionComplementPackage.add(toFolder: folder) != nil)
        let (complements, store) = try ExtensionUserScriptsTests().complements()
        defer { try? FileManager.default.removeItem(at: store) }
        let delegate = WorkerProbe(complements: complements)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        controller.delegate = delegate
        ExtensionBaseURL.registerScheme()
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
        let id = UUID().uuidString
        context.uniqueIdentifier = id
        ExtensionBaseURL.apply(to: context, id: id)
        context.setPermissionStatus(.grantedExplicitly, for: .nativeMessaging)
        complements.loadedContext = { $0 == id ? context : nil }
        try controller.load(context)
        defer { try? controller.unload(context) }
        try await delegate.wait()
        #expect(delegate.messages == [Self.expected])
    }

    /// What the copy carries: the messages WebKit gets wrong in any locale,
    /// with each locale's own, and nothing else.
    @Test func theWorkersTable() throws {
        let files = ["_locales/en/messages.json": Self.english, "_locales/fr/messages.json": Self.french]
        let literal = ExtensionMessagesFix.workerTable { files[$0].map { Data($0.utf8) } }
        let table = try #require(JSONSerialization.jsonObject(with: Data(literal.utf8)) as? [String: [String: Any]])
        #expect(Set(table.keys) == ["en", "fr"])
        #expect(Set(table["en"]?.keys ?? [:].keys) == ["version", "direct", "dollars", "mixed"])
        #expect(Set(table["fr"]?.keys ?? [:].keys) == ["version"])
        #expect(ExtensionMessagesFix.workerTable { _ in nil } == "null")
    }
}
