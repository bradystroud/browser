import XCTest
@testable import WebEngineCore

final class SiteDataScopeTests: XCTestCase {
    private let list = PublicSuffixListTests.shipped

    private func scope(_ hosts: String...) throws -> SiteDataScope {
        try SiteDataScope(hosts: hosts, publicSuffixList: list)
    }

    func testCookieNameFilter() throws {
        let s = try scope("mcas.ms").limitedToCookieNames(["AdallomAuth*", "Exact"])
        XCTAssertTrue(s.matchesCookie(domain: ".mcas.ms", name: "AdallomAuth00"))
        XCTAssertTrue(s.matchesCookie(domain: ".mcas.ms", name: "AdallomAuth01"))
        XCTAssertTrue(s.matchesCookie(domain: "outlook.cloud.microsoft.mcas.ms", name: "Exact"))
        XCTAssertFalse(s.matchesCookie(domain: ".mcas.ms", name: "adallomauth00"), "cookie names are case sensitive")
        XCTAssertFalse(s.matchesCookie(domain: ".mcas.ms", name: "ExactNot"))
        XCTAssertFalse(s.matchesCookie(domain: ".mcas.ms", name: "MUIDB"))
        XCTAssertFalse(s.matchesCookie(domain: ".login.microsoftonline.com", name: "AdallomAuth00"), "the domain still has to match")
    }

    func testNoNameFilterMatchesEveryName() throws {
        let s = try scope("mcas.ms")
        XCTAssertNil(s.cookieNames)
        XCTAssertTrue(s.matchesCookie(domain: ".mcas.ms", name: "anything"))
    }

    func testCookieNameFilterRefusesEverything() throws {
        let s = try scope("mcas.ms")
        XCTAssertThrowsError(try s.limitedToCookieNames([]))
        XCTAssertThrowsError(try s.limitedToCookieNames(["*"]))
        XCTAssertThrowsError(try s.limitedToCookieNames([" "]))
        XCTAssertThrowsError(try s.limitedToCookieNames(["a*b"]), "only a trailing * is a pattern")
    }

    func testExactHostAndSubdomain() throws {
        let s = try scope("app.example.com")
        XCTAssertTrue(s.matchesCookieDomain("app.example.com"))
        XCTAssertTrue(s.matchesCookieDomain(".app.example.com"))
        XCTAssertTrue(s.matchesCookieDomain("api.app.example.com"))
    }

    func testParentWithinRegistrableDomain() throws {
        let s = try scope("app.example.com")
        XCTAssertTrue(s.matchesCookieDomain(".example.com"))
        XCTAssertFalse(s.matchesCookieDomain("example.com"), "a host-only cookie never reaches a subdomain")
        let uk = try scope("a.b.example.co.uk")
        XCTAssertTrue(uk.matchesCookieDomain(".b.example.co.uk"))
        XCTAssertTrue(uk.matchesCookieDomain(".example.co.uk"))
    }

    func testNeverAboveRegistrableDomain() throws {
        let s = try scope("app.example.com")
        XCTAssertFalse(s.matchesCookieDomain(".com"))
        XCTAssertFalse(s.matchesCookieDomain("com"))
        XCTAssertFalse(try scope("example.co.uk").matchesCookieDomain(".co.uk"))
    }

    func testHostOnlyCookieOfParentNotMatched() throws {
        let s = try scope("app.example.com")
        XCTAssertFalse(s.matchesCookieDomain("example.com"))
        XCTAssertTrue(s.matchesCookieDomain(".example.com"))
        XCTAssertTrue(s.matchesCookieDomain("app.example.com"))
    }

    func testDescendantAcrossPrivateSuffixNotMatched() throws {
        let s = try scope("amazonaws.com")
        XCTAssertTrue(s.matchesCookieDomain("www.amazonaws.com"))
        XCTAssertFalse(s.matchesCookieDomain("bucket.s3.amazonaws.com"))
        XCTAssertFalse(s.matchesCookieDomain(".bucket.s3.amazonaws.com"))
        let pages = try scope("user.github.io")
        XCTAssertFalse(pages.matchesCookieDomain(".github.io"))
        XCTAssertFalse(pages.matchesCookieDomain("other.github.io"))
    }

    func testStrictValidation() {
        for bad in ["https://a.com:99999", "a..com", "a.com:", "user@", "[::1", "ftp://a.com", "a.com:0",
                    "-a.com", "a-.com", "a.com-", "a_.b_", "a.com_", "1.2.3", "999.1.1.1", "a%20b.com", "a.com:80:80",
                    "[a.com]", "exa mple.com", String(repeating: "a", count: 64) + ".com",
                    Array(repeating: "abcdefghi", count: 30).joined(separator: ".") + ".com"] {
            XCTAssertThrowsError(try scope(bad), bad) { XCTAssertEqual($0 as? SiteDataScopeError, .invalid(bad), bad) }
        }
        XCTAssertEqual(try scope("my_app.example.com").hosts, ["my_app.example.com"])
        XCTAssertEqual(try scope("HTTP://a.example.com:65535/x").hosts, ["a.example.com"])
    }

    func testCredentialsAndBackslashNeverShiftTheHost() throws {
        XCTAssertThrowsError(try scope("a.com@b.com"))
        XCTAssertThrowsError(try scope("https://user@a.com"))
        XCTAssertThrowsError(try scope("https://a.com:80@b.com"))
        XCTAssertEqual(try scope("https://a.com\\@b.com").hosts, ["a.com"])
        XCTAssertEqual(try scope("https://a.com\\b.com").hosts, ["a.com"])
    }

    func testIPv6Canonicalisation() throws {
        let s = try scope("0:0:0:0:0:0:0:1")
        XCTAssertEqual(s.hosts, ["::1"])
        XCTAssertTrue(s.matchesCookieDomain("[::1]"))
        XCTAssertTrue(s.matchesCookieDomain("::1"))
        XCTAssertTrue(s.matchesCookieDomain("[0:0:0:0:0:0:0:1]"))
        XCTAssertFalse(s.matchesCookieDomain("[::2]"))
        XCTAssertEqual(try scope("[2001:DB8:0:0:0:0:0:1]:8080").hosts, ["2001:db8::1"])
        XCTAssertTrue(try scope("[2001:db8::1]").matchesCookieDomain("[2001:0db8:0:0:0:0:0:1]"))
        XCTAssertEqual(s.origins, ["https://[::1]", "http://[::1]"])
    }

    func testSiblingSiteNotMatched() throws {
        let s = try scope("example.com")
        XCTAssertFalse(s.matchesCookieDomain("other.com"))
        XCTAssertFalse(s.matchesCookieDomain("notexample.com"))
        XCTAssertFalse(s.matchesCookieDomain("example.com.evil.com"))
        XCTAssertFalse(s.matchesCookieDomain(""))
    }

    func testPublicSuffixRefused() {
        XCTAssertThrowsError(try scope("com")) { XCTAssertEqual($0 as? SiteDataScopeError, .publicSuffix("com")) }
        XCTAssertThrowsError(try scope("co.uk")) { XCTAssertEqual($0 as? SiteDataScopeError, .publicSuffix("co.uk")) }
        XCTAssertThrowsError(try scope(".co.uk")) { XCTAssertEqual($0 as? SiteDataScopeError, .publicSuffix("co.uk")) }
    }

    func testEmptyAndInvalid() {
        XCTAssertThrowsError(try SiteDataScope(hosts: [], publicSuffixList: list)) {
            XCTAssertEqual($0 as? SiteDataScopeError, .empty)
        }
        XCTAssertThrowsError(try scope("  ")) { XCTAssertEqual($0 as? SiteDataScopeError, .invalid("  ")) }
        XCTAssertThrowsError(try scope("exa mple.com")) { XCTAssertEqual($0 as? SiteDataScopeError, .invalid("exa mple.com")) }
        XCTAssertThrowsError(try scope("a..com")) { XCTAssertEqual($0 as? SiteDataScopeError, .invalid("a..com")) }
    }

    func testNormalisation() throws {
        XCTAssertEqual(try scope("https://App.Example.com:8443/path?q=1#f").hosts, ["app.example.com"])
        XCTAssertEqual(try scope(".Example.COM.").hosts, ["example.com"])
        XCTAssertEqual(try scope("  example.com  ").hosts, ["example.com"])
    }

    func testIDNBecomesPunycode() throws {
        XCTAssertEqual(try scope("bücher.example").hosts, ["xn--bcher-kva.example"])
        XCTAssertEqual(try scope("https://BÜCHER.example/x").hosts, ["xn--bcher-kva.example"])
    }

    func testLocalhostAndIPs() throws {
        let local = try scope("localhost")
        XCTAssertTrue(local.matchesCookieDomain("localhost"))
        XCTAssertTrue(local.matchesCookieDomain("app.localhost"))
        XCTAssertFalse(local.matchesCookieDomain("example.com"))
        XCTAssertEqual(local.sites, ["localhost"])
        let sub = try scope("app.localhost")
        XCTAssertFalse(sub.matchesCookieDomain("localhost"))

        let ip = try scope("http://127.0.0.1:3000")
        XCTAssertEqual(ip.hosts, ["127.0.0.1"])
        XCTAssertTrue(ip.matchesCookieDomain("127.0.0.1"))
        XCTAssertFalse(ip.matchesCookieDomain("0.0.1"))
        XCTAssertEqual(ip.sites, ["127.0.0.1"])

        let v6 = try scope("[::1]:8080")
        XCTAssertEqual(v6.hosts, ["::1"])
        XCTAssertEqual(v6.origins, ["https://[::1]", "http://[::1]"])
    }

    func testMultipleHostsUnion() throws {
        let s = try scope("a.example.com", "other.org", "a.example.com")
        XCTAssertEqual(s.hosts, ["a.example.com", "other.org"])
        XCTAssertTrue(s.matchesCookieDomain(".example.com"))
        XCTAssertTrue(s.matchesCookieDomain("www.other.org"))
        XCTAssertFalse(s.matchesCookieDomain("third.net"))
    }

    func testSitesAndMatchesSite() throws {
        let s = try scope("app.example.com", "www.example.co.uk", "localhost")
        XCTAssertEqual(s.sites, ["example.co.uk", "example.com", "localhost"])
        XCTAssertTrue(s.matchesSite("example.com"))
        XCTAssertTrue(s.matchesSite("Example.CO.UK"))
        XCTAssertFalse(s.matchesSite("app.example.com"))
        XCTAssertFalse(s.matchesSite("other.com"))
    }

    func testOrigins() throws {
        XCTAssertEqual(try scope("example.com").origins, ["https://example.com", "http://example.com"])
    }
}
