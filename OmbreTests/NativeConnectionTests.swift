import Foundation
@testable import Ombre
import Testing
import WebKit

/// An extension asking for its Safari app (`runtime.connectNative`) gets a
/// port that stays open, silent: Bitwarden logs an error at any close (a
/// script error for WebKit) and connects again 10 s later, endlessly.
@MainActor
struct NativeConnectionTests {
    /// Bitwarden writes to the port at once (the Safari app is always there),
    /// and connects again whenever it closes.
    @available(macOS 15.4, *)
    @Test(arguments: [false, true])
    func aConnectionStaysOpenWithoutErrors(writes: Bool) async throws {
        let source = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: source) }
        let manifest = """
        {"manifest_version": 3, "name": "Native test", "description": "N", "version": "1.0",
         "permissions": ["nativeMessaging"],
         "background": {"service_worker": "background.js"}}
        """
        try Data(manifest.utf8).write(to: source.appendingPathComponent("manifest.json"))
        let script = """
        const report = text => chrome.runtime.sendNativeMessage("com.example.app", { command: "result", text });
        function connect() {
                // Kept, as Bitwarden does (`this.port`).
            const port = globalThis.port = chrome.runtime.connectNative("com.example.app");
            port.onMessage.addListener(message => report("got " + message.command));
            port.onDisconnect.addListener(() => {
                console.error("NativeMessaging port disconnected");
                setTimeout(connect, 200);
            });
            \(writes ? "port.postMessage({ command: \"hello\" });" : "")
        }
        connect();
        """
        try Data(script.utf8).write(to: source.appendingPathComponent("background.js"))

        let store = UUID()
        let controller = WKWebExtensionController(configuration: .init(identifier: store))
        let delegate = Recorder()
        controller.delegate = delegate
        let webKit = try #require(ExtensionDataFolder.webKit)
        let storeFolder = webKit.appendingPathComponent("WebExtensions/\(store.uuidString)")
        defer { try? FileManager.default.removeItem(at: storeFolder) }
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: source))
        context.setPermissionStatus(.grantedExplicitly, for: .nativeMessaging)
        try controller.load(context)
        defer { try? controller.unload(context) }

        let deadline = ContinuousClock.now + .seconds(10)
        while delegate.connections == 0 || (writes && delegate.results.isEmpty), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        // The old close came after 1 s: twice that, and its new connection.
        try await Task.sleep(for: .seconds(2))
        #expect(delegate.connections == 1, "\(delegate.results)")
        #expect(context.errors.isEmpty, "\(context.errors.map(\.localizedDescription))")
        // What it writes is answered with Bitwarden's app's "not there".
        #expect(delegate.results == (writes ? ["got disconnected"] : []), "\(delegate.results)")
        #expect(delegate.ports.allSatisfy { port in NativeAppPort.open.contains { $0 === port } })
    }
}

@available(macOS 15.4, *)
@MainActor
private final class Recorder: NSObject, WKWebExtensionControllerDelegate {
    var connections = 0
    var results: [String] = []
    var ports: [WKWebExtension.MessagePort] = []

    func webExtensionController(
        _ controller: WKWebExtensionController,
        connectUsing port: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        connections += 1
        ports.append(port)
        NativeAppPort.accept(port, completionHandler: completionHandler)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        sendMessage message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext,
        replyHandler: @escaping (Any?, (any Error)?) -> Void
    ) {
        if let text = (message as? [String: Any])?["text"] as? String { results.append(text) }
        replyHandler(nil, nil)
    }
}
