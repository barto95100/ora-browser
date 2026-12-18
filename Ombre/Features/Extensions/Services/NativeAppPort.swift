import WebKit

/// What an extension gets when it asks for its app (`runtime.connectNative`):
/// only Safari can reach the app part of a Safari extension.
///
/// The port is accepted and kept open, silent. Any close is an error for
/// Bitwarden ("NativeMessaging port disconnected because of error: unknown",
/// a script error for WebKit), and it connects again 10 s later, endlessly;
/// open, it asks no more. A refusal is a runtime error at each try too.
///
/// What the extension writes on it is answered "disconnected", the word of
/// Bitwarden's app for "not there": its calls (Touch ID…) fail at once
/// instead of waiting a minute, and it closes the port itself, without an
/// error (its next retry, 10 s later, opens one that stays). Other
/// extensions don't know the word and ignore it.
@available(macOS 15.4, *)
@MainActor
enum NativeAppPort {
    /// The ports kept open, until the extension closes them (WebKit closes
    /// them when it unloads).
    private(set) static var open: [WKWebExtension.MessagePort] = []
    /// More is a leak: closed ones go first, then the oldest.
    static let maximumOpen = 16

    /// Bitwarden's "sleep": its app answers after 10 s, which keeps its
    /// background alive and paces its vault timeout check; refused at once,
    /// it was asked again at once, endlessly. Answered the same way. Only the
    /// extension's background is woken, by its own question.
    nonisolated static let sleepDelay: Duration = .seconds(10)

    static func accept(
        _ port: WKWebExtension.MessagePort,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        port.messageHandler = { [weak port] _, _ in
            MainActor.assumeIsolated {
                port?.sendMessage(["command": "disconnected"], completionHandler: nil)
            }
        }
        port.disconnectHandler = { [weak port] _ in
            MainActor.assumeIsolated { open.removeAll { $0 === port } }
        }
        open.removeAll(where: \.isDisconnected)
        if open.count >= maximumOpen {
            open.removeFirst().disconnect()
        }
        open.append(port)
        completionHandler(nil)
    }

    static func answerSleep(
        _ message: Any,
        after delay: Duration = sleepDelay,
        replyHandler: @escaping (Any?, (any Error)?) -> Void
    ) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay / .seconds(1)) {
            replyHandler(message, nil)
        }
    }
}
