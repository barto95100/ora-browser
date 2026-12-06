import AppKit
import SwiftUI

// MARK: - URLBar

struct URLBar: View {
    @EnvironmentObject var tabManager: TabManager
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var sidebarManager: SidebarManager
    @EnvironmentObject var toolbarManager: ToolbarManager
    @EnvironmentObject var toastManager: ToastManager
    @EnvironmentObject var historyManager: HistoryManager
    @EnvironmentObject var downloadManager: DownloadManager
    @EnvironmentObject var privacyMode: PrivacyMode

    @Environment(\.theme) private var theme

    // Display mode state
    @State private var showCopiedAnimation = false
    @State private var startWheelAnimation = false

    // Inline launcher state
    @StateObject private var launcherViewModel = LauncherViewModel()
    @State private var launcherInput = ""
    /// The engine of a keyword typed then Tab: the search goes to it.
    @State private var keywordMatch: LauncherMatch?
    @FocusState private var isLauncherFocused: Bool
    @State private var mouseHasMoved = false
    @State private var mouseMonitor = MouseMovedMonitor()
    @State private var mouseDownMonitor: Any?
    @State private var editingFieldFrame: CGRect = .zero
    @State private var suggestionsFrame: CGRect = .zero
    @Environment(\.window) private var window
    @State private var suppressInitialSearch = false
    /// The window stays put while the pointer is over the address.
    @State private var moveLock = WindowMoveLock()
    /// A drag on the address before it can be typed in: the text it covers.
    @State private var dragSelection: LauncherTextField.DragSelection?
    @State private var addressTextFrame: CGRect = .zero

    let onSidebarToggle: () -> Void

    private var isEditing: Bool {
        appState.isURLBarEditing
    }

    // MARK: - Helpers

    /// Readable over the page's header color (WCAG AA, see `ReadableForeground`).
    private func foreground(_ tab: Tab) -> ReadableForeground {
        ReadableForeground(on: tab.backgroundColor)
    }

    private func triggerCopy(_ text: String) {
        ClipboardUtils.triggerCopy(
            text,
            showCopiedAnimation: $showCopiedAnimation,
            startWheelAnimation: $startWheelAnimation
        )
    }

    var buttonForegroundColor: Color {
        tabManager.activeTab.map { foreground($0).primary } ?? .gray
    }

    /// For the buttons that dim it when idle (×0.7) or off (×0.6): still 3:1.
    private func dimmableColor(_ dimming: Double) -> Color {
        tabManager.activeTab.map { foreground($0).icon(dimmedBy: dimming) } ?? .gray
    }

    private func shareCurrentPage(tab: Tab, sourceView: NSView, sourceRect: NSRect) {
        let url = tab.url
        let title = tab.title.isEmpty ? String(localized: "Shared from Ombre") : tab.title
        let items: [Any] = [title, url]
        let picker = NSSharingServicePicker(items: items)
        picker.delegate = nil
        DispatchQueue.main.async {
            picker.show(relativeTo: sourceRect, of: sourceView, preferredEdge: .minY)
        }
    }

    // MARK: - Inline Launcher

    private func startEditing() {
        guard !isEditing else { return }
        // Pre-fill input before animation so the text field isn't empty on appear
        if let tab = tabManager.activeTab {
            launcherInput = tab.url.absoluteString
        }
        withAnimation(.easeOut(duration: 0.25)) {
            appState.isURLBarEditing = true
        }
    }

    private func setupInlineLauncher() {
        suppressInitialSearch = true
        if launcherInput.isEmpty, let tab = tabManager.activeTab {
            launcherInput = tab.url.absoluteString
        }
        launcherViewModel.searchEngineService.setTheme(theme)
        launcherViewModel.configure(
            tabManager: tabManager,
            historyManager: historyManager,
            downloadManager: downloadManager,
            appState: appState,
            privacyMode: privacyMode,
            onSubmit: onLauncherSubmit,
            onDismiss: dismissEditing,
            navigateInCurrentTab: true
        )
        launcherViewModel.onChooseEngine = { engine, typed in choose(engine, typed: typed) }

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            isLauncherFocused = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            suppressInitialSearch = false
        }

        mouseHasMoved = false
        mouseMonitor.start { mouseHasMoved = true }

        // End editing when the user clicks anywhere else in the window. The
        // event is passed through untouched, so the click still reaches its
        // target (a sidebar tab, the page...), as in Safari.
        if mouseDownMonitor == nil {
            mouseDownMonitor = NSEvent.addLocalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { event in
                if isEditing, isOutsideEditingArea(event) {
                    dismissEditing()
                }
                return event
            }
        }
    }

    /// Whether a mouse-down landed in this window but outside both the URL
    /// field and its suggestions list.
    private func isOutsideEditingArea(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, let contentView = window.contentView else {
            return false
        }
        // SwiftUI's global space is top-left based, AppKit's may not be.
        var point = contentView.convert(event.locationInWindow, from: nil)
        if !contentView.isFlipped {
            point.y = contentView.bounds.height - point.y
        }
        return !editingFieldFrame.contains(point) && !suggestionsFrame.contains(point)
    }

    private func cleanupInlineLauncher() {
        mouseMonitor.stop()
        dragSelection = nil
        launcherViewModel.onChooseEngine = nil
        if let monitor = mouseDownMonitor {
            NSEvent.removeMonitor(monitor)
            mouseDownMonitor = nil
        }
        DispatchQueue.main.async {
            guard !appState.isURLBarEditing else { return }
            isLauncherFocused = false
            mouseHasMoved = false
            suppressInitialSearch = false
            launcherInput = ""
            keywordMatch = nil
            launcherViewModel.reset()
        }
    }

    private func dismissEditing() {
        DispatchQueue.main.async {
            guard appState.isURLBarEditing else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                appState.isURLBarEditing = false
            }
        }
    }

    // MARK: - Body

    var body: some View {
        if let tab = tabManager.activeTab {
            HStack(spacing: 4) {
                if toolbarManager.isToolbarHidden || sidebarManager.sidebarPosition == .secondary {
                    WindowControls(isFullscreen: appState.isFullscreen)
                }

                // With the sidebar shown, its button is next to the window
                // buttons, at the top of the sidebar.
                if sidebarManager.sidebarPosition == .primary, sidebarManager.isSidebarHidden {
                    URLBarButton(
                        systemName: "sidebar.left",
                        isEnabled: true,
                        foregroundColor: dimmableColor(0.7),
                        action: onSidebarToggle
                    )
                    .ombreShortcutHelp("Toggle Sidebar", for: KeyboardShortcuts.App.toggleSidebar)
                    // The extensions follow the sidebar button.
                    ExtensionStrip(foregroundColor: dimmableColor(0.7), maxVisible: 3)
                }

                // Back button
                URLBarButton(
                    systemName: "chevron.left",
                    isEnabled: tabManager.activeTab?.canGoBack ?? false,
                    foregroundColor: dimmableColor(0.7),
                    action: { tabManager.activeTab?.goBack() }
                )
                .ombreShortcutHelp("Go Back", for: KeyboardShortcuts.Navigation.back)

                // Forward button
                URLBarButton(
                    systemName: "chevron.right",
                    isEnabled: tabManager.activeTab?.canGoForward ?? false,
                    foregroundColor: dimmableColor(0.7),
                    action: { tabManager.activeTab?.goForward() }
                )
                .ombreShortcutHelp("Go Forward", for: KeyboardShortcuts.Navigation.forward)

                // Reload button
                URLBarButton(
                    systemName: "arrow.clockwise",
                    isEnabled: tabManager.activeTab != nil,
                    foregroundColor: dimmableColor(0.7),
                    action: { tabManager.activeTab?.reload() }
                )
                .ombreShortcutHelp("Reload This Page", for: KeyboardShortcuts.Navigation.reload)

                // URL field area - morphs between display and launcher input.
                // One view (not a Group, whose modifiers go to each mode):
                // a drag begun on the shown address goes on once editing.
                ZStack {
                    if isEditing {
                        inlineLauncherInput(tab: tab)
                            .transition(.blurReplace)
                    } else {
                        urlDisplayField(tab: tab)
                            .transition(.blurReplace)
                    }
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                    editingFieldFrame = frame
                }
                // In the title bar, a drag would move the window: here it
                // selects the address's text.
                .modifier(WindowMoveLockArea(lock: moveLock, window: window))
                .simultaneousGesture(addressDrag)
                .overlay(alignment: .top) {
                    if isEditing {
                        suggestionsOverlay()
                            .offset(y: 38)
                            // AppKit content (its blurred background): a fade, not a move.
                            .transition(.opacity)
                    }
                }
                .zIndex(1)

                URLBarMenuButton(
                    foregroundColor: dimmableColor(0.7),
                    tab: tabManager.activeTab,
                    onShare: { sourceView, sourceRect in
                        if let activeTab = tabManager.activeTab {
                            shareCurrentPage(tab: activeTab, sourceView: sourceView, sourceRect: sourceRect)
                        }
                    }
                )

                if sidebarManager.sidebarPosition == .secondary {
                    if sidebarManager.isSidebarHidden {
                        ExtensionStrip(foregroundColor: dimmableColor(0.7), maxVisible: 3)
                    }
                    URLBarButton(
                        systemName: "sidebar.right",
                        isEnabled: true,
                        foregroundColor: dimmableColor(0.7),
                        action: onSidebarToggle
                    )
                    .ombreShortcutHelp("Toggle Sidebar", for: KeyboardShortcuts.App.toggleSidebar)
                }
            }
            .padding(4)
            .background(
                Rectangle()
                    .fill(tab.backgroundColor)
            )
            .animation(.easeOut(duration: 0.25), value: isEditing)
            // Hidden button for keyboard shortcut
            .overlay(
                Button("") { startEditing() }
                    .ombreShortcut(KeyboardShortcuts.Address.focus)
                    .opacity(0)
                    .allowsHitTesting(false)
            )
            .onChange(of: tabManager.activeTab?.id) { _, _ in
                if isEditing { dismissEditing() }
            }

            .onChange(of: appState.showLauncher) { _, newValue in
                // Dismiss URL bar editing if the center launcher is opened
                if newValue, isEditing { dismissEditing() }
            }
            .onReceive(NotificationCenter.default.publisher(for: .copyAddressURL)) { note in
                guard NotificationWindowScope.concerns(
                    target: note.object, window: window, keyWindow: NSApp.keyWindow
                ) else { return }
                if let activeTab = tabManager.activeTab {
                    ClipboardUtils.copyWithToast(
                        activeTab.url.absoluteString,
                        toastManager: toastManager
                    )
                }
            }
        }
    }

    // MARK: - URL Display Field (non-editing)

    /// The lock, warning or globe (a spinner while loading).
    private func securityIndicator(tab: Tab) -> some View {
        ZStack {
            if tab.isLoading {
                ProgressView()
                    .scaleEffect(0.5)
                    // AppKit's spinner follows the appearance, not a color.
                    .environment(\.colorScheme, foreground(tab).isLight ? .dark : .light)
            } else {
                // A lock, like Safari: the shield is the privacy protections'.
                Image(systemName: Self.securitySymbol(tab.security))
                    .font(.system(size: 12))
                    .foregroundColor(buttonForegroundColor)
                    .help(Self.securityHelp(tab.security))
            }
        }
        .frame(width: 16, height: 16)
    }

    /// Said in words, like Safari: HTTP, insecure content, or a certificate
    /// accepted with "Continue Anyway".
    @ViewBuilder private func notSecurePrefix(tab: Tab) -> some View {
        if tab.security == .notSecure {
            Text("Not Secure")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(buttonForegroundColor)
                .fixedSize()
            Text(verbatim: " — ")
                .font(.system(size: 14))
                .foregroundColor(tabManager.activeTab.map { foreground($0).secondary } ?? .gray)
        }
    }

    /// Reader mode and translation, when the page offers them.
    @ViewBuilder
    private func pageButtons(_ tab: Tab) -> some View {
        if let page = tab.browserPage {
            ReaderButton(page: page, foregroundColor: buttonForegroundColor)
        }
        if let runtime = tab.runtime {
            PageTranslationButton(
                tab: tab,
                runtime: runtime,
                foregroundColor: buttonForegroundColor,
                isOverDark: foreground(tab).isLight
            )
        }
    }

    private func urlDisplayField(tab: Tab) -> some View {
        HStack(spacing: 8) {
            securityIndicator(tab: tab)

            ZStack(alignment: .leading) {
                CopiedURLOverlay(
                    foregroundColor: buttonForegroundColor,
                    showCopiedAnimation: $showCopiedAnimation,
                    startWheelAnimation: $startWheelAnimation
                )

                // URL display
                let parts = URLDisplayUtils.displayParts(
                    url: tab.url,
                    title: tab.title,
                    showFull: toolbarManager.showFullURL
                )
                HStack(spacing: 0) {
                    notSecurePrefix(tab: tab)
                    Text(parts.host)
                        .font(.system(size: 14))
                        .foregroundColor(buttonForegroundColor)
                    if let title = parts.title {
                        Text(verbatim: " / \(title)")
                            .font(.system(size: 14))
                            .foregroundColor(tabManager.activeTab.map { foreground($0).secondary } ?? .gray)
                    }
                    Spacer()
                }
                .lineLimit(1)
                .truncationMode(.middle)
                .opacity(showCopiedAnimation ? 0 : 1)
                .offset(y: showCopiedAnimation ? (startWheelAnimation ? -12 : 12) : 0)
                .animation(.easeOut(duration: 0.3), value: showCopiedAnimation)
                .animation(.easeOut(duration: 0.3), value: startWheelAnimation)
            }
            .font(.system(size: 14))
            .foregroundColor(buttonForegroundColor)
            // The field's whole height: a drag from there selects too.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                addressTextFrame = frame
            }
            // The address alone, as a button that edits it (VoiceOver); the
            // bar's other buttons stay reachable.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Address")
            .accessibilityValue(
                tab.security == .notSecure
                    ? String(localized: "Not Secure, \(tab.url.absoluteString)")
                    : tab.url.absoluteString
            )
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { startEditing() }

            if privacyMode.isPrivate {
                PrivateBrowsingBadge(foregroundColor: buttonForegroundColor)
            }

            pageButtons(tab)

            PrivacyShieldButton(
                tab: tab,
                foregroundColor: buttonForegroundColor,
                offColor: foreground(tab).muted
            )

            if !privacyMode.isPrivate {
                // At the top of the sidebar while it shows its header.
                if sidebarManager.isSidebarHidden || !SidebarHeader.isShown(
                    position: sidebarManager.sidebarPosition,
                    isToolbarHidden: toolbarManager.isToolbarHidden,
                    isFullscreen: appState.isFullscreen
                ) {
                    AgentIndicator(foregroundColor: buttonForegroundColor)
                }
                FocusIndicator(foregroundColor: buttonForegroundColor)
                URLBarTools(foregroundColor: buttonForegroundColor)
            }

            MediaCaptureIndicator(
                state: tab.mediaCaptureState,
                foregroundColor: buttonForegroundColor,
                pausedColor: foreground(tab).muted
            ) { device in
                tab.toggleCapture(device)
            }

            // A gesture before the bar's own (which starts editing) so the
            // click copies; a check mark tells it.
            Image(systemName: showCopiedAnimation ? "checkmark" : "link")
                .font(.system(size: 12, weight: showCopiedAnimation ? .semibold : .regular))
                .foregroundColor(buttonForegroundColor)
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
                .highPriorityGesture(TapGesture().onEnded {
                    if let activeTab = tabManager.activeTab {
                        triggerCopy(activeTab.url.absoluteString)
                    }
                })
                .accessibilityAddTraits(.isButton)
                .ombreShortcutHelp("Copy URL", for: KeyboardShortcuts.Address.copyURL)
                .accessibilityLabel(Text("Copy URL"))
        }
        .frame(height: 30)
        .padding(.horizontal, 8)
        .background(
            ConditionallyConcentricRectangle(cornerRadius: 10, style: .continuous)
                .fill(tabManager.activeTab.map { foreground($0).fieldFill } ?? .clear)
        )
        .contentShape(Rectangle())
        .onTapGesture { startEditing() }
    }

    // MARK: - Inline Launcher Input (editing)

    private func inlineLauncherInput(tab: Tab) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isValidURL(launcherInput) ? "globe" : "magnifyingglass")
                .font(.system(size: 12))
                .foregroundColor(buttonForegroundColor)
                .frame(width: 16, height: 16)

            if let keywordMatch {
                SearchEngineCapsule(
                    text: keywordMatch.text,
                    color: keywordMatch.color,
                    foregroundColor: keywordMatch.foregroundColor,
                    icon: keywordMatch.icon
                )
                .scaleEffect(0.85)
            }

            LauncherTextField(
                text: $launcherInput,
                font: NSFont.systemFont(ofSize: 14, weight: .regular),
                onTab: matchKeyword,
                onSubmit: {
                    if keywordMatch != nil {
                        onLauncherSubmit()
                    } else {
                        launcherViewModel.executeCommand()
                    }
                },
                onDelete: {
                    // Back over the engine: its keyword again.
                    guard launcherInput.isEmpty, let match = keywordMatch else { return false }
                    launcherInput = match.originalAlias
                    keywordMatch = nil
                    return true
                },
                onMoveUp: {
                    launcherViewModel.moveFocusedElement(.up)
                },
                onMoveDown: {
                    launcherViewModel.moveFocusedElement(.down)
                },
                cursorColor: foreground(tab).primary,
                textColor: foreground(tab).primary,
                placeholder: String(localized: "Search the web or enter URL..."),
                placeholderColor: foreground(tab).secondary,
                onKeyEquivalent: launcherViewModel.handleKeyEquivalent,
                dragSelection: dragSelection,
                selectsFromSelectedText: true
            )
            .textFieldStyle(PlainTextFieldStyle())
            .focused($isLauncherFocused)
            .onChange(of: launcherInput) { _, newValue in
                launcherViewModel.currentText = newValue
                guard !suppressInitialSearch else { return }
                launcherViewModel.searchHandler(newValue)
            }
            .onChange(of: keywordMatch?.text) { _, engine in
                launcherViewModel.hasChosenEngine = engine != nil
            }
            .onKeyPress(.escape) {
                dismissEditing()
                return .handled
            }
        }
        .onAppear {
            setupInlineLauncher()
        }
        .onDisappear {
            cleanupInlineLauncher()
        }
        .frame(height: 30)
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            ConditionallyConcentricRectangle(cornerRadius: 10, style: .continuous)
                .fill(tabManager.activeTab.map { foreground($0).fieldFill } ?? .clear)
                .overlay(
                    ConditionallyConcentricRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(
                            buttonForegroundColor.opacity(0.1),
                            lineWidth: 1.2
                        )
                )
        )
    }

    // MARK: - Suggestions Overlay

    @ViewBuilder
    private func suggestionsOverlay() -> some View {
        if keywordMatch == nil, !launcherViewModel.suggestions.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(launcherViewModel.suggestions) { suggestion in
                    LauncherSuggestionItem(
                        suggestion: suggestion,
                        focusedElement: $launcherViewModel.focusedElement
                    )
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.launcherMainBackground)
            .background(BlurEffectView(material: .popover, blendingMode: .withinWindow))
            .clipShape(ConditionallyConcentricRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                ConditionallyConcentricRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(theme.foreground.opacity(0.05), lineWidth: 1)
                    .padding(0.25)
            )
            .shadow(color: .black.opacity(0.1), radius: 20, x: 0, y: 10)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                suggestionsFrame = frame
            }
            .onDisappear { suggestionsFrame = .zero }
            .environment(\.launcherMouseHasMoved, mouseHasMoved)
        }
    }
}

// MARK: - Searching from the address bar

private extension URLBar {
    func onLauncherSubmit(_ newInput: String? = nil) {
        let correctInput = newInput ?? launcherInput

        if let keywordMatch {
            // Nothing typed after the keyword: nothing to search yet.
            guard !correctInput.trimmingCharacters(in: .whitespaces).isEmpty else { return }
            if let url = launcherViewModel.searchEngineService.urlToOpen(
                for: keywordMatch, query: correctInput, isPrivate: privacyMode.isPrivate
            ) {
                tabManager.activeTab?.loadURL(url.absoluteString)
            }
        } else if let defaultEngine = launcherViewModel.searchEngineService.getDefaultSearchEngine(
            for: tabManager.activeContainer?.id
        ) {
            let customEngine = launcherViewModel.searchEngineService.settings.customSearchEngines
                .first { $0.searchURL == defaultEngine.searchURL }
            let match = defaultEngine.toLauncherMatch(
                originalAlias: correctInput,
                customEngine: customEngine
            )
            if let url = launcherViewModel.searchEngineService.urlToOpen(
                for: match, query: correctInput, isPrivate: privacyMode.isPrivate
            ) {
                tabManager.activeTab?.loadURL(url.absoluteString)
            }
        }
        dismissEditing()
    }

    /// A keyword (or its start, « youtu ») then Tab: the search goes to its
    /// engine, like in the launcher. Hidden engines' keywords do nothing.
    func matchKeyword() {
        guard !launcherInput.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        launcherViewModel.takeKeyword()
    }

    /// Its capsule; what is typed next goes to it.
    func choose(_ engine: SearchEngine, typed: String) {
        let custom = launcherViewModel.searchEngineService.settings.customSearchEngines
            .first { $0.searchURL == engine.searchURL }
        keywordMatch = engine.toLauncherMatch(originalAlias: typed, customEngine: custom)
        launcherInput = ""
    }
}

// MARK: - Selecting the address by dragging

private extension URLBar {
    /// A drag on the shown address: it can be typed in at once, and the
    /// text dragged over is selected (not all of it first), as in Safari.
    var addressDrag: some Gesture {
        DragGesture(minimumDistance: 3, coordinateSpace: .global)
            .onChanged { value in
                guard let start = windowPoint(value.startLocation), let end = windowPoint(value.location)
                else { return }
                // A new drag (one cancelled may have left its own): only from
                // the address not typed in yet.
                if dragSelection?.start != start {
                    guard !isEditing, addressTextFrame.contains(value.startLocation) else { return }
                }
                dragSelection = .init(start: start, end: end)
                startEditing()
            }
            .onEnded { _ in
                dragSelection = nil
            }
    }

    /// From SwiftUI's global space (top-left based) to the window's.
    func windowPoint(_ point: CGPoint) -> NSPoint? {
        guard let contentView = window?.contentView else { return nil }
        var local = point
        if !contentView.isFlipped {
            local.y = contentView.bounds.height - local.y
        }
        return contentView.convert(local, to: nil)
    }
}

// MARK: - Page security

extension URLBar {
    static func securitySymbol(_ security: PageSecurity) -> String {
        switch security {
        case .secure: "lock.fill"
        case .notSecure: "exclamationmark.triangle.fill"
        case .local: "globe"
        }
    }

    static func securityHelp(_ security: PageSecurity) -> String {
        switch security {
        case .secure: String(localized: "Secure connection")
        case .notSecure: String(localized: "This connection is not secure.")
        case .local: ""
        }
    }
}
