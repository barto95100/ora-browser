import SwiftUI

struct LauncherTextField: NSViewRepresentable {
    @Binding var text: String
    var font: NSFont
    let onTab: () -> Void
    let onSubmit: () -> Void
    let onDelete: () -> Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void
    var cursorColor: Color
    var textColor: Color?
    var placeholder: String
    /// The placeholder's color (AppKit's own otherwise, which can vanish
    /// over a page's header color).
    var placeholderColor: Color?
    /// A key with ⌘ (or another modifier) while typing: true if handled
    /// (⌘↩ asks the space's AI, see `KeyboardShortcuts.Address.askAI`).
    var onKeyEquivalent: ((NSEvent) -> Bool)?
    /// The text to select, from a drag that began on the address before it
    /// could be typed in (see `URLBar`).
    var dragSelection: DragSelection?
    /// A press on the selected text then a drag selects from there (the
    /// address bar) instead of dragging the selection away.
    var selectsFromSelectedText = false

    /// Two points in the window's coordinates: where a drag began, where it
    /// is now.
    struct DragSelection: Equatable {
        var start: NSPoint
        var end: NSPoint
    }

    class CustomTextField: NSTextField {
        var cursorColor: NSColor?
        var keyEquivalentHandler: ((NSEvent) -> Bool)?
        /// Kept until the field is typed in, then applied.
        private var pendingDragSelection: DragSelection?

        override class var cellClass: AnyClass? {
            get { LauncherTextFieldCell.self }
            set {}
        }

        /// Selects the text between the drag's two points.
        func select(_ drag: DragSelection) {
            guard let editor = currentEditor() as? NSTextView else {
                pendingDragSelection = drag
                return
            }
            pendingDragSelection = nil
            let start = editor.characterIndexForInsertion(at: editor.convert(drag.start, from: nil))
            let end = editor.characterIndexForInsertion(at: editor.convert(drag.end, from: nil))
            editor.setSelectedRange(NSRange(location: min(start, end), length: abs(end - start)))
        }

        /// The drag ended before the field could be typed in.
        func forgetDragSelection() {
            pendingDragSelection = nil
        }

        /// Only while typing in it, before the menus see the key.
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if currentEditor() != nil, keyEquivalentHandler?(event) == true { return true }
            return super.performKeyEquivalent(with: event)
        }

        private func configureEditorIfNeeded() {
            guard let textView = currentEditor() as? NSTextView else { return }
            if let color = cursorColor {
                textView.insertionPointColor = color
            }
            textView.isHorizontallyResizable = true
            textView.isVerticallyResizable = false
            textView.textContainerInset = .zero
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(
                width: .greatestFiniteMagnitude,
                height: bounds.height
            )
            textView.textContainer?.lineBreakMode = .byClipping
            textView.textContainer?.maximumNumberOfLines = 1
            if let drag = pendingDragSelection {
                select(drag)
            }
        }

        /// The field is shown to be typed in (launcher, address being
        /// edited): it takes the keyboard itself. SwiftUI's focus does not
        /// always reach an AppKit field, and a web page kept it: typing then
        /// went nowhere.
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, currentEditor() == nil else { return }
                window.makeFirstResponder(self)
            }
        }

        override func becomeFirstResponder() -> Bool {
            let didBecome = super.becomeFirstResponder()
            if didBecome {
                configureEditorIfNeeded()
            }
            return didBecome
        }

        override func textDidBeginEditing(_ notification: Notification) {
            super.textDidBeginEditing(notification)
            configureEditorIfNeeded()
        }
    }

    private static func setPlaceholder(_ text: String, color: Color?, font: NSFont, on field: NSTextField) {
        guard let color else {
            field.placeholderString = text
            return
        }
        field.placeholderAttributedString = NSAttributedString(
            string: text,
            attributes: [.foregroundColor: NSColor(color), .font: font]
        )
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> CustomTextField {
        let textField = CustomTextField()
        textField.keyEquivalentHandler = onKeyEquivalent
        textField.delegate = context.coordinator
        textField.font = font
        textField.bezelStyle = .roundedBezel
        textField.isBordered = false
        textField.focusRingType = .none
        textField.drawsBackground = false
        Self.setPlaceholder(placeholder, color: placeholderColor, font: font, on: textField)
        textField.lineBreakMode = .byClipping
        textField.maximumNumberOfLines = 1
        textField.usesSingleLineMode = true
        textField.cell?.wraps = false
        textField.cell?.isScrollable = true
        if let textColor {
            textField.textColor = NSColor(textColor)
        }
        return textField
    }

    func updateNSView(_ nsView: CustomTextField, context: Context) {
        if nsView.stringValue != text {
            // Prevent the AppKit delegate callback from bouncing this write
            // straight back into SwiftUI during the same update pass.
            context.coordinator.isProgrammaticUpdate = true
            nsView.stringValue = text
            context.coordinator.isProgrammaticUpdate = false
        }
        nsView.cursorColor = NSColor(cursorColor)
        nsView.keyEquivalentHandler = onKeyEquivalent
        Self.setPlaceholder(placeholder, color: placeholderColor, font: font, on: nsView)
        if let textColor {
            nsView.textColor = NSColor(textColor)
        }
        if let drag = dragSelection, drag != context.coordinator.lastDragSelection {
            context.coordinator.lastDragSelection = drag
            nsView.select(drag)
        } else if dragSelection == nil {
            nsView.forgetDragSelection()
        }
        (nsView.cell as? LauncherTextFieldCell)?.selectsFromSelectedText = selectsFromSelectedText
        if let textView = nsView.currentEditor() as? NSTextView {
            textView.insertionPointColor = nsView.cursorColor
            textView.isHorizontallyResizable = true
            textView.isVerticallyResizable = false
            textView.textContainerInset = .zero
            textView.textContainer?.widthTracksTextView = false
            textView.textContainer?.containerSize = NSSize(
                width: .greatestFiniteMagnitude,
                height: nsView.bounds.height
            )
            textView.textContainer?.lineBreakMode = .byClipping
            textView.textContainer?.maximumNumberOfLines = 1
        }
    }

    class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: LauncherTextField
        var isProgrammaticUpdate = false
        var lastDragSelection: DragSelection?

        init(_ parent: LauncherTextField) {
            self.parent = parent
        }

        func controlTextDidChange(_ obj: Notification) {
            guard !isProgrammaticUpdate else { return }
            if let textField = obj.object as? NSTextField, parent.text != textField.stringValue {
                parent.text = textField.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertTab(_:)) {
                parent.onTab()
                return true
            } else if selector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            } else if selector == #selector(NSResponder.deleteBackward(_:)) {
                return parent.onDelete()
            } else if selector == #selector(NSResponder.moveUp(_:)) || selector ==
                #selector(NSResponder.moveToBeginningOfParagraph(_:))
            {
                parent.onMoveUp()
                return true
            } else if selector == #selector(NSResponder.moveDown(_:)) || selector ==
                #selector(NSResponder.moveToEndOfParagraph(_:))
            {
                parent.onMoveDown()
                return true
            }

            return false
        }
    }
}

/// Gives the field its own field editor (`LauncherFieldEditor`).
final class LauncherTextFieldCell: NSTextFieldCell {
    var selectsFromSelectedText = false {
        didSet { editor.selectsFromSelectedText = selectsFromSelectedText }
    }

    private lazy var editor: LauncherFieldEditor = {
        let editor = LauncherFieldEditor()
        editor.isFieldEditor = true
        return editor
    }()

    override func fieldEditor(for controlView: NSView) -> NSTextView? {
        editor
    }
}

/// With `selectsFromSelectedText`, a press on the selected text then a drag
/// selects from there, like elsewhere in the field, instead of dragging the
/// selection away: the address is shown all selected, and choosing a part
/// of it is what the press is for.
final class LauncherFieldEditor: NSTextView {
    var selectsFromSelectedText = false

    override func mouseDown(with event: NSEvent) {
        if selectsFromSelectedText, Self.startsNewSelection(
               clickCount: event.clickCount,
               modifiers: event.modifierFlags
           ),
           selectedRange().length > 0
        {
            let index = characterIndexForInsertion(at: convert(event.locationInWindow, from: nil))
            setSelectedRange(NSRange(location: index, length: 0))
        }
        super.mouseDown(with: event)
    }

    /// A single press with no modifier (⇧ extends the selection, ⌘ and
    /// the others keep their own use); double and triple clicks select a
    /// word or the whole address as usual.
    nonisolated static func startsNewSelection(clickCount: Int, modifiers: NSEvent.ModifierFlags) -> Bool {
        clickCount == 1 && modifiers.isDisjoint(with: [.shift, .command, .option, .control])
    }
}
