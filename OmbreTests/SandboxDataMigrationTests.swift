import Foundation
@testable import Ombre
import Testing

/// Ombre's data copied out of its sandbox container (`SandboxDataMigration`),
/// on made-up folders and settings of the tests' own.
struct SandboxDataMigrationTests {
    private let root = FileManager.default.temporaryDirectory.appending(path: "migration-\(UUID().uuidString)")
    private let id = "com.example.migration-\(UUID().uuidString)"

    private var places: SandboxDataMigration.Places {
        SandboxDataMigration.Places(
            container: root.appending(path: "Containers/\(id)/Data/Library"),
            library: root.appending(path: "Library"),
            bundleIdentifier: id,
            folderName: "Ombre Dev"
        )
    }

    private func write(_ text: String, at path: String, in folder: URL) throws {
        let file = folder.appending(path: path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
    }

    private func read(_ path: String) -> String? {
        (try? Data(contentsOf: places.library.appending(path: path))).flatMap { String(bytes: $0, encoding: .utf8) }
    }

    @Test func copiesTheContainersDataWhereOmbreNowLooks() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let container = places.container
        try write("db", at: "Application Support/Ombre/OmbreData.sqlite", in: container)
        try write("site", at: "WebKit/WebsiteDataStore/A/cookies", in: container)
        try write("ext", at: "WebKit/WebExtensions/B/storage", in: container)
        try write("cookie", at: "Cookies/Cookies.binarycookies", in: container)
        try write("http", at: "HTTPStorages/\(id)/httpstorages.sqlite", in: container)
        // Installed extensions: their packages by their path in the container.
        let oldPackage = places.oldFolder.appending(path: "Extensions/x").path(percentEncoded: false)
        let escaped = oldPackage.replacingOccurrences(of: "/", with: "\\/")
        try write(
            #"[{"path":"\#(escaped)"}]"#,
            at: "Application Support/Ombre/Extensions/extensions.json",
            in: container
        )
        // What an old run outside the sandbox left: moved aside.
        try write("stale", at: "WebKit/\(id)/WebsiteDataStore/C/cookies", in: places.library)

        let defaults = try #require(UserDefaults(suiteName: id))
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        let settings = try PropertyListSerialization.data(
            fromPropertyList: ["theme": "dark"],
            format: .binary,
            options: 0
        )
        try FileManager.default.createDirectory(
            at: container.appending(path: "Preferences"), withIntermediateDirectories: true
        )
        try settings.write(to: container.appending(path: "Preferences/\(id).plist"))
        defaults.set("stale", forKey: "theme")

        SandboxDataMigration.migrate(places, defaults: defaults)

        #expect(read("Application Support/Ombre Dev/OmbreData.sqlite") == "db")
        #expect(read("WebKit/\(id)/WebsiteDataStore/A/cookies") == "site")
        #expect(read("WebKit/\(id)/WebExtensions/B/storage") == "ext")
        #expect(read("Cookies/\(id).binarycookies") == "cookie")
        #expect(read("HTTPStorages/\(id)/httpstorages.sqlite") == "http")
        #expect(read("WebKit/\(id)/WebsiteDataStore.old/C/cookies") == "stale")
        #expect(read("WebKit/\(id)/WebsiteDataStore/C/cookies") == nil)
        let newPackage = places.newFolder.appending(path: "Extensions/x").path(percentEncoded: false)
        #expect(read("Application Support/Ombre Dev/Extensions/extensions.json")
            == #"[{"path":"\#(newPackage.replacingOccurrences(of: "/", with: "\\/"))"}]"#)
        #expect(defaults.string(forKey: "theme") == "dark")
        #expect(defaults.bool(forKey: SandboxDataMigration.doneKey))
        // The container is left as it was.
        #expect(FileManager.default.fileExists(atPath: container.appending(path: "Application Support/Ombre").path))
        #expect(!FileManager.default.fileExists(atPath: places.newFolder.path + ".migrating"))
    }

    /// A failed copy is tried again at the next launch; what was copied
    /// isn't (never moved aside again).
    @Test func aFailedCopyIsTriedAgain() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        try write("db", at: "Application Support/Ombre/OmbreData.sqlite", in: places.container)
        try write("icon", at: "Caches/Ombre/Favicons/a.png", in: places.container)
        try write("leftover", at: "Application Support/Ombre Dev.migrating/x", in: places.library)
        // A file where the Caches folder goes: that copy fails.
        try write("blocking", at: "Caches", in: places.library)
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }

        SandboxDataMigration.migrate(places, defaults: defaults)
        #expect(!defaults.bool(forKey: SandboxDataMigration.doneKey))
        #expect(read("Application Support/Ombre Dev/OmbreData.sqlite") == "db")
        #expect(read("Application Support/Ombre Dev/x") == nil)

        try FileManager.default.removeItem(at: places.library.appending(path: "Caches"))
        SandboxDataMigration.migrate(places, defaults: defaults)
        #expect(defaults.bool(forKey: SandboxDataMigration.doneKey))
        #expect(read("Caches/Ombre Dev/Favicons/a.png") == "icon")
        #expect(!FileManager.default
            .fileExists(atPath: places.library.appending(path: "Application Support/Ombre Dev.old").path))
    }

    @Test func withoutAContainerNothingIsCopied() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try #require(UserDefaults(suiteName: id))
        defer { UserDefaults.standard.removePersistentDomain(forName: id) }
        SandboxDataMigration.migrate(places, defaults: defaults)
        #expect(!FileManager.default.fileExists(atPath: places.library.path))
        #expect(defaults.bool(forKey: SandboxDataMigration.doneKey))
    }

    @Test func outsideTheSandboxWebKitHasAFolderPerApp() throws {
        // The tests' app is in the sandbox: WebKit's folder is the library's.
        #expect(AppSandbox.isActive)
        #expect(StaleData.webKit == StaleData.library?.appendingPathComponent("WebKit", isDirectory: true))
        try write("site", at: "WebKit/WebsiteDataStore/A/cookies", in: places.container)
        defer { try? FileManager.default.removeItem(at: root) }
        let copies = SandboxDataMigration.copies(places).map(\.to.path)
        #expect(copies.contains(places.library.appending(path: "WebKit/\(id)/WebsiteDataStore").path))
        #expect(copies.contains(places.library.appending(path: "Caches/\(id)/WebKit").path))
    }
}
