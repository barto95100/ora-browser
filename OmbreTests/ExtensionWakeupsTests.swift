import Foundation
@testable import Ombre
import Testing
import WebKit

/// While nothing changes, Ombre's answers to an extension never make it send
/// runtime messages to its pages (each one wakes a page's process): an
/// extension that acts like Bitwarden (its "sleep" loop, a native connection
/// it opens again when it closes, `chrome.idle`) and tells its pages about
/// each change.
@MainActor
@Suite(.serialized)
struct ExtensionWakeupsTests {
    private static let manifest = #"{"manifest_version":3,"name":"W","description":"W","version":"1","#
        + #""permissions":["idle","nativeMessaging"],"background":{"service_worker":"sw.js"}}"#

    private static let worker = """
    const tell = message => chrome.runtime.sendMessage(message).catch(() => {});
    function connect() {
        // Kept, as Bitwarden does (`this.port`).
        const port = globalThis.port = chrome.runtime.connectNative("com.example.app");
        port.onDisconnect.addListener(() => {
            console.error("NativeMessaging port disconnected");
            tell({ disconnected: true });
            setTimeout(connect, 200);
        });
    }
    connect();
    (async () => {
        for (;;) {
            await chrome.runtime.sendNativeMessage("com.example.app", { command: "sleep" });
            chrome.runtime.sendNativeMessage("probe", "slept");
        }
    })();
    chrome.idle.setDetectionInterval(15);
    chrome.idle.onStateChanged.addListener(state => tell({ idle: state }));
    chrome.runtime.onMessage.addListener(message => {
        if (message !== "ping") return;
        chrome.runtime.sendNativeMessage("probe", "worker got ping");
        tell({ pong: true });
    });
    """

    private static let page = """
    <script src="page.js"></script>
    """

    private static let pageScript = """
    chrome.runtime.onMessage.addListener(message =>
        chrome.runtime.sendNativeMessage("probe", "page got " + JSON.stringify(message)));
    chrome.runtime.sendNativeMessage("probe", "page ready");
    chrome.runtime.sendMessage("ping").catch(error => chrome.runtime.sendNativeMessage("probe", "ping " + error));
    """

    @Test func nothingChangesNoRuntimeMessage() async throws {
        guard #available(macOS 15.4, *) else { return }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wake-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let files = [
            "manifest.json": Self.manifest,
            "sw.js": Self.worker,
            "page.html": Self.page,
            "page.js": Self.pageScript
        ]
        for (path, content) in files {
            try content.write(to: folder.appendingPathComponent(path), atomically: true, encoding: .utf8)
        }
        #expect(ExtensionComplementPackage.add(toFolder: folder)?.apis == ["idle"])
        let user = ExtensionIdleNotificationsTests.User()
        // Close to its interval (15 s): a timer would look again within a second.
        user.since = 14.9
        let defaults = try #require(UserDefaults(suiteName: "ExtensionWakeupsTests-\(UUID().uuidString)"))
        let complements = ExtensionComplements(
            privacy: ExtensionPrivacy(settings: ExtensionComplementTests.Setting(), defaults: defaults, key: "p"),
            idle: ExtensionIdle(source: user.source, usesSystemEvents: false),
            grants: ExtensionComplementGrants(defaults: defaults, key: "grants")
        )
        let delegate = AppLike(complements: complements)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        controller.delegate = delegate
        ExtensionBaseURL.registerScheme()
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
        let id = UUID().uuidString
        context.uniqueIdentifier = id
        ExtensionBaseURL.apply(to: context, id: id)
        context.setPermissionStatus(.grantedExplicitly, for: .nativeMessaging)
        context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.Permission(rawValue: "idle"))
        complements.loadedContext = { $0 == id ? context : nil }
        try controller.load(context)
        defer {
            try? controller.unload(context)
            complements.extensionUnloaded(context)
        }
        // One of its pages, listening.
        let configuration = try #require(context.webViewConfiguration)
        let page = WKWebView(frame: .zero, configuration: configuration)
        page.load(URLRequest(url: context.baseURL.appendingPathComponent("page.html")))
        // It hears the extension's messages.
        try await delegate.wait(for: #"page got {"pong":true}"#)
        let heard = delegate.messages.filter { $0.hasPrefix("page got") }.count

        // The user, active now, becomes idle: no notification, nothing told;
        // its "sleep" loop runs, its connection stays.
        user.since = 30
        try await Task.sleep(for: .seconds(3))
        #expect(delegate.messages.filter { $0.hasPrefix("page got") }.count == heard)
        #expect(delegate.messages.filter { $0 == "slept" }.count >= 5)
        #expect(delegate.connections == 1)
        #expect(context.errors.isEmpty, "\(context.errors.map(\.localizedDescription))")

        #expect(complements.idle.isWatching)

        // A real change (its app goes away): the page is told.
        #expect(delegate.ports.map(\.isDisconnected) == [false])
        for port in delegate.ports {
            port.disconnect()
        }
        try await delegate.wait(for: #"page got {"disconnected":true}"#)
        _ = page
    }
}

/// Ombre's answers to an extension's app (`NativeAppPort`), the "sleep"
/// shortened; what the extension tells "probe" is recorded.
@available(macOS 15.4, *)
@MainActor
private final class AppLike: NSObject, WKWebExtensionControllerDelegate {
    let complements: ExtensionComplements
    var messages: [String] = []
    var connections = 0
    var ports: [WKWebExtension.MessagePort] = []

    init(complements: ExtensionComplements) {
        self.complements = complements
    }

    func wait(for message: String) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !messages.contains(message), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        try #require(messages.contains(message), "waited for \(message), got \(messages)")
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        sendMessage message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext,
        replyHandler: @escaping (Any?, (any Error)?) -> Void
    ) {
        if applicationIdentifier == ExtensionComplements.applicationIdentifier {
            Task { @MainActor in
                do {
                    let value = try await complements.handle(message, from: extensionContext)
                    replyHandler(["value": value ?? NSNull()], nil)
                } catch {
                    replyHandler(["error": error.localizedDescription], nil)
                }
            }
            return
        }
        if (message as? [String: Any])?["command"] as? String == "sleep" {
            NativeAppPort.answerSleep(message, after: .milliseconds(200), replyHandler: replyHandler)
            return
        }
        if let text = message as? String { messages.append(text) }
        replyHandler(nil, nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        connectUsing port: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        if port.applicationIdentifier == ExtensionComplements.applicationIdentifier,
           complements.connect(port, for: extensionContext)
        {
            completionHandler(nil)
            return
        }
        connections += 1
        ports.append(port)
        NativeAppPort.accept(port, completionHandler: completionHandler)
    }
}
