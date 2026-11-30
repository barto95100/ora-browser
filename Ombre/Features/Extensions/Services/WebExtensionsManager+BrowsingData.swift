import AppKit
import SwiftData
@preconcurrency import WebKit

/// Where `chrome.browsingData` removes (`ExtensionBrowsingData`): every
/// space's websites data, history and downloads list, and the private
/// windows' for an extension allowed there.
@available(macOS 15.4, *)
extension WebExtensionsManager {
    func setUpBrowsingData() {
        complements.browsingData.target = ExtensionBrowsingData.Target(
            stores: { includesPrivate in
                // The spaces' stores only: never one of a space being
                // deleted (it would be in use, and stay on the disk).
                let onDisk = await withCheckedContinuation { continuation in
                    WKWebsiteDataStore.fetchAllDataStoreIdentifiers { continuation.resume(returning: $0) }
                }
                let spaces = (try? ModelContext(DatabaseRecovery.mainContainer)
                    .fetch(FetchDescriptor<TabContainer>()).map(\.id)) ?? []
                var stores = spaces.filter(Set(onDisk).contains).map {
                    BrowserEngine.shared.makeProfile(identifier: $0, isPrivate: false).dataStore
                }
                if includesPrivate { stores += BrowserEngine.shared.privateDataStores }
                return stores
            },
            removeHistory: { [weak self] since, includesPrivate in
                HistoryManager.removeAll(since: since, in: ModelContext(DatabaseRecovery.mainContainer))
                guard includesPrivate else { return }
                for window in self?.privateWindows ?? [] {
                    if let context = window.tabManager?.modelContext {
                        HistoryManager.removeAll(since: since, in: context)
                    }
                }
            },
            removeDownloads: { [weak self] since, includesPrivate in
                DownloadManager.removeFinished(since: since, in: ModelContext(DatabaseRecovery.mainContainer))
                for window in self?.orderedWindows ?? [] {
                    guard let tabManager = window.tabManager else { continue }
                    if window.isPrivateWindow {
                        guard includesPrivate else { continue }
                        DownloadManager.removeFinished(since: since, in: tabManager.modelContext)
                    }
                    tabManager.downloadManager.refreshRecentDownloads()
                }
            },
            alwaysAllowed: { [weak self] id in
                let names = self?.installed.first { $0.id == id }?.record.browsingDataAllowed ?? []
                return Set(names.compactMap(ExtensionBrowsingData.Consent.init(rawValue:)))
            },
            allowAlways: { [weak self] consents, id in
                self?.updateRecord(id: id) { record in
                    record.browsingDataAllowed = Array(Set(record.browsingDataAllowed)
                        .union(consents.map(\.rawValue))).sorted()
                }
            },
            ask: { [weak self] caller, consents, removal in
                guard let self else { return .refuse }
                let text = ExtensionBrowsingData.question(name: caller.name, consents: consents, removal: removal)
                let choice = await withCheckedContinuation { continuation in
                    // Not over a private window it isn't allowed in.
                    let window = caller.includesPrivate ? self.focusedWindow : self.focusedNormalWindow
                    self.ask(title: text.title, message: text.message, in: window?.window, buttons: [
                        String(localized: "Allow Once"),
                        String(localized: "Always Allow"),
                        String(localized: "browsingData.refuse", defaultValue: "Don't Allow")
                    ]) { continuation.resume(returning: $0) }
                }
                return switch choice {
                case 0: .once
                case 1: .always
                default: .refuse
                }
            },
            announce: { message in
                ToastManager.shared.show(message, type: .info, icon: .system("trash"))
            }
        )
    }

    private var privateWindows: [ExtensionWindow] {
        orderedWindows.filter(\.isPrivateWindow)
    }

    /// "Always Ask" in its details: asked again the next time.
    func forgetBrowsingDataAllowed(id: String) {
        updateRecord(id: id) { $0.browsingDataAllowed = [] }
    }
}
