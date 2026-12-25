import XCTest
@testable import WebEngineCore

final class LoopbackHostTests: XCTestCase {
    /// The same cases as AgentPageScript's onLoopback, the password rule.
    func testLiteralMatchesThePasswordRule() {
        for host in ["localhost", "LOCALHOST", "app.localhost", "a.b.localhost", "127.0.0.1", "127.1.2.3", "::1", "[::1]", "localhost."] {
            XCTAssertTrue(LoopbackHost.isLiteral(host), host)
        }
        for host in ["", "localhost.com", "notlocalhost", "128.0.0.1", "127.0.0", "127.0.0.1.example.com",
                     "127.0.0.256", "::2", "example.com", "0.0.0.0", "ssw.local-sswtimepro.com"] {
            XCTAssertFalse(LoopbackHost.isLiteral(host), host)
        }
    }

    func testLoopbackAddresses() {
        for address in ["127.0.0.1", "127.255.255.254", "::1", "0:0:0:0:0:0:0:1", "::ffff:127.0.0.1"] {
            XCTAssertTrue(LoopbackHost.isLoopbackAddress(address), address)
        }
        for address in ["10.0.0.1", "192.168.1.2", "::", "::2", "fe80::1", "::ffff:10.0.0.1", "localhost"] {
            XCTAssertFalse(LoopbackHost.isLoopbackAddress(address), address)
        }
    }

    func testResolvesLocalhostToLoopback() throws {
        let addresses = try XCTUnwrap(LoopbackHost.resolve("localhost"))
        XCTAssertTrue(addresses.allSatisfy(LoopbackHost.isLoopbackAddress), "\(addresses)")
    }
}

final class AgentInsecureHostPolicyTests: XCTestCase {
    private func resolver(_ table: [String: [String]]) -> (String) -> [String]? {
        { table[$0] }
    }

    func testUnlistedHostIsNeverDecided() {
        let decision = AgentInsecureHostPolicy.decide(host: "localhost", allowList: ["app.test"], resolve: resolver([:]))
        XCTAssertEqual(decision, .notListed)
    }

    func testLiteralLoopbackIsTrustedWithNoLookup() {
        let decision = AgentInsecureHostPolicy.decide(host: "LocalHost", allowList: ["localhost"]) { _ in
            XCTFail("a loopback name needs no lookup")
            return nil
        }
        guard case .trust = decision else { return XCTFail("\(decision)") }
        guard case .trust = AgentInsecureHostPolicy.decide(host: "::1", allowList: ["::1"], resolve: resolver([:])) else {
            return XCTFail("::1")
        }
    }

    func testHostsFileNameResolvingOnlyToLoopbackIsTrusted() {
        let table = ["ssw.local-sswtimepro.com": ["127.0.0.1", "::1"]]
        let decision = AgentInsecureHostPolicy.decide(host: "ssw.local-sswtimepro.com",
                                                      allowList: ["ssw.local-sswtimepro.com"], resolve: resolver(table))
        XCTAssertEqual(decision, .trust("ssw.local-sswtimepro.com resolves only to 127.0.0.1, ::1"))
    }

    func testListedHostResolvingOutsideIsRefused() {
        let table = ["example.com": ["93.184.216.34"]]
        let decision = AgentInsecureHostPolicy.decide(host: "example.com", allowList: ["example.com"], resolve: resolver(table))
        XCTAssertEqual(decision, .refuse("example.com resolves to 93.184.216.34, which is not loopback"))
    }

    func testOneAddressOutsideIsEnoughToRefuse() {
        let table = ["dev.test": ["127.0.0.1", "10.1.2.3"]]
        let decision = AgentInsecureHostPolicy.decide(host: "dev.test", allowList: ["dev.test"], resolve: resolver(table))
        XCTAssertEqual(decision, .refuse("dev.test resolves to 10.1.2.3, which is not loopback"))
    }

    func testUnresolvableAndNonLoopbackAddressesAreRefused() {
        guard case .refuse = AgentInsecureHostPolicy.decide(host: "gone.test", allowList: ["gone.test"], resolve: resolver([:])) else {
            return XCTFail("an unresolvable host")
        }
        for address in ["10.0.0.1", "192.168.0.10", "fe80::1"] {
            guard case .refuse = AgentInsecureHostPolicy.check(host: address, resolve: resolver([:])) else {
                return XCTFail(address)
            }
        }
    }

    func testParseHosts() throws {
        XCTAssertEqual(try AgentInsecureHostPolicy.parseHosts("Localhost, app.test.,[::1],::1"), ["localhost", "app.test", "::1"])
        for bad in ["", "a,,b", "https://localhost", "localhost:7107", "*.localhost", "localhost/x", "user@localhost"] {
            XCTAssertThrowsError(try AgentInsecureHostPolicy.parseHosts(bad), bad)
        }
    }
}
