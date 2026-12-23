import AppKit

/// Help > Fix MCAS Sign-In Loop: deletes only Microsoft Defender for Cloud
/// Apps' own session cookie in the window's profile, in both engines, and
/// reloads the profile's tabs on the MCAS proxy.
///
/// MCAS (the session proxy behind `*.mcas.ms` URLs) keeps its session in
/// `AdallomAuth00` on `.mcas.ms` (Adallom was its name before Microsoft), split
/// into `AdallomAuth01`... when it grows. A stale one makes MCAS send every
/// request back to Entra, which sends it straight back to MCAS: a sign-in
/// loop. Without it MCAS starts a new session from the Entra sign-in, which
/// stays, so the user does not sign in again. Nothing else is touched: not
/// the Entra cookies, not the apps' own cookies or storage.
enum MCASSessionReset {
    static let host = "mcas.ms"
    static let cookieNames = ["AdallomAuth*"]

    static func run(profile: Profile, window: NSWindow?) {
        // A private tab's cookies live in its own engine tab; closing the tab
        // drops them, and there is no profile store to clear.
        if profile.isPrivate {
            show(in: window, title: "Not available in a private window",
                 text: "Each private tab keeps its own cookies. Close the tab that loops and open the site in a new one.")
            return
        }
        guard let suffixes = SiteDataCommands.suffixes,
              let scope = try? SiteDataScope(hosts: [host], publicSuffixList: suffixes).limitedToCookieNames(cookieNames)
        else {
            show(in: window, title: "Could not reset MCAS", text: "The Public Suffix List is missing from this build.")
            return
        }
        Engines.deleteCookies(profileId: profile.id, scope: scope) { result in
            NSLog("Browser: MCAS reset profile=%@ deleted=%d failures=%d", profile.id, result.cookies.count, result.failures.count)
            let reloaded = reloadProxiedTabs(profileId: profile.id)
            if !result.failures.isEmpty {
                let reasons = result.failures.map { "\($0.engine.displayName): \($0.reason)" }.joined(separator: "\n")
                show(in: window, title: "MCAS reset was not complete",
                     text: "Deleted \(result.cookies.count) MCAS session cookie(s).\n\(reasons)")
            } else if result.cookies.isEmpty {
                show(in: window, title: "No MCAS session to reset",
                     text: "Profile '\(profile.name)' has no MCAS session cookie. If the loop continues, sign out of Microsoft and sign in again.")
            } else if reloaded == 0 {
                show(in: window, title: "MCAS session reset",
                     text: "Deleted \(result.cookies.count) MCAS session cookie(s) in profile '\(profile.name)'. Open the Microsoft app again.")
            }
            // With tabs reloaded and nothing wrong, the reload is the answer.
        }
    }

    /// Reloads every tab of the profile that is on the MCAS proxy, in any
    /// window. Returns how many.
    @discardableResult
    private static func reloadProxiedTabs(profileId: String) -> Int {
        var count = 0
        for controller in WindowManager.shared.windowControllers where controller.profile.id == profileId {
            for tab in controller.tabs where isProxied(tab.urlString) {
                tab.reload()
                count += 1
            }
        }
        return count
    }

    static func isProxied(_ urlString: String) -> Bool {
        guard let host = URL(string: urlString)?.host?.lowercased() else { return false }
        return host == Self.host || host.hasSuffix("." + Self.host)
    }

    private static func show(in window: NSWindow?, title: String, text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        if let window, window.isVisible {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }
}

extension BrowserWindowController {
    @objc func fixMCASSignInLoop(_ sender: Any?) {
        MCASSessionReset.run(profile: profile, window: window)
    }
}
