import Foundation
@testable import Ombre
import Testing
import WebKit

/// A list chosen in its menu with the mouse gets `mouseup` and `click` after
/// `change`, as in Firefox and Chrome: a site that only listens to click on
/// it (an administration tool) did nothing in Ombre.
@MainActor
struct SelectMenuClickTests {
    /// Listens only to click on the lists (and, for the order, to change on
    /// one), in the page and in a frame.
    private static let page = """
    <select id="list"><option></option><option value="0">bloquer</option>
      <option value="3">envoyer courriel de bienvenue</option></select>
    <select id="multiple" multiple><option value="a">a</option><option value="b">b</option></select>
    <select id="tall" size="3"><option value="a">a</option><option value="b">b</option></select>
    <div id="host"></div>
    <iframe id="frame" srcdoc="<select id=list><option></option><option value=0>bloquer</option></select>"></iframe>
    <script>
      window.events = [];
      function listen(doc, name) {
        for (const id of ['list', 'multiple', 'tall']) {
          const list = doc.getElementById(id);
          if (!list) continue;
          list.addEventListener('click', (e) => events.push(
            `${name}:${id}:click:${e.target.tagName}:${list.value}:${e.detail}:${e.bubbles}`));
        }
        doc.addEventListener('mouseup', (e) => events.push(`${name}:mouseup:${e.target.tagName}`));
      }
      listen(document, 'page');
      document.getElementById('list').addEventListener('change', () => events.push('page:list:change'));
      // A page's own listener on the document (jQuery's delegation): before the click.
      document.addEventListener('change', (e) => events.push(`page:document:change:${e.target.id}`));
      // A list in a shadow root (a web component).
      const shadow = document.getElementById('host').attachShadow({ mode: 'open' });
      shadow.innerHTML = '<select id="inner"><option></option><option value="1">un</option></select>';
      shadow.getElementById('inner').addEventListener('click', (e) =>
        events.push(`shadow:inner:click:${e.target.tagName}:${e.detail}`));
      // The user's gestures, as WebKit sends them for a choice in the menu.
      window.choose = function (doc, id, value, { mouse = true, key = false } = {}) {
        const list = doc.getElementById(id);
        if (mouse) list.dispatchEvent(new MouseEvent('mousedown', { bubbles: true, composed: true, button: 0 }));
        if (key) list.dispatchEvent(new KeyboardEvent('keydown', { bubbles: true, composed: true, key: 'ArrowDown' }));
        list.value = value;
        list.dispatchEvent(new Event('input', { bubbles: true }));
        list.dispatchEvent(new Event('change', { bubbles: true }));
      };
    </script>
    """

    private func makeWebView(requiresUserEvents: Bool) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let script = SelectMenuClickScript.userScript
        configuration.userContentController.addUserScript(WKUserScript(
            source: SelectMenuClickScript.source(requiresUserEvents: requiresUserEvents),
            injectionTime: .atDocumentStart,
            forMainFrameOnly: script.forMainFrameOnly,
            in: BrowserPage.contentWorld(script.world)
        ))
        return WKWebView(frame: .init(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
    }

    private func load(_ webView: WKWebView) async throws {
        webView.loadHTMLString(Self.page, baseURL: URL(string: "https://admin.example/"))
        for _ in 0 ..< 100 {
            let ready = try? await webView.evaluateJavaScript(
                "typeof window.choose === 'function' && !!document.getElementById('frame').contentDocument"
                    + "?.getElementById('list')"
            )
            if ready as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("The page didn't load")
    }

    private func events(after action: String, in webView: WKWebView) async throws -> [String] {
        let value = try await webView.evaluateJavaScript("events.length = 0; \(action); events")
        return value as? [String] ?? []
    }

    @Test func aChoiceInTheMenuClicksTheOptionAfterChange() async throws {
        let webView = makeWebView(requiresUserEvents: false)
        try await load(webView)

        let events = try await events(after: "choose(document, 'list', '3')", in: webView)
        #expect(events == [
            "page:list:change", "page:document:change:list", "page:mouseup:OPTION", "page:list:click:OPTION:3:0:true"
        ])
    }

    @Test func inAShadowRootToo() async throws {
        let webView = makeWebView(requiresUserEvents: false)
        try await load(webView)

        let events = try await events(
            after: "choose(document.getElementById('host').shadowRoot, 'inner', '1')",
            in: webView
        )
        #expect(events.contains("shadow:inner:click:OPTION:0"), "\(events)")
        #expect(events.count(where: { $0.contains("click") }) == 1, "\(events)")
    }

    @Test func inAFrameToo() async throws {
        let webView = makeWebView(requiresUserEvents: false)
        try await load(webView)

        let events = try await events(
            after: """
            const frame = document.getElementById('frame').contentDocument;
            listen(frame, 'frame'); choose(frame, 'list', '0')
            """,
            in: webView
        )
        #expect(events == ["frame:mouseup:OPTION", "frame:list:click:OPTION:0:0:true"])
    }

    /// Nothing for a choice with the keyboard, a list showing several
    /// options, or a list changed by a script; and once per choice.
    @Test func nothingElseGetsAClick() async throws {
        let webView = makeWebView(requiresUserEvents: false)
        try await load(webView)

        for action in [
            "choose(document, 'list', '0', { mouse: false })",
            "choose(document, 'list', '0', { key: true })",
            "choose(document, 'multiple', 'b')",
            "choose(document, 'tall', 'b')"
        ] {
            let events = try await events(after: action, in: webView)
            #expect(!events.contains { $0.contains("click") || $0.contains("mouseup") }, "\(action): \(events)")
        }
        // A second change without the menu opened again.
        _ = try await events(after: "choose(document, 'list', '3')", in: webView)
        let again = try await events(
            after: """
            const list = document.getElementById('list'); list.value = '0';
            list.dispatchEvent(new Event('change', { bubbles: true }))
            """,
            in: webView
        )
        #expect(again == ["page:list:change", "page:document:change:list"])
    }

    /// In Ombre, only the user's own events count: a page's script that
    /// sends them gets no click.
    @Test func aPagesOwnEventsGetNoClick() async throws {
        let webView = makeWebView(requiresUserEvents: true)
        try await load(webView)

        let events = try await events(after: "choose(document, 'list', '3')", in: webView)
        #expect(events == ["page:list:change", "page:document:change:list"])
    }

    @Test func ombrePagesGetTheScriptInItsWorldInEveryFrame() {
        let script = OmbreBrowserScripts.userScripts().first { $0.name == SelectMenuClickScript.userScript.name }
        #expect(script?.world == .app)
        #expect(script?.forMainFrameOnly == false)
        #expect(script?.injectionTime == .atDocumentStart)
        #expect(script?.source.contains("const requiresUserEvents = true;") == true)
    }
}
