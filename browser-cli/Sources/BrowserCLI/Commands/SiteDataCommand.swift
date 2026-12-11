import Foundation
import BrowserCLIProtocol

/// `browser site-data clear --profile <name> --domain <host>...` -- cookies
/// plus the storage each engine can clear per site. Like `cookies`, it never
/// prints a stored value and never starts the app.
public enum SiteDataCommand {
    static let usage = "usage: browser site-data clear --profile <name> --domain <host> [--domain <host>]..."

    public static func run(args: ParsedArgs) -> Bool {
        guard args.positionals.first == "clear" else {
            FileHandle.standardError.write(Data((usage + "\n").utf8))
            return false
        }
        let rest = args.droppingPositionals(1)
        switch CookiesCommand.clear(command: "site-data-clear", args: rest) {
        case .success(let request):
            return CookiesCommand.send(request, args: rest, noun: "site-data", text: text)
        case .failure(let error):
            return Output.emitError(error.message, json: rest.jsonOutput)
        }
    }

    static func text(_ response: CLIResponse) -> String {
        var lines = (response.cookies ?? []).map { "\($0.engine)\t\($0.domain)\t\($0.name)" }
        if let message = response.message { lines.append(message) }
        for result in response.siteData ?? [] {
            lines.append("\(result.engine):")
            lines.append("  cleared: " + (result.cleared.isEmpty ? "nothing" : result.cleared.joined(separator: ", ")))
            for item in result.notCleared {
                lines.append("  not cleared: \(item.what)" + (item.reason.map { " (\($0))" } ?? ""))
            }
        }
        return lines.joined(separator: "\n")
    }
}
