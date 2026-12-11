import WebKit
import XCTest
@testable import WebKitAdapter

/// Cookie listing and deletion against real, persistent per-profile WebKit
/// stores (the same `WKWebsiteDataStore(forIdentifier:)` the app's tabs use),
/// so the isolation between two profiles is the one the app really gets.
/// Each test makes its own two profile ids and removes their stores after.
///
/// The storage test writes localStorage for 127.0.0.1, the one host the
/// harness's loopback server serves.
@MainActor
final class SiteDataTests: XCTestCase {
    private var profileA = UUID().uuidString
    private var profileB = UUID().uuidString
    /// Profiles whose store a test created: WebKit refuses to remove one that
    /// never existed, which is not a failure to clean up.
    private var touched: Set<String> = []

    /// Stores the cookies were seeded through. They stay alive for the test:
    /// WebKit writes cookies to disk lazily, and a store dropped right after
    /// `setCookie` can take unwritten cookies with it, which left the jar
    /// empty in a run of these tests on their own. That the adapter keeps
    /// its own store alive is covered by the storage test, which holds none.
    private var seedStores: [WKWebsiteDataStore] = []

    private func seed(_ profile: String, _ cookies: [HTTPCookie]) async {
        touched.insert(profile)
        let store = WKWebsiteDataStore(forIdentifier: ProfileDataStoreKey.identifier(forProfileId: profile))
        seedStores.append(store)
        for cookie in cookies {
            await store.httpCookieStore.setCookie(cookie)
        }
    }

    private static let suffixList: PublicSuffixList = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/App/Passkeys/public_suffix_list.dat")
        // Reading it is part of the setup: an empty list would make every
        // scope below pass for the wrong reason.
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        return PublicSuffixList(datText: text)
    }()

    override func setUp() async throws {
        try await super.setUp()
        _ = NSApplication.shared
        XCTAssertFalse(Self.suffixList.isEmpty)
    }

    override func tearDown() async throws {
        seedStores.removeAll()
        for profile in touched {
            let id = ProfileDataStoreKey.identifier(forProfileId: profile)
            // WebKit's network process can still be closing the store's files
            // as the test ends, so removal gets a couple of seconds to succeed.
            var lastError: Error?
            for _ in 0..<20 {
                do {
                    try await WKWebsiteDataStore.remove(forIdentifier: id)
                    lastError = nil
                    break
                } catch {
                    lastError = error
                    try await Task.sleep(nanoseconds: 100_000_000)
                }
            }
            if let lastError {
                XCTFail("Removing the test store \(profile) failed: \(lastError)")
            }
        }
        try await super.tearDown()
    }

    func testDeleteCookiesRemovesExactlyTheScopedOnesInOneProfile() async throws {
        for profile in [profileA, profileB] {
            await seed(profile, [
                try makeCookie(name: "host", domain: "app.example.com"),
                try makeCookie(name: "parent", domain: ".example.com"),
                try makeCookie(name: "other", domain: "other.com"),
            ])
        }

        let scope = try SiteDataScope(hosts: ["app.example.com"], publicSuffixList: Self.suffixList)
        let deleted = try await delete(profileA, scope)

        XCTAssertEqual(Set(deleted.map(\.name)), ["host", "parent"])
        XCTAssertTrue(deleted.allSatisfy { $0.engine == .webkit })
        let remainingA = try await names(profileA)
        let remainingB = try await names(profileB)
        XCTAssertEqual(remainingA, ["other"])
        XCTAssertEqual(remainingB, ["host", "other", "parent"])
    }

    func testListReportsAttributesWithoutValues() async throws {
        await seed(profileA, [try makeCookie(name: "sid", domain: "app.example.com", secure: true, httpOnly: true, sameSite: .sameSiteStrict)])

        let cookies = try await list(profileA)

        let cookie = try XCTUnwrap(cookies.first)
        XCTAssertEqual(cookies.count, 1)
        XCTAssertEqual(cookie.domain, "app.example.com")
        XCTAssertEqual(cookie.path, "/")
        XCTAssertTrue(cookie.secure)
        XCTAssertTrue(cookie.httpOnly)
        XCTAssertEqual(cookie.sameSite, "strict")
        XCTAssertNotNil(cookie.expires)
    }

    func testDeleteWithNoMatchDeletesNothing() async throws {
        await seed(profileA, [try makeCookie(name: "keep", domain: "other.com")])

        let scope = try SiteDataScope(hosts: ["app.example.com"], publicSuffixList: Self.suffixList)
        let deleted = try await delete(profileA, scope)

        XCTAssertTrue(deleted.isEmpty)
        let remaining = try await names(profileA)
        XCTAssertEqual(remaining, ["keep"])
    }

    func testClearSiteStorageRemovesOnlyTheScopedProfilesRecords() async throws {
        let server = try LocalHTTPServer(routes: ["/page": .html("<!DOCTYPE html><title>p</title>")])
        try server.start()
        defer { server.stop() }

        try await writeLocalStorage(profile: profileA, url: server.url("/page"))
        try await writeLocalStorage(profile: profileB, url: server.url("/page"))
        let beforeA = try await siteRecords(profileA)
        let beforeB = try await siteRecords(profileB)
        XCTAssertEqual(beforeA, ["127.0.0.1"])
        XCTAssertEqual(beforeB, ["127.0.0.1"])

        let scope = try SiteDataScope(hosts: ["127.0.0.1"], publicSuffixList: Self.suffixList)
        let report = await withCheckedContinuation { continuation in
            WebKitEngine.clearSiteStorage(profileId: profileA, scope: scope) { continuation.resume(returning: $0) }
        }

        XCTAssertFalse(report.failed)
        XCTAssertEqual(report.cleared.count, 1)
        XCTAssertTrue(report.cleared.first?.contains("local storage") == true, "\(report.cleared)")
        let afterA = try await siteRecords(profileA)
        let afterB = try await siteRecords(profileB)
        XCTAssertEqual(afterA, [])
        XCTAssertEqual(afterB, ["127.0.0.1"])
    }

    // MARK: - Helpers

    /// Opens `url` in a web view on the profile's store, writes localStorage,
    /// and lets both go, so nothing here keeps the store alive afterwards.
    private func writeLocalStorage(profile: String, url: String) async throws {
        touched.insert(profile)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = WKWebsiteDataStore(forIdentifier: ProfileDataStoreKey.identifier(forProfileId: profile))
        let webView = WKWebView(frame: .init(x: 0, y: 0, width: 200, height: 200), configuration: configuration)
        let loader = LoadWaiter()
        webView.navigationDelegate = loader
        webView.load(URLRequest(url: try XCTUnwrap(URL(string: url))))
        try await loader.finished(timeout: 10)
        _ = try await webView.callAsyncJavaScript("localStorage.setItem('k', 'v'); return localStorage.getItem('k')", contentWorld: .page)
        // The write reaches the store asynchronously: wait until a fresh
        // handle on the store lists it, rather than for a fixed time.
        try await waitForRecord(profile)
        webView.navigationDelegate = nil
    }

    private func waitForRecord(_ profile: String) async throws {
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if try await !siteRecords(profile).isEmpty { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("No site data record appeared for \(profile) within 10 s")
    }

    /// Display names of the profile's non-cookie records, read through a
    /// store that is dropped again before returning.
    private func siteRecords(_ profile: String) async throws -> [String] {
        touched.insert(profile)
        let store = WKWebsiteDataStore(forIdentifier: ProfileDataStoreKey.identifier(forProfileId: profile))
        let types = WKWebsiteDataStore.allWebsiteDataTypes().subtracting([WKWebsiteDataTypeCookies])
        let records = await store.dataRecords(ofTypes: types)
        return records.map(\.displayName).sorted()
    }

    private func makeCookie(name: String, domain: String, secure: Bool = false, httpOnly: Bool = false,
                            sameSite: HTTPCookieStringPolicy? = nil) throws -> HTTPCookie {
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: "secret-value", .domain: domain, .path: "/",
            .expires: Date().addingTimeInterval(86_400),
        ]
        if secure { properties[.secure] = "TRUE" }
        if httpOnly { properties[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        if let sameSite { properties[.sameSitePolicy] = sameSite }
        return try XCTUnwrap(HTTPCookie(properties: properties))
    }

    private func list(_ profile: String) async throws -> [EngineCookie] {
        try await withCheckedThrowingContinuation { continuation in
            WebKitEngine.listCookies(profileId: profile) { continuation.resume(with: $0) }
        }
    }

    private func delete(_ profile: String, _ scope: SiteDataScope) async throws -> [EngineCookie] {
        try await withCheckedThrowingContinuation { continuation in
            WebKitEngine.deleteCookies(profileId: profile, scope: scope) { continuation.resume(with: $0) }
        }
    }

    private func names(_ profile: String) async throws -> Set<String> {
        Set(try await list(profile).map(\.name))
    }
}

@MainActor
private final class LoadWaiter: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Error>?
    private var outcome: Result<Void, Error>?

    /// Returns when the navigation ends, throws its own error when it
    /// failed, and throws a timeout instead of hanging.
    func finished(timeout: TimeInterval) async throws {
        if let outcome { return try outcome.get() }
        let deadline = Task { [weak self] in
            try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            self?.complete(.failure(NSError(domain: "SiteDataTests", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "the page did not finish loading within \(Int(timeout)) s"])))
        }
        defer { deadline.cancel() }
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { complete(.success(())) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { complete(.failure(error)) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { complete(.failure(error)) }

    private func complete(_ result: Result<Void, Error>) {
        guard outcome == nil else { return }
        outcome = result
        continuation?.resume(with: result)
        continuation = nil
    }
}
