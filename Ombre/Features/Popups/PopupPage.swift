import AppKit
import Combine
@preconcurrency import WebKit

/// Where a popup belongs: the space and privacy mode of the tab that opened
/// it (or of the page that opened the popup that opened it), and where its
/// downloads go. Kept by value: the popup outlives a closed tab.
@MainActor
struct PopupContext {
    let spaceID: UUID
    let isPrivate: Bool
    let privateSession: UUID?
    let downloadManager: DownloadManager?
    /// The tab whose page opened it (directly or through Peek or a popup),
    /// while it is open: the popup's links to new windows open beside it.
    private(set) weak var openerTab: Tab?

    init(
        spaceID: UUID,
        isPrivate: Bool,
        privateSession: UUID?,
        downloadManager: DownloadManager?,
        openerTab: Tab? = nil
    ) {
        self.spaceID = spaceID
        self.isPrivate = isPrivate
        self.privateSession = privateSession
        self.downloadManager = downloadManager
        self.openerTab = openerTab
    }

    init(tab: Tab) {
        self.init(
            spaceID: tab.container.id,
            isPrivate: tab.isPrivate,
            privateSession: tab.tabManager?.privateSessionID,
            downloadManager: tab.downloadManager ?? tab.tabManager?.downloadManager,
            openerTab: tab
        )
    }
}

/// A popup's page (`window.open` with a size), like a tab of its space: its
/// own scripts and protections, site permissions asked in the popup, dialogs
/// and logins as sheets, file uploads, downloads.
@MainActor
final class PopupPage: ObservableObject {
    let page: BrowserPage
    let context: PopupContext
    /// A site permission the page waits for, asked in the popup.
    @Published private(set) var permissionRequest: SitePermissionRequest?
    /// The camera and microphone the page uses (shown in the address bar).
    @Published fileprivate(set) var mediaCaptureState = BrowserMediaCaptureState()
    /// The page's address and how safe its connection is (the address bar).
    @Published private(set) var address: URL?
    @Published private(set) var security: PageSecurity = .local
    /// The page's dialogs and login sheets.
    let sheets = PageSheetPresenter()
    /// Closes the popup's window (`window.close()`, a popup only opened for a
    /// file).
    var closeWindow: (() -> Void)?
    /// Little Ombre's: the windows its page opens are tabs of its browser
    /// window (a popup's open beside its opener tab). Linked to the page
    /// with WebKit's configuration, else loading the address (⌘-click).
    var opensLinkTab: ((URL?, WKWebViewConfiguration?, BrowserNewTabDisposition) -> WKWebView?)?
    /// The page's address or title changed (the window's title follows).
    var pageDidChange: (() -> Void)?
    /// The page that opened the popup: the site a download it only opened
    /// for is asked for.
    var openerURL: URL?
    /// The page the popup shows, for the tabs its links open.
    var shownURL: URL? {
        page.lastCommittedURL ?? openerURL
    }
    private let pageDelegate: PopupPageDelegate
    /// Ombre's own password autofill (Little Ombre's), like a tab's: its
    /// suggestions over the page.
    private(set) var passwordCoordinator: PasswordAutofillCoordinator?
    @Published var passwordOverlayState: PasswordAutofillOverlayState?
    @Published var passwordTriggerOverlayState: PasswordAutofillOverlayState?
    /// Where the pages it shows are recorded (Little Ombre's; a popup isn't
    /// recorded): never for a private page.
    var history: (manager: HistoryManager, space: TabContainer)?
    private var lastRecordedURL: URL?

    /// Made with WebKit's `configuration` (required: it shares its opener's
    /// process and data), linked to `opener`.
    convenience init(configuration: WKWebViewConfiguration, opener: BrowserPage?, context: PopupContext) {
        self.init(
            page: Tab.makeLinkedBrowserPage(
                configuration: configuration,
                opener: opener,
                spaceID: context.spaceID,
                isPrivate: context.isPrivate,
                privateSession: context.privateSession
            ),
            context: context
        )
    }

    /// With a page made elsewhere (an extension's page, see
    /// `BrowserPopupWindow.openExtensionPage`).
    init(page: BrowserPage, context: PopupContext) {
        self.context = context
        self.page = page
        pageDelegate = PopupPageDelegate()
        pageDelegate.popup = self
        page.delegate = pageDelegate
    }

    /// Reads the page's address and security again.
    func updateAddress() {
        let url = page.currentURL
        if address != url { address = url }
        let security = page.security
        if self.security != security { self.security = security }
    }

    /// Offers the passwords of its space, as a tab does.
    func enablePasswords() {
        guard passwordCoordinator == nil else { return }
        passwordCoordinator = PasswordAutofillCoordinator(host: self)
    }

    /// Stops offering them (the page went to a tab, which offers them).
    func disablePasswords() {
        passwordCoordinator?.clearAutofillState()
        passwordCoordinator = nil
    }

    /// The page loaded: recorded in the history, if it has one, once per
    /// address (a reload only updates the title).
    func recordVisit() {
        guard let history, !context.isPrivate, let url = page.currentURL,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return }
        let title = page.title ?? ""
        if lastRecordedURL == url {
            history.manager.updateTitle(title, for: url, container: history.space)
            return
        }
        lastRecordedURL = url
        history.manager.record(title: title, url: url, container: history.space)
    }

    func updateRecordedTitle() {
        guard let history, let url = lastRecordedURL, url == page.currentURL, let title = page.title, !title.isEmpty
        else { return }
        history.manager.updateTitle(title, for: url, container: history.space)
    }

    /// The popup closes: what the page waits for is refused.
    func close() {
        disablePasswords()
        cancelPermissionRequest()
        sheets.dismiss()
        page.teardown()
    }

    func presentPermissionRequest(_ request: SitePermissionRequest) {
        permissionRequest?.resolve(granted: false)
        permissionRequest = request
    }

    func answerPermissionRequest(granted: Bool, remember: Bool) {
        guard let request = permissionRequest else { return }
        permissionRequest = nil
        SitePermissionGate.answer(
            request,
            granted: granted,
            remember: remember,
            spaceID: context.spaceID,
            isPrivate: context.isPrivate
        )
    }

    func cancelPermissionRequest() {
        guard let request = permissionRequest else { return }
        permissionRequest = nil
        request.resolve(granted: false)
    }

    /// Whether the space's protections apply to this site (not exempted).
    func areProtectionsEnabled(for url: URL) -> Bool {
        guard let site = WebSite.registrableDomain(of: url) else { return true }
        return !SettingsStore.shared.privacySettings(for: context.spaceID).exemptSites.contains(site)
    }
}

extension PopupPage: PasswordAutofillHost {
    var isPrivate: Bool {
        context.isPrivate
    }

    var passwordSpaceID: UUID? {
        context.spaceID
    }

    var browserPage: BrowserPage? {
        page
    }

    var pageWindow: NSWindow? {
        page.window
    }

    func runPasswordScript(_ script: String) {
        page.evaluateJavaScript(script)
    }
}

/// Follows a popup's page, like a tab's delegate (`TabBrowserPageDelegate`).
private final class PopupPageDelegate: BrowserPageDelegate {
    weak var popup: PopupPage?

    /// In front: its window is on screen.
    private func isShown(_ page: BrowserPage) -> Bool {
        page.window?.isVisible ?? false
    }

    func browserPage(_ page: BrowserPage, didChangeURL url: URL?) {
        popup?.updateAddress()
        // In-page navigations (history API) are visits too, once loaded.
        if page.isLoading == false { popup?.recordVisit() }
        popup?.pageDidChange?()
        WebExtensionsHub.pageChanged(page, url: true)
    }

    func browserPage(_ page: BrowserPage, didChangeMediaCaptureState state: BrowserMediaCaptureState) {
        if popup?.mediaCaptureState != state { popup?.mediaCaptureState = state }
    }

    func browserPageDidChangeSecurity(_ page: BrowserPage) {
        popup?.updateAddress()
    }

    func browserPage(_ page: BrowserPage, didChangeTitle title: String?) {
        popup?.pageDidChange?()
        // The title known once loaded is often empty: the history follows it.
        popup?.updateRecordedTitle()
        WebExtensionsHub.pageChanged(page, title: true)
    }

    func browserPage(_ page: BrowserPage, didUpdateNavigation event: BrowserNavigationEvent) {
        if event.phase != .committed { WebExtensionsHub.pageChanged(page, loading: true) }
        switch event.phase {
        case .started:
            popup?.cancelPermissionRequest()
            popup?.passwordCoordinator?.clearAutofillState()
        case .committed:
            popup?.sheets.dialogPolicy.pageDidCommitNewDocument()
            popup?.updateAddress()
        case .finished:
            popup?.recordVisit()
        }
    }

    /// A popup opening a popup: in the same space.
    func browserPage(
        _ page: BrowserPage,
        openPopupWith configuration: WKWebViewConfiguration,
        windowFeatures: WKWindowFeatures,
        openerOrigin: URL?
    ) -> WKWebView? {
        guard let popup else { return nil }
        return BrowserPopupWindow.open(
            configuration: configuration,
            windowFeatures: windowFeatures,
            openerWindow: page.window,
            opener: page,
            openerOrigin: openerOrigin,
            openerURL: popup.shownURL,
            context: popup.context
        )
    }

    /// Any other window the popup opens (`target="_blank"`, `window.open`
    /// without a size, "Open Link in New Tab"): a tab linked to it beside its
    /// tab, as the context menu says; another popup window once that tab is
    /// closed (or unloaded, or moved to another space).
    func browserPage(
        _ page: BrowserPage,
        linkedPageWith configuration: WKWebViewConfiguration,
        for url: URL?,
        disposition: BrowserNewTabDisposition
    ) -> WKWebView? {
        if let open = popup?.opensLinkTab, let webView = open(url, configuration, disposition) {
            return webView
        }
        if let tab = liveOpenerTab, let tabManager = tab.tabManager {
            // The tab's window comes forward with the tab, not behind the popup.
            let window = tab.browserPage?.window
            if let webView = tabManager.openLinkedTab(
                url: url, from: tab, configuration: configuration, disposition: disposition,
                openerURL: popup?.shownURL, openerPage: page
            ) {
                if disposition == .foreground { window?.makeKeyAndOrderFront(nil) }
                return webView
            }
        }
        return browserPage(page, openPopupWith: configuration, windowFeatures: WKWindowFeatures(), openerOrigin: nil)
    }

    /// Little Ombre: ⌘-click opens the link in a background tab, ⌘⇧-click in
    /// front, like Safari. Opened here and the navigation cancelled: allowed,
    /// WebKit would ask for a new window, opened in front.
    func browserPage(
        _ page: BrowserPage,
        decidePolicyFor navigationAction: BrowserNavigationAction
    ) -> BrowserNavigationActionDisposition {
        guard let open = popup?.opensLinkTab, navigationAction.modifierFlags.contains(.command),
              let url = navigationAction.request.url
        else { return .allow }
        let inFront = navigationAction.modifierFlags.contains(.shift)
        // No tab (its space gone): WebKit goes on, a popup window as before.
        return open(url, nil, inFront ? .foreground : .background) == nil ? .allow : .cancel
    }

    /// ⌘-click and the like: a tab beside the opener tab, if it is still there.
    func browserPage(_ page: BrowserPage, didRequestOpenInNewTab url: URL, disposition: BrowserNewTabDisposition) {
        if let open = popup?.opensLinkTab {
            _ = open(url, nil, disposition)
            return
        }
        guard let tab = liveOpenerTab, let tabManager = tab.tabManager else { return }
        tabManager.openLinkTab(url, from: tab, disposition: disposition, openerURL: popup?.shownURL)
    }

    /// The opener tab, if a tab can still open beside it: not closed or
    /// being closed (checked before anything else of a deleted tab is read),
    /// with its page, in the popup's space (the tab may have moved; the
    /// popup's data is its first space's).
    private var liveOpenerTab: Tab? {
        guard let popup, let tab = popup.context.openerTab, !tab.isClosing, tab.modelContext != nil,
              !tab.isDeleted, tab.browserPage != nil, tab.parentContainer?.id == popup.context.spaceID
        else { return nil }
        return tab
    }

    /// The password script, when the page offers Ombre's passwords.
    func browserPage(_ page: BrowserPage, didReceiveScriptMessage message: BrowserScriptMessage) {
        guard message.name == "passwordManager", let body = message.body as? String else { return }
        popup?.passwordCoordinator?.handleMessage(body, pageURL: page.currentURL)
    }

    /// `window.close()` from the popup.
    func browserPageDidClose(_ page: BrowserPage) {
        popup?.closeWindow?()
    }

    func browserPage(
        _ page: BrowserPage,
        requestPermission permission: BrowserPermissionKind,
        origin: URL?,
        decisionHandler: @escaping (BrowserPermissionDecision) -> Void
    ) {
        // No notifications from a popup: it goes once its task is done, and
        // a click would lead nowhere.
        guard let popup, isShown(page), permission != .notifications else {
            decisionHandler(.deny)
            return
        }
        SitePermissionGate.request(
            permission,
            origin: origin,
            spaceID: popup.context.spaceID,
            isPrivate: popup.context.isPrivate,
            present: { popup.presentPermissionRequest($0) },
            decisionHandler: decisionHandler
        )
    }

    func browserPage(
        _ page: BrowserPage,
        queryPermission permission: BrowserPermissionKind,
        origin: URL?
    ) -> BrowserPermissionDecision {
        guard let popup else { return .prompt }
        // Refused when asked (see above): never "granted".
        if permission == .notifications { return .deny }
        return SitePermissionGate.query(
            permission,
            origin: origin,
            spaceID: popup.context.spaceID,
            isPrivate: popup.context.isPrivate
        )
    }

    func browserPage(
        _ page: BrowserPage,
        runOpenPanelWith options: BrowserOpenPanelOptions,
        completion: @escaping ([URL]?) -> Void
    ) {
        BrowserOpenPanel.run(options, completion: completion)
    }

    func browserPage(
        _ page: BrowserPage,
        runJavaScriptDialog dialog: BrowserJavaScriptDialog,
        completion: @escaping (BrowserJavaScriptDialogReply) -> Void
    ) {
        guard let popup else {
            completion(.refused)
            return
        }
        popup.sheets.runJavaScriptDialog(dialog, in: page.window, isShown: isShown(page), completion: completion)
    }

    func browserPage(
        _ page: BrowserPage,
        authenticate request: HTTPAuthenticationRequest,
        completion: @escaping (URLCredential?) -> Void
    ) {
        guard let popup else {
            completion(nil)
            return
        }
        popup.sheets.authenticate(
            request,
            in: page.window,
            isShown: isShown(page),
            isPrivate: popup.context.isPrivate,
            completion: completion
        )
    }

    /// Once the site may download (asked in the popup), to the downloads of
    /// the tab's window, even once that tab is closed. A popup only opened
    /// for the file then closes, like such a tab.
    func browserPage(_ page: BrowserPage, didStartDownload download: BrowserDownloadTask) {
        guard let popup, let downloadManager = popup.context.downloadManager else {
            download.cancel()
            return
        }
        // Read now: the page's download state changes once WebKit goes on.
        let closesPopup = TabBrowserPageDelegate.closesTab(
            afterDownloadNavigation: page.isDownloadNavigation,
            shown: page.lastCommittedURL
        )
        DownloadPermission.check(
            download,
            site: DownloadPermission.site(
                shown: page.lastCommittedURL,
                opener: popup.openerURL,
                file: download.originalURL
            ),
            spaceID: popup.context.spaceID,
            isPrivate: popup.context.isPrivate,
            present: { popup.presentPermissionRequest($0) },
            start: { downloadManager.handleDownload(download) },
            done: { [weak popup] in
                if closesPopup { popup?.closeWindow?() }
            }
        )
    }

    func browserPage(_ page: BrowserPage, allowsContentBlockingFor url: URL) -> Bool {
        popup?.areProtectionsEnabled(for: url) ?? true
    }

    func browserPage(_ page: BrowserPage, removesLinkTrackingFrom url: URL) -> Bool {
        guard let popup else { return false }
        return SettingsStore.shared.privacySettings(for: popup.context.spaceID).blockThirdPartyTrackers
            && popup.areProtectionsEnabled(for: url)
    }
}
