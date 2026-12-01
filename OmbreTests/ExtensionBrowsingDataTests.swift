import Foundation
@testable import Ombre
import SwiftData
import Testing
import WebKit

/// `chrome.browsingData` (`ExtensionBrowsingData`): Chrome's checks, the
/// user asked first for cookies, history and the websites' data, never
/// passwords nor form data. Only stores and databases of the tests' own.
@MainActor
@Suite(.serialized)
struct ExtensionBrowsingDataTests {
    /// What the removal reached and asked, in place of Ombre's data and the user.
    @MainActor
    final class Spy {
        var answer: ExtensionBrowsingData.Answer = .once
        var asked: [Set<ExtensionBrowsingData.Consent>] = []
        var always: Set<ExtensionBrowsingData.Consent> = []
        var history: [Date] = []
        var downloads: [Date] = []
        var storesAsked: [Bool] = []
        var announced: [String] = []
        var stores: [WKWebsiteDataStore] = []

        func make() -> ExtensionBrowsingData {
            let data = ExtensionBrowsingData()
            data.target = .init(
                stores: { includesPrivate in
                    self.storesAsked.append(includesPrivate)
                    return self.stores
                },
                removeHistory: { since, _ in self.history.append(since) },
                removeDownloads: { since, _ in self.downloads.append(since) },
                alwaysAllowed: { _ in self.always },
                allowAlways: { consents, _ in self.always.formUnion(consents) },
                ask: { _, consents, _ in
                    self.asked.append(consents)
                    return self.answer
                },
                announce: { self.announced.append($0) }
            )
            return data
        }
    }

    private let caller = ExtensionBrowsingData.Caller(id: "x", name: "Clear Cache", includesPrivate: false)

    private func remove(
        _ data: ExtensionBrowsingData,
        _ kinds: [String: Any],
        options: [String: Any] = [:],
        method: String = "remove"
    ) async throws {
        _ = try await data.handle(
            "remove",
            ["method": method, "options": options, "dataToRemove": kinds],
            caller: caller
        )
    }

    private func message(of error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? ""
    }

    // MARK: - Chrome's checks

    @Test func passwordsAndFormDataAloneAreNotSupported() async throws {
        let spy = Spy()
        let data = spy.make()
        for (method, kind) in [("removePasswords", "passwords"), ("removeFormData", "formData")] {
            do {
                try await remove(data, [kind: true], method: method)
                Issue.record("\(method) removed something")
            } catch {
                #expect(message(of: error) == "'browsingData.\(method)' is not supported.")
            }
        }
        #expect(spy.asked.isEmpty && spy.storesAsked.isEmpty && spy.announced.isEmpty)
    }

    @Test func withOtherDataTheyAreIgnored() async throws {
        let spy = Spy()
        try await remove(spy.make(), ["cache": true, "passwords": true, "formData": true, "history": false])
        #expect(spy.storesAsked == [false])
        #expect(spy.history.isEmpty)
        #expect(spy.announced == ["Clear Cache removed: cache (all websites)"])
        let removal = try ExtensionBrowsingData.removal(from: ["dataToRemove": ["cookies": true, "passwords": true]])
        #expect(removal.kinds == [.cookies])
        #expect(removal.ignored == [.passwords])
    }

    @Test func originsAsChrome() throws {
        let both = ["origins": ["https://a.com"], "excludeOrigins": ["https://b.com"]]
        #expect(throws: ExtensionComplementFailure.self) {
            try ExtensionBrowsingData.removal(from: ["options": both, "dataToRemove": ["cookies": true]])
        }
        // History and downloads aren't kept by website.
        #expect(throws: ExtensionComplementFailure.self) {
            try ExtensionBrowsingData.removal(from: [
                "options": ["origins": ["https://a.com"]], "dataToRemove": ["cookies": true, "history": true]
            ])
        }
        #expect(throws: ExtensionComplementFailure.self) {
            try ExtensionBrowsingData.removal(from: [
                "options": ["origins": ["not an origin"]], "dataToRemove": ["cookies": true]
            ])
        }
        // WebKit has no date by website: refused rather than removing more.
        #expect(throws: ExtensionComplementFailure.self) {
            try ExtensionBrowsingData.removal(from: [
                "options": ["origins": ["https://a.com"], "since": 1000], "dataToRemove": ["cookies": true]
            ])
        }
        #expect(throws: ExtensionComplementFailure.self) {
            try ExtensionBrowsingData.removal(from: [
                "options": ["excludeOrigins": ["https://a.com"], "since": 1000], "dataToRemove": ["cookies": true]
            ])
        }
        let dated = try ExtensionBrowsingData.removal(from: [
            "options": ["since": 1_700_000_000_000], "dataToRemove": ["cookies": true]
        ])
        #expect(dated.since == Date(timeIntervalSince1970: 1_700_000_000))
        let removal = try ExtensionBrowsingData.removal(from: [
            "options": ["origins": ["https://Mail.Example.com"]],
            "dataToRemove": ["cookies": true, "localStorage": true]
        ])
        #expect(removal.sites == .only(["mail.example.com"]))
        #expect(ExtensionBrowsingData.settings["dataRemovalPermitted"] as? [String: Bool] == Dictionary(
            uniqueKeysWithValues: ExtensionBrowsingData.Kind.allCases.map { ($0.rawValue, !$0.isRefused) }
        ))
    }

    // MARK: - The user

    @Test func theCacheAloneIsNeverAsked() async throws {
        let spy = Spy()
        try await remove(spy.make(), ["cache": true], options: ["since": 1000])
        #expect(spy.asked.isEmpty)
        #expect(spy.storesAsked == [false])
    }

    @Test func cookiesHistoryAndWebsiteDataAreAskedFirst() async throws {
        let spy = Spy()
        let data = spy.make()
        try await remove(data, ["cookies": true, "cache": true])
        try await remove(data, ["history": true, "indexedDB": true, "downloads": true])
        #expect(spy.asked == [[.cookies], [.history, .siteData]])
        // "Allow Once": asked again next time.
        try await remove(data, ["cookies": true])
        #expect(spy.asked.count == 3)
        #expect(spy.history == [.distantPast])
        #expect(spy.downloads == [.distantPast])
    }

    @Test func alwaysAllowIsKeptForWhatWasAsked() async throws {
        let spy = Spy()
        let data = spy.make()
        spy.answer = .always
        try await remove(data, ["cookies": true])
        #expect(spy.always == [.cookies])
        spy.answer = .refuse
        try await remove(data, ["cookies": true])
        #expect(spy.asked.count == 1)
        // History wasn't allowed: asked, and refused.
        do {
            try await remove(data, ["history": true, "cookies": true])
            Issue.record("Removed without the user")
        } catch {
            #expect(message(of: error) == "The user didn't allow removing this data.")
        }
        #expect(spy.asked.last == [.history])
        #expect(spy.history.isEmpty)
        // Only the two removals of cookies alone.
        #expect(spy.storesAsked.count == 2)
        #expect(spy.announced.count == 2)
    }

    @Test func theQuestionSaysWhatGoes() {
        let removal = ExtensionBrowsingData.Removal(kinds: [.cookies], since: nil, sites: .all, ignored: [])
        let text = ExtensionBrowsingData.question(name: "Clear Cache", consents: [.cookies], removal: removal)
        #expect(text.title == "Clear Cache would like to remove your cookies from all websites.")
        #expect(text.message == "You will be signed out of your websites.")
        let some = ExtensionBrowsingData.Removal(
            kinds: [.cookies],
            since: nil,
            sites: .only(["a.com", "b.com"]),
            ignored: []
        )
        #expect(ExtensionBrowsingData
            .announcement(some, by: "Clear Cache") == "Clear Cache removed: cookies (2 websites)")
        let history = ExtensionBrowsingData.Removal(kinds: [.history], since: nil, sites: .all, ignored: [])
        #expect(ExtensionBrowsingData.announcement(history, by: "Clear Cache") == "Clear Cache removed: history")
    }

    // MARK: - The data itself

    private func cookie(_ domain: String) throws -> HTTPCookie {
        try #require(HTTPCookie(properties: [
            .domain: domain, .path: "/", .name: "n", .value: "v", .expires: Date().addingTimeInterval(3600)
        ]))
    }

    private func domains(in store: WKWebsiteDataStore) async -> Set<String> {
        await Set(store.httpCookieStore.allCookies().map(\.domain))
    }

    /// Only the websites given, or all but them; the private windows' only
    /// for an extension allowed there.
    @Test func cookiesOfSomeWebsitesInTheStores() async throws {
        let store = WKWebsiteDataStore.nonPersistent()
        for domain in ["a.example", "b.example", "c.example"] {
            try await store.httpCookieStore.setCookie(cookie(domain))
        }
        let types: Set = [WKWebsiteDataTypeCookies]
        await ExtensionBrowsingData.remove(types, since: .distantPast, sites: .only(["www.a.example"]), from: store)
        #expect(await domains(in: store) == ["b.example", "c.example"])
        await ExtensionBrowsingData.remove(types, since: .distantPast, sites: .except(["c.example"]), from: store)
        #expect(await domains(in: store) == ["c.example"])
        await ExtensionBrowsingData.remove(types, since: .distantPast, sites: .all, from: store)
        #expect(await domains(in: store).isEmpty)

        let spy = Spy()
        spy.answer = .once
        let other = WKWebsiteDataStore.nonPersistent()
        try await other.httpCookieStore.setCookie(cookie("d.example"))
        spy.stores = [other]
        let data = spy.make()
        _ = try await data.handle(
            "remove",
            ["dataToRemove": ["cookies": true]],
            caller: .init(id: "x", name: "X", includesPrivate: true)
        )
        #expect(spy.storesAsked == [true])
        #expect(await domains(in: other).isEmpty)
    }

    @Test func historyAndDownloadsSinceADate() throws {
        let container = DatabaseRecovery.inMemoryContainer()
        let context = ModelContext(container)
        let now = Date()
        let url = try #require(URL(string: "https://example.com/"))
        for (title, date) in [("old", now.addingTimeInterval(-7200)), ("new", now)] {
            context.insert(History(
                url: url, title: title, faviconURL: url, createdAt: date, lastAccessedAt: date, visitCount: 1
            ))
        }
        let old = Download(originalURL: url, fileName: "old")
        old.status = .completed
        old.createdAt = now.addingTimeInterval(-7200)
        let new = Download(originalURL: url, fileName: "new")
        new.status = .completed
        let running = Download(originalURL: url, fileName: "running")
        running.status = .downloading
        [old, new, running].forEach(context.insert)
        try context.save()

        let since = now.addingTimeInterval(-3600)
        HistoryManager.removeAll(since: since, in: context)
        DownloadManager.removeFinished(since: since, in: context)
        #expect(try context.fetch(FetchDescriptor<History>()).map(\.title) == ["old"])
        #expect(try Set(context.fetch(FetchDescriptor<Download>()).map(\.fileName)) == ["old", "running"])
    }
}
