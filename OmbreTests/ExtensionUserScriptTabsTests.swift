import Foundation
@testable import Ombre
import Testing
import WebKit

/// `tabs.sendMessage` and `tabs.connect` from the worker reach the tab's
/// user scripts (`runtime.onMessage`, `runtime.onConnect`), as in Chrome:
/// Tampermonkey's commands to an open page (its reload) went nowhere.
@MainActor
struct ExtensionUserScriptTabsTests {
    /// The user script answers the extension's messages and ports, then
    /// asks the worker to start.
    private static let userScript = """
    chrome.runtime.onMessage.addListener((message, sender, respond) => {
      if (message.ask) respond({ echo: message.ask, from: sender.id });
      if (message.later) { setTimeout(() => respond({ later: message.later }), 10); return true; }
    });
    chrome.runtime.onConnect.addListener(port => {
      port.onMessage.addListener(message => port.postMessage({ back: message.text, name: port.name }));
    });
    chrome.runtime.sendMessage({ go: true });
    """

    private static let worker = """
    const say = text => browser.runtime.sendNativeMessage("probe", text);
    chrome.runtime.onUserScriptMessage.addListener((message, sender, respond) => {
      if (!message.go) return;
      const tabId = sender.tab && sender.tab.id;
      // No such tab, the callback form: Chrome's error in runtime.lastError.
      let lastError = "pending";
      chrome.tabs.sendMessage(424242, { ask: "nobody" }, () => {
        lastError = chrome.runtime.lastError ? "set" : "none";
      });
      Promise.all([
        chrome.tabs.sendMessage(tabId, { ask: "hi" }),
        chrome.tabs.sendMessage(tabId, { later: "soon" }, { frameId: 0 })
      ]).then(replies => {
        const port = chrome.tabs.connect(tabId, { name: "back" });
        port.onMessage.addListener(reply => say(JSON.stringify(replies.concat([reply, { lastError }]))));
        port.postMessage({ text: "yo" });
      }, error => say("error " + error.message));
      respond("ok");
    });
    chrome.userScripts.configureWorld({ messaging: true })
      .then(() => chrome.userScripts.register([{ id: "t", matches: ["https://example.com/*"], js: [{ file: "user.js" }] }]))
      .then(() => say("ready"));
    """

    @Test func theWorkersMessagesAndPortsReachTheTabsUserScripts() async throws {
        guard #available(macOS 15.4, *) else { return }
        try await run { delegate, _, _ in
            try await delegate.wait(for: 2)
            let said = try #require(delegate.messages.last)
            let replies = try #require(
                JSONSerialization.jsonObject(with: Data(said.utf8)) as? [[String: String]], "\(said)"
            )
            #expect(replies == [
                ["echo": "hi", "from": ExtensionUserScriptsTests.extensionID],
                ["later": "soon"],
                ["back": "yo", "name": "back"],
                ["lastError": "set"]
            ])
        }
    }

    /// Checked as the scripts' own messages: never another frame, a private
    /// page without private access, a website it may not read, or without
    /// the API; nothing listening is no answer.
    @Test func whatTheTabsMessagesNeed() async throws {
        guard #available(macOS 15.4, *) else { return }
        try await run { delegate, complements, context in
            try await delegate.wait(for: 2)
            let messages = complements.userScriptMessages
            let ask: [String: Any] = ["index": 0, "url": "https://example.com/", "message": ["ask": "x"]]
            func reply(_ extra: [String: Any] = [:]) async throws -> [String: Any] {
                try await messages.tabMessage(ask.merging(extra) { $1 }, context: context)
            }
            #expect(try await reply()["responded"] as? Bool == true)
            // Another frame than the main one: not reached.
            #expect(try await reply(["frameId": 3])["received"] as? Bool == false)
            // Another address at that place: not that tab.
            #expect(try await reply(["url": "https://other.example/"])["received"] as? Bool == false)
            // Nothing answers: received, no answer.
            #expect(try await reply(["message": ["nothing": 1]])["responded"] as? Bool == false)
            // A private page, the extension not allowed there.
            context.hasAccessToPrivateData = false
            let page = messages.checks.page
            messages.checks.page = { context, location in
                page(context, location).map { TabPage(webView: $0.webView, isPrivate: true, worlds: $0.worlds) }
            }
            #expect(try await reply()["received"] as? Bool == false)
            context.hasAccessToPrivateData = true
            #expect(try await reply()["responded"] as? Bool == true)
            // A website it may not read.
            messages.checks.mayRead = { _, _ in false }
            #expect(try await reply()["received"] as? Bool == false)
            // Not allowed to use user scripts.
            messages.checks.allowsUserScripts = { _ in false }
            await #expect(throws: ExtensionComplementFailure.self) { try await reply() }
        }
    }

    /// Ombre's copy of a test extension, its worker running, and a page of
    /// example.com with its user scripts in a tab WebKit knows.
    @available(macOS 15.4, *)
    private func run(
        _ body: (TabsProbe, ExtensionComplements, WKWebExtensionContext) async throws -> Void
    ) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tabs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [
            "manifest.json": #"{"manifest_version":3,"name":"T","version":"1","permissions":["userScripts","tabs"],"#
                + #""host_permissions":["<all_urls>"],"background":{"service_worker":"sw.js"}}"#,
            "user.js": Self.userScript,
            "sw.js": Self.worker
        ]
        for (path, content) in files {
            try content.write(to: folder.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        #expect(ExtensionComplementPackage.add(toFolder: folder) != nil)
        #expect(ExtensionComplementPackage.setUserScriptsAllowed(true, at: folder.path))
        let (complements, storeFolder) = try ExtensionUserScriptsTests().complements()
        defer { try? FileManager.default.removeItem(at: storeFolder) }
        let delegate = TabsProbe(complements: complements)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        controller.delegate = delegate
        ExtensionBaseURL.registerScheme()
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
        let id = ExtensionUserScriptsTests.extensionID
        context.uniqueIdentifier = id
        ExtensionBaseURL.apply(to: context, id: id)
        context.hasAccessToPrivateData = true
        for permission in context.webExtension.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        context.setPermissionStatus(.grantedExplicitly, for: .nativeMessaging)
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
            allowsPrivate: true,
            registered: complements.userScripts.registered(for: id)
        )], isPrivate: false, url: URL(string: "https://example.com/"))
        let world = try #require(plan.worlds.first)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.webExtensionController = controller
        for script in plan.scripts {
            configuration.userContentController.addUserScript(WKUserScript(
                source: script.source,
                injectionTime: script.injectionTime,
                forMainFrameOnly: script.forMainFrameOnly,
                in: script.worldName.map { WKContentWorld.world(name: $0) } ?? .page
            ))
        }
        let contentWorld = WKContentWorld.world(name: world.name)
        configuration.userContentController.addScriptMessageHandler(
            complements.userScriptMessages.handler(for: world),
            contentWorld: contentWorld,
            name: ExtensionUserScriptMessages.handlerName
        )
        let webView = WKWebView(frame: .zero, configuration: configuration)
        // The tab WebKit gives the extension, and the page Ombre finds there.
        let tab = TestTab(webView: webView)
        delegate.window = TestWindow(tab: tab)
        try controller.didOpenWindow(#require(delegate.window))
        controller.didOpenTab(tab)
        complements.userScriptMessages.checks.page = { _, location in
            location.index == 0 && location.url == webView.url?.absoluteString
                ? TabPage(webView: webView, isPrivate: false, worlds: [contentWorld]) : nil
        }
        webView.loadHTMLString("<html><body></body></html>", baseURL: URL(string: "https://example.com/"))
        try await body(delegate, complements, context)
    }
}

/// The tests' controller delegate with one window and its tab.
@available(macOS 15.4, *)
@MainActor
private final class TabsProbe: WorkerProbe {
    var window: TestWindow?

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openWindowsFor extensionContext: WKWebExtensionContext
    ) -> [any WKWebExtensionWindow] {
        window.map { [$0] } ?? []
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        focusedWindowFor extensionContext: WKWebExtensionContext
    ) -> (any WKWebExtensionWindow)? {
        window
    }

    func wait(for count: Int) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while messages.count < count, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        if messages.count < count { Issue.record("The worker said \(messages)") }
    }
}

@available(macOS 15.4, *)
@MainActor
private final class TestWindow: NSObject, WKWebExtensionWindow {
    let tab: TestTab

    init(tab: TestTab) {
        self.tab = tab
        super.init()
        tab.window = self
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        [tab]
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        tab
    }
}

@available(macOS 15.4, *)
@MainActor
private final class TestTab: NSObject, WKWebExtensionTab {
    let webView: WKWebView
    weak var window: TestWindow?

    init(webView: WKWebView) {
        self.webView = webView
    }

    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        window
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        0
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        webView
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        webView.url
    }
}
