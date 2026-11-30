import Foundation
@testable import Ombre
import Testing
import WebKit

extension TabManagerTests {
    /// The real Tampermonkey, from the Chrome Web Store (downloaded, as
    /// Ombre installs it): a user script saved through its own dashboard
    /// runs in a page, and its dashboard, in a tab, shows its version.
    /// Needs the network: `OMBRE_SKIP_NETWORK_TESTS=1` skips it (offline).
    @MainActor
    @Suite(.enabled(if: ProcessInfo.processInfo.environment["OMBRE_SKIP_NETWORK_TESTS"] != "1"))
    struct Tampermonkey {
        private static let storeID = "dhdgffkkebhmkfjojejmpbldmpobfkfo"
        private static let script = """
        // ==UserScript==
        // @name Ombre test
        // @match https://example.com/*
        // ==/UserScript==
        const banner = document.createElement("div");
        banner.id = "ombre-test-banner";
        banner.textContent = "Tampermonkey works";
        document.documentElement.appendChild(banner);
        """

        private static let menuScript = """
        // ==UserScript==
        // @name Ombre menu test
        // @match https://example.com/*
        // @grant GM_registerMenuCommand
        // ==/UserScript==
        document.documentElement.dataset.ombreScript = "ran";
        GM_registerMenuCommand("Ombre menu", () => { document.documentElement.dataset.ombreMenu = "ran"; });
        """

        @Test func aSavedUserScriptRunsInThePage() async throws {
            guard #available(macOS 15.4, *) else { return }
            try await withTampermonkey { context in
                try await save(Self.script, with: context)
                try await dashboardShowsTheVersion(of: context)
                try await withExamplePage { _, page in
                    let banner = try await wait("the user script's banner") {
                        try? await page.webView.evaluateJavaScript(
                            "(document.getElementById('ombre-test-banner') || {}).textContent || null"
                        ) as? String
                    }
                    #expect(banner == "Tampermonkey works")
                }
            }
        }

        /// A script's menu command (`GM_registerMenuCommand`) shows in
        /// Tampermonkey's popup for the page, and runs in it when chosen.
        @Test func aMenuCommandShowsInThePopupAndRuns() async throws {
            guard #available(macOS 15.4, *) else { return }
            try await withTampermonkey { context in
                try await save(Self.menuScript, with: context)
                try await withExamplePage { tab, page in
                    _ = try await wait("the script") {
                        try? await page.webView.evaluateJavaScript(
                            "document.documentElement.dataset.ombreScript || null"
                        ) as? String
                    }
                    let adapter = WebExtensionsManager.shared.adapter(for: tab)
                    let popup = try #require(context.action(for: adapter)?.popupWebView)
                    let clicked = try await wait("the command in the popup") {
                        try? await popup.evaluateJavaScript("""
                        (() => {
                          const all = Array.from(document.querySelectorAll("body *"));
                          const item = all.find(e => e.children.length === 0 && e.textContent.trim() === "Ombre menu");
                          if (!item) return null;
                          for (const type of ["mousedown", "mouseup", "click"]) {
                            item.dispatchEvent(new MouseEvent(type, { bubbles: true, cancelable: true, view: window }));
                          }
                          return "clicked";
                        })()
                        """) as? String
                    }
                    #expect(clicked == "clicked")
                    let ran = try await wait("the command run in the page") {
                        try? await page.webView.evaluateJavaScript(
                            "document.documentElement.dataset.ombreMenu || null"
                        ) as? String
                    }
                    #expect(ran == "ran")
                }
            }
        }

        /// Its commands to a page already open go through `tabs.sendMessage`:
        /// with "Auto reload on script enabled" on, turning a script off in
        /// its popup reloads the tab.
        @Test func turningAScriptOffInThePopupReloadsTheTab() async throws {
            guard #available(macOS 15.4, *) else { return }
            try await withTampermonkey { context in
                let uuid = try #require(try await save(Self.menuScript, with: context))
                try await dashboard(["method": "setOption", "name": "autoReload", "value": true], with: context)
                try await withExamplePage { tab, page in
                    _ = try await wait("the script") {
                        try? await page.webView.evaluateJavaScript(
                            "document.documentElement.dataset.ombreScript || null"
                        ) as? String
                    }
                    _ = try await page.webView.evaluateJavaScript("document.documentElement.dataset.before = 'yes'; 1")
                    // As its popup's switch does, for the tab shown.
                    let adapter = WebExtensionsManager.shared.adapter(for: tab)
                    let popup = try #require(context.action(for: adapter)?.popupWebView)
                    _ = try await wait("the popup") {
                        try? await popup.evaluateJavaScript(
                            "typeof chrome === 'object' && document.readyState === 'complete' ? 'ready' : null"
                        ) as? String
                    }
                    // Its welcome page (tampermonkey.net), opened on install,
                    // may come late and take the tab's place: closed, and
                    // example.com the active tab, twice in a row.
                    var settled = 0
                    let active = try await wait("example.com alone and active") {
                        tab.tabManager?.activateTab(tab)
                        let state = try? await popup.callAsyncJavaScript(
                            """
                            for (const other of await chrome.tabs.query({})) {
                                if (other.url !== "https://example.com/") await chrome.tabs.remove(other.id);
                            }
                            const [active] = await chrome.tabs.query({ active: true, lastFocusedWindow: true });
                            return active && active.url === "https://example.com/" ? "yes" : "no";
                            """,
                            contentWorld: .page
                        ) as? String
                        settled = state == "yes" ? settled + 1 : 0
                        if settled == 1 { try? await Task.sleep(for: .seconds(1)) }
                        return settled >= 2 ? "yes" : nil
                    }
                    #expect(active == "yes")
                    _ = try await popup.callAsyncJavaScript(
                        """
                        return await new Promise(done => chrome.runtime.sendMessage(
                          { method: "modifyScriptOptions", uuid, enabled: false }, () => done(1)));
                        """,
                        arguments: ["uuid": uuid],
                        contentWorld: .page
                    )
                    let reloaded = try await wait("the tab reloaded") {
                        try? await page.webView.evaluateJavaScript(
                            "document.documentElement.dataset.before ? null : location.href"
                        ) as? String
                    }
                    #expect(reloaded == "https://example.com/")
                }
            }
        }

        /// Tampermonkey installed as Ombre installs it, with "Allow User
        /// Scripts" and private windows (the test windows are private).
        @available(macOS 15.4, *)
        private func withTampermonkey(_ body: (WKWebExtensionContext) async throws -> Void) async throws {
            let manager = WebExtensionsManager.shared
            let review = try await manager.reviewFromWebStore(Self.storeID)
            manager.install(review, allowAllSites: true)
            defer { manager.remove(id: review.id) }
            manager.setAllowsUserScripts(true, id: review.id)
            manager.setAllowsPrivateBrowsing(true, id: review.id)
            // Running again with "Allow User Scripts" (its copy says so).
            let context = try await wait("Tampermonkey running with user scripts") {
                manager.installed.first { $0.id == review.id }?.context.flatMap { context in
                    context.isLoaded && context.webExtension
                        .manifest[ExtensionComplementPackage.userScriptsAllowedKey] as? Bool == true ? context : nil
                }
            }
            try await body(context)
        }

        /// A tab of a browser window the extensions know, on example.com.
        private func withExamplePage(_ body: (Tab, BrowserPage) async throws -> Void) async throws {
            try await TabManagerTestWindow.run { window in
                // Off screen, ordered in front of the others (never shown,
                // never key): the window the extensions see as the last
                // focused one, whatever the tests before left.
                let nsWindow = NSWindow(
                    contentRect: .init(x: -20000, y: -20000, width: 400, height: 300),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: true
                )
                nsWindow.isReleasedWhenClosed = false
                nsWindow.orderFront(nil)
                WebExtensionsHub.registerWindow(nsWindow, tabManager: window.tabManager, isPrivate: true)
                defer { nsWindow.close() }
                let tab = try await window.openSettled("tab")
                let page = try #require(tab.browserPage)
                try page.load(URLRequest(url: #require(URL(string: "https://example.com/"))))
                try await body(tab, page)
            }
        }

        /// Its dashboard in one of Ombre's tabs (the page Ombre makes for an
        /// extension's page): its version under its title, from
        /// `i18n.getMessage("v0version0")`, which WebKit gets wrong and
        /// Ombre's complement rebuilds. The tab's page had lost the
        /// complement: it showed "v0version0".
        @available(macOS 15.4, *)
        private func dashboardShowsTheVersion(of context: WKWebExtensionContext) async throws {
            let url = try #require(URL(string: context.baseURL.absoluteString + "options.html#nav=dashboard"))
            let page = try #require(WebExtensionsHub.extensionPage(
                for: url, spaceID: UUID(), isPrivate: false, privateSession: nil
            ))
            defer { page.teardown() }
            page.load(URLRequest(url: url))
            // Its first draw comes before it is ready: the last one counts.
            let expected = "v" + (context.webExtension.version ?? "?")
            var label: String?
            let deadline = ContinuousClock.now + .seconds(15)
            while label != expected, ContinuousClock.now < deadline {
                label = try? await page.webView.evaluateJavaScript(
                    "(document.querySelector('.version') || {}).textContent || null"
                ) as? String
                try await Task.sleep(for: .milliseconds(250))
            }
            #expect(label == expected)
        }

        /// As its editor saves a new script (its dashboard, options.html).
        @available(macOS 15.4, *)
        @discardableResult
        private func save(_ code: String, with context: WKWebExtensionContext) async throws -> String? {
            let reply = try await dashboard([
                "method": "saveScript", "uuid": "new-user-script", "code": code, "new_script": true,
                "clean": false, "force": false, "reload": false
            ], with: context)
            #expect(reply["installed"] as? Bool == true)
            return reply["uuid"] as? String
        }

        /// A message from its dashboard (options.html) to its worker, as its
        /// own pages send them; the answer.
        @available(macOS 15.4, *)
        @discardableResult
        private func dashboard(_ message: [String: Any], with context: WKWebExtensionContext) async throws
            -> [String: Any]
        {
            let page = try WKWebView(frame: .zero, configuration: #require(context.webViewConfiguration))
            let loaded = LoadWaiter()
            page.navigationDelegate = loaded
            page.load(URLRequest(url: context.baseURL.appendingPathComponent("options.html")))
            try await loaded.wait()
            return try await wait("the dashboard's answer") {
                try? await page.callAsyncJavaScript(
                    "return await new Promise(done => chrome.runtime.sendMessage(message, reply => done(reply || null)));",
                    arguments: ["message": message],
                    contentWorld: .page
                ) as? [String: Any]
            }
        }

        private func wait<T>(_ what: String, _ value: () async throws -> T?) async throws -> T {
            let deadline = ContinuousClock.now + .seconds(30)
            while ContinuousClock.now < deadline {
                if let value = try await value() { return value }
                try await Task.sleep(for: .milliseconds(250))
            }
            Issue.record("Waited too long for \(what)")
            throw CancellationError()
        }
    }
}
