// Never shows a text (paths and logs): skipped by scripts/check-localization.py.
import Foundation
import OSLog

/// Ombre left the App Sandbox (Gatekeeper refused the apps it downloaded,
/// "created by an AppSandbox"). Its data, until then in its sandbox
/// container, is copied once to where it now lives: Ombre's own files, the
/// websites' data (sign-ins), the extensions' and the settings. The
/// container is left as it is, as a backup; what was already at a
/// destination (from an old run outside the sandbox) is moved aside, never
/// removed.
enum SandboxDataMigration {
    static let logger = Logger(category: "SandboxDataMigration")
    /// Set once done (or with nothing to copy): never copied again.
    static let doneKey = "SandboxDataMigrated"
    /// What was copied already (by destination), and the launches tried: a
    /// failed copy is tried again at the next launches, the others not.
    static let copiedKey = "SandboxDataMigratedItems"
    static let attemptsKey = "SandboxDataMigrationAttempts"
    static let maximumAttempts = 3

    struct Places {
        /// The container's library: `~/Library/Containers/<id>/Data/Library`.
        let container: URL
        /// The user's `~/Library`.
        let library: URL
        let bundleIdentifier: String
        /// Ombre's folder from now on (`OmbreDataFolder.name`).
        let folderName: String

        /// Ombre's folder in the container: always `Ombre`.
        var oldFolder: URL {
            container.appending(path: "Application Support/Ombre", directoryHint: .isDirectory)
        }

        var newFolder: URL {
            library.appending(path: "Application Support/\(folderName)", directoryHint: .isDirectory)
        }
    }

    /// What goes where. Outside the sandbox, WebKit keeps an app's data in
    /// `WebKit/<bundle id>` (every folder WebKit had) and
    /// `Caches/<bundle id>/WebKit`. Not `Cookies/Cookies.binarycookies`:
    /// macOS refuses to read it, and it only holds the cookies of Ombre's own
    /// requests outside the pages (search suggestions, extension and filter
    /// list updates), never the websites' (WebKit's).
    static func copies(_ places: Places) -> [(from: URL, to: URL)] {
        let id = places.bundleIdentifier
        func old(_ path: String) -> URL {
            places.container.appending(path: path)
        }
        func new(_ path: String) -> URL {
            places.library.appending(path: path)
        }
        let webKit = (try? FileManager.default.contentsOfDirectory(atPath: old("WebKit").path)) ?? []
        return [
            (places.oldFolder, places.newFolder),
            (old("Caches/Ombre"), new("Caches/\(places.folderName)"))
        ] + webKit.filter { !$0.hasPrefix(".") }.sorted().map {
            (old("WebKit/\($0)"), new("WebKit/\(id)/\($0)"))
        } + [
            (old("Caches/WebKit"), new("Caches/\(id)/WebKit")),
            (old("HTTPStorages/\(id)"), new("HTTPStorages/\(id)"))
        ]
    }

    /// At launch, before anything reads Ombre's data. Never in the sandbox
    /// (the tests' app), never twice.
    static func runAtLaunch() {
        guard !AppSandbox.isActive, !TestHost.isActive else { return }
        let defaults = UserDefaults.standard
        guard !defaults.bool(forKey: doneKey) else { return }
        let library = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Library")
        let id = AppIdentity.bundleIdentifier
        let places = Places(
            container: library.appending(path: "Containers/\(id)/Data/Library"),
            library: library,
            bundleIdentifier: id,
            folderName: OmbreDataFolder.name
        )
        migrate(places, defaults: defaults)
    }

    /// Copies what the container has, then marks it done in `defaults`
    /// (the app's domain, `bundleIdentifier`). A failed copy is tried again
    /// at the next launch, up to `maximumAttempts` launches; one that macOS
    /// refuses (no permission) doesn't make it try again: it would be
    /// refused again.
    static func migrate(_ places: Places, defaults: UserDefaults) {
        let files = FileManager.default
        guard files.fileExists(atPath: places.container.path) else {
            defaults.set(true, forKey: doneKey)
            return
        }
        // First: the settings replace the whole domain, these keys included.
        if defaults.stringArray(forKey: copiedKey) == nil {
            importPreferences(places, into: defaults)
            defaults.set([String](), forKey: copiedKey)
        }
        var copied = Set(defaults.stringArray(forKey: copiedKey) ?? [])
        var failed = false
        for (source, target) in copies(places) where files.fileExists(atPath: source.path) {
            guard !copied.contains(target.path) else { continue }
            switch copy(source, to: target) {
            case .copied:
                copied.insert(target.path)
                defaults.set(copied.sorted(), forKey: copiedKey)
                if target == places.newFolder { rewriteExtensionPaths(places) }
            case .refused:
                break
            case .failed:
                failed = true
            }
        }
        let attempts = defaults.integer(forKey: attemptsKey) + 1
        defaults.set(attempts, forKey: attemptsKey)
        if failed, attempts < maximumAttempts {
            logger.error("Some of Ombre's data wasn't copied: tried again at the next launch")
            return
        }
        defaults.set(true, forKey: doneKey)
        logger.notice("Copied Ombre's data out of its sandbox container (kept as it was)")
    }

    private enum CopyResult {
        case copied
        /// No permission: logged, not tried again for its own sake.
        case refused
        /// Anything else (disk full, file busy…): tried again.
        case failed
    }

    /// Through a `.migrating` copy: an interrupted one never looks complete.
    /// A copy on the same disk is a clone (APFS): instant, no space taken.
    private static func copy(_ from: URL, to destination: URL) -> CopyResult {
        let files = FileManager.default
        let partial = destination.deletingLastPathComponent()
            .appending(path: destination.lastPathComponent + ".migrating")
        do {
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try moveAside(destination)
            // Only ever an interrupted copy of ours.
            if files.fileExists(atPath: partial.path) { try files.removeItem(at: partial) }
            try files.copyItem(at: from, to: partial)
            try files.moveItem(at: partial, to: destination)
            return .copied
        } catch where isPermanent(error) {
            try? files.removeItem(at: partial)
            logger.error("""
            Left \(from.lastPathComponent, privacy: .public) in the sandbox container, \
            not allowed to copy it: \(error, privacy: .public)
            """)
            return .refused
        } catch {
            logger.error("Couldn't copy \(from.lastPathComponent, privacy: .public): \(error, privacy: .public)")
            return .failed
        }
    }

    /// No permission (macOS protects the file, or its rights refuse Ombre):
    /// the same at every launch.
    static func isPermanent(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSCocoaErrorDomain,
           [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code)
        {
            return true
        }
        if error.domain == NSPOSIXErrorDomain, [Int(EACCES), Int(EPERM)].contains(error.code) {
            return true
        }
        return (error.userInfo[NSUnderlyingErrorKey] as? Error).map(isPermanent) ?? false
    }

    /// `<name>.old`, `<name>.old 2`…: kept, never removed.
    private static func moveAside(_ url: URL) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: url.path) else { return }
        let parent = url.deletingLastPathComponent()
        var aside = parent.appending(path: url.lastPathComponent + ".old")
        var number = 2
        while files.fileExists(atPath: aside.path) {
            aside = parent.appending(path: url.lastPathComponent + ".old \(number)")
            number += 1
        }
        try files.moveItem(at: url, to: aside)
        logger.notice("Moved aside \(url.lastPathComponent, privacy: .public), found where Ombre's data goes")
    }

    /// The installed extensions' packages are known by their full path,
    /// which was in the container.
    private static func rewriteExtensionPaths(_ places: Places) {
        let registry = places.newFolder.appending(path: "Extensions/extensions.json")
        guard var text = try? String(contentsOf: registry, encoding: .utf8) else { return }
        let old = places.oldFolder.path(percentEncoded: false)
        let new = places.newFolder.path(percentEncoded: false)
        // JSON writes "/" as "\/".
        for (before, after) in [(old, new), (escaped(old), escaped(new))] {
            text = text.replacingOccurrences(of: before, with: after)
        }
        do {
            try text.write(to: registry, atomically: true, encoding: .utf8)
        } catch {
            logger.error("Couldn't update the extensions' paths: \(error, privacy: .public)")
        }
    }

    private static func escaped(_ path: String) -> String {
        path.replacingOccurrences(of: "/", with: "\\/")
    }

    /// The settings: the container's replace what an old run outside the
    /// sandbox left.
    private static func importPreferences(_ places: Places, into defaults: UserDefaults) {
        let file = places.container.appending(path: "Preferences/\(places.bundleIdentifier).plist")
        guard let data = try? Data(contentsOf: file),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return }
        defaults.setPersistentDomain(values, forName: places.bundleIdentifier)
    }
}
