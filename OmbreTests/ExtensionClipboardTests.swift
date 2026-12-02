import AppKit
@testable import Ombre
import Testing

/// A Safari extension from an app copies through Ombre, as through its app in
/// Safari (Bitwarden's `copyToClipboard` and `readFromClipboard`), on a
/// pasteboard of the tests' own, never the Mac's.
@MainActor
struct ExtensionClipboardTests {
    private func withPasteboard(_ body: (NSPasteboard) throws -> Void) rethrows {
        let pasteboard = NSPasteboard(name: .init("ombre-tests-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        try body(pasteboard)
    }

    @Test func aCopyIsOnTheClipboardAndConcealed() {
        withPasteboard { pasteboard in
            let clipboard = ExtensionClipboard(pasteboard: pasteboard)
            #expect(clipboard.answer("copyToClipboard", data: "secret", from: "bitwarden") == nil)
            #expect(pasteboard.string(forType: .string) == "secret")
            #expect(pasteboard.types?.contains(PasswordKeychain.concealedType) == true)
        }
    }

    /// Bitwarden's "Clear clipboard": an empty text, still its own copy.
    @Test func clearingCopiesAnEmptyText() {
        withPasteboard { pasteboard in
            let clipboard = ExtensionClipboard(pasteboard: pasteboard)
            _ = clipboard.answer("copyToClipboard", data: "secret", from: "bitwarden")
            #expect(clipboard.answer("readFromClipboard", data: nil, from: "bitwarden") == "secret")
            _ = clipboard.answer("copyToClipboard", data: "", from: "bitwarden")
            #expect(pasteboard.string(forType: .string) == "")
            #expect(pasteboard.types?.contains(PasswordKeychain.concealedType) == true)
            #expect(clipboard.answer("readFromClipboard", data: nil, from: "bitwarden") == "")
        }
    }

    /// Bitwarden clears the clipboard after a delay only if it still holds
    /// what it copied: it reads it back. Nothing else is ever read.
    @Test func anExtensionReadsOnlyWhatItCopied() {
        withPasteboard { pasteboard in
            let clipboard = ExtensionClipboard(pasteboard: pasteboard)
            pasteboard.clearContents()
            pasteboard.setString("the user's", forType: .string)
            #expect(clipboard.answer("readFromClipboard", data: nil, from: "bitwarden") == nil)

            _ = clipboard.answer("copyToClipboard", data: "secret", from: "bitwarden")
            #expect(clipboard.answer("readFromClipboard", data: nil, from: "bitwarden") == "secret")
            #expect(clipboard.answer("readFromClipboard", data: nil, from: "other") == nil)

            // The user copied something else since.
            pasteboard.clearContents()
            pasteboard.setString("the user's", forType: .string)
            #expect(clipboard.answer("readFromClipboard", data: nil, from: "bitwarden") == nil)
        }
    }

    @Test func aCopyWithoutTextChangesNothing() {
        withPasteboard { pasteboard in
            let clipboard = ExtensionClipboard(pasteboard: pasteboard)
            pasteboard.clearContents()
            pasteboard.setString("the user's", forType: .string)
            _ = clipboard.answer("copyToClipboard", data: 42, from: "bitwarden")
            #expect(pasteboard.string(forType: .string) == "the user's")
        }
    }

    /// Only these two commands, and only from a Safari extension's app.
    @Test func onlyASafariExtensionsClipboardCommandsAreAccepted() {
        let safari = ExtensionRecord(
            source: .safariApp(appexPath: "/Applications/A.app/Contents/PlugIns/a.appex", bundleIdentifier: "a.safari"),
            name: "A",
            appName: "A"
        )
        let file = ExtensionRecord(source: .file(packagePath: "/tmp/b"), name: "B", appName: nil)
        let store = ExtensionRecord(
            source: .chromeWebStore(storeID: "c", packagePath: "/tmp/c.zip"), name: "C", appName: nil
        )
        #expect(ExtensionClipboard.accepts("copyToClipboard", from: safari))
        #expect(ExtensionClipboard.accepts("readFromClipboard", from: safari))
        #expect(!ExtensionClipboard.accepts("downloadFile", from: safari))
        #expect(!ExtensionClipboard.accepts("copyToClipboard", from: file))
        #expect(!ExtensionClipboard.accepts("readFromClipboard", from: store))
        #expect(!ExtensionClipboard.accepts("copyToClipboard", from: nil))
    }
}
