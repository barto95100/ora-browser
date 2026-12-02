import Foundation

/// A list (`<select>` showing one choice) whose option is chosen in its menu
/// with the mouse: WebKit's menu (an `NSMenu`) takes the mouse up, so the
/// page gets `input` and `change`, and no click after. Firefox and Chrome then
/// send `mouseup` and `click` (bubbling, `detail` 0) to the option chosen; a
/// site that reads the list on click did nothing in Ombre (and in Safari).
/// Ombre sends those two, right after `change`, from its own world (nothing
/// in the page's), in every frame, without a timer:
/// - only after the mouse opened the menu (`mousedown` on the list), with no
///   key pressed since: a choice made with the keyboard gets nothing;
/// - only for events from the user (`isTrusted`): a list a page's script
///   changes (or a `change` it sends itself) gets nothing;
/// - once: the list is forgotten at its first `change`.
/// Limits: keys used inside the open menu never reach the page (a choice
/// made there with the keyboard gets the click too); a page that stops the
/// change before the list's root (document or shadow root), or a list in a
/// closed shadow root, gets none; the events aren't trusted ones.
/// `mousedown` on the option, which Firefox also sends, isn't: it can't come
/// before `change` any more.
enum SelectMenuClickScript {
    static let userScript = BrowserUserScript(
        name: "ombre-select-menu-click",
        source: source(),
        injectionTime: .atDocumentStart,
        forMainFrameOnly: false
    )

    /// `requiresUserEvents`: false only for the tests, whose events come
    /// from a script.
    static func source(requiresUserEvents: Bool = true) -> String {
        """
        (function () {
            if (window.__ombreSelectMenuClick) return;
            window.__ombreSelectMenuClick = true;
            const requiresUserEvents = \(requiresUserEvents);
            const fromUser = (event) => !requiresUserEvents || event.isTrusted;
            const isMenuList = (element) =>
                element instanceof HTMLSelectElement && !element.multiple && element.size <= 1;

            let openedList = null;
            function clickChosenOption(event) {
                const list = event.composedPath()[0];
                if (list !== openedList || !fromUser(event)) return;
                openedList = null;
                const option = list.selectedIndex >= 0 ? list.options[list.selectedIndex] : null;
                if (!option) return;
                for (const type of ['mouseup', 'click']) {
                    option.dispatchEvent(new MouseEvent(type, {
                        bubbles: true, cancelable: true, composed: true, view: window, detail: 0
                    }));
                }
            }
            // On the window, captured: before any of the page's listeners.
            window.addEventListener('mousedown', (event) => {
                // The list itself, in an open shadow root too.
                const element = event.composedPath()[0];
                openedList = event.button === 0 && fromUser(event) && isMenuList(element) ? element : null;
                if (!openedList) return;
                // Its change bubbles to its root (the document, or its shadow
                // root: it doesn't leave it); listened to there, after the
                // page's listeners already in place.
                const root = openedList.getRootNode();
                root.removeEventListener('change', clickChosenOption);
                root.addEventListener('change', clickChosenOption);
            }, true);
            window.addEventListener('keydown', (event) => {
                if (fromUser(event)) openedList = null;
            }, true);
        })();
        """
    }
}
