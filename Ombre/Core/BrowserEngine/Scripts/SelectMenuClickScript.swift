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
            // The element itself, inside a shadow root too.
            const origin = (event) => event.composedPath()[0];

            let openedList = null;
            document.addEventListener('mousedown', (event) => {
                const element = origin(event);
                openedList = event.button === 0 && fromUser(event) && isMenuList(element) ? element : null;
            }, true);
            document.addEventListener('keydown', (event) => {
                if (fromUser(event)) openedList = null;
            }, true);
            // On the window, last: after the page's own listeners for change.
            window.addEventListener('change', (event) => {
                const list = origin(event);
                if (list !== openedList || !fromUser(event)) return;
                openedList = null;
                const option = list.selectedIndex >= 0 ? list.options[list.selectedIndex] : null;
                if (!option) return;
                for (const type of ['mouseup', 'click']) {
                    option.dispatchEvent(new MouseEvent(type, {
                        bubbles: true, cancelable: true, composed: true, view: window, detail: 0
                    }));
                }
            });
        })();
        """
    }
}
