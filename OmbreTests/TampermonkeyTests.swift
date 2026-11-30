import Foundation
@testable import Ombre
import Testing
import WebKit

extension TabManagerTests {
    /// The real Tampermonkey, from the Chrome Web Store (downloaded, as
    /// Ombre installs it): a user script saved through its own dashboard
    /// runs in a page. Needs the network: `OMBRE_SKIP_NETWORK_TESTS=1`
    /// skips it (offline).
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

        @Test func aSavedUserScriptRunsInThePage() async throws {
            guard #available(macOS 15.4, *) else { return }
            let manager = WebExtensionsManager.shared
            let review = try await manager.reviewFromWebStore(Self.storeID)
            manager.install(review, allowAllSites: true)
            defer { manager.remove(id: review.id) }
            manager.setAllowsUserScripts(true, id: review.id)
            // The test windows are private.
            manager.setAllowsPrivateBrowsing(true, id: review.id)
            let context = try await wait("Tampermonkey running") {
                manager.installed.first { $0.id == review.id }?.context
            }
            try await save(Self.script, with: context)

            try await TabManagerTestWindow.run { window in
                let nsWindow = NSWindow(
                    contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                    styleMask: [.titled],
                    backing: .buffered,
                    defer: true
                )
                nsWindow.isReleasedWhenClosed = false
                WebExtensionsHub.registerWindow(nsWindow, tabManager: window.tabManager, isPrivate: true)
                defer { nsWindow.close() }
                let tab = try await window.openSettled("tab")
                let page = try #require(tab.browserPage)
                try page.load(URLRequest(url: #require(URL(string: "https://example.com/"))))
                let banner = try await wait("the user script's banner") {
                    try? await page.webView.evaluateJavaScript(
                        "(document.getElementById('ombre-test-banner') || {}).textContent || null"
                    ) as? String
                }
                #expect(banner == "Tampermonkey works")
            }
        }

        /// As its editor saves a new script (its dashboard, options.html).
        @available(macOS 15.4, *)
        private func save(_ code: String, with context: WKWebExtensionContext) async throws {
            let dashboard = try WKWebView(frame: .zero, configuration: #require(context.webViewConfiguration))
            let loaded = LoadWaiter()
            dashboard.navigationDelegate = loaded
            dashboard.load(URLRequest(url: context.baseURL.appendingPathComponent("options.html")))
            try await loaded.wait()
            let saved = try await wait("the script saved") {
                try? await dashboard.callAsyncJavaScript(
                    """
                    return await new Promise(done => chrome.runtime.sendMessage({ method: "saveScript",
                      uuid: "new-user-script", code, new_script: true, clean: false, force: false, reload: false },
                      reply => done(reply && reply.installed === true ? "yes" : null)));
                    """,
                    arguments: ["code": code],
                    contentWorld: .page
                ) as? String
            }
            #expect(saved == "yes")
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
