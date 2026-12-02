import AppKit
import Foundation
@testable import Ombre
import Testing
@preconcurrency import WebKit

extension TabManagerTests {
    /// An extension finds the browser window (`windows.getCurrent`, then
    /// `windows.get` with its id) from its popup and from its background,
    /// whether the window came before or after the extension loaded. A window
    /// not on screen yet when the extension loads (at launch) counts:
    /// Bitwarden's background failed there, and its popup stayed empty.
    @MainActor
    struct ExtensionWindows {
        private static let check = """
        async function check() {
          try {
            const current = await browser.windows.getCurrent();
            if (!current || current.id == null) return "no-window";
            const same = await browser.windows.get(current.id);
            return same && same.id === current.id ? "ok" : "other-window";
          } catch (e) {
            return "error: " + e.message;
          }
        }
        """

        private static func makeExtension() throws -> URL {
            let folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("windows-extension-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let files = [
                "manifest.json": """
                {"manifest_version": 3, "name": "Windows probe", "version": "1.0",
                 "background": {"service_worker": "background.js"}, "permissions": ["tabs"],
                 "action": {"default_popup": "popup.html"}}
                """,
                "background.js": check + """

                browser.runtime.onMessage.addListener((message, sender, sendResponse) => {
                  check().then(sendResponse);
                  return true;
                });
                """,
                "popup.html": "<html><body><script src=\"popup.js\"></script></body></html>",
                "popup.js": check + """

                check().then(r => { document.documentElement.dataset.popup = r; });
                browser.runtime.sendMessage("check")
                  .then(r => { document.documentElement.dataset.background = r; })
                  .catch(e => { document.documentElement.dataset.background = "error: " + e.message; });
                """
            ]
            for (name, text) in files {
                try text.write(to: folder.appendingPathComponent(name), atomically: true, encoding: .utf8)
            }
            return folder
        }

        /// A browser window, never shown (as at launch, before it is on screen).
        private static func register(_ window: TabManagerTestWindow) -> NSWindow {
            let nsWindow = NSWindow(
                contentRect: .init(x: 0, y: 0, width: 400, height: 300),
                styleMask: [.titled],
                backing: .buffered,
                defer: true
            )
            nsWindow.isReleasedWhenClosed = false
            WebExtensionsHub.registerWindow(nsWindow, tabManager: window.tabManager, isPrivate: false)
            return nsWindow
        }

        @available(macOS 15.4, *)
        private static func load(_ folder: URL) async throws -> WKWebExtensionContext {
            let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
            let id = UUID().uuidString
            context.uniqueIdentifier = id
            ExtensionBaseURL.registerScheme()
            ExtensionBaseURL.apply(to: context, id: id)
            context.setPermissionStatus(.grantedExplicitly, for: .tabs)
            try WebExtensionsManager.shared.controller.load(context)
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                context.loadBackgroundContent { error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume() }
                }
            }
            return context
        }

        /// The popup's page, as an action shows it.
        @available(macOS 15.4, *)
        private static func popupAnswers(of context: WKWebExtensionContext) async throws -> [String?] {
            let configuration = try #require(context.webViewConfiguration)
            let webView = WKWebView(frame: .init(x: 0, y: 0, width: 300, height: 400), configuration: configuration)
            webView.load(URLRequest(url: context.baseURL.appendingPathComponent("popup.html")))
            var answers: [String?] = []
            for key in ["popup", "background"] {
                try await answers.append(value(key, in: webView))
            }
            return answers
        }

        private static func value(_ key: String, in webView: WKWebView) async throws -> String? {
            let clock = ContinuousClock()
            let deadline = clock.now + .seconds(10)
            while clock.now < deadline {
                let value = try? await webView.evaluateJavaScript("document.documentElement.dataset.\(key) ?? null")
                if let answer = value as? String { return answer }
                try? await Task.sleep(for: .milliseconds(50))
            }
            Issue.record("No answer for \(key)")
            return nil
        }

        @Test(arguments: [true, false])
        func theWindowIsFoundFromThePopupAndTheBackground(windowFirst: Bool) async throws {
            guard #available(macOS 15.4, *) else { return }
            try await TabManagerTestWindow.run { window in
                let folder = try Self.makeExtension()
                defer { try? FileManager.default.removeItem(at: folder) }
                var nsWindow = windowFirst ? Self.register(window) : nil
                let context = try await Self.load(folder)
                defer { try? WebExtensionsManager.shared.controller.unload(context) }
                if nsWindow == nil { nsWindow = Self.register(window) }
                defer { nsWindow?.close() }

                let answers = try await Self.popupAnswers(of: context)
                #expect(answers == ["ok", "ok"], "\(answers)")
            }
        }
    }
}

/// An extension whose files fail their code signature check (its popup an
/// empty bubble until Ombre was quit) is loaded again, once.
@MainActor
struct ExtensionSignatureRecoveryTests {
    @Test func aSignatureFailureReloadsTheExtensionOnce() {
        guard #available(macOS 15.4, *) else { return }
        let failure = NSError(
            domain: WKWebExtension.errorDomain,
            code: WKWebExtension.Error.Code.invalidResourceCodeSignature.rawValue
        )
        let other = NSError(domain: WKWebExtension.errorDomain, code: WKWebExtension.Error.Code.unknown.rawValue)
        let id = UUID().uuidString

        #expect(!ExtensionSignatureRecovery.shouldReload(id, errors: [other]))
        #expect(ExtensionSignatureRecovery.shouldReload(id, errors: [other, failure]))
        // Not in a loop.
        #expect(!ExtensionSignatureRecovery.shouldReload(id, errors: [failure]))
        #expect(ExtensionSignatureRecovery.shouldReload(UUID().uuidString, errors: [failure]))
    }
}
