// Never shows a text (paths and logs): skipped by scripts/check-localization.py.
import Foundation
import OSLog
import WebKit

private let logger = Logger(category: "Extensions")

/// What WebKit keeps on disk for an extension: `removeData` empties its
/// storage but leaves its folder (state, registered scripts, network rules,
/// over 100 MB for a content blocker).
enum ExtensionDataFolder {
    /// `<WebKit>/WebExtensions/<store>/<extension>`; nil for an identifier
    /// that isn't a UUID or a Chrome Web Store id (never a path).
    static func url(webKit: URL, store: UUID, extensionID: String) -> URL? {
        guard isExtensionID(extensionID) else { return nil }
        return webKit
            .appendingPathComponent("WebExtensions", isDirectory: true)
            .appendingPathComponent(store.uuidString, isDirectory: true)
            .appendingPathComponent(extensionID, isDirectory: true)
    }

    /// WebKit's folder of the app (`StaleData.webKit`).
    static var webKit: URL? {
        StaleData.webKit
    }

    /// The folders of extensions no longer in the registry: removed before
    /// Ombre deleted their folder, or kept by an earlier store (a whole
    /// store goes when none of its extensions is installed). Only stores
    /// named by a UUID, and extensions by a UUID or a Chrome Web Store id; an
    /// extension in the registry is always kept.
    static func orphans(in root: URL, keeping installedIDs: Set<String>, currentStore: UUID) -> [URL] {
        let kept = Set(installedIDs.map { $0.uppercased() })
        return folders(in: root, named: { UUID(uuidString: $0) != nil }).flatMap { store -> [URL] in
            let extensions = folders(in: store, named: isExtensionID)
            let orphans = extensions.filter { !kept.contains($0.lastPathComponent.uppercased()) }
            let isCurrent = store.lastPathComponent.uppercased() == currentStore.uuidString.uppercased()
            if !isCurrent, orphans.count == extensions.count { return [store] }
            return orphans
        }
    }

    /// An extension's id as WebKit names its folder: a UUID, or a Chrome
    /// Web Store id (32 letters from a to p).
    static func isExtensionID(_ name: String) -> Bool {
        UUID(uuidString: name) != nil || ChromeWebStore.isExtensionID(name)
    }

    private static func folders(in folder: URL, named isName: (String) -> Bool) -> [URL] {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey]
        )) ?? []
        return contents.filter { url in
            isName(url.lastPathComponent)
                && (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Removes `orphans`, at launch; logged with the space freed.
    static func removeOrphans(keeping installedIDs: Set<String>, currentStore: UUID) {
        guard let webKit else { return }
        let root = webKit.appendingPathComponent("WebExtensions", isDirectory: true)
        var removed: [(name: String, bytes: Int64)] = []
        for folder in orphans(in: root, keeping: installedIDs, currentStore: currentStore) {
            let bytes = StaleData.size(of: folder)
            do {
                try FileManager.default.removeItem(at: folder)
                let store = folder.deletingLastPathComponent().lastPathComponent
                let name = store == "WebExtensions" ? "store \(folder.lastPathComponent)" : folder.lastPathComponent
                removed.append((name, bytes))
            } catch {
                let reason = error.localizedDescription
                logger
                    .error("Removing \(folder.lastPathComponent, privacy: .public) failed: \(reason, privacy: .public)")
            }
        }
        StaleData.logRemovals(removed, of: "extension data")
    }

    /// Removals under way, by extension id: an extension added again with
    /// the same id (its Chrome Web Store id) waits for them.
    @MainActor private static var removals: [String: Task<Void, Never>] = [:]

    /// Removes all the data of an extension already unloaded, in the
    /// background (see `removeAll`).
    @available(macOS 15.4, *)
    @MainActor
    static func startRemoval(of extensionID: String, from controller: WKWebExtensionController) {
        let previous = removals[extensionID]
        let task = Task { @MainActor in
            await previous?.value
            await removeAll(of: extensionID, from: controller)
        }
        removals[extensionID] = task
        Task { @MainActor in
            await task.value
            if removals[extensionID] == task { removals[extensionID] = nil }
        }
    }

    /// Waits for the removal of an extension with this id, if one is under way.
    @MainActor
    static func waitForRemoval(of extensionID: String) async {
        await removals[extensionID]?.value
    }

    /// All the data of an extension already unloaded: its storage through
    /// WebKit, then its folder.
    @available(macOS 15.4, *)
    @MainActor
    static func removeAll(of extensionID: String, from controller: WKWebExtensionController) async {
        let types = WKWebExtensionController.allExtensionDataTypes
        let records = await controller.dataRecords(ofTypes: types)
        let own = records.filter { $0.uniqueIdentifier == extensionID }
        if !own.isEmpty { await controller.removeData(ofTypes: types, from: own) }

        guard let webKit, let store = controller.configuration.identifier,
              let folder = url(webKit: webKit, store: store, extensionID: extensionID)
        else { return }
        await Task.detached(priority: .utility) {
            do {
                try FileManager.default.removeItem(at: folder)
            } catch CocoaError.fileNoSuchFile {
                // Nothing kept.
            } catch {
                logger.error("Removing an extension's data failed: \(error.localizedDescription, privacy: .public)")
            }
        }.value
    }
}
