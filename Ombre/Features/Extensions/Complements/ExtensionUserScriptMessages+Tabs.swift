import Foundation
@preconcurrency import WebKit

/// Where a tab is, as the extension sees it (`tabs.get`): WebKit gives
/// extensions numbers of its own, which Ombre doesn't see. Ombre lists its
/// windows and their tabs to WebKit in an order it knows: the tab at
/// `index`, with this address, in the window at `windowPosition` when two
/// windows have one.
struct TabLocation: Equatable {
    let windowPosition: Int?
    let index: Int
    let url: String

    init?(_ details: [String: Any]) {
        guard let index = (details["index"] as? NSNumber)?.intValue, index >= 0,
              let url = details["url"] as? String
        else { return nil }
        self.index = index
        self.url = url
        windowPosition = (details["windowPosition"] as? NSNumber)?.intValue
    }
}

/// A tab's web page, for its user scripts: an extension's own page is none.
@MainActor
struct TabPage {
    let webView: WKWebView
    let isPrivate: Bool
    /// The user scripts' worlds installed in it (`ExtensionUserScriptInjector`).
    let worlds: [WKContentWorld]
}

/// `tabs.sendMessage` and `tabs.connect` to the user scripts of a tab, as in
/// Chrome: to `runtime.onMessage` and `runtime.onConnect` of the worlds with
/// messaging of the extension, in the tab's main frame, checked as their own
/// messages (the extension may use them, the website and private windows).
@available(macOS 15.4, *)
@MainActor
extension ExtensionUserScriptMessages {
    /// `tabs.sendMessage`: `{received, responded, value}`, the first answer
    /// of the tab's worlds, asked together (one that holds its answer
    /// doesn't keep the others').
    func tabMessage(_ details: [String: Any], context: WKWebExtensionContext) async throws -> [String: Any] {
        let none: [String: Any] = ["received": false, "responded": false]
        guard let (page, worlds) = try target(details, context: context) else { return none }
        let value: [String: Any] = [
            "message": details["message"] ?? NSNull(),
            "sender": ["id": context.uniqueIdentifier]
        ]
        let webView = page.webView
        let state = Gathering(count: worlds.count)
        let payload = JSONValue(value)
        let reply: JSONValue = await withCheckedContinuation { continuation in
            state.finish = { continuation.resume(returning: JSONValue($0)) }
            for world in worlds {
                Task { @MainActor in
                    let answer = try? await webView.callAsyncJavaScript(
                        Self.deliverySource,
                        arguments: [
                            "key": Self.portDeliveryKey, "kind": "tabMessage", "port": "", "value": payload.value
                        ],
                        in: nil,
                        contentWorld: world
                    ) as? [String: Any]
                    state.add(answer ?? [:])
                }
            }
        }
        return reply.value
    }

    /// Plain JSON values between tasks of the main actor.
    private struct JSONValue: @unchecked Sendable {
        let value: [String: Any]

        init(_ value: [String: Any]) {
            self.value = value
        }
    }

    /// The worlds' answers as they come: the first that answered, else
    /// whether one received it, once all did.
    @MainActor
    private final class Gathering {
        private var remaining: Int
        private var received = false
        var finish: (([String: Any]) -> Void)?

        init(count: Int) {
            remaining = count
        }

        func add(_ answer: [String: Any]) {
            guard let done = finish else { return }
            if answer["responded"] as? Bool == true {
                finish = nil
                return done(answer)
            }
            received = received || answer["received"] as? Bool == true
            remaining -= 1
            if remaining == 0 {
                finish = nil
                done(["received": received, "responded": false])
            }
        }
    }

    /// `tabs.connect`: a port from the worker (its id) to the first of the
    /// tab's worlds that listens; whether one did.
    func tabConnect(_ details: [String: Any], context: WKWebExtensionContext) async throws -> [String: Any] {
        guard let portID = details["port"] as? String, Self.isPortID(portID), userPorts[portID] == nil,
              let (page, worlds) = try target(details, context: context),
              // Its worker's channel (opened by the complement), waited for.
              await port(for: context) != nil, userPorts[portID] == nil
        else { return ["connected": false] }
        let value: [String: Any] = [
            "name": details["name"] as? String ?? "",
            "sender": ["id": context.uniqueIdentifier]
        ]
        for world in worlds {
            // Known before the page has it: what the page sends at once arrives.
            userPorts[portID] = UserPort(
                extensionID: context.uniqueIdentifier,
                worldName: world.name ?? "",
                isMainFrame: true,
                webView: page.webView,
                frame: nil,
                world: world
            )
            let listened = try? await page.webView.callAsyncJavaScript(
                Self.deliverySource,
                arguments: ["key": Self.portDeliveryKey, "kind": "tabConnect", "port": portID, "value": value],
                in: nil,
                contentWorld: world
            ) as? Bool
            if listened == true { return ["connected": true] }
            userPorts[portID] = nil
        }
        return ["connected": false]
    }

    /// The tab's page and its worlds this message may reach; nil when none
    /// (another frame than the main one: not reached).
    private func target(
        _ details: [String: Any],
        context: WKWebExtensionContext
    ) throws -> (TabPage, [WKContentWorld])? {
        guard checks.allowsUserScripts(context) else { throw ExtensionComplementFailure.notAllowed("userScripts") }
        if let frameId = (details["frameId"] as? NSNumber)?.intValue, frameId != 0 { return nil }
        guard let location = TabLocation(details), let page = checks.page(context, location),
              !page.isPrivate || context.hasAccessToPrivateData,
              let url = page.webView.url, checks.mayRead(context, url)
        else { return nil }
        let id = context.uniqueIdentifier
        let prefix = ExtensionUserScriptInjector.worldName(extensionID: id, worldId: nil)
        let registered = checks.registered(id)
        let worlds = page.worlds.filter { world in
            guard let name = world.name, name.hasPrefix(prefix) else { return false }
            let worldId = String(name.dropFirst(prefix.count))
            return registered.world(worldId.isEmpty ? nil : worldId).messaging
        }
        return worlds.isEmpty ? nil : (page, worlds)
    }
}
