import Foundation
import WebKit

/// Cookie and site-storage operations on a profile's WebKit data store.
///
/// A profile's store is `WKWebsiteDataStore(forIdentifier:)`, which exists
/// only from macOS 14. Before that every profile shares WebKit's one default
/// store, so clearing "one profile's" data would clear everyone's; the
/// operations refuse rather than do that.
extension WebKitEngine {
    private static let unavailableReason = "WebKit keeps every profile's data in one store on this version of macOS, so it can't be cleared for one profile"

    static func listCookies(profileId: String, completion: @escaping (Result<[EngineCookie], EngineSiteDataError>) -> Void) {
        guard #available(macOS 14.0, *) else {
            return completion(.failure(.unavailable(unavailableReason)))
        }
        let store = profileStore(profileId)
        store.httpCookieStore.getAllCookies { cookies in
            // The store is held until the answer: dropped, it answers empty.
            withExtendedLifetime(store) { completion(.success(cookies.map(engineCookie))) }
        }
    }

    static func deleteCookies(profileId: String, scope: SiteDataScope, completion: @escaping (Result<[EngineCookie], EngineSiteDataError>) -> Void) {
        guard #available(macOS 14.0, *) else {
            return completion(.failure(.unavailable(unavailableReason)))
        }
        // Held until every deletion has answered: a data store released
        // mid-operation answers empty and drops the work.
        let store = profileStore(profileId)
        let cookieStore = store.httpCookieStore
        cookieStore.getAllCookies { cookies in
            let matching = cookies.filter { scope.matchesCookie(domain: $0.domain, name: $0.name) }
            guard !matching.isEmpty else {
                return withExtendedLifetime(store) { completion(.success([])) }
            }
            var remaining = matching.count
            for cookie in matching {
                cookieStore.delete(cookie) {
                    remaining -= 1
                    if remaining == 0 {
                        withExtendedLifetime(store) { completion(.success(matching.map(engineCookie))) }
                    }
                }
            }
        }
    }

    static func clearSiteStorage(profileId: String, scope: SiteDataScope, completion: @escaping (EngineSiteDataReport) -> Void) {
        guard #available(macOS 14.0, *) else {
            return completion(EngineSiteDataReport(engine: .webkit, cleared: [], notCleared: [("storage", unavailableReason)], failed: true))
        }
        let store = profileStore(profileId)
        let types = WKWebsiteDataStore.allWebsiteDataTypes().subtracting([WKWebsiteDataTypeCookies])
        store.fetchDataRecords(ofTypes: types) { records in
            let matching = records.filter { scope.matchesSite($0.displayName) }
            guard !matching.isEmpty else {
                return withExtendedLifetime(store) { completion(EngineSiteDataReport(engine: .webkit, cleared: [], notCleared: [])) }
            }
            var report = EngineSiteDataReport(engine: .webkit, cleared: [], notCleared: [])
            var remaining = matching.count
            for record in matching {
                let recordTypes = record.dataTypes.intersection(types)
                store.removeData(ofTypes: recordTypes, for: [record]) {
                    let names = recordTypes.map(humanName).sorted().joined(separator: ", ")
                    report.cleared.append("\(record.displayName): \(names) (WebKit clears the whole site, not one host)")
                    remaining -= 1
                    if remaining == 0 {
                        report.cleared.sort()
                        withExtendedLifetime(store) { completion(report) }
                    }
                }
            }
        }
    }

    // Callers have already checked the OS, so the store exists as an ordinary
    // property here.
    @available(macOS 14.0, *)
    private static func profileStore(_ profileId: String) -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: ProfileDataStoreKey.identifier(forProfileId: profileId))
    }

    private static func engineCookie(_ cookie: HTTPCookie) -> EngineCookie {
        let sameSite: String?
        switch cookie.sameSitePolicy {
        case .some(.sameSiteLax): sameSite = "lax"
        case .some(.sameSiteStrict): sameSite = "strict"
        default: sameSite = nil
        }
        return EngineCookie(
            engine: .webkit, domain: cookie.domain, path: cookie.path, name: cookie.name,
            expires: cookie.expiresDate, httpOnly: cookie.isHTTPOnly, secure: cookie.isSecure,
            sameSite: sameSite)
    }

    // Only reached with a per-profile store, which is macOS 14; the file
    // system type needs 13.
    @available(macOS 14.0, *)
    private static func humanName(_ type: String) -> String {
        switch type {
        case WKWebsiteDataTypeDiskCache: return "disk cache"
        case WKWebsiteDataTypeMemoryCache: return "memory cache"
        case WKWebsiteDataTypeOfflineWebApplicationCache: return "offline application cache"
        case WKWebsiteDataTypeLocalStorage: return "local storage"
        case WKWebsiteDataTypeSessionStorage: return "session storage"
        case WKWebsiteDataTypeIndexedDBDatabases: return "IndexedDB"
        case WKWebsiteDataTypeWebSQLDatabases: return "WebSQL"
        case WKWebsiteDataTypeServiceWorkerRegistrations: return "service workers"
        case WKWebsiteDataTypeFetchCache: return "fetch cache"
        case WKWebsiteDataTypeFileSystem: return "file system"
        default: return type.replacingOccurrences(of: "WKWebsiteDataType", with: "")
        }
    }
}
