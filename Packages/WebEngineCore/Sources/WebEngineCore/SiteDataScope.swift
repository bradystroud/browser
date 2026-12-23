import Foundation

public enum SiteDataScopeError: Error, Equatable, Sendable {
    case empty
    /// The host is itself a public suffix (`com`, `co.uk`): clearing it would
    /// wipe every site under it.
    case publicSuffix(String)
    case invalid(String)
}

/// The hosts a site-data command (list or clear cookies and storage) acts on,
/// and the rules for which stored records belong to them.
///
/// A cookie set for `.example.com` is visible to `app.example.com`, so asking
/// about `app.example.com` has to include it, while `other.com` and anything
/// above the registrable domain (`.com`) must never match. That boundary is
/// the real Public Suffix List, never a heuristic.
public struct SiteDataScope: Sendable {
    /// Normalised (ASCII, lowercase, no dots at the ends), de-duplicated, sorted.
    public let hosts: [String]
    /// Cookie names a deletion is limited to; nil means every name. A name
    /// ending in `*` matches by prefix, for a cookie its site splits into
    /// numbered parts (`AdallomAuth00`, `AdallomAuth01`).
    public private(set) var cookieNames: [String]?
    private let suffixes: PublicSuffixList

    public init(hosts: [String], publicSuffixList: PublicSuffixList) throws {
        guard !hosts.isEmpty else { throw SiteDataScopeError.empty }
        var normalised = Set<String>()
        for input in hosts {
            let host = try Self.normalise(input)
            if !Self.isIPAddress(host), !Self.isLocalName(host), publicSuffixList.isPublicSuffix(host) {
                throw SiteDataScopeError.publicSuffix(host)
            }
            normalised.insert(host)
        }
        self.hosts = normalised.sorted()
        self.suffixes = publicSuffixList
    }

    /// The same scope, matching only cookies with one of `names`. An empty
    /// name, or a lone `*`, is refused: it would mean every cookie, which the
    /// scope without a filter already says.
    public func limitedToCookieNames(_ names: [String]) throws -> SiteDataScope {
        let cleaned = names.map { $0.trimmingCharacters(in: .whitespaces) }
        guard !cleaned.isEmpty else { throw SiteDataScopeError.empty }
        for name in cleaned where name.isEmpty || name == "*" || name.dropLast().contains("*") {
            throw SiteDataScopeError.invalid(name)
        }
        var copy = self
        copy.cookieNames = Array(Set(cleaned)).sorted()
        return copy
    }

    /// True when a cookie is in scope by both its domain and, with a name
    /// filter, its name. Names compare exactly, as cookie names are case
    /// sensitive.
    public func matchesCookie(domain: String, name: String) -> Bool {
        guard matchesCookieDomain(domain) else { return false }
        guard let cookieNames else { return true }
        return cookieNames.contains { pattern in
            pattern.hasSuffix("*") ? name.hasPrefix(String(pattern.dropLast())) : name == pattern
        }
    }

    /// True when a cookie stored for `domain` is visible to one of the scope's
    /// hosts. Engines report a domain cookie with a leading dot and a
    /// host-only cookie without one, and only a domain cookie reaches
    /// subdomains, so only a dotted `domain` may match a parent of the host.
    public func matchesCookieDomain(_ domain: String) -> Bool {
        var domain = domain.lowercased()
        // Chromium keeps the brackets on a host-only IPv6 cookie domain.
        if domain.hasPrefix("["), domain.hasSuffix("]") {
            domain = Self.canonicalIPv6(String(domain.dropFirst().dropLast())) ?? domain
        } else if let canonical = Self.canonicalIPv6(domain) {
            domain = canonical
        }
        let isDomainCookie = domain.hasPrefix(".")
        while domain.hasPrefix(".") { domain.removeFirst() }
        guard !domain.isEmpty else { return false }
        return hosts.contains { host in
            if domain == host { return true }
            if domain.hasSuffix("." + host) {
                // A private suffix (`s3.amazonaws.com`) makes a descendant a
                // different site, so a subdomain only counts within one site.
                if Self.isLocalName(host) { return true }
                if Self.isIPAddress(host) { return false }
                return registrableDomain(of: domain) == registrableDomain(of: host)
            }
            // Never above the registrable domain.
            guard isDomainCookie, host.hasSuffix("." + domain), let registrable = registrableDomain(of: host) else { return false }
            return domain == registrable || domain.hasSuffix("." + registrable)
        }
    }

    /// The registrable domain of each host (the host itself when it has none),
    /// de-duplicated and sorted.
    public var sites: [String] {
        Set(hosts.map { registrableDomain(of: $0) ?? $0 }).sorted()
    }

    /// WebKit names a website-data record by its registrable domain.
    public func matchesSite(_ displayName: String) -> Bool {
        let name = PublicSuffixList.asciiDomain(displayName) ?? displayName.lowercased()
        return sites.contains(name)
    }

    public var origins: [String] {
        hosts.flatMap { host in
            let authority = host.contains(":") ? "[\(host)]" : host
            return ["https://\(authority)", "http://\(authority)"]
        }
    }

    private func registrableDomain(of host: String) -> String? {
        if Self.isIPAddress(host) || Self.isLocalName(host) { return nil }
        guard let suffix = suffixes.publicSuffix(of: host), host != suffix, host.hasSuffix("." + suffix) else { return nil }
        let prefix = host.dropLast(suffix.count + 1)
        guard let label = prefix.split(separator: ".", omittingEmptySubsequences: false).last, !label.isEmpty else { return nil }
        return label + "." + suffix
    }

    private static func isIPAddress(_ host: String) -> Bool {
        WebAuthnRelyingParty.isIPAddress(host)
    }

    /// `localhost` is the one single-label name a developer legitimately
    /// scopes to; it has no registrable domain, so it matches only itself and
    /// its subdomains.
    private static func isLocalName(_ host: String) -> Bool {
        host == "localhost"
    }

    private static func normalise(_ input: String) throws -> String {
        let invalid = SiteDataScopeError.invalid(input)
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scheme = text.range(of: "://") {
            let name = text[..<scheme.lowerBound].lowercased()
            guard name == "http" || name == "https" else { throw invalid }
            text = String(text[scheme.upperBound...])
        }
        // A browser ends the authority at a backslash as well as a slash, and
        // credentials in a scope are never needed: refusing them leaves no
        // parsing difference that could shift which host is meant.
        if let end = text.firstIndex(where: { "/?#\\".contains($0) }) { text = String(text[..<end]) }
        guard !text.contains("@") else { throw invalid }
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { throw invalid }
            let rest = text[text.index(after: close)...]
            guard rest.isEmpty || isPort(rest.dropFirst(), prefixed: rest.first == ":") else { throw invalid }
            text = String(text[text.index(after: text.startIndex)..<close])
            guard let canonical = canonicalIPv6(text) else { throw invalid }
            return canonical
        }
        if let canonical = canonicalIPv6(text) { return canonical }
        if let colon = text.lastIndex(of: ":") {
            guard isPort(text[text.index(after: colon)...], prefixed: true) else { throw invalid }
            text = String(text[..<colon])
        }
        while text.hasPrefix(".") { text.removeFirst() }
        guard let host = PublicSuffixList.asciiDomain(text), isValidHostname(host) || isIPv4(host) else { throw invalid }
        return host
    }

    private static func isPort(_ digits: Substring, prefixed: Bool) -> Bool {
        guard prefixed, !digits.isEmpty, digits.count <= 5, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else { return false }
        return Int(digits).map { (1...65535).contains($0) } ?? false
    }

    private static func isIPv4(_ host: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, host, &address) == 1
    }

    /// The one textual form of an IPv6 address, so expanded and compressed
    /// spellings compare equal.
    private static func canonicalIPv6(_ host: String) -> String? {
        var address = in6_addr()
        guard inet_pton(AF_INET6, host, &address) == 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &address, &buffer, socklen_t(buffer.count)) != nil else { return nil }
        return String(cString: buffer)
    }

    private static func isValidHostname(_ host: String) -> Bool {
        guard host.utf8.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        for (index, label) in labels.enumerated() {
            let isFinal = index == labels.count - 1
            guard (1...63).contains(label.utf8.count), !label.hasPrefix("-"), !label.hasSuffix("-") else { return false }
            let permitted = label.utf8.allSatisfy { byte in
                (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57) || byte == 45 || (byte == 95 && !isFinal)
            }
            guard permitted else { return false }
            if isFinal, label.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }) { return false }
        }
        return true
    }
}
