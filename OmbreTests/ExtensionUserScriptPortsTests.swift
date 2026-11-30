import Foundation
@testable import Ombre
import Testing
import WebKit

/// A user script's `runtime.connect` to its worker's
/// `runtime.onUserScriptConnect`, and the events Chrome gives user scripts
/// (`runtime.onMessage`, `runtime.onConnect`): Tampermonkey's content script
/// stopped without them, and no user script ran.
@MainActor
struct ExtensionUserScriptPortsTests {
    private static let worker = """
    chrome.runtime.onUserScriptConnect.addListener(port => {
      // At once, before the page's first message: it must arrive.
      port.postMessage({ hello: port.name });
      port.onMessage.addListener(message => {
        port.postMessage({ echo: message.text, name: port.name, url: port.sender.url });
        if (message.text === "bye") port.disconnect();
      });
    });
    chrome.userScripts.configureWorld({ messaging: true })
      .then(() => chrome.userScripts.register([{ id: "p", matches: ["https://example.com/*"], js: [{ file: "user.js" }] }]))
      .then(() => browser.runtime.sendNativeMessage("probe", "ready"))
      .catch(error => browser.runtime.sendNativeMessage("probe", "error " + error.message));
    """

    /// The user script: a port opened at once, a message sent before it is
    /// open; what comes back, and whether the port ended, in the document.
    private static func userScript(keepOpen: Bool) -> String {
        "const keepOpen = \(keepOpen);\n" + userScriptBody
    }

    private static let userScriptBody = """
    const root = document.documentElement;
    root.dataset.events = [typeof chrome.runtime.onMessage.addListener,
      typeof chrome.runtime.onConnect.addListener].join(" ");
    const port = chrome.runtime.connect({ name: "tab" });
    port.onMessage.addListener(message => {
      root.dataset.replies = (root.dataset.replies || "") + JSON.stringify(message) + ";";
      if (message.echo === "hi" && !keepOpen) port.postMessage({ text: "bye" });
    });
    port.onDisconnect.addListener(() => { root.dataset.ended = "yes"; });
    port.postMessage({ text: "hi" });
    """

    /// Ombre's copy of a test extension running in a controller, and a page
    /// of example.com with its user scripts, as Ombre installs them.
    @available(macOS 15.4, *)
    private func run(
        keepOpen: Bool = false,
        _ body: (ExtensionComplements, WKWebView, ExtensionUserScriptInjector.MessagingWorld) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("ports-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [
            "manifest.json": #"{"manifest_version":3,"name":"P","version":"1","permissions":["userScripts"],"#
                + #""host_permissions":["<all_urls>"],"background":{"service_worker":"sw.js"}}"#,
            "user.js": Self.userScript(keepOpen: keepOpen),
            "sw.js": Self.worker
        ]
        for (path, content) in files {
            try content.write(to: folder.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        #expect(ExtensionComplementPackage.add(toFolder: folder) != nil)
        #expect(ExtensionComplementPackage.setUserScriptsAllowed(true, at: folder.path))
        let (complements, storeFolder) = try ExtensionUserScriptsTests().complements()
        defer { try? FileManager.default.removeItem(at: storeFolder) }
        let delegate = WorkerProbe(complements: complements)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        controller.delegate = delegate
        ExtensionBaseURL.registerScheme()
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
        let id = ExtensionUserScriptsTests.extensionID
        context.uniqueIdentifier = id
        ExtensionBaseURL.apply(to: context, id: id)
        // Its page has no data on disk: private, as Ombre sees it.
        context.hasAccessToPrivateData = true
        context.setPermissionStatus(.grantedExplicitly, for: .nativeMessaging)
        context.setPermissionStatus(.grantedExplicitly, for: .userScripts)
        try context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.MatchPattern(string: "<all_urls>"))
        complements.loadedContext = { $0 == id ? context : nil }
        try controller.load(context)
        defer {
            try? controller.unload(context)
            complements.extensionUnloaded(context)
            complements.userScripts.forget(id: id)
        }
        try await delegate.wait()
        #expect(delegate.messages == ["ready"])

        let plan = ExtensionUserScriptInjector.plan([.init(
            extensionID: id,
            access: .init(allURLs: true, granted: [], denied: []),
            allowsPrivate: false,
            registered: complements.userScripts.registered(for: id)
        )], isPrivate: false, url: URL(string: "https://example.com/"))
        let world = try #require(plan.worlds.first)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let content = configuration.userContentController
        for script in plan.scripts {
            content.addUserScript(WKUserScript(
                source: script.source,
                injectionTime: script.injectionTime,
                forMainFrameOnly: script.forMainFrameOnly,
                in: script.worldName.map { WKContentWorld.world(name: $0) } ?? .page
            ))
        }
        content.addScriptMessageHandler(
            complements.userScriptMessages.handler(for: world),
            contentWorld: WKContentWorld.world(name: world.name),
            name: ExtensionUserScriptMessages.handlerName
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        let loaded = LoadWaiter()
        webView.navigationDelegate = loaded
        webView.loadHTMLString("<html><body></body></html>", baseURL: URL(string: "https://example.com/"))
        try await loaded.wait()
        try await body(complements, webView, world)
    }

    private func value(_ key: String, in webView: WKWebView, until done: (String) -> Bool) async throws -> String {
        let deadline = ContinuousClock.now + .seconds(10)
        var last = ""
        while ContinuousClock.now < deadline {
            last = try await webView.evaluateJavaScript("document.documentElement.dataset.\(key) || ''") as? String ?? ""
            if done(last) { return last }
            try await Task.sleep(for: .milliseconds(50))
        }
        return last
    }

    /// Messages both ways on the port, in order, and its end from the
    /// worker; the events Chrome gives user scripts are there.
    @Test func aUserScriptTalksToItsWorkerThroughAPort() async throws {
        guard #available(macOS 15.4, *) else { return }
        try await run { complements, webView, _ in
            #expect(try await value("events", in: webView) { !$0.isEmpty } == "function function")
            let replies = try await value("replies", in: webView) { $0.components(separatedBy: ";").count > 3 }
                .components(separatedBy: ";").filter { !$0.isEmpty }
                .compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: String] }
            #expect(replies == [
                ["hello": "tab"],
                ["echo": "hi", "name": "tab", "url": "https://example.com/"],
                ["echo": "bye", "name": "tab", "url": "https://example.com/"]
            ])
            #expect(try await value("ended", in: webView) { $0 == "yes" } == "yes")
            #expect(complements.userScriptMessages.openPortIDs.isEmpty)
        }
    }

    /// A port talks only to the page and world that opened it; a world
    /// without messaging opens none.
    @Test func aPortIsOnlyItsPagesAndWorlds() async throws {
        guard #available(macOS 15.4, *) else { return }
        try await run(keepOpen: true) { complements, webView, world in
            let messages = complements.userScriptMessages
            _ = try await value("replies", in: webView) { !$0.isEmpty }
            #expect(messages.openPortIDs.count == 1)
            let origin = ExtensionUserScriptMessages.Origin(
                world: world,
                worldName: world.name,
                frameURL: URL(string: "https://example.com/"),
                isMainFrame: true,
                isPrivate: true
            )
            let other = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
            let ids = messages.openPortIDs + ["unknown"]
            defer { #expect(messages.openPortIDs.count == 1) }
            for id in ids {
                // Another page.
                #expect(throws: ExtensionComplementFailure.self) {
                    try messages.portMessage("x", disconnect: false, port: id, from: .init(
                        origin: origin, webView: other, frame: nil, world: WKContentWorld.world(name: world.name)
                    ))
                }
                // Another world of the same page.
                let page = ExtensionUserScriptMessages.Origin(
                    world: world, worldName: "page", frameURL: origin.frameURL, isMainFrame: true, isPrivate: false
                )
                #expect(throws: ExtensionComplementFailure.self) {
                    try messages.portMessage("x", disconnect: true, port: id, from: .init(
                        origin: page, webView: webView, frame: nil, world: .page
                    ))
                }
            }
            // An id that isn't a random one, or one already open.
            let source = ExtensionUserScriptMessages.PortOrigin(
                origin: origin, webView: webView, frame: nil, world: WKContentWorld.world(name: world.name)
            )
            for id in ["../x", "a", messages.openPortIDs.first ?? ""] {
                await #expect(throws: ExtensionComplementFailure.self) {
                    try await messages.connect(name: "x", port: id, from: source)
                }
            }
            // A world without messaging: refused before anything opens.
            let off = ExtensionUserScriptInjector.MessagingWorld(
                extensionID: world.extensionID,
                worldId: "off",
                name: ExtensionUserScriptInjector.worldName(extensionID: world.extensionID, worldId: "off")
            )
            await #expect(throws: ExtensionComplementFailure.self) {
                try await messages.connect(name: "x", port: UUID().uuidString, from: .init(
                    origin: .init(
                        world: off,
                        worldName: off.name,
                        frameURL: origin.frameURL,
                        isMainFrame: true,
                        isPrivate: false
                    ),
                    webView: webView, frame: nil, world: WKContentWorld.world(name: off.name)
                ))
            }
        }
    }
}
