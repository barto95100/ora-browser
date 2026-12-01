import Foundation

extension ExtensionComplementScript {
    /// `chrome.browsingData` (`ExtensionBrowsingData`): every method is one
    /// call to Ombre, which checks and removes.
    static let browsingDataPart = #"""
        if (declared.has("browsingData")) {
            const removing = (method, options, dataToRemove, callback) => either(call("browsingData", "remove",
                { method: method, options: options || {}, dataToRemove: dataToRemove || {} }), callback);
            const browsingData = {
                remove: (options, dataToRemove, callback) => removing("remove", options, dataToRemove, callback),
                settings: callback => either(call("browsingData", "settings", {}), callback)
            };
            const single = {
                removeAppcache: "appcache", removeCache: "cache", removeCacheStorage: "cacheStorage",
                removeCookies: "cookies", removeDownloads: "downloads", removeFileSystems: "fileSystems",
                removeFormData: "formData", removeHistory: "history", removeIndexedDB: "indexedDB",
                removeLocalStorage: "localStorage", removePasswords: "passwords", removePluginData: "pluginData",
                removeServiceWorkers: "serviceWorkers", removeWebSQL: "webSQL"
            };
            for (const method of Object.keys(single)) {
                browsingData[method] = (options, callback) =>
                    removing(method, options, { [single[method]]: true }, callback);
            }
            install("browsingData", browsingData);
        }

    """#
}
