import Foundation

/// Cookie and site-storage operations on a profile's Chromium request
/// context, through the bridge's `BRWSiteData`.
///
/// The one thing that needs care is the context itself. Creating it starts
/// Chromium reading the profile's extension folders (see
/// `CEFExtensionRuntime`), so a context is only reached through
/// `whenProfileReady`, and a profile with no context in this session and no
/// cookie file on disk is reported as empty without creating one at all.
extension CEFEngine {
    private static let nothingStored = "no Chromium data in this profile"

    static func listCookies(profileId: String, completion: @escaping (Result<[EngineCookie], EngineSiteDataError>) -> Void) {
        withContext(profileId, empty: { completion(.success([])) }) {
            BRWSiteData.listCookies(profileId: profileId) { cookies, ok in
                completion(ok ? .success(cookies.map(engineCookie)) : .failure(.unavailable(cookieFailure)))
            }
        }
    }

    static func deleteCookies(profileId: String, scope: SiteDataScope, completion: @escaping (Result<[EngineCookie], EngineSiteDataError>) -> Void) {
        withContext(profileId, empty: { completion(.success([])) }) {
            BRWSiteData.deleteCookies(profileId: profileId, matching: { scope.matchesCookie(domain: $0, name: $1) }) { deleted, ok, saved in
                guard ok else { return completion(.failure(.unavailable(cookieFailure))) }
                // Reported as a failure so the clear does not read as done:
                // an unsaved deletion can come back after a restart.
                guard saved else {
                    return completion(.failure(.unavailable(
                        "Chromium deleted \(deleted.count) cookie(s) but did not confirm it saved that, so they may come back after a restart; run the clear again to check")))
                }
                completion(.success(deleted.map(engineCookie)))
            }
        }
    }

    static func clearSiteStorage(profileId: String, scope: SiteDataScope, completion: @escaping (EngineSiteDataReport) -> Void) {
        let httpCache = (what: "HTTP cache", reason: "Chromium can't clear its cache for one site")
        guard hasContext(profileId) else {
            // No context means no tab of this profile is open either.
            return completion(EngineSiteDataReport(engine: .cef, cleared: [], notCleared: [("storage", nothingStored), httpCache]))
        }
        BRWSiteData.clearStorage(profileId: profileId, origins: scope.origins) { outcome, cleared, failed in
            var report = EngineSiteDataReport(engine: .cef, cleared: cleared.sorted(), notCleared: [])
            switch outcome {
            case .noBrowser:
                report.notCleared.append(("storage", "no Chromium tab is open in this profile; open one and run it again"))
            default:
                report.failed = !failed.isEmpty
                for origin in failed.keys.sorted() {
                    report.notCleared.append((origin, failed[origin] ?? "Chromium could not clear it"))
                }
            }
            if outcome != .noBrowser {
                report.notCleared.append(("session storage", "Chromium can't clear session storage for one site; close the site's tabs to drop it"))
            }
            if outcome != .noBrowser {
                report.notCleared.append(("shared storage, interest groups, shader cache", "Chromium can only clear these for the whole profile"))
            }
            report.notCleared.append(httpCache)
            completion(report)
        }
    }

    private static let cookieFailure = "Chromium would not list this profile's cookies"

    /// Whether the profile's context exists in this session or could hold
    /// anything from an earlier one.
    private static func hasContext(_ profileId: String) -> Bool {
        if BRWExtensionRuntime.isProfileContextInitialized(profileId) { return true }
        guard let root = profilesRootPath else { return false }
        return FileManager.default.fileExists(atPath: "\(root)/\(profileId)/Cookies")
    }

    private static func withContext(_ profileId: String, empty: @escaping () -> Void, _ body: @escaping () -> Void) {
        guard hasContext(profileId) else { return empty() }
        CEFExtensionRuntime.shared.whenProfileReady(profileId, body)
    }

    private static func engineCookie(_ cookie: BRWSiteCookie) -> EngineCookie {
        EngineCookie(
            engine: .cef, domain: cookie.domain, path: cookie.path, name: cookie.name,
            expires: cookie.expires, httpOnly: cookie.httpOnly, secure: cookie.secure,
            sameSite: cookie.sameSite)
    }
}
