import Foundation
import BrowserCLIProtocol

/// `browser cookies list|clear`. Lists cookie metadata and deletes cookies;
/// a cookie's value has no field anywhere on this path, which is the same
/// credential boundary every other command keeps.
///
/// These need the running app's stores, so like `tabs` they never start it.
public enum CookiesCommand {
    static let usage = "usage: browser cookies list [--profile <name>] [--domain <host>]... [--limit N]\n       browser cookies clear --profile <name> --domain <host> [--domain <host>]... [--name <cookie>]..."

    public static func run(args: ParsedArgs) -> Bool {
        guard let sub = args.positionals.first else {
            return usageError(args: args)
        }
        let rest = args.droppingPositionals(1)
        switch sub {
        case "list":
            if let problem = domainProblem(rest) { return Output.emitError(problem, json: rest.jsonOutput) }
            return send(listRequest(args: rest), args: rest, text: listText)
        case "clear":
            switch clearRequest(args: rest) {
            case .success(let request): return send(request, args: rest, text: clearText)
            case .failure(let error): return Output.emitError(error.message, json: rest.jsonOutput)
            }
        default:
            return usageError(args: args)
        }
    }

    // MARK: Requests

    static func listRequest(args: ParsedArgs) -> CLIRequest {
        var requestArgs: [String: String] = [:]
        if let profile = args.flags["profile"] { requestArgs["profile"] = profile }
        if let domains = domains(args), !domains.isEmpty { requestArgs["domains"] = domains }
        if let limit = args.flags["limit"] { requestArgs["limit"] = limit }
        return CLIRequest(command: "cookies-list", args: requestArgs)
    }

    /// `--name` limits the clear to cookies with that name; a trailing `*`
    /// matches by prefix (`AdallomAuth*`).
    static func clearRequest(args: ParsedArgs) -> Result<CLIRequest, SimpleError> {
        let request = clear(command: "cookies-clear", args: args, extraFlags: ["name"])
        guard case .success(let made) = request else { return request }
        let names = args.repeated["name"] ?? []
        if names.contains(where: { $0.isEmpty || $0 == "*" || $0.contains(where: { $0.isWhitespace || $0.isNewline }) }) {
            return .failure(SimpleError("A --name must be one cookie name with no spaces; a lone * is not allowed."))
        }
        guard !names.isEmpty else { return .success(made) }
        var requestArgs = made.args
        requestArgs["names"] = names.joined(separator: "\n")
        return .success(CLIRequest(command: made.command, args: requestArgs))
    }

    /// Shared with `site-data clear`: both are destructive, so both refuse to
    /// connect without a profile and at least one domain.
    static func clear(command: String, args: ParsedArgs, extraFlags: Set<String> = []) -> Result<CLIRequest, SimpleError> {
        if let problem = destructiveArgumentProblem(args, extraFlags: extraFlags) { return .failure(SimpleError(problem)) }
        guard let profile = args.flags["profile"], !profile.isEmpty else {
            return .failure(SimpleError("--profile is required."))
        }
        guard let domains = domains(args), !domains.isEmpty else {
            return .failure(SimpleError("--domain is required."))
        }
        return .success(CLIRequest(command: command, args: ["profile": profile, "domains": domains]))
    }

    private static let allowedClearFlags: Set<String> = ["profile", "domain", "profiles-root", "socket"]

    /// A clear is destructive, so it refuses anything it does not recognise
    /// rather than guess. A flag value starting with `--` means the value
    /// swallowed the next flag (`--profile --profiles-root x` would drop the
    /// scratch target and reach the real app).
    static func destructiveArgumentProblem(_ args: ParsedArgs, extraFlags: Set<String> = []) -> String? {
        // Neither the stray argument nor the flag is echoed: either can be a
        // pasted URL that carries credentials.
        if !args.positionals.isEmpty { return "Unexpected extra argument; a clear takes only flags." }
        if args.flags.keys.contains(where: { !allowedClearFlags.contains($0) && !extraFlags.contains($0) }) {
            let extra = extraFlags.sorted().map { "--\($0), " }.joined()
            return "Unknown flag for a clear command; it takes --profile, --domain, \(extra)--profiles-root, --socket and --json."
        }
        for (flag, values) in args.repeated.sorted(by: { $0.key < $1.key }) where values.contains(where: { $0.hasPrefix("--") }) {
            return "The value of --\(flag) starts with '--'; a value is missing."
        }
        for flag in args.flags.keys.sorted() where (args.flags[flag] ?? "").hasPrefix("--") {
            return "The value of --\(flag) starts with '--'; a value is missing."
        }
        return domainProblem(args)
    }

    /// Every `--domain` occurrence must be one non-empty host: an empty one
    /// dropped silently would clear (or list) a different set than was typed,
    /// and a line break inside one value would become several scopes.
    static func domainProblem(_ args: ParsedArgs) -> String? {
        let values = args.repeated["domain"] ?? []
        if values.contains(where: \.isEmpty) || args.flags["domain"] == "" {
            return "A --domain is empty; give it a host name."
        }
        if values.contains(where: { $0.contains(where: { $0.isWhitespace || $0.isNewline }) }) {
            return "A --domain value must be one host name with no spaces or line breaks."
        }
        return nil
    }

    /// Newline-separated, because the flat request arguments are a string
    /// dictionary and a host can never contain a newline.
    static func domains(_ args: ParsedArgs) -> String? {
        let values = (args.repeated["domain"] ?? []).filter { !$0.isEmpty }
        return values.isEmpty ? nil : values.joined(separator: "\n")
    }

    // MARK: Output

    static func listText(_ response: CLIResponse) -> String {
        var lines = (response.cookies ?? []).map { row($0) }
        if lines.isEmpty { lines = ["(no cookies)"] }
        if let more = response.moreCount, more > 0 {
            lines.append("... and \(more) more; narrow with --domain or raise --limit (up to 10000)")
        }
        // The message carries per-engine failures, which an empty list would hide.
        if let message = response.message { lines.append(message) }
        return lines.joined(separator: "\n")
    }

    static func clearText(_ response: CLIResponse) -> String {
        var lines = (response.cookies ?? []).map { "\($0.engine)\t\($0.domain)\t\($0.name)" }
        lines.append(response.message ?? "Deleted \(response.cookies?.count ?? 0) cookies.")
        return lines.joined(separator: "\n")
    }

    static func row(_ cookie: CLICookieInfo, timeZone: TimeZone = .current) -> String {
        [cookie.engine, cookie.domain, cookie.path, cookie.name,
         expiry(cookie.expires, timeZone: timeZone), flags(cookie)].joined(separator: "\t")
    }

    static func expiry(_ date: Date?, timeZone: TimeZone = .current) -> String {
        guard let date else { return "session" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    static func flags(_ cookie: CLICookieInfo) -> String {
        var parts: [String] = []
        if cookie.httpOnly { parts.append("HttpOnly") }
        if cookie.secure { parts.append("Secure") }
        if let sameSite = cookie.sameSite, !sameSite.isEmpty { parts.append("SameSite=\(sameSite)") }
        return parts.isEmpty ? "-" : parts.joined(separator: ",")
    }

    // MARK: Sending

    /// An app that predates these commands answers "unknown command".
    static func tooOldMessage(for response: CLIResponse, noun: String) -> String? {
        guard let error = response.error, error.hasPrefix("unknown command: ") else { return nil }
        return "This Browser is too old for `browser \(noun)`; update it."
    }

    static func send(_ request: CLIRequest, args: ParsedArgs, noun: String = "cookies", text: @escaping (CLIResponse) -> String) -> Bool {
        do {
            let response = try SocketTargetResolver.send(request, args: args)
            guard response.ok else {
                // A failed clear still says what each engine did or refused.
                if response.siteData != nil {
                    if args.jsonOutput {
                        Output.emit(response, json: true) { _ in "" }
                    } else {
                        let detail = [response.error.map { "Error: \($0)" }, text(response)].compactMap { $0 }.joined(separator: "\n")
                        FileHandle.standardError.write(Data("\(detail)\n".utf8))
                    }
                    return false
                }
                let message = tooOldMessage(for: response, noun: noun) ?? response.error ?? "\(request.command) failed"
                return Output.emitError(message, json: args.jsonOutput)
            }
            return Output.emit(response, json: args.jsonOutput, text: text)
        } catch {
            return Output.emitError("\(error)", json: args.jsonOutput)
        }
    }

    private static func usageError(args: ParsedArgs) -> Bool {
        FileHandle.standardError.write(Data((usage + "\n").utf8))
        return false
    }
}
