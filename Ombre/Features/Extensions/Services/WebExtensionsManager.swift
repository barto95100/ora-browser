import AppKit
import OSLog
@preconcurrency import WebKit

/// Runs the extensions with WebKit (macOS 15.4+): one controller for the
/// pages of normal windows, the installed extensions (Safari extensions of
/// installed apps), their permissions, and the windows and tabs they see.
/// The controller delegate is in `WebExtensionsManager+Delegate.swift`.
@available(macOS 15.4, *)
@MainActor
final class WebExtensionsManager: NSObject, ObservableObject {
    struct Installed: Identifiable {
        var record: ExtensionRecord
        var context: WKWebExtensionContext?
        var loadError: String?
        var id: String {
            record.id
        }
    }

    /// An extension about to be added (from an app, the Chrome Web Store or
    /// a file), read to show what it asks for.
    @MainActor
    struct Review: Identifiable {
        /// Its id once added (its package is already named after it).
        let id: String
        let source: ExtensionRecord.Source
        /// The app that brings it, for a Safari extension.
        let appName: String?
        /// The team that signs a Safari extension.
        var signingTeam: String?
        let fallbackName: String
        let webExtension: WKWebExtension
        /// What Ombre added to its copy (`ExtensionComplementPackage`).
        var added: ExtensionComplementPackage.Added?

        var name: String {
            webExtension.displayName ?? fallbackName
        }

        var originText: String {
            ExtensionRecord(id: id, source: source, name: name, appName: appName).originText
        }

        /// What it asks for, as its developer wrote it (not what Ombre added),
        /// with the APIs Ombre adds (WebKit doesn't list them).
        var permissions: [String] {
            let added = Set(added?.permissions ?? [])
            let complements = ExtensionComplementScript.permissions
                .intersection(ExtensionComplements.declaredPermissions(of: webExtension).required)
            return Set(webExtension.requestedPermissions.map(\.rawValue)).subtracting(added).union(complements).sorted()
        }

        /// Allowed when it is added: what it asks for, and what Ombre added.
        var grantedPermissions: [String] {
            webExtension.requestedPermissions.map(\.rawValue).sorted()
        }

        var sites: [String] {
            webExtension.allRequestedMatchPatterns.map(\.string).sorted()
        }
    }

    enum Failure: LocalizedError {
        case appRemoved
        /// Its `.appex` is no longer the one installed: another bundle id, or
        /// not validly signed.
        case appChanged
        /// A Safari extension not signed by a developer team: not installed.
        case notSigned
        case nativeMessagingUnsupported
        case noAnchor

        var errorDescription: String? {
            switch self {
            case .appRemoved: String(localized: "The app that brings this extension isn't installed anymore.")
            case .appChanged:
                String(
                    localized: "The app that brings this extension has changed: remove the extension, then install it again."
                )
            case .notSigned: String(
                    localized: "This extension isn't signed by its developer: Ombre doesn't install it."
                )
            case .nativeMessagingUnsupported: String(localized: "Ombre can't talk to the extension's app.")
            case .noAnchor: String(localized: "No window to show the popup in.")
            }
        }
    }

    static let shared = WebExtensionsManager()
    /// Safari extensions on the App Store (what Safari opens).
    static let appStoreURL = URL(string: "macappstore://apps.apple.com/story/id1377753262")

    let controller: WKWebExtensionController
    /// The APIs Ombre adds (`ExtensionComplements`).
    let complements = ExtensionComplements()
    @Published private(set) var installed: [Installed] = []
    @Published private(set) var candidates: [SafariExtensionCandidate] = []
    /// Bumped when an extension's button (icon, badge, state) changes.
    @Published private(set) var actionsRevision = 0
    /// Updates that ask for more than what was allowed: kept until reviewed
    /// (see `+Updates.swift`).
    @Published var pendingUpdates: [String: PendingUpdate] = [:]
    /// What the last update check found, for the settings.
    @Published var updateStatus: String?
    @Published var isCheckingUpdates = false
    var updateTimer: Timer?

    let logger = Logger(category: "Extensions")
    /// The button the next popup shows under (see `ExtensionActionButtons`).
    weak var popupAnchor: NSView?
    /// The window the next popup the extension asks for shows in.
    weak var popupWindow: NSWindow?

    private let registry = ExtensionRegistry.standard
    /// The complement's channel in the extensions' pages (`ExtensionComplements`).
    let complementHandler: ExtensionComplementHandler
    private var windows: [ObjectIdentifier: ExtensionWindow] = [:]
    private var tabs: [UUID: ExtensionTab] = [:]
    /// Tabs the extensions were told about (`didOpenTab`).
    private var openTabIDs: Set<UUID> = []
    /// Peek and popup pages told as tabs, by page (see `ExtensionPageAdapters.swift`).
    var pageTabs: [ObjectIdentifier: ExtensionPageTab] = [:]
    /// Popup windows told to the extensions, by window.
    var popupWindows: [ObjectIdentifier: ExtensionPopupWindow] = [:]
    /// Messages to an extension's app already logged (`id:command`).
    var loggedNativeCommands: Set<String> = []
    /// The extensions' buttons (their id) and menus (`menuAnchorKey`) in
    /// every window: a popup not opened by a click shows under one.
    let popupAnchors = NSMapTable<NSView, NSString>.weakToStrongObjects()
    private var keyMonitor: Any?
    private var activeTabIDs: [ObjectIdentifier: UUID] = [:]
    private var isStarted = false
    /// Decided from private windows, never saved (see `PrivateSiteDecisions`).
    var privateSiteDecisions = PrivateSiteDecisions()
    private var privateWindowsObserver: NSObjectProtocol?
    private var notificationResponseObserver: NSObjectProtocol?
    /// "Allow User Scripts" written in the copies, one after another.
    var userScriptsWrites: Task<Void, Never>?
    private var scanTask: Task<Void, Never>?
    /// Extensions settings views on screen now: only then is a return to
    /// Ombre (from the App Store) worth a new scan.
    private(set) var candidateViewers = 0
    /// Scans started, for the tests.
    private(set) var scansStarted = 0

    override private init() {
        ExtensionBaseURL.registerScheme()
        let configuration = WKWebExtensionController.Configuration(identifier: Self.storeIdentifier)
        // The extension's own pages (popup, background) say they are Safari,
        // like Ombre's pages: extensions tell browsers apart by the user agent
        // (Bitwarden's popup stops on WebKit's bare one, without "Safari/").
        let pageConfiguration = configuration.webViewConfiguration ?? WKWebViewConfiguration()
        pageConfiguration.applicationNameForUserAgent = SafariUserAgent.current
        // APIs Chrome has and WebKit doesn't, in the extensions' pages, from
        // Ombre: nothing of their packages changes (an app's extension too).
        let complementHandler = ExtensionComplementHandler()
        self.complementHandler = complementHandler
        ExtensionComplements.configure(pageConfiguration, handler: complementHandler)
        configuration.webViewConfiguration = pageConfiguration
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        complementHandler.target = { [weak self] in self.map { ($0.complements, $0.controller) } }
        complements.askUser = { [weak self] names, context, answer in
            self?.askComplementPermissions(names, for: context, answer: answer) ?? answer(false)
        }
        controller.delegate = self
        setUpUserScripts()
        setUpBrowsingData()
        // A click, a button or a dismissal of an extension's notification.
        notificationResponseObserver = NotificationCenter.default.addObserver(
            forName: .extensionNotificationResponse, object: nil, queue: .main
        ) { [weak self] note in
            guard let info = note.userInfo, let id = info["extensionID"] as? String,
                  let notificationID = info["notificationID"] as? String,
                  let response = info["response"] as? ExtensionNotifications.Response
            else { return }
            MainActor.assumeIsolated {
                self?.complements.notifications.respond(response, extensionID: id, notificationID: notificationID)
            }
        }
        privateWindowsObserver = NotificationCenter.default.addObserver(
            forName: PrivateWindows.lastWindowDidClose, object: PrivateWindows.shared, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.forgetPrivateSiteDecisions() }
        }
    }

    /// Where the extensions keep their data, the same at every launch.
    private static var storeIdentifier: UUID {
        let key = "extensions.storeIdentifier"
        if let stored = UserDefaults.standard.string(forKey: key), let identifier = UUID(uuidString: stored) {
            return identifier
        }
        let identifier = UUID()
        UserDefaults.standard.set(identifier.uuidString, forKey: key)
        return identifier
    }

    // MARK: - Launch

    func start() {
        guard !isStarted else { return }
        isStarted = true
        BrowserEngine.shared.webExtensionController = controller
        let records = registry.read()
        installed = (records ?? registry.load()).map { Installed(record: $0) }
        // Only with a registry read as it is: else nothing is known
        // installed, and every extension's data would look orphaned.
        if let records, !TestHost.isActive {
            let installedIDs = Set(records.map(\.id))
            let store = Self.storeIdentifier
            Task.detached(priority: .utility) {
                ExtensionDataFolder.removeOrphans(keeping: installedIDs, currentStore: store)
            }
        }
        for item in installed where item.record.isEnabled {
            Task { await load(id: item.id) }
        }
        scheduleUpdateChecks()

        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { self.windowBecameKey(window) }
        }
        center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            let window = note.object as? NSWindow
            MainActor.assumeIsolated { self.windowWillClose(window) }
        }
        // What goes wrong in an extension (its background page, its scripts).
        center.addObserver(forName: WKWebExtensionContext.errorsDidUpdateNotification, object: nil, queue: .main) {
            note in
            let context = note.object as? WKWebExtensionContext
            MainActor.assumeIsolated { self.logErrors(of: context) }
        }
        // The extensions' keyboard shortcuts (see `+Commands.swift`).
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Local monitors run on the main thread; only whether an
            // extension took the key crosses back.
            nonisolated(unsafe) let keyEvent = event
            let handled = MainActor.assumeIsolated { self.handleShortcut(keyEvent) }
            return handled ? nil : event
        }
        // Back from the App Store, with the extensions' settings open: a new
        // app may bring an extension. Not at every ⌘Tab otherwise.
        center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { self.appBecameActive() }
        }
    }

    // MARK: - Installed extensions

    var loadedContexts: [(record: ExtensionRecord, context: WKWebExtensionContext)] {
        installed.compactMap { item in item.context.map { (record: item.record, context: $0) } }
    }

    /// The extensions' settings appear (and scan) or go.
    func candidatesAppeared() {
        candidateViewers += 1
        refreshCandidates()
    }

    func candidatesDisappeared() {
        candidateViewers = max(0, candidateViewers - 1)
    }

    func appBecameActive() {
        if candidateViewers > 0 { refreshCandidates() }
    }

    /// Looks for Safari extensions in the installed apps, off the main thread.
    func refreshCandidates() {
        scansStarted += 1
        scanTask?.cancel()
        scanTask = Task {
            let found = await Task.detached(priority: .utility) { SafariExtensionScanner.scan() }.value
            guard !Task.isCancelled else { return }
            let installedIdentifiers = Set(installed.compactMap(\.record.bundleIdentifier))
            let available = found.filter { !installedIdentifiers.contains($0.bundleIdentifier) }
            if available != candidates { candidates = available }
        }
    }

    /// Reads an extension found in an app, to show what it asks for before
    /// installing it.
    func review(_ candidate: SafariExtensionCandidate) async throws -> Review {
        guard let bundle = Bundle(url: candidate.appexURL) else { throw Failure.appRemoved }
        let appexURL = candidate.appexURL
        guard let team = await Task.detached(priority: .userInitiated, operation: {
            SafariExtensionIdentity.signingTeam(of: appexURL)
        }).value else { throw Failure.notSigned }
        let webExtension = try await WKWebExtension(appExtensionBundle: bundle)
        return Review(
            id: UUID().uuidString,
            source: .safariApp(appexPath: candidate.appexURL.path, bundleIdentifier: candidate.bundleIdentifier),
            appName: candidate.appName,
            signingTeam: team,
            fallbackName: candidate.name,
            webExtension: webExtension
        )
    }

    /// Installs a reviewed extension, with what it asked for; its websites
    /// on all of them, or each asked for the first time (like Safari).
    func install(_ review: Review, allowAllSites: Bool) {
        // The same store extension reviewed twice: added once.
        guard index(of: review.id) == nil else {
            if let path = review.source.packagePath, installed.allSatisfy({ $0.record.path != path }) {
                ExtensionPackages.remove(path: path)
            }
            return
        }
        var record = ExtensionRecord(id: review.id, source: review.source, name: review.name, appName: review.appName)
        record.shortName = review.webExtension.displayShortName
        record.signingTeam = review.signingTeam
        record.grantedPermissions = review.grantedPermissions
        record.grantedMatchPatterns = review.sites
        record.otherSites = allowAllSites ? .allow : .ask
        installed.append(Installed(record: record))
        save()
        // The last check didn't know this one.
        if record.storeID != nil { resetUpdateStatus() }
        if let bundleIdentifier = record.bundleIdentifier {
            candidates.removeAll { $0.bundleIdentifier == bundleIdentifier }
        }
        run(review.webExtension, id: record.id)
        if PasswordManagerExtensionOffer.isPasswordManager(record.name) {
            PasswordManagerExtensionOffer.offer(id: record.id, name: record.displayShortName, on: NSApp.keyWindow)
        }
    }

    func setEnabled(_ enabled: Bool, id: String) {
        guard let index = index(of: id), installed[index].record.isEnabled != enabled else { return }
        installed[index].record.isEnabled = enabled
        save()
        if enabled {
            Task { await load(id: id) }
        } else {
            unload(at: index)
            complements.extensionDisabled(id: id)
            PasswordManagerChoice.extensionGone(id: id, name: installed[index].record.displayShortName)
        }
    }

    /// Removes the extension and its data.
    func remove(id: String) {
        guard let index = index(of: id) else { return }
        unload(at: index)
        let record = installed.remove(at: index).record
        save()
        complements.extensionRemoved(id: record.id)
        PasswordManagerChoice.extensionGone(id: record.id, name: record.displayShortName)
        if record.storeID != nil { resetUpdateStatus() }
        if let pending = pendingUpdates.removeValue(forKey: id) {
            ExtensionPackages.remove(path: pending.package.path)
        }
        if record.bundleIdentifier == nil { ExtensionPackages.remove(path: record.path) }
        ExtensionDataFolder.startRemoval(of: id, from: controller)
        // Its app's extension can be offered again, if the settings show it.
        if candidateViewers > 0 { refreshCandidates() }
    }

    /// Clicks the extension's button: its popup under `anchor`, or its action.
    /// `window`: where a popup without anchor shows (else the front window).
    func performAction(_ context: WKWebExtensionContext, for tab: Tab?, anchor: NSView?, window: NSWindow? = nil) {
        popupAnchor = anchor
        popupWindow = window
        context.performAction(for: tab.map { adapter(for: $0) })
    }

    func actionDidChange() {
        actionsRevision += 1
    }

    private func load(id: String) async {
        guard let index = index(of: id), installed[index].context == nil else { return }
        let record = installed[index].record
        do {
            let webExtension: WKWebExtension
            if record.bundleIdentifier != nil {
                guard let bundle = Bundle(path: record.path) else { throw Failure.appRemoved }
                // The extension that was allowed, never another one at its path.
                guard bundle.bundleIdentifier == record.bundleIdentifier else { throw Failure.appChanged }
                let url = bundle.bundleURL
                let team = await Task.detached(priority: .userInitiated) {
                    SafariExtensionIdentity.signingTeam(of: url)
                }.value
                guard team != nil else { throw Failure.notSigned }
                guard SafariExtensionIdentity.accepts(team: team, recorded: record.signingTeam) else {
                    throw Failure.appChanged
                }
                if record.signingTeam == nil { updateRecord(id: id) { $0.signingTeam = team } }
                webExtension = try await WKWebExtension(appExtensionBundle: bundle)
            } else {
                // Ombre's package: a .zip, or a folder.
                // "Allow User Scripts", in a copy made since (an update).
                await writeUserScriptsSetting(id: id, evenIfOff: false)
                let isArchive = record.path.hasSuffix(".zip")
                let package = URL(fileURLWithPath: record.path, isDirectory: !isArchive)
                webExtension = try await WKWebExtension(resourceBaseURL: package)
            }
            run(webExtension, id: id)
        } catch {
            fail(id: id, error)
        }
    }

    private func run(_ webExtension: WKWebExtension, id: String) {
        guard let index = index(of: id), installed[index].record.isEnabled, installed[index].context == nil else {
            return
        }
        let context = WKWebExtensionContext(for: webExtension)
        context.uniqueIdentifier = id
        ExtensionBaseURL.apply(baseURL(of: webExtension, id: id), to: context)
        #if DEBUG
            context.isInspectable = true
        #endif
        applyAccess(installed[index].record, to: context)
        do {
            try controller.load(context)
            installed[index].context = context
            installed[index].loadError = nil
            userScriptsChanged()
            // Tabs opened before it loaded (at launch, before the windows
            // were known): without them, their pages' scripts can't talk to it.
            for tabID in openTabIDs {
                if let adapter = tabs[tabID] { context.didOpenTab(adapter) }
            }
            // Peek and popups too.
            for adapter in pageTabs.values where adapter.page != nil {
                context.didOpenTab(adapter)
            }
            if let name = webExtension.displayName, name != installed[index].record.name {
                installed[index].record.name = name
                save()
            }
            if let shortName = webExtension.displayShortName, shortName != installed[index].record.shortName {
                installed[index].record.shortName = shortName
                save()
            }
            if let version = webExtension.version, version != installed[index].record.version {
                installed[index].record.version = version
                save()
            }
            for error in webExtension.errors {
                logger.warning("\(webExtension.displayName ?? id, privacy: .public): \(error.localizedDescription)")
            }
        } catch {
            fail(id: id, error)
        }
    }

    /// Runs another version of an installed extension in place of the
    /// current one (an update): same id, so same data and permissions.
    func replaceRunning(id: String, with webExtension: WKWebExtension) {
        guard let index = index(of: id) else { return }
        unload(at: index)
        if installed[index].record.isEnabled {
            run(webExtension, id: id)
        } else if let version = webExtension.version {
            installed[index].record.version = version
            save()
        }
    }

    /// Stops it and starts it again (its contexts read their manifest again).
    func reload(id: String) {
        guard let index = index(of: id), installed[index].context != nil else { return }
        unload(at: index)
        Task { await load(id: id) }
    }

    private func unload(at index: Int) {
        guard let context = installed[index].context else { return }
        complements.extensionUnloaded(context)
        try? controller.unload(context)
        installed[index].context = nil
        userScriptsChanged()
    }

    private func logErrors(of context: WKWebExtensionContext?) {
        guard let context else { return }
        let name = context.webExtension.displayName ?? context.uniqueIdentifier
        for error in context.errors {
            logger.error("\(name, privacy: .public) error: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func fail(id: String, _ error: Error) {
        logger.error("Extension \(id, privacy: .public) not loaded: \(error.localizedDescription, privacy: .public)")
        if let index = index(of: id) {
            installed[index].loadError = error.localizedDescription
            PasswordManagerChoice.extensionGone(id: id, name: installed[index].record.displayShortName)
        }
    }

    /// Changes an installed extension's record, keeps it, and applies its
    /// website access to the running extension at once.
    func updateRecord(id: String, _ change: (inout ExtensionRecord) -> Void) {
        guard let index = index(of: id) else { return }
        change(&installed[index].record)
        save()
        if let context = installed[index].context {
            applyAccess(installed[index].record, to: context)
        }
        actionDidChange()
    }

    func record(for context: WKWebExtensionContext) -> ExtensionRecord? {
        installed.first { $0.id == context.uniqueIdentifier }?.record
    }

    func index(of id: String) -> Int? {
        installed.firstIndex { $0.id == id }
    }

    private func save() {
        registry.save(installed.map(\.record))
    }

    // MARK: - Windows and tabs

    func adapter(for tab: Tab) -> ExtensionTab {
        if let adapter = tabs[tab.id] { return adapter }
        let adapter = ExtensionTab(tab: tab, manager: self)
        tabs[tab.id] = adapter
        return adapter
    }

    /// A window's loaded tabs: the space it shows first, favorites, pinned
    /// tabs then the others as in the sidebar; then its other spaces' tabs.
    func loadedTabs(of tabManager: TabManager) -> [Tab] {
        let activeContainerID = tabManager.activeContainer?.id
        func rank(_ type: TabType) -> Int {
            switch type {
            case .fav: 0
            case .pinned: 1
            case .normal: 2
            }
        }
        return tabs.values
            .compactMap(\.tab)
            .filter { openTabIDs.contains($0.id) && $0.tabManager === tabManager }
            .filter { $0.browserPage != nil && !$0.isClosing }
            .sorted { lhs, rhs in
                let lhsActive = lhs.container.id == activeContainerID
                let rhsActive = rhs.container.id == activeContainerID
                if lhsActive != rhsActive { return lhsActive }
                if lhs.container.id != rhs.container.id {
                    return lhs.container.createdAt < rhs.container.createdAt
                }
                if rank(lhs.type) != rank(rhs.type) { return rank(lhs.type) < rank(rhs.type) }
                return lhs.order > rhs.order
            }
    }

    func window(for tabManager: TabManager) -> ExtensionWindow? {
        windows.values.first { $0.tabManager === tabManager }
    }

    /// The windows, private ones included, front to back.
    var orderedWindows: [ExtensionWindow] {
        NSApp.orderedWindows.compactMap { windows[ObjectIdentifier($0)] }
    }

    /// Browser and popup windows, front to back (`windows.getAll`).
    var orderedAllWindows: [any WKWebExtensionWindow] {
        NSApp.orderedWindows.compactMap { window -> (any WKWebExtensionWindow)? in
            windows[ObjectIdentifier(window)] ?? popupWindows[ObjectIdentifier(window)]
        }
    }

    var focusedWindow: ExtensionWindow? {
        NSApp.keyWindow.flatMap { windows[ObjectIdentifier($0)] } ?? orderedWindows.first
    }

    /// The front normal window: what Ombre opens itself (options pages) never
    /// goes to a private window.
    var focusedNormalWindow: ExtensionWindow? {
        if let window = focusedWindow, !window.isPrivateWindow { return window }
        return orderedWindows.first { !$0.isPrivateWindow }
    }

    func registerWindow(_ window: NSWindow, tabManager: TabManager, isPrivate: Bool) {
        let key = ObjectIdentifier(window)
        if let existing = windows[key] {
            if existing.window === window {
                existing.tabManager = tabManager
                return
            }
            // A window gone without being told (its address is reused).
            activeTabIDs[key] = nil
            controller.didCloseWindow(existing)
        }
        let adapter = ExtensionWindow(window: window, tabManager: tabManager, isPrivate: isPrivate, manager: self)
        windows[key] = adapter
        controller.didOpenWindow(adapter)
        // Its tabs opened before the window was known: told again, now that
        // they have a window.
        for tab in loadedTabs(of: tabManager) {
            controller.didOpenTab(self.adapter(for: tab))
        }
        if window.isKeyWindow { controller.didFocusWindow(adapter) }
    }

    func tabOpened(_ tab: Tab) {
        guard openTabIDs.insert(tab.id).inserted else { return }
        controller.didOpenTab(adapter(for: tab))
    }

    func tabClosed(_ tab: Tab) {
        guard openTabIDs.remove(tab.id) != nil, let adapter = tabs.removeValue(forKey: tab.id) else { return }
        controller.didCloseTab(adapter, windowIsClosing: false)
    }

    func activeTabChanged(in tabManager: TabManager) {
        guard let window = window(for: tabManager), let tab = tabManager.activeTab, tab.browserPage != nil,
              let windowKey = window.window.map(ObjectIdentifier.init)
        else { return }
        let previous = activeTabIDs[windowKey].flatMap { tabs[$0] }
        guard previous?.tab?.id != tab.id else { return }
        tabOpened(tab)
        activeTabIDs[windowKey] = tab.id
        controller.didActivateTab(adapter(for: tab), previousActiveTab: previous)
    }

    func tabChanged(_ tab: Tab, url: Bool, title: Bool, loading: Bool) {
        guard openTabIDs.contains(tab.id) else { return }
        var properties: WKWebExtension.TabChangedProperties = []
        if url { properties.insert(.URL) }
        if title { properties.insert(.title) }
        if loading { properties.insert(.loading) }
        guard !properties.isEmpty else { return }
        controller.didChangeTabProperties(properties, for: adapter(for: tab))
        // Another website in front: the buttons' dot (access asked) follows.
        if url, tab.tabManager?.activeTab?.id == tab.id { actionDidChange() }
    }

    private func windowBecameKey(_ window: NSWindow?) {
        guard let window, let adapter = windows[ObjectIdentifier(window)] else { return }
        controller.didFocusWindow(adapter)
    }

    private func windowWillClose(_ window: NSWindow?) {
        guard let window, let adapter = windows.removeValue(forKey: ObjectIdentifier(window)) else { return }
        activeTabIDs[ObjectIdentifier(window)] = nil
        controller.didCloseWindow(adapter)
    }
}
