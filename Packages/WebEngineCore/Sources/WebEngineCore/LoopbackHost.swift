import Foundation

/// Which hosts are this machine. Two agent-page rules depend on it: typing a
/// test password (`page type --allow-password`) and loading past a bad
/// certificate (`--allow-insecure-host`).
///
/// `isLiteral` is the same rule as `onLoopback` in AgentPageScript and the
/// WebMCP form check in DevToolsProtocolAutomation, which run in the page
/// and cannot call Swift: change all three together.
public enum LoopbackHost {
    /// Lowercased, without IPv6 brackets or a trailing dot.
    public static func normalized(_ host: String) -> String {
        var value = host.trimmingCharacters(in: .whitespaces).lowercased()
        if value.hasPrefix("["), value.hasSuffix("]") { value = String(value.dropFirst().dropLast()) }
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    /// `localhost`, `*.localhost`, `::1`, or a dotted IPv4 address in
    /// 127.0.0.0/8: loopback by its name alone, with no lookup.
    public static func isLiteral(_ host: String) -> Bool {
        let host = normalized(host)
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || isLoopbackIPv4(host)
    }

    /// A numeric address that is loopback: 127.0.0.0/8, `::1`, or an
    /// IPv4-mapped 127.0.0.0/8 (`::ffff:127.0.0.1`).
    public static func isLoopbackAddress(_ address: String) -> Bool {
        let address = normalized(address)
        if isLoopbackIPv4(address) { return true }
        var v6 = in6_addr()
        guard inet_pton(AF_INET6, address, &v6) == 1 else { return false }
        let bytes = withUnsafeBytes(of: v6) { Array($0) }
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return true }
        let mapped = bytes[0..<10].allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
        return mapped && bytes[12] == 127
    }

    private static func isLoopbackIPv4(_ host: String) -> Bool {
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127"
            && octets.allSatisfy { !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && UInt8($0) != nil }
    }

    /// Every address the system resolver gives for `host` (the hosts file
    /// first, then DNS), as numeric strings. nil when it cannot resolve.
    /// This blocks while the lookup runs.
    public static func resolve(_ host: String) -> [String]? {
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var list: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(normalized(host), nil, &hints, &list) == 0, let first = list else { return nil }
        defer { freeaddrinfo(first) }
        var addresses: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let entry = cursor {
            var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            if let address = entry.pointee.ai_addr,
               getnameinfo(address, entry.pointee.ai_addrlen, &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 {
                let text = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
                if !addresses.contains(text) { addresses.append(text) }
            }
            cursor = entry.pointee.ai_next
        }
        return addresses.isEmpty ? nil : addresses
    }
}

/// Which hosts an agent page may load past a certificate error
/// (`browser page open/navigate/reload/popup --allow-insecure-host`): only a
/// host the agent named, and only while that host is this machine. It is
/// for local dev servers whose certificate names another host, such as a
/// `localhost` dev certificate served on a name the hosts file maps to
/// 127.0.0.1.
///
/// This is never the user's saved exceptions (CertificateExceptions): it
/// trusts any certificate for the host, which is safe only because the
/// connection never leaves the machine. So the host is resolved again at
/// every certificate challenge, and one address that is not loopback
/// refuses it.
public enum AgentInsecureHostPolicy {
    public enum Decision: Equatable {
        /// The agent did not name the host: the usual certificate rules apply.
        case notListed
        /// Load past the certificate error. The text says why the host is
        /// this machine.
        case trust(String)
        /// The agent named the host, but it is not only this machine.
        case refuse(String)
    }

    /// Splits a flag value (comma-separated, from one or more flags) into
    /// normalized hosts. Throws a message for a value that is not a bare
    /// host: a scheme, a path, a port, a wildcard or a blank entry.
    public static func parseHosts(_ value: String) throws -> Set<String> {
        var hosts: Set<String> = []
        for raw in value.split(separator: ",", omittingEmptySubsequences: false) {
            let entry = raw.trimmingCharacters(in: .whitespaces)
            let host = LoopbackHost.normalized(entry)
            let bareIPv6 = entry.hasPrefix("[") || (host.contains(":") && LoopbackHost.isLoopbackAddress(host))
            guard !host.isEmpty, !host.contains("/"), !host.contains("*"), !host.contains("@"),
                  bareIPv6 || !host.contains(":")
            else {
                throw HostError("--allow-insecure-host takes host names only, such as localhost or app.local.test (no scheme, port, path or wildcard): \"\(entry)\".")
            }
            hosts.insert(host)
        }
        return hosts
    }

    public struct HostError: Error, CustomStringConvertible {
        public let description: String
        init(_ description: String) { self.description = description }
    }

    /// Whether `host` is only this machine, and why. `resolve` is
    /// LoopbackHost.resolve outside tests.
    public static func check(host: String, resolve: (String) -> [String]?) -> Decision {
        let host = LoopbackHost.normalized(host)
        if LoopbackHost.isLiteral(host) { return .trust("\(host) is a loopback name") }
        if host.contains(":") || host.allSatisfy({ $0.isNumber || $0 == "." }) {
            return .refuse("\(host) is an address that is not loopback (only 127.0.0.0/8 and ::1 are)")
        }
        guard let addresses = resolve(host), !addresses.isEmpty else {
            return .refuse("\(host) does not resolve, so it cannot be shown to be this machine")
        }
        let outside = addresses.filter { !LoopbackHost.isLoopbackAddress($0) }
        guard outside.isEmpty else {
            return .refuse("\(host) resolves to \(outside.joined(separator: ", ")), which is not loopback")
        }
        return .trust("\(host) resolves only to \(addresses.joined(separator: ", "))")
    }

    /// The decision for a certificate error on `host`, for a page whose
    /// agent named `allowList`.
    public static func decide(host: String, allowList: Set<String>, resolve: (String) -> [String]?) -> Decision {
        guard allowList.contains(LoopbackHost.normalized(host)) else { return .notListed }
        return check(host: host, resolve: resolve)
    }
}
