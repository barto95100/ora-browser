import CoreServices
import Foundation
import OSLog

/// A downloaded file's quarantine, as Safari sets it: a web download, by
/// Ombre, with where it came from. Gatekeeper then checks the file the first
/// time it's opened (with "Open Anyway" when it refuses). Ombre is outside
/// the App Sandbox: nothing else quarantines its downloads.
enum DownloadQuarantine {
    private static let logger = Logger(category: "DownloadQuarantine")

    /// The file and the page it came from, http(s) only. None for a private
    /// window: macOS keeps them in its record of downloads.
    static func properties(source: URL?, page: URL?, isPrivate: Bool) -> [String: Any] {
        var properties: [String: Any] = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String,
            kLSQuarantineAgentNameKey as String: Bundle.main
                .object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Ombre", // not shown
            kLSQuarantineAgentBundleIdentifierKey as String: AppIdentity.bundleIdentifier
        ]
        guard !isPrivate else { return properties }
        if let source = web(source) { properties[kLSQuarantineDataURLKey as String] = source }
        if let page = web(page) { properties[kLSQuarantineOriginURLKey as String] = page }
        return properties
    }

    static func apply(to file: URL, source: URL?, page: URL?, isPrivate: Bool) {
        var values = URLResourceValues()
        values.quarantineProperties = properties(source: source, page: page, isPrivate: isPrivate)
        var file = file
        do {
            try file.setResourceValues(values)
        } catch {
            logger.error("Couldn't quarantine a download: \(error, privacy: .public)")
        }
    }

    private static func web(_ url: URL?) -> URL? {
        guard let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        return url
    }
}
