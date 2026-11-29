import Foundation
@testable import Ombre
import Testing
import WebKit

/// The complement never keeps an extension's worker from starting, and the
/// worker starts as in Chrome.
@MainActor
struct ExtensionComplementStartTests {
    private static let manifest = #"{"manifest_version":3,"name":"S","version":"1","permissions":["idle"],"#
        + #""background":{"service_worker":"sw.js"}}"#
    private static let say = #"const say = text => chrome.runtime.sendNativeMessage("probe", String(text));"#

    /// The extension's worker, run in Ombre's copy (its complement as
    /// `complement` says, if given); what it said, and what Ombre was told.
    @available(macOS 15.4, *)
    private func run(
        _ files: [String: String],
        complement: ((String) -> String)? = nil
    ) async throws -> (said: [String], failures: [String]) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("start-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        for (path, content) in files.merging(["manifest.json": Self.manifest], uniquingKeysWith: { old, _ in old }) {
            let url = folder.appendingPathComponent(path)
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
        #expect(ExtensionComplementPackage.add(toFolder: folder)?.apis == ["idle"])
        if let complement {
            let url = folder.appendingPathComponent(ExtensionComplementPackage.complementFile)
            try complement(String(contentsOf: url, encoding: .utf8)).write(to: url, atomically: true, encoding: .utf8)
        }
        let (complements, _) = try ExtensionUserScriptsTests().complements()
        var failures: [String] = []
        complements.complementDidFail = { _, message in failures.append(message) }
        let delegate = WorkerProbe(complements: complements)
        let controller = WKWebExtensionController(configuration: .nonPersistent())
        controller.delegate = delegate
        ExtensionBaseURL.registerScheme()
        let context = try await WKWebExtensionContext(for: WKWebExtension(resourceBaseURL: folder))
        let id = UUID().uuidString
        context.uniqueIdentifier = id
        ExtensionBaseURL.apply(to: context, id: id)
        context.setPermissionStatus(.grantedExplicitly, for: .nativeMessaging)
        context.setPermissionStatus(.grantedExplicitly, for: WKWebExtension.Permission(rawValue: "idle"))
        complements.loadedContext = { $0 == id ? context : nil }
        try controller.load(context)
        defer {
            try? controller.unload(context)
            complements.extensionUnloaded(context)
        }
        try await delegate.wait()
        // What else comes (Ombre's report goes on its own channel).
        try await Task.sleep(for: .milliseconds(500))
        return (delegate.messages, failures)
    }

    /// A complement that fails to load: the worker runs, Ombre is told.
    @Test func aComplementThatThrowsLetsTheWorkerRun() async throws {
        guard #available(macOS 15.4, *) else { return }
        let result = try await run(
            ["sw.js": Self.say + #"say("ran " + typeof chrome.idle);"#],
            complement: { _ in #"throw new Error("complement broke");"# }
        )
        #expect(result.said == ["ran undefined"])
        #expect(result.failures == ["complement broke"])
    }

    /// One that fails while it adds the APIs: the same.
    @Test func aComplementThatFailsInsideLetsTheWorkerRun() async throws {
        guard #available(macOS 15.4, *) else { return }
        let result = try await run(
            ["sw.js": Self.say + #"say("ran");"#],
            complement: { $0.replacingOccurrences(of: "const isWorker =", with: "null.broken; const isWorker =") }
        )
        #expect(result.said == ["ran"])
        #expect(result.failures.count == 1 && result.failures.first?.contains("null") == true)
    }

    /// WebKit runs the waiting microtasks when a worker first imports a
    /// script; Chrome doesn't. Tampermonkey imports an empty file, then
    /// counts its start as over after one microtask: its listeners were
    /// refused, and its popup waited forever.
    @Test func startsAsInChromeAfterAnEmptyImport() async throws {
        guard #available(macOS 15.4, *) else { return }
        let result = try await run([
            "empty.js": "\n",
            "lib/code.js": #"globalThis.imported = (globalThis.imported || 0) + 1;"#,
            "sw.js": Self.say + """
            let starting = true;
            (async () => { await null; starting = false; })();
            importScripts("/empty.js");
            say("starting " + starting + " " + typeof chrome.idle);
            importScripts("lib/code.js");
            say("imported " + globalThis.imported);
            """
        ])
        #expect(result.said == ["starting true object", "imported 1"])
        #expect(result.failures.isEmpty)
    }

    /// Only the package's empty files are imported first: never one with
    /// code (it would run twice), elsewhere or missing.
    @Test func onlyEmptyImportsAreImportedFirst() {
        let files = ["empty.js": " \n", "js/blank.js": "", "code.js": "run()", "js/x.js": "\t"]
        let source = #"""
        importScripts("/empty.js"); importScripts('blank.js'); importScripts("/code.js");
        importScripts("https://example.com/empty.js", "/js/x.js"); importScripts("../empty.js");
        importScripts("/missing.js"); importScripts("/empty.js"); importScripts(name);
        importScripts("./empty.js"); importScripts("/js//blank.js"); importScripts("e%6dpty.js");
        """#
        let paths = ExtensionComplementPackage.emptyImports(of: Data(source.utf8), directory: "js") {
            files[$0].map { Data($0.utf8) }
        }
        #expect(paths == ["/empty.js", "blank.js"])
    }
}
