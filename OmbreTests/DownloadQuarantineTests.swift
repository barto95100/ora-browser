import CoreServices
import Foundation
@testable import Ombre
import Testing

/// Downloads quarantined as Safari's (`DownloadQuarantine`): Gatekeeper's
/// usual check at the first opening, never "created by an AppSandbox".
struct DownloadQuarantineTests {
    private let source = URL(string: "https://example.com/App.dmg")
    private let page = URL(string: "https://example.com/download")

    @Test func aWebDownloadByOmbreWithWhereItCameFrom() throws {
        let properties = DownloadQuarantine.properties(source: source, page: page, isPrivate: false)
        #expect(properties[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeWebDownload as String)
        #expect(properties[kLSQuarantineAgentBundleIdentifierKey as String] as? String == AppIdentity.bundleIdentifier)
        #expect(properties[kLSQuarantineDataURLKey as String] as? URL == source)
        #expect(properties[kLSQuarantineOriginURLKey as String] as? URL == page)

        let file = FileManager.default.temporaryDirectory.appending(path: "quarantine-\(UUID().uuidString).dmg")
        try Data("x".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        DownloadQuarantine.apply(to: file, source: source, page: page, isPrivate: false)
        let applied = try #require(try file.resourceValues(forKeys: [.quarantinePropertiesKey]).quarantineProperties)
        // In the sandbox (the tests' app), macOS keeps only the agent: the
        // type and addresses are checked in Ombre itself (manual tests).
        let agent = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String
        #expect(applied[kLSQuarantineAgentNameKey as String] as? String == agent)
    }

    @Test func aPrivateWindowsSaysNotWhere() {
        let properties = DownloadQuarantine.properties(source: source, page: page, isPrivate: true)
        #expect(properties[kLSQuarantineDataURLKey as String] == nil)
        #expect(properties[kLSQuarantineOriginURLKey as String] == nil)
        #expect(properties[kLSQuarantineTypeKey as String] as? String == kLSQuarantineTypeWebDownload as String)
        let blob = DownloadQuarantine.properties(
            source: URL(string: "blob:https://a.com/1"),
            page: nil,
            isPrivate: false
        )
        #expect(blob[kLSQuarantineDataURLKey as String] == nil)
    }
}
