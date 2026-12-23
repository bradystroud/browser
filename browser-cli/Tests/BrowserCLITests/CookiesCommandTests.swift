import XCTest
import BrowserCLIProtocol
@testable import BrowserCLI

final class CookiesCommandTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!

    func testRepeatedFlagsKeepEveryValueInOrder() {
        let parsed = ArgParser.parse(["cookies", "clear", "--domain", "a.com", "--profile", "work", "--domain", "b.com"])
        XCTAssertEqual(parsed.repeated["domain"], ["a.com", "b.com"])
        XCTAssertEqual(parsed.flags["domain"], "b.com")
        XCTAssertEqual(parsed.repeated["profile"], ["work"])
    }

    func testListRequestOmitsAbsentOptionsAndJoinsDomains() {
        let bare = CookiesCommand.listRequest(args: ArgParser.parse(["list"]))
        XCTAssertEqual(bare.command, "cookies-list")
        XCTAssertTrue(bare.args.isEmpty)

        let full = CookiesCommand.listRequest(args: ArgParser.parse(["list", "--profile", "work", "--domain", "a.com", "--domain", "b.com", "--limit", "5"]))
        XCTAssertEqual(full.args, ["profile": "work", "domains": "a.com\nb.com", "limit": "5"])
    }

    func testClearRequiresProfileAndDomainBeforeConnecting() {
        if case .success = CookiesCommand.clearRequest(args: ArgParser.parse(["--domain", "a.com"])) { XCTFail("profile missing") }
        if case .success = CookiesCommand.clearRequest(args: ArgParser.parse(["--profile", "work"])) { XCTFail("domain missing") }
        if case .success = CookiesCommand.clearRequest(args: ArgParser.parse(["--profile", "", "--domain", "a.com"])) { XCTFail("empty profile") }
        XCTAssertFalse(BrowserCLIEntry.run(["cookies", "clear", "--domain", "a.com"]))
        XCTAssertFalse(BrowserCLIEntry.run(["site-data", "clear", "--profile", "work"]))
    }

    func testClearRequestEncoding() throws {
        let parsed = ArgParser.parse(["--profile", "work", "--domain", "a.com", "--domain", "b.com"])
        let request = try CookiesCommand.clearRequest(args: parsed).get()
        XCTAssertEqual(request.command, "cookies-clear")
        XCTAssertEqual(request.args, ["profile": "work", "domains": "a.com\nb.com"])
        let siteData = try CookiesCommand.clear(command: "site-data-clear", args: parsed).get()
        XCTAssertEqual(siteData.command, "site-data-clear")
    }

    func testClearRequestCarriesCookieNames() throws {
        let parsed = ArgParser.parse(["--profile", "work", "--domain", "mcas.ms", "--name", "AdallomAuth*", "--name", "Other"])
        let request = try CookiesCommand.clearRequest(args: parsed).get()
        XCTAssertEqual(request.args, ["profile": "work", "domains": "mcas.ms", "names": "AdallomAuth*\nOther"])
    }

    func testClearRefusesAnEverythingName() {
        for name in ["*", "", "a b"] {
            let parsed = ArgParser.parse(["--profile", "work", "--domain", "mcas.ms", "--name", name])
            if case .success = CookiesCommand.clearRequest(args: parsed) { XCTFail("accepted --name '\(name)'") }
        }
    }

    func testSiteDataClearTakesNoName() {
        let parsed = ArgParser.parse(["--profile", "work", "--domain", "mcas.ms", "--name", "AdallomAuth*"])
        if case .success = CookiesCommand.clear(command: "site-data-clear", args: parsed) { XCTFail("site-data clear took --name") }
    }

    func testSubcommandsAreRequired() {
        XCTAssertFalse(BrowserCLIEntry.run(["cookies"]))
        XCTAssertFalse(BrowserCLIEntry.run(["cookies", "export"]))
        XCTAssertFalse(BrowserCLIEntry.run(["site-data"]))
        XCTAssertFalse(BrowserCLIEntry.run(["site-data", "list"]))
    }

    func testRowFormatsSessionAndDatedCookies() {
        let session = CLICookieInfo(engine: "WebKit", domain: ".example.com", path: "/", name: "sid", expires: nil, httpOnly: true, secure: true, sameSite: "Lax")
        XCTAssertEqual(CookiesCommand.row(session, timeZone: utc), "WebKit\t.example.com\t/\tsid\tsession\tHttpOnly,Secure,SameSite=Lax")

        let dated = CLICookieInfo(engine: "Chromium", domain: "a.com", path: "/x", name: "t", expires: Date(timeIntervalSince1970: 1_800_000_000), httpOnly: false, secure: false, sameSite: nil)
        XCTAssertEqual(CookiesCommand.row(dated, timeZone: utc), "Chromium\ta.com\t/x\tt\t2027-01-15 08:00\t-")
    }

    func testListTextNotesRowsLeftOut() {
        let cookie = CLICookieInfo(engine: "WebKit", domain: "a.com", path: "/", name: "n", expires: nil, httpOnly: false, secure: false, sameSite: nil)
        let text = CookiesCommand.listText(CLIResponse(ok: true, cookies: [cookie], moreCount: 3))
        XCTAssertTrue(text.contains("and 3 more"))
        XCTAssertEqual(CookiesCommand.listText(CLIResponse(ok: true, cookies: [])), "(no cookies)")
    }

    func testListTextKeepsTheServerMessageWhenThereAreNoCookies() {
        let text = CookiesCommand.listText(CLIResponse(ok: true, message: "0 cookie(s) in profile 'work'; WebKit: needs macOS 14", cookies: []))
        XCTAssertEqual(text, "(no cookies)\n0 cookie(s) in profile 'work'; WebKit: needs macOS 14")
    }

    func testClearTextEndsWithTheServerSummary() {
        let cookie = CLICookieInfo(engine: "WebKit", domain: "a.com", path: "/", name: "n", expires: nil, httpOnly: false, secure: false, sameSite: nil)
        let text = CookiesCommand.clearText(CLIResponse(ok: true, message: "Deleted 1 cookies from profile 'work'", cookies: [cookie]))
        XCTAssertEqual(text, "WebKit\ta.com\tn\nDeleted 1 cookies from profile 'work'")
    }

    func testSiteDataTextShowsClearedAndNotClearedWithReason() {
        let result = CLISiteDataResult(engine: "Chromium", cleared: ["local storage"], notCleared: [CLISiteDataItem(what: "HTTP cache", reason: "cannot be cleared per site")])
        let text = SiteDataCommand.text(CLIResponse(ok: true, message: "done", siteData: [result]))
        XCTAssertEqual(text, "done\nChromium:\n  cleared: local storage\n  not cleared: HTTP cache (cannot be cleared per site)")
    }

    func testAnOldAppIsReportedAsTooOld() {
        let old = CLIResponse.failure("unknown command: cookies-list")
        XCTAssertEqual(CookiesCommand.tooOldMessage(for: old, noun: "cookies"), "This Browser is too old for `browser cookies`; update it.")
        XCTAssertEqual(CookiesCommand.tooOldMessage(for: .failure("unknown command: site-data-clear"), noun: "site-data"), "This Browser is too old for `browser site-data`; update it.")
        XCTAssertNil(CookiesCommand.tooOldMessage(for: .failure("No profile named 'x'."), noun: "cookies"))
    }

    func testExpiresTravelsAsISO8601() throws {
        let cookie = CLICookieInfo(engine: "WebKit", domain: "a.com", path: "/", name: "n", expires: Date(timeIntervalSince1970: 1_800_000_000), httpOnly: false, secure: false, sameSite: nil)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(CLIResponse(ok: true, cookies: [cookie]))
        XCTAssertTrue(String(decoding: data, as: UTF8.self).contains("2027-01-15T08:00:00Z"))
        let decoded = try SocketClient.responseDecoder.decode(CLIResponse.self, from: data)
        XCTAssertEqual(decoded.cookies?.first?.expires, cookie.expires)
    }

    private func clearFails(_ argv: [String], file: StaticString = #filePath, line: UInt = #line) {
        if case .success = CookiesCommand.clear(command: "cookies-clear", args: ArgParser.parse(argv)) {
            XCTFail("accepted \(argv)", file: file, line: line)
        }
    }

    func testClearRefusesAFlagValueThatSwallowedAnotherFlag() {
        clearFails(["--profile", "--profiles-root", "/tmp/x", "--domain", "a.com"])
        clearFails(["--profile", "w", "--domain", "--json"])
    }

    func testClearRefusesExtraPositionalsAndUnknownFlags() {
        clearFails(["extra", "--profile", "w", "--domain", "a.com"])
        clearFails(["--profile", "w", "--domain", "a.com", "--limit", "5"])
        clearFails(["--profile", "w", "--domain", "a.com", "--no-launch"])
    }

    func testClearRefusesDomainWithWhitespaceOrNewline() {
        clearFails(["--profile", "w", "--domain", "a.com\nb.com"])
        clearFails(["--profile", "w", "--domain", "a.com b.com"])
    }

    func testClearAcceptsTargetingFlagsAndJSON() throws {
        let parsed = ArgParser.parse(["--profile", "w", "--domain", "a.com", "--profiles-root", "/tmp/x", "--socket", "/tmp/s", "--json"])
        XCTAssertNoThrow(try CookiesCommand.clear(command: "cookies-clear", args: parsed).get())
    }

    func testSiteDataTextPrintsDeletedCookieRowsFirst() {
        let cookie = CLICookieInfo(engine: "WebKit", domain: "a.com", path: "/", name: "n", expires: nil, httpOnly: false, secure: false, sameSite: nil)
        let text = SiteDataCommand.text(CLIResponse(ok: true, message: "done", cookies: [cookie]))
        XCTAssertEqual(text, "WebKit\ta.com\tn\ndone")
    }

    func testCookieInfoEncodesNoValueKey() throws {
        let cookie = CLICookieInfo(engine: "WebKit", domain: "a.com", path: "/", name: "n", expires: nil, httpOnly: false, secure: false, sameSite: nil)
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(cookie)) as? [String: Any]
        XCTAssertNil(object?["value"])
        XCTAssertEqual(Set(object?.keys ?? [:].keys), ["engine", "domain", "path", "name", "httpOnly", "secure"])
    }

    func testOldResponseWithoutNewFieldsDecodes() throws {
        let decoded = try JSONDecoder().decode(CLIResponse.self, from: Data(#"{"ok":true,"message":"m"}"#.utf8))
        XCTAssertNil(decoded.cookies)
        XCTAssertNil(decoded.siteData)
        XCTAssertNil(decoded.moreCount)
    }

    func testResponseWithNewFieldsDecodesInAnOlderDecoder() throws {
        struct Old: Codable { let ok: Bool; let message: String? }
        let cookie = CLICookieInfo(engine: "WebKit", domain: "a.com", path: "/", name: "n", expires: nil, httpOnly: false, secure: false, sameSite: nil)
        let data = try JSONEncoder().encode(CLIResponse(ok: true, message: "m", cookies: [cookie], moreCount: 1))
        let old = try JSONDecoder().decode(Old.self, from: data)
        XCTAssertEqual(old.message, "m")
    }

    func testEmptyDomainOccurrencesAreRefusedNotDropped() {
        let laterEmpty = ArgParser.parse(["--profile", "work", "--domain", "a.com", "--domain", ""])
        if case .success = CookiesCommand.clearRequest(args: laterEmpty) { XCTFail("an empty --domain must not be dropped") }
        let trailingEmpty = ArgParser.parse(["--profile", "work", "--domain", "a.com", "--domain"])
        if case .success = CookiesCommand.clearRequest(args: trailingEmpty) { XCTFail("a trailing --domain with no value must not be dropped") }
        XCTAssertNotNil(CookiesCommand.domainProblem(ArgParser.parse(["--domain", "a.com\nb.com"])))
        XCTAssertNil(CookiesCommand.domainProblem(ArgParser.parse(["--domain", "a.com", "--domain", "b.com"])))
    }

    func testClearErrorsDoNotEchoWhatWasTyped() {
        let secret = "https://user:hunter2@a.com/"
        let positional = CookiesCommand.destructiveArgumentProblem(ArgParser.parse([secret, "--profile", "work", "--domain", "a.com"]))
        let flag = CookiesCommand.destructiveArgumentProblem(ArgParser.parse(["--hunter2", "x", "--profile", "work", "--domain", "a.com"]))
        XCTAssertNotNil(positional)
        XCTAssertNotNil(flag)
        XCTAssertFalse(positional?.contains("hunter2") ?? true)
        XCTAssertFalse(flag?.contains("hunter2") ?? true)
    }
}
