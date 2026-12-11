import AppKit

/// Both rendering engines, running side by side in this one process, and
/// the only way anything outside Engine/ reaches either.
///
/// Why one process can hold both: CEF here is an external-pump embedder.
/// `BRWMessagePump` drives `CefDoMessageLoopWork()` from main-queue blocks
/// and run-loop timers on the ordinary main run loop, and WKWebView is an
/// in-process NSView whose web content, networking and GPU work live in
/// WebKit's own XPC processes and reach the UI process through the same
/// run loop. Neither replaces the other's loop, and neither cares which
/// NSApplication subclass is running. What must be shared is decided here:
///
/// - `NSApp` is CEF's `BRWApplication`, always. CEF needs it installed
///   before anything touches `NSApplication.shared`; WebKit needs no
///   subclass at all and runs under it unchanged.
/// - Quitting is CEF's: `-[BRWApplication terminate:]` closes every window
///   (WebKit tabs included) through the window close handler, waits for
///   CEF's browsers to finish closing, posts AppKit's
///   `willTerminateNotification` itself, then exits. WebKit's own quit hook
///   (which closes windows from that notification) is not registered: the
///   windows are already closed by then.
/// - Every process-wide setting (downloads folder, blocking lists, threat
///   lists, background-tab policy) goes to both engines.
/// - Extensions have one install list, WebKit's. Chromium runs the same
///   list in CEF tabs (`CEFExtensionRuntime`), and `extensions` covers both.
enum Engines {
    static func engine(_ choice: EngineChoice) -> BrowserEngine.Type {
        switch choice {
        case .cef: return CEFEngine.self
        case .webkit: return WebKitEngine.self
        }
    }

    /// What `choice` can do. Read at the point of use: a capability may
    /// only become known at runtime.
    static func capabilities(for choice: EngineChoice) -> EngineCapabilities {
        engine(choice).capabilities
    }

    /// Whether either engine can do something, for process-wide UI (a menu
    /// that only makes sense if some tab could use it).
    static func anyEngine(_ capability: (EngineCapabilities) -> Bool) -> Bool {
        EngineChoice.allCases.contains { capability(capabilities(for: $0)) }
    }

    /// Must run before anything touches NSApplication.shared.
    static func bootstrapApplication() {
        CEFEngine.bootstrapApplication()
    }

    /// Both or nothing: a tab of either engine can open at any time.
    static func initialize(profilesRootPath: String) -> Bool {
        EngineChoice.allCases.allSatisfy { engine($0).initialize(profilesRootPath: profilesRootPath) }
    }

    static func createTab(engine choice: EngineChoice, profileName: String, profileId: String, hostView: NSView, initialURL: String, runsExtensions: Bool) -> EngineTab {
        engine(choice).createTab(profileName: profileName, profileId: profileId, hostView: hostView, initialURL: initialURL, runsExtensions: runsExtensions)
    }

    static func createPrivateTab(engine choice: EngineChoice, hostView: NSView, initialURL: String) -> EngineTab {
        engine(choice).createPrivateTab(hostView: hostView, initialURL: initialURL)
    }

    /// CEF owns quitting -- see the type's doc comment.
    static func setWindowCloseHandler(_ handler: @escaping () -> Void) {
        CEFEngine.setWindowCloseHandler(handler)
    }

    static var isTerminating: Bool { CEFEngine.isTerminating }

    static func setVisualLookUpAvailable(_ available: Bool) {
        EngineChoice.allCases.forEach { engine($0).setVisualLookUpAvailable(available) }
    }

    static func setBackgroundTabPolicy(_ policy: BackgroundTabPolicy) {
        EngineChoice.allCases.forEach { engine($0).setBackgroundTabPolicy(policy) }
    }

    static func setDownloadDirectory(_ path: String) {
        EngineChoice.allCases.forEach { engine($0).setDownloadDirectory(path) }
    }

    static func updateContentBlocking(domains: [String], profileSettings: [String: EngineProfileBlockingSettings]) {
        EngineChoice.allCases.forEach { engine($0).updateContentBlocking(domains: domains, profileSettings: profileSettings) }
    }

    static func setThreatInterstitialBuilder(_ builder: @escaping (_ host: String, _ originalURL: String) -> String) {
        EngineChoice.allCases.forEach { engine($0).setThreatInterstitialBuilder(builder) }
    }

    static func updateThreatBlocking(domains: [String], profileSettings: [String: EngineProfileThreatSettings]) {
        EngineChoice.allCases.forEach { engine($0).updateThreatBlocking(domains: domains, profileSettings: profileSettings) }
    }

    /// The one extension system, where this OS has it: the engine that owns
    /// the install list, with every engine that runs the same list beside it
    /// (see CombinedExtensionManager).
    static var extensions: EngineExtensionManager? {
        CombinedExtensionManager.wrapping(EngineChoice.allCases.lazy.compactMap { engine($0).extensions }.first)
    }

    /// Where each profile's extension install list and packages live (see
    /// ExtensionsCoordinator.storageDirectory). Before `initialize`: an
    /// engine that runs the install list reads it before it starts.
    static func setExtensionStorageDirectory(_ directory: @escaping (String) -> URL?) {
        EngineChoice.allCases.forEach { engine($0).extensionRuntime?.setStorageDirectory(directory) }
    }

    /// Whether engines that run another engine's install list run it at all
    /// in this session. Before `initialize`; fixed until the app quits.
    static func setFollowerExtensionRuntimesTurnedOn(_ on: Bool) {
        EngineChoice.allCases.forEach { engine($0).extensionRuntime?.setTurnedOn(on) }
    }

    /// The same switch as the next launch will read it, for what an install
    /// consent says about those engines.
    static func setFollowerExtensionRuntimesNextLaunch(_ isOn: @escaping () -> Bool) {
        EngineChoice.allCases.forEach { engine($0).extensionRuntime?.setNextLaunchSetting(isOn) }
    }

    /// Whether every tab of `engine` in the profile runs the profile's
    /// extensions in this session, with no way to keep a single tab out.
    /// A page that must not meet them (an agent's) cannot open there.
    static func extensionsReachEveryTab(engine: EngineChoice, profileId: String) -> Bool {
        (extensions as? CombinedExtensionManager)?.extensionsReachEveryTab(engine: engine, profileId: profileId) ?? false
    }

    // MARK: Site data

    /// Cookies from every engine that holds some for the profile, plus the
    /// engines that could not say. One engine's failure never hides the
    /// other's cookies.
    static func listCookies(profileId: String, completion: @escaping (EnginesCookieResult) -> Void) {
        gatherCookies(completion: completion) { choice, done in
            engine(choice).listCookies(profileId: profileId, completion: done)
        }
    }

    /// Deletes the profile's cookies `scope` covers in every engine and
    /// reports the ones deleted.
    static func deleteCookies(profileId: String, scope: SiteDataScope, completion: @escaping (EnginesCookieResult) -> Void) {
        gatherCookies(completion: completion) { choice, done in
            engine(choice).deleteCookies(profileId: profileId, scope: scope, completion: done)
        }
    }

    /// Clears the profile's non-cookie storage for `scope` in every engine,
    /// one report per engine.
    static func clearSiteStorage(profileId: String, scope: SiteDataScope, completion: @escaping ([EngineSiteDataReport]) -> Void) {
        var reports: [EngineChoice: EngineSiteDataReport] = [:]
        let choices = EngineChoice.allCases
        for choice in choices {
            engine(choice).clearSiteStorage(profileId: profileId, scope: scope) { report in
                reports[choice] = report
                if reports.count == choices.count {
                    completion(choices.compactMap { reports[$0] })
                }
            }
        }
    }

    private static func gatherCookies(
        completion: @escaping (EnginesCookieResult) -> Void,
        run: (EngineChoice, @escaping (Result<[EngineCookie], EngineSiteDataError>) -> Void) -> Void
    ) {
        var outcomes: [EngineChoice: Result<[EngineCookie], EngineSiteDataError>] = [:]
        let choices = EngineChoice.allCases
        for choice in choices {
            run(choice) { outcome in
                outcomes[choice] = outcome
                guard outcomes.count == choices.count else { return }
                var merged = EnginesCookieResult(cookies: [], failures: [])
                for choice in choices {
                    switch outcomes[choice] {
                    case .success(let cookies):
                        merged.cookies.append(contentsOf: cookies)
                    case .failure(.unavailable(let reason)):
                        merged.failures.append((engine: choice, reason: reason))
                    case nil:
                        break
                    }
                }
                completion(merged)
            }
        }
    }
}

/// Cookies from every engine, and the engines that could not report.
struct EnginesCookieResult {
    var cookies: [EngineCookie]
    var failures: [(engine: EngineChoice, reason: String)]
}
