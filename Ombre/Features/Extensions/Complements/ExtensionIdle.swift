import AppKit
import CoreGraphics

/// `chrome.idle`, which WebKit lacks: whether the user is active, idle (no
/// input for the extension's detection interval) or the screen is locked,
/// as in Chrome (the interval from 15 s, 60 s by default).
///
/// Watched only while an extension listens to `onStateChanged`, from the
/// Mac's notifications only, never a timer: the screen locks or unlocks, the
/// display or the Mac sleeps (idle) or wakes, Ombre becomes active; and,
/// while the user is idle, their first mouse or key event. So the event comes
/// with the display's sleep rather than at the end of the interval (a display
/// that never sleeps: never told idle), and while the display sleeps the user
/// is idle whatever the interval; otherwise `queryState` reads the last input.
@MainActor
final class ExtensionIdle {
    /// Where the user's state comes from (the tests give their own).
    struct Source {
        var secondsSinceInput: @MainActor () -> TimeInterval
        var isLocked: @MainActor () -> Bool

        static var system: Source {
            Source(
                secondsSinceInput: {
                    // Any input event (kCGAnyInputEventType).
                    CGEventType(rawValue: ~0).map {
                        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0)
                    } ?? 0
                },
                isLocked: {
                    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
                    return session?["CGSSessionScreenIsLocked"] as? Bool == true // not shown
                }
            )
        }
    }

    static let defaultInterval = 60
    static let minimumInterval = 15
    /// Chrome's longest: 4 hours.
    static let maximumInterval = 4 * 60 * 60

    var source: Source
    /// The state changed for an extension that listens.
    var stateChanged: (_ extensionID: String, _ state: String) -> Void = { _, _ in }

    private var intervals: [String: Int] = [:]
    /// The extensions that listen, and the state they were told last.
    private var watching: [String: String] = [:]
    /// The display or the Mac sleeps: the user is idle.
    private var asleep = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    /// While the user is idle: their first mouse or key event.
    private var inputMonitors: [Any] = []
    /// The Mac's notifications and events (not in the tests).
    private let usesSystemEvents: Bool

    init(source: Source = .system, usesSystemEvents: Bool = true) {
        self.source = source
        self.usesSystemEvents = usesSystemEvents
    }

    func handle(_ method: String, _ details: [String: Any], extensionID: String) throws -> Any? {
        switch method {
        case "queryState":
            guard let seconds = details["detectionIntervalInSeconds"] as? Int else {
                throw ExtensionComplementFailure.invalid("Invalid detectionIntervalInSeconds.") // not shown
            }
            return state(interval: Self.clamped(seconds))
        case "setDetectionInterval":
            guard let seconds = details["intervalInSeconds"] as? Int else {
                throw ExtensionComplementFailure.invalid("Invalid intervalInSeconds.") // not shown
            }
            intervals[extensionID] = Self.clamped(seconds)
            if watching[extensionID] != nil { evaluate() }
            return nil
        case "watch":
            if watching[extensionID] == nil {
                watching[extensionID] = state(interval: interval(of: extensionID))
                observe()
                evaluate()
            }
            return nil
        default:
            throw ExtensionComplementFailure.unknownCall("idle.\(method)")
        }
    }

    static func clamped(_ seconds: Int) -> Int {
        min(max(seconds, minimumInterval), maximumInterval)
    }

    func interval(of extensionID: String) -> Int {
        intervals[extensionID] ?? Self.defaultInterval
    }

    /// "locked", "idle" or "active", as in Chrome.
    func state(interval: Int) -> String {
        if source.isLocked() { return "locked" }
        return asleep || source.secondsSinceInput() >= TimeInterval(interval) ? "idle" : "active"
    }

    /// Tells what changed, nothing else: the next notification or input
    /// event looks again.
    func evaluate() {
        stopInputMonitors()
        guard !watching.isEmpty else { return }
        for (id, told) in watching {
            let now = state(interval: interval(of: id))
            if now != told {
                watching[id] = now
                stateChanged(id, now)
            }
        }
        if watching.values.contains("idle") { startInputMonitors() }
    }

    /// The display or the Mac went to sleep (`true`) or woke.
    func sleepChanged(asleep: Bool) {
        self.asleep = asleep
        evaluate()
    }

    /// The extension stopped: no longer watched for it.
    func forget(extensionID: String) {
        watching[extensionID] = nil
        intervals[extensionID] = nil
        if watching.isEmpty {
            stopInputMonitors()
            // Its wake would not be heard.
            asleep = false
            for (center, observer) in observers {
                center.removeObserver(observer)
            }
            observers = []
        }
    }

    var isWatching: Bool {
        !watching.isEmpty
    }

    /// Back: the mouse moves or a key is pressed (in another app too, for
    /// the mouse), told at once.
    private func startInputMonitors() {
        guard usesSystemEvents, inputMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .scrollWheel, .keyDown]
        let back = { [weak self] in
            guard let self, !inputMonitors.isEmpty else { return }
            // Someone is there: the display is on.
            asleep = false
            evaluate()
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { _ in
            MainActor.assumeIsolated { back() }
        }) {
            inputMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            MainActor.assumeIsolated { back() }
            return event
        }) {
            inputMonitors.append(local)
        }
    }

    private func stopInputMonitors() {
        for monitor in inputMonitors {
            NSEvent.removeMonitor(monitor)
        }
        inputMonitors = []
    }

    private func observe() {
        guard usesSystemEvents, observers.isEmpty else { return }
        let changed: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.evaluate() }
        }
        let slept: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.sleepChanged(asleep: true) }
        }
        let woke: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.sleepChanged(asleep: false) }
        }
        let distributed = DistributedNotificationCenter.default()
        let workspace = NSWorkspace.shared.notificationCenter
        let locks: [Notification.Name] = [.init("com.apple.screenIsLocked"), .init("com.apple.screenIsUnlocked")]
        let sleeps = [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification]
        let wakes = [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification]
        typealias Handler = @Sendable (Notification) -> Void
        func add(_ center: NotificationCenter, _ names: [Notification.Name], _ handler: @escaping Handler) {
            for name in names {
                observers.append((center, center.addObserver(forName: name, object: nil, queue: .main, using: handler)))
            }
        }
        add(distributed, locks, changed)
        add(workspace, sleeps, slept)
        add(workspace, wakes, woke)
        add(NotificationCenter.default, [NSApplication.didBecomeActiveNotification], changed)
    }
}
