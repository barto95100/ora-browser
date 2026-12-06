import AppKit
@testable import Ombre
import Testing

/// A drag in the address bar selects its text instead of moving the window
/// (the bar sits in the hidden title bar). Windows of the tests' own, never
/// shown.
@MainActor
struct AddressBarDragTests {
    private func makeWindow() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 500, height: 200),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: true
        )
        window.isReleasedWhenClosed = false
        return window
    }

    // MARK: - The window stays put

    @Test func theWindowCannotBeMovedWhileThePointerIsOverTheAddress() {
        let window = makeWindow()
        let lock = WindowMoveLock()
        lock.lock(window)
        #expect(!window.isMovable)
        lock.lock(window)
        lock.unlock()
        #expect(window.isMovable)
    }

    @Test func aWindowThatCouldNotBeMovedStaysSo() {
        let window = makeWindow()
        window.isMovable = false
        let lock = WindowMoveLock()
        lock.lock(window)
        lock.unlock()
        #expect(!window.isMovable)
    }

    @Test func lockingAnotherWindowFreesTheFirst() {
        let first = makeWindow()
        let second = makeWindow()
        let lock = WindowMoveLock()
        lock.lock(first)
        lock.lock(second)
        #expect(first.isMovable)
        #expect(!second.isMovable)
        lock.unlock()
        #expect(second.isMovable)
    }

    // MARK: - The field selects

    private func makeField(in window: NSWindow) -> LauncherTextField.CustomTextField {
        let field = LauncherTextField.CustomTextField(frame: NSRect(x: 20, y: 20, width: 400, height: 22))
        field.stringValue = "https://example.com/some/page"
        window.contentView?.addSubview(field)
        return field
    }

    /// A point in the window's coordinates, at the start of a character.
    private func point(before index: Int, in editor: NSTextView, of window: NSWindow) -> NSPoint {
        let onScreen = editor.firstRect(forCharacterRange: NSRange(location: index, length: 1), actualRange: nil)
        let inWindow = window.convertFromScreen(onScreen)
        return NSPoint(x: inWindow.minX + 1, y: inWindow.midY)
    }

    @Test func theFieldHasItsOwnFieldEditor() {
        let window = makeWindow()
        let field = makeField(in: window)
        #expect(window.makeFirstResponder(field))
        #expect(field.currentEditor() is LauncherFieldEditor)
    }

    @Test func aDragSelectsTheTextItCovers() throws {
        let window = makeWindow()
        let field = makeField(in: window)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let start = point(before: 8, in: editor, of: window)
        let end = point(before: 19, in: editor, of: window)
        field.select(.init(start: end, end: start))
        #expect(editor.selectedRange() == NSRange(location: 8, length: 11))
    }

    /// From the address not typed in yet: kept until the field is, then
    /// applied instead of selecting it all.
    @Test func aDragBeforeTheFieldIsTypedInIsKept() throws {
        let window = makeWindow()
        let field = makeField(in: window)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        let start = point(before: 8, in: editor, of: window)
        let end = point(before: 19, in: editor, of: window)
        window.makeFirstResponder(nil)
        #expect(field.currentEditor() == nil)

        field.select(.init(start: start, end: end))
        #expect(window.makeFirstResponder(field))
        #expect(editor.selectedRange() == NSRange(location: 8, length: 11))
    }

    @Test func aDragEndedBeforeTheFieldIsTypedInIsForgotten() throws {
        let window = makeWindow()
        let field = makeField(in: window)
        field.select(.init(start: .zero, end: NSPoint(x: 200, y: 30)))
        field.forgetDragSelection()
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(editor.selectedRange() == NSRange(location: 0, length: field.stringValue.count))
    }

    /// Only the address bar's field: the launcher's keeps dragging its
    /// selected text away.
    @Test func onlyTheAddressBarSelectsFromSelectedText() throws {
        let window = makeWindow()
        let field = makeField(in: window)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? LauncherFieldEditor)
        #expect(!editor.selectsFromSelectedText)
        (field.cell as? LauncherTextFieldCell)?.selectsFromSelectedText = true
        #expect(editor.selectsFromSelectedText)
    }

    @Test func onlyAPlainSinglePressStartsANewSelection() {
        #expect(LauncherFieldEditor.startsNewSelection(clickCount: 1, modifiers: []))
        #expect(LauncherFieldEditor.startsNewSelection(clickCount: 1, modifiers: [.capsLock]))
        #expect(!LauncherFieldEditor.startsNewSelection(clickCount: 2, modifiers: []))
        #expect(!LauncherFieldEditor.startsNewSelection(clickCount: 1, modifiers: [.shift]))
        #expect(!LauncherFieldEditor.startsNewSelection(clickCount: 1, modifiers: [.command]))
    }
}
