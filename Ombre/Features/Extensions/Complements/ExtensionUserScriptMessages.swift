import Foundation
import os.log
@preconcurrency import WebKit

private let logger = Logger(category: "ExtensionComplements")

/// `chrome.runtime.sendMessage` from the user scripts of a world with
/// messaging (`configureWorld`) to `runtime.onUserScriptMessage` of their
/// extension's service worker, as in Chrome.
///
/// The extension is the one of the world the message comes from (Ombre's
/// handler of that world, which no page reaches), never what the message
/// says. The worker listens through a native port to Ombre's channel
/// (`connectNative`), opened by the complement; woken when it sleeps.
@available(macOS 15.4, *)
@MainActor
final class ExtensionUserScriptMessages {
    static let handlerName = ExtensionComplementScript.userScriptHandlerName
    static let noReceiver = "Could not establish connection. Receiving end does not exist." // not shown
    static let portClosed = "The message port closed before a response was received." // not shown
    static let disconnectedPort = "Attempting to use a disconnected port object" // not shown
    /// The function of a messaging world that receives its ports' messages.
    static let portDeliveryKey = "__ombreUserScriptPort" // not shown
    /// Calls it; false when the world doesn't know the port.
    static let deliverySource =
        #"const deliver = globalThis[key]; return typeof deliver === "function" && deliver(kind, port, value);"# // not shown

    /// What a message is checked against, from Ombre.
    struct Checks {
        /// The extension running now, by id.
        var context: @MainActor (String) -> WKWebExtensionContext?
        /// Whether it may use `chrome.userScripts` (its manifest).
        var allowsUserScripts: @MainActor (WKWebExtensionContext) -> Bool
        var registered: @MainActor (String) -> ExtensionUserScripts.Registered
        /// Whether it may read the frame's page (Settings › Extensions).
        var mayRead: @MainActor (WKWebExtensionContext, URL) -> Bool = ExtensionUserScriptMessages.mayRead
        /// The page of a tab as the extension sees it (`tabs.sendMessage`).
        var page: @MainActor (WKWebExtensionContext, TabLocation) -> TabPage? = { _, _ in nil }
    }

    static func mayRead(_ context: WKWebExtensionContext, _ url: URL) -> Bool {
        switch context.permissionStatus(for: url) {
        case .grantedExplicitly, .grantedImplicitly: true
        default: false
        }
    }

    /// A reply from the worker, whatever it holds (a JSON value).
    private struct Reply: @unchecked Sendable {
        let value: Any?
    }

    /// What the message comes from.
    struct Origin {
        let world: ExtensionUserScriptInjector.MessagingWorld
        /// The world WebKit says it was posted in.
        let worldName: String
        let frameURL: URL?
        let isMainFrame: Bool
        let isPrivate: Bool
    }

    var checks: Checks
    /// How long a sleeping worker has to listen again.
    var wakeTimeout: Duration = .seconds(5)

    private(set) var ports: [String: WKWebExtension.MessagePort] = [:]
    private var waiting: [String: [UUID: CheckedContinuation<WKWebExtension.MessagePort?, Never>]] = [:]
    private var pending: [String: (extensionID: String, reply: CheckedContinuation<Reply, Error>)] = [:]
    private var handlers: [String: Handler] = [:]
    /// Ports opened by user scripts (`runtime.connect`), by Ombre's id: the
    /// page, frame and world that opened each, the only ones it talks to.
    var userPorts: [String: UserPort] = [:]

    struct UserPort {
        let extensionID: String
        let worldName: String
        let isMainFrame: Bool
        weak var webView: WKWebView?
        /// Nil: the page's main frame (a port the worker opened, `tabs.connect`).
        let frame: WKFrameInfo?
        let world: WKContentWorld
    }

    /// Where a user script's port message comes from (`frame`: where the
    /// worker's messages go, needed to open a port).
    struct PortOrigin {
        let origin: Origin
        weak var webView: WKWebView?
        let frame: WKFrameInfo?
        let world: WKContentWorld
    }

    /// The ports open now (for tests).
    var openPortIDs: [String] {
        Array(userPorts.keys)
    }

    init(checks: Checks) {
        self.checks = checks
    }

    /// The handler of a messaging world, one per world (shared by the pages).
    func handler(for world: ExtensionUserScriptInjector.MessagingWorld) -> WKScriptMessageHandlerWithReply {
        if let handler = handlers[world.name] { return handler }
        let handler = Handler(world: world, messages: self)
        handlers[world.name] = handler
        return handler
    }

    /// The worker listens (`connectNative` to Ombre's channel).
    func connect(_ port: WKWebExtension.MessagePort, for context: WKWebExtensionContext) {
        let id = context.uniqueIdentifier
        if let previous = ports[id], previous !== port { closed(previous, id: id) }
        ports[id] = port
        port.messageHandler = { [weak self, weak port] message, _ in
            MainActor.assumeIsolated {
                guard let self, let port, self.ports[id] === port else { return }
                self.answer(message, extensionID: id)
            }
        }
        port.disconnectHandler = { [weak self, weak port] _ in
            MainActor.assumeIsolated {
                guard let self, let port else { return }
                self.closed(port, id: id)
            }
        }
        for continuation in (waiting.removeValue(forKey: id) ?? [:]).values {
            continuation.resume(returning: port)
        }
    }

    /// The extension stops: what waits for it gets Chrome's error.
    func extensionUnloaded(id: String) {
        if let port = ports[id] {
            closed(port, id: id)
            port.disconnect()
        }
    }

    private func closed(_ port: WKWebExtension.MessagePort, id: String) {
        guard ports[id] === port else { return }
        ports[id] = nil
        for (portID, item) in userPorts where item.extensionID == id {
            deliver("disconnect", nil, to: portID)
        }
        for (key, item) in pending where item.extensionID == id {
            pending[key] = nil
            item.reply.resume(throwing: ExtensionComplementFailure.invalid(Self.portClosed))
        }
    }

    /// `{kind: "reply", id, value}` or `{…, error}` from the worker.
    private func answer(_ message: Any?, extensionID: String) {
        if let message = message as? [String: Any], let portID = message["port"] as? String,
           userPorts[portID]?.extensionID == extensionID
        {
            switch message["kind"] as? String {
            case "portMessage": deliver("message", message["message"], to: portID)
            case "portDisconnect": deliver("disconnect", message["error"], to: portID)
            default: break
            }
            return
        }
        guard let message = message as? [String: Any], message["kind"] as? String == "reply",
              let id = message["id"] as? String, let item = pending[id], item.extensionID == extensionID
        else { return }
        pending[id] = nil
        if let error = message["error"] as? String {
            item.reply.resume(throwing: ExtensionComplementFailure.invalid(error))
        } else {
            item.reply.resume(returning: Reply(value: message["value"]))
        }
    }

    /// Checks a message, as Chrome would refuse it; the extension's context.
    func check(_ origin: Origin) throws -> WKWebExtensionContext {
        let id = origin.world.extensionID
        guard origin.worldName == origin.world.name, let context = checks.context(id) else {
            throw ExtensionComplementFailure.invalid(Self.noReceiver)
        }
        guard checks.allowsUserScripts(context) else {
            throw ExtensionComplementFailure.notAllowed("userScripts")
        }
        guard checks.registered(id).world(origin.world.worldId).messaging else {
            throw ExtensionComplementFailure
                .invalid("Messaging is not enabled for this user script world.") // not shown
        }
        guard !origin.isPrivate || context.hasAccessToPrivateData,
              let url = origin.frameURL, checks.mayRead(context, url)
        else {
            throw ExtensionComplementFailure.invalid("Cannot access the contents of this page.") // not shown
        }
        return context
    }

    /// A message from a user script: the worker's answer.
    func send(_ body: Any?, from origin: Origin) async throws -> Any? {
        let context = try check(origin)
        let id = context.uniqueIdentifier
        guard let port = await port(for: context) else {
            throw ExtensionComplementFailure.invalid(Self.noReceiver)
        }
        let messageID = UUID().uuidString
        let sender = Self.sender(of: origin, extensionID: id)
        let message = (body as? [String: Any])?["message"] ?? NSNull()
        let reply: Reply = try await withCheckedThrowingContinuation { continuation in
            pending[messageID] = (id, continuation)
            port.sendMessage(
                ["kind": "message", "id": messageID, "message": message, "sender": sender]
            ) { [weak self] error in
                guard let error else { return }
                MainActor.assumeIsolated {
                    guard let item = self?.pending.removeValue(forKey: messageID) else { return }
                    logger.notice("User script message not delivered: \(error.localizedDescription, privacy: .public)")
                    item.reply.resume(throwing: ExtensionComplementFailure.invalid(Self.noReceiver))
                }
            }
        }
        return reply.value
    }

    /// `runtime.MessageSender` of a user script, as in Chrome.
    private static func sender(of origin: Origin, extensionID: String) -> [String: Any] {
        var sender: [String: Any] = ["id": extensionID]
        if let url = origin.frameURL {
            sender["url"] = url.absoluteString
            if let scheme = url.scheme, let host = url.host {
                sender["origin"] = "\(scheme)://\(host)" + (url.port.map { ":\($0)" } ?? "")
            }
        }
        if origin.isMainFrame { sender["frameId"] = 0 }
        return sender
    }

    /// A user script's `runtime.connect`: a port to the worker's
    /// `runtime.onUserScriptConnect`, checked as a message. Its id is the
    /// page's, known there at once: what the worker sends right away
    /// reaches it. A new random id only (never one open).
    func connect(name: String, port portID: String, from source: PortOrigin) async throws {
        guard Self.isPortID(portID), userPorts[portID] == nil else {
            throw ExtensionComplementFailure.invalid(Self.noReceiver)
        }
        let context = try check(source.origin)
        let id = context.uniqueIdentifier
        guard source.webView != nil, let frame = source.frame, let port = await port(for: context),
              userPorts[portID] == nil
        else {
            throw ExtensionComplementFailure.invalid(Self.noReceiver)
        }
        userPorts[portID] = UserPort(
            extensionID: id,
            worldName: source.origin.worldName,
            isMainFrame: source.origin.isMainFrame,
            webView: source.webView,
            frame: frame,
            world: source.world
        )
        let message: [String: Any] = [
            "kind": "connect", "port": portID, "name": name,
            "sender": Self.sender(of: source.origin, extensionID: id)
        ]
        do {
            try await port.sendMessage(message)
        } catch {
            userPorts[portID] = nil
            throw ExtensionComplementFailure.invalid(Self.noReceiver)
        }
    }

    /// A port id a page made: letters, digits and dashes (a UUID).
    static func isPortID(_ value: String) -> Bool {
        (8 ... 64).contains(value.count) && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }

    /// A message on a user script's port, or its end (`message` nil and
    /// `disconnect`): only from the page and world that opened it, in the
    /// same kind of frame (its random id never reaches the page's world).
    func portMessage(_ message: Any?, disconnect: Bool, port portID: String, from source: PortOrigin) throws {
        guard let item = userPorts[portID], item.extensionID == source.origin.world.extensionID,
              item.worldName == source.origin.worldName, item.webView != nil, item.webView === source.webView,
              item.isMainFrame == source.origin.isMainFrame
        else { throw ExtensionComplementFailure.invalid(Self.disconnectedPort) }
        if disconnect {
            userPorts[portID] = nil
            ports[item.extensionID]?.sendMessage(["kind": "portDisconnect", "port": portID], completionHandler: nil)
            return
        }
        do {
            _ = try check(source.origin)
        } catch {
            end(portID, error.localizedDescription)
            throw error
        }
        guard let port = ports[item.extensionID], !port.isDisconnected else {
            end(portID, Self.noReceiver)
            throw ExtensionComplementFailure.invalid(Self.disconnectedPort)
        }
        port.sendMessage(["kind": "portMessage", "port": portID, "message": message ?? NSNull()]) { [weak self] error in
            guard error != nil else { return }
            MainActor.assumeIsolated { self?.end(portID, Self.noReceiver) }
        }
    }

    /// Ombre ends the port: both sides are told.
    private func end(_ portID: String, _ error: String) {
        guard let item = userPorts[portID] else { return }
        ports[item.extensionID]?.sendMessage(["kind": "portDisconnect", "port": portID], completionHandler: nil)
        deliver("disconnect", error, to: portID)
    }

    /// To the user script's port: a message from the worker, or its end
    /// (then forgotten). A page that can't receive it any longer, or no
    /// longer knows it (another document in the frame), ends it.
    private func deliver(_ kind: String, _ value: Any?, to portID: String) {
        guard let item = userPorts[portID] else { return }
        let isEnd = kind == "disconnect"
        if isEnd { userPorts[portID] = nil }
        guard let webView = item.webView else {
            if !isEnd { endFromPage(portID, extensionID: item.extensionID) }
            return
        }
        let frame = item.frame, world = item.world, extensionID = item.extensionID
        // In order: each call is sent before the task waits.
        Task { @MainActor [weak self, weak webView] in
            do {
                let known = try await webView?.callAsyncJavaScript(
                    Self.deliverySource,
                    arguments: ["key": Self.portDeliveryKey, "kind": kind, "port": portID, "value": value ?? NSNull()],
                    in: frame,
                    contentWorld: world
                )
                if !isEnd, known as? Bool != true { self?.endFromPage(portID, extensionID: extensionID) }
            } catch {
                if !isEnd { self?.endFromPage(portID, extensionID: extensionID) }
            }
        }
    }

    /// The page went: the worker's side of the port ends.
    private func endFromPage(_ portID: String, extensionID: String) {
        guard userPorts.removeValue(forKey: portID) != nil else { return }
        ports[extensionID]?.sendMessage(["kind": "portDisconnect", "port": portID], completionHandler: nil)
    }

    /// Its worker's port, waking it when it sleeps.
    func port(for context: WKWebExtensionContext) async -> WKWebExtension.MessagePort? {
        let id = context.uniqueIdentifier
        if let port = ports[id], !port.isDisconnected { return port }
        Task { try? await context.loadBackgroundContent() }
        let timeout = wakeTimeout
        let key = UUID()
        return await withCheckedContinuation { continuation in
            waiting[id, default: [:]][key] = continuation
            // Only this wait: another, later, has its own time.
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                guard let self, let item = waiting[id]?.removeValue(forKey: key) else { return }
                item.resume(returning: nil)
            }
        }
    }

    /// `chrome.runtime` of a messaging world: `id` and `sendMessage`,
    /// through Ombre's handler of that world only.
    static func runtimeSource(extensionID: String) -> String {
        let id = (try? JSONSerialization.data(withJSONObject: extensionID, options: .fragmentsAllowed))
            .flatMap { String(bytes: $0, encoding: .utf8) } ?? "\"\""
        return #"""
        (() => {
        const handlers = window.webkit && window.webkit.messageHandlers;
        const handler = handlers && handlers.\#(handlerName);
        if (!handler || globalThis.chrome && globalThis.chrome.runtime) return;
        const post = message => handler.postMessage(message);
        const id = \#(id);
        const unwrap = reply => {
            if (reply && typeof reply.error === "string") throw new Error(reply.error);
            return reply ? reply.value : undefined;
        };
        let lastError;
        function sendMessage(...values) {
            const callback = typeof values[values.length - 1] === "function" ? values.pop() : undefined;
            if (values.length > 1 && values[0] === id) values.shift();
            const promise = Promise.resolve(post({ message: values[0] === undefined ? null : values[0] })).then(unwrap);
            if (!callback) return promise;
            promise.then(value => callback(value), () => callback(undefined));
            return undefined;
        }
        function event(listeners = new Set()) {
            return Object.freeze({
                addListener: listener => { if (typeof listener === "function") listeners.add(listener); },
                removeListener: listener => { listeners.delete(listener); },
                hasListener: listener => listeners.has(listener),
                hasListeners: () => listeners.size > 0,
                dispatch: (...values) => listeners.forEach(listener => {
                    try { listener(...values); } catch (e) { setTimeout(() => { throw e; }); }
                })
            });
        }
        // What the extension sends (`tabs.sendMessage`, `tabs.connect`).
        const messageListeners = new Set(), connectListeners = new Set();
        const onMessage = event(messageListeners), onConnect = event(connectListeners);
        """# + portsSource + #"""
        const runtime = Object.freeze({
            id: id,
            sendMessage: sendMessage,
            connect: connect,
            onMessage: onMessage,
            onConnect: onConnect,
            get lastError() { return lastError; }
        });
        globalThis.chrome = Object.freeze({ runtime: runtime });
        globalThis.browser = globalThis.chrome;
        })();
        """# // not shown
    }

    /// `runtime.connect` of a messaging world (inside `runtimeSource`).
    private static var portsSource: String {
        #"""
        // Ports to the worker (`runtime.onUserScriptConnect`), by id.
        const ports = new Map();
        const newID = () => typeof crypto === "object" && typeof crypto.randomUUID === "function"
            ? crypto.randomUUID()
            : Array.from({ length: 4 }, () => Math.random().toString(36).slice(2, 10)).join("-");
        const ended = (open, error) => {
            if (open.closed) return;
            open.closed = true;
            ports.delete(open.id);
            lastError = error ? { message: String(error) } : undefined;
            try { open.onDisconnect.dispatch(open.port); } finally { lastError = undefined; }
        };
        const makePort = (portID, name, ready, sender) => {
            const open = { id: portID, ready: ready, closed: false, queue: [], onMessage: event(), onDisconnect: event() };
            open.port = Object.freeze({
                name: name,
                sender: sender,
                onMessage: open.onMessage,
                onDisconnect: open.onDisconnect,
                postMessage: message => {
                    if (open.closed) throw new Error("\#(disconnectedPort)");
                    const value = message === undefined ? null : JSON.parse(JSON.stringify(message));
                    if (!open.ready) return void open.queue.push(value);
                    Promise.resolve(post({ post: { port: open.id, message: value } })).then(unwrap)
                        .catch(error => ended(open, error && error.message));
                },
                disconnect: () => {
                    if (open.closed) return;
                    open.closed = true;
                    ports.delete(open.id);
                    if (open.ready) post({ disconnect: { port: open.id } });
                }
            });
            ports.set(open.id, open);
            return open;
        };
        function connect(...values) {
            if (values.length && (typeof values[0] === "string" || values[0] === undefined)) values.shift();
            const info = values[0] || {};
            // Known here at once: what the worker sends first arrives. Its
            // own messages wait until Ombre opened the port.
            const open = makePort(newID(), info.name === undefined ? "" : String(info.name), false, undefined);
            Promise.resolve(post({ connect: { name: open.port.name, port: open.id } })).then(unwrap).then(() => {
                open.ready = true;
                if (open.closed) return void post({ disconnect: { port: open.id } });
                for (const message of open.queue.splice(0)) {
                    post({ post: { port: open.id, message: message } });
                }
            }).catch(error => ended(open, error && error.message));
            return open.port;
        }
        // `tabs.sendMessage`: to `runtime.onMessage`, the first answer wins;
        // none waiting (no `true`, no promise): answered with nothing.
        const received = (message, sender) => new Promise(resolve => {
            if (!messageListeners.size) return resolve({ received: false, responded: false });
            let answered = false, later = false;
            const respond = value => {
                if (answered) return;
                let copy;
                try { copy = value === undefined ? null : JSON.parse(JSON.stringify(value)); }
                catch (e) { answered = true; return resolve({ received: true, responded: false }); }
                answered = true;
                resolve({ received: true, responded: true, value: copy });
            };
            for (const listener of Array.from(messageListeners)) {
                try {
                    const result = listener(message, sender, respond);
                    if (result === true) later = true;
                    else if (result && typeof result.then === "function") {
                        later = true;
                        result.then(respond, () => {});
                    }
                } catch (e) { setTimeout(() => { throw e; }); }
            }
            if (!later && !answered) { answered = true; resolve({ received: true, responded: false }); }
        });
        Object.defineProperty(globalThis, "\#(portDeliveryKey)", {
            value: (kind, port, value) => {
                const sender = Object.freeze(Object.assign({}, value && value.sender));
                if (kind === "tabMessage") return received(value && value.message, sender);
                if (kind === "tabConnect") {
                    // A port the extension opens (`tabs.connect`), to `runtime.onConnect`.
                    if (!connectListeners.size || ports.has(port)) return false;
                    const open = makePort(port, String(value && value.name || ""), true, sender);
                    onConnect.dispatch(open.port);
                    return true;
                }
                const open = ports.get(port);
                if (!open) return false;
                if (kind === "message") open.onMessage.dispatch(value, open.port);
                else if (kind === "disconnect") ended(open, value);
                return true;
            }
        });
        // The page goes: its ports end, as in Chrome.
        addEventListener("pagehide", () => {
            for (const open of Array.from(ports.values())) open.port.disconnect();
        });
        """# // not shown
    }

    /// A messaging world's handler: what it receives comes from that world.
    final class Handler: NSObject, WKScriptMessageHandlerWithReply {
        let world: ExtensionUserScriptInjector.MessagingWorld
        weak var messages: ExtensionUserScriptMessages?

        init(world: ExtensionUserScriptInjector.MessagingWorld, messages: ExtensionUserScriptMessages) {
            self.world = world
            self.messages = messages
        }

        func userContentController(
            _ userContentController: WKUserContentController,
            didReceive message: WKScriptMessage
        ) async -> (Any?, String?) {
            guard let messages else { return (nil, Self.notReady) }
            let origin = Origin(
                world: world,
                worldName: message.world.name ?? "",
                frameURL: message.frameInfo.request.url,
                isMainFrame: message.frameInfo.isMainFrame,
                isPrivate: message.webView.map { !$0.configuration.websiteDataStore.isPersistent } ?? true
            )
            let body = message.body as? [String: Any]
            let source = PortOrigin(
                origin: origin, webView: message.webView, frame: message.frameInfo, world: message.world
            )
            do {
                if let connect = body?["connect"] as? [String: Any], let port = connect["port"] as? String {
                    try await messages.connect(name: connect["name"] as? String ?? "", port: port, from: source)
                    return (["value": NSNull()], nil)
                }
                if let post = body?["post"] as? [String: Any], let port = post["port"] as? String {
                    try messages.portMessage(post["message"], disconnect: false, port: port, from: source)
                    return (["value": NSNull()], nil)
                }
                if let end = body?["disconnect"] as? [String: Any], let port = end["port"] as? String {
                    try messages.portMessage(nil, disconnect: true, port: port, from: source)
                    return (["value": NSNull()], nil)
                }
                return try await (["value": messages.send(message.body, from: origin) ?? NSNull()], nil)
            } catch {
                return (["error": error.localizedDescription], nil)
            }
        }

        private static let notReady = "Ombre isn't ready." // not shown
    }
}
