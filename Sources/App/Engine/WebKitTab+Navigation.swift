import AppKit
import WebKit

/// Per-tab bookkeeping the navigation delegate needs across callbacks.
/// A class held by WebKitTab (extensions can't add stored properties), so
/// this file owns every field it reads and writes.
final class WebKitNavigationState {
    /// Bumped at every provisional start, so an async step that began for
    /// one navigation (the favicon read in didFinish) can tell it has been
    /// superseded by the next one.
    var generation = 0

    /// A main-frame navigation has started and not yet committed or failed.
    var isProvisional = false

    /// The navigation that loads our own error/crash page. Its commit and
    /// finish are not a visit: the page is ours, not the site's.
    var errorPageNavigation: WKNavigation?

    /// The real URL behind the error page currently on screen, so reload()
    /// retries the site instead of re-rendering the error HTML.
    var failedURL: URL?

    /// The last main-frame response's status, or why the document never
    /// came (WebKitTab.mainDocumentLoad).
    var mainDocumentLoad: EngineMainDocumentLoad?

    /// When the last automatic reload after a content-process crash
    /// happened. A second crash soon after shows the crash page instead of
    /// looping.
    var lastCrashReload: Date?

    /// The navigation loading the threat interstitial, and the URL it
    /// guards, until it commits.
    var pendingThreatInterstitial: (navigation: WKNavigation, guardedURL: String)?

    /// History entries showing the threat interstitial, each mapped to the
    /// exact URL it is warning about. Keyed by entry rather than by URL,
    /// because a page can put any URL it likes on screen but cannot make its
    /// own entry one we loaded as a warning. An entry's guarded URL is
    /// removed once its continue link is used, as CEF's
    /// BRWThreatListConsumeContinue does.
    let threatInterstitialGuards = NSMapTable<WKBackForwardListItem, NSString>.weakToStrongObjects()

    /// Leaf fingerprints this tab accepted only because of a user's
    /// certificate exception, so securityStatus() can still report them as
    /// not valid.
    var certificatesAcceptedByException: Set<String> = []

    /// The certificate failure behind the error page on screen, so its
    /// "Visit Anyway" link can only ever ask about that one certificate.
    var certificateFailure: EngineCertificateFailure?

    /// An "Open in another app?" sheet is up for this tab.
    var externalAppPromptShowing = false
    /// The user said Cancel to one; the page gets no more until it commits
    /// a new navigation, so a page looping on the redirect can't keep asking.
    var externalAppPromptsSuppressed = false
}

extension WebKitTab: WKNavigationDelegate {
    // MARK: - Policy

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        recordExternalSchemeDiagnostic("decidePolicyFor", [
            "scheme": navigationAction.request.url?.scheme ?? "nil",
            "url": navigationAction.request.url?.absoluteString ?? "nil",
            "navigationType": navigationAction.navigationType.rawValue,
            "isMainFrame": navigationAction.targetFrame?.isMainFrame ?? false,
            "hasTargetFrame": navigationAction.targetFrame != nil,
            "external": navigationAction.request.url.map(Self.isExternalScheme) ?? false,
            "userClick": Self.isUserClick(navigationAction),
            "hasWindow": webView.window != nil,
            "attachedSheet": webView.window?.attachedSheet != nil,
        ])
        if let url = navigationAction.request.url, Self.isExternalScheme(url) {
            decisionHandler(.cancel)
            openExternally(url, navigationAction: navigationAction)
            return
        }
        // target="_blank"/window.open() -- see
        // webView(_:createWebViewWith:for:windowFeatures:) for the matching
        // new-tab signal. The threat-warning check only applies to top-level
        // main-frame navigations, matching
        // BRWClientHandler::OnBeforeResourceLoad's own scope for this feature.
        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url, let host = url.host,
           WebKitEngine.shouldWarn(host: host, profileName: profileName),
           let dataURLString = WebKitEngine.interstitialDataURL(host: host, originalURL: url.absoluteString),
           let dataURL = URL(string: dataURLString) {
            decisionHandler(.cancel)
            if let navigation = webView.load(URLRequest(url: dataURL)) {
                navigationState.pendingThreatInterstitial = (navigation, url.absoluteString)
            }
            return
        }
        // Cmd/Cmd+Shift/Shift/middle-click on an ordinary <a href> -- the
        // WebKit counterpart of BRWClientHandler::OnOpenURLFromTab. WebKit
        // (unlike Blink) doesn't resolve these into a disposition itself, but
        // WKNavigationAction does carry the originating event's own modifiers
        // and button, so this stays race-free (no live keyboard-state query)
        // and still respects a page's own preventDefault(), which suppresses
        // the navigation before this is ever consulted.
        if let disposition = Self.clickDisposition(for: navigationAction),
           let url = navigationAction.request.url {
            decisionHandler(.cancel)
            // The new tab is loaded by the browser, which the engine's own
            // limits on page-initiated data:/file: navigations don't cover.
            guard PopupTargetPolicy.isAllowed(targetURL: url.absoluteString, openerOrigin: Self.sourceOrigin(of: navigationAction)) else {
                NSLog("Browser: refused a new tab for %@", Self.schemeForLog(url.absoluteString))
                return
            }
            delegate?.engineTabDidRequestNewTab(url: url.absoluteString, disposition: disposition)
            return
        }
        if let url = navigationAction.request.url, url.host == WebKitErrorPage.certificateExceptionHost {
            decisionHandler(.cancel)
            requestCertificateException(navigationAction: navigationAction)
            return
        }
        if let url = navigationAction.request.url,
           let originalURL = ThreatWarningLink.originalURL(fromContinueLink: url.absoluteString) {
            decisionHandler(.cancel)
            continueToThreatenedSite(originalURL, navigationAction: navigationAction)
            return
        }
        // Asked again for each server redirect, so a hop onto a site the tab
        // will show in the other engine stops here too, before it is sent.
        if navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url?.absoluteString,
           delegate?.engineTabShouldStartMainFrameNavigation(url) == false {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// The interstitial's "Continue anyway" link, the WebKit counterpart of
    /// BRWClientHandler::OnBeforeResourceLoad's interception of the same
    /// marker URL. Any page can link to the marker, so a bypass is recorded
    /// only for a main-frame navigation away from a page this tab loaded as
    /// the interstitial, only for exactly the URL that interstitial was
    /// guarding, only once, and only for an http(s) target. Anything else --
    /// an iframe, a link on an ordinary page, a doctored `url=` -- is
    /// cancelled and records nothing, so no site can switch off the warning
    /// for itself or another. The bypass lasts for the rest of the session,
    /// per profile, and covers the host and its subdomains, as on CEF.
    private func continueToThreatenedSite(_ originalURL: String, navigationAction: WKNavigationAction) {
        guard navigationAction.targetFrame?.isMainFrame == true,
              let currentItem = webView.backForwardList.currentItem,
              let guardedURL = navigationState.threatInterstitialGuards.object(forKey: currentItem) as String?,
              guardedURL == originalURL,
              let target = URL(string: originalURL),
              let scheme = target.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = target.host, !host.isEmpty else {
            NSLog("Browser: ignored a threat-warning continue link outside the warning page")
            return
        }
        navigationState.threatInterstitialGuards.removeObject(forKey: currentItem)
        WebKitEngine.addThreatSessionBypass(host: host, profileName: profileName)
        loadURL(originalURL)
    }

    /// The error page's "Visit Anyway…" link. Any page can link to the
    /// marker host, so it does something only as a clicked main-frame link
    /// on this tab's own certificate error page, and even then it only asks
    /// the user: nothing is trusted without their answer.
    private func requestCertificateException(navigationAction: WKNavigationAction) {
        guard navigationAction.targetFrame?.isMainFrame == true,
              navigationAction.navigationType == .linkActivated,
              let failure = navigationState.certificateFailure,
              let failedURL = navigationState.failedURL,
              failedURL.absoluteString == failure.url,
              webView.url == failedURL else {
            NSLog("Browser: ignored a certificate-exception link outside the certificate error page")
            return
        }
        delegate?.engineTabDidRequestCertificateException()
    }

    /// The standard macOS link-click modifier overrides, or nil for an
    /// ordinary click that should just navigate in place.
    static func clickDisposition(for navigationAction: WKNavigationAction) -> EngineWindowOpenDisposition? {
        clickDisposition(navigationType: navigationAction.navigationType,
                         buttonNumber: navigationAction.buttonNumber,
                         modifierFlags: navigationAction.modifierFlags)
    }

    static func clickDisposition(navigationType: WKNavigationType, buttonNumber: Int,
                                 modifierFlags: NSEvent.ModifierFlags) -> EngineWindowOpenDisposition? {
        guard navigationType == .linkActivated else { return nil }
        // WebKit reports a button mask in WKNavigationAction.buttonNumber.
        // AppKit's middle button index is 2, so its mask is 1 << 2.
        if buttonNumber == (1 << 2) { return .backgroundTab }
        let modifiers = modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers.contains(.command) { return modifiers.contains(.shift) ? .foregroundTab : .backgroundTab }
        if modifiers.contains(.shift) { return .newWindow }
        return nil
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if navigationResponse.isForMainFrame, let url = navigationResponse.response.url {
            if let http = navigationResponse.response as? HTTPURLResponse {
                navigationState.mainDocumentLoad = EngineMainDocumentLoad(url: url.absoluteString, httpStatus: http.statusCode)
            } else if url.scheme != "http", url.scheme != "https" {
                // An http(s) URL with no HTTP response is our own error page
                // (loadHTMLString at the failed URL), which must not replace
                // the failure it explains.
                navigationState.mainDocumentLoad = EngineMainDocumentLoad(url: url.absoluteString, httpStatus: nil)
            }
        }
        if let status = WebKitDownloadPolicy.undisplayableErrorStatus(navigationResponse),
           let url = navigationResponse.response.url {
            decisionHandler(.cancel)
            // After the cancel has run, so it cannot cancel the error page too.
            DispatchQueue.main.async { [weak self] in
                self?.showErrorPage(WebKitErrorPage.httpError(status: status, url: url), for: url)
            }
            return
        }
        decisionHandler(WebKitDownloadPolicy.shouldDownload(navigationResponse) ? .download : .allow)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    // MARK: - Navigation lifecycle
    //
    // CEF's order, which this reproduces: OnBeforeBrowse (will-start) ->
    // OnLoadingProgressChange (repeatedly) -> OnLoadStart (document start)
    // -> OnFaviconURLChange -> OnLoadEnd (commit, i.e. "visited").

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationState.generation += 1
        navigationState.isProvisional = true
        delegate?.engineTabDidChangeSecurityState()
        guard let url = webView.url?.absoluteString else { return }
        delegate?.engineTabWillStartMainFrameNavigation(url)
    }

    /// CEF's OnBeforeBrowse runs again for every redirect hop, so the
    /// optimistic omnibox text follows the redirect there too.
    func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        guard let url = webView.url?.absoluteString else { return }
        delegate?.engineTabWillStartMainFrameNavigation(url)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        navigationState.isProvisional = false
        delegate?.engineTabDidChangeSecurityState()
        if let pending = navigationState.pendingThreatInterstitial, navigation === pending.navigation {
            navigationState.pendingThreatInterstitial = nil
            if let item = webView.backForwardList.currentItem {
                navigationState.threatInterstitialGuards.setObject(pending.guardedURL as NSString, forKey: item)
            }
        }
        if navigation !== navigationState.errorPageNavigation {
            navigationState.failedURL = nil
            navigationState.certificateFailure = nil
        }
        navigationState.externalAppPromptsSuppressed = false
        // CEF's OnLoadStart, which fires after commit but before the new
        // document's own scripts run. didCommit is the closest WebKit hook:
        // the response has started arriving and the old document is gone,
        // but nothing guarantees the page's inline scripts haven't run yet.
        // A script that truly must win that race belongs in a WKUserScript
        // at .atDocumentStart instead.
        delegate?.engineTabDidStartMainFrameLoad()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        if navigation === navigationState.errorPageNavigation {
            navigationState.errorPageNavigation = nil
            return
        }
        reportFinishedNavigation()
    }

    /// The document committed and then failed part-way (a dropped
    /// connection mid-page). What arrived is on screen, so it still counts
    /// as a visit -- CEF's OnLoadEnd fires for a main frame that committed
    /// whether or not it completed. A cancel is different: it means a newer
    /// navigation replaced this one, and that one gets its own report.
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        if navigation === navigationState.errorPageNavigation {
            navigationState.errorPageNavigation = nil
            return
        }
        NSLog("Browser: WebKit load failed after commit for %@: %@", webView.url?.absoluteString ?? "(nil)", error.localizedDescription)
        guard !Self.isBenignNavigationError(error) else { return }
        reportFinishedNavigation()
    }

    /// The navigation never committed: DNS, offline, refused connection,
    /// TLS failure. Without this the tab keeps showing the previous page (or
    /// stays blank) with nothing explaining why.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        navigationState.isProvisional = false
        delegate?.engineTabDidChangeSecurityState()
        if navigation === navigationState.errorPageNavigation {
            navigationState.errorPageNavigation = nil
            return
        }
        let failingURL = Self.failingURL(of: error) ?? webView.url
        recordExternalSchemeDiagnostic("didFailProvisionalNavigation", [
            "url": failingURL?.absoluteString ?? "nil",
            "domain": (error as NSError).domain, "code": (error as NSError).code,
            "description": error.localizedDescription,
        ])
        NSLog("Browser: WebKit load failed for %@: %@ (%@ %d)", failingURL?.absoluteString ?? "(nil)",
              error.localizedDescription, (error as NSError).domain, (error as NSError).code)
        guard !Self.isBenignNavigationError(error), let failingURL else { return }
        navigationState.mainDocumentLoad = EngineMainDocumentLoad(
            url: failingURL.absoluteString, httpStatus: nil,
            error: "\(error.localizedDescription) (\((error as NSError).domain) \((error as NSError).code))")
        let failure = certificateFailure(from: error as NSError, url: failingURL)
        let page = WebKitErrorPage.loadFailure(error: error as NSError, url: failingURL,
                                               offersCertificateException: failure != nil)
        showErrorPage(page, for: failingURL)
        navigationState.certificateFailure = failure
        if let failure { delegate?.engineTabDidRefuseCertificate(failure) }
    }

    /// The renderer process died (a crash, or the OS reclaiming memory).
    /// Reload once automatically, the way Safari does; a second death soon
    /// after shows a page explaining it instead of crash-looping.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        let url = webView.url
        NSLog("Browser: WebKit web content process terminated for %@", url?.absoluteString ?? "(nil)")
        NotificationCenter.default.post(name: .engineTabContentProcessDidTerminate, object: self)
        let now = Date()
        if let last = navigationState.lastCrashReload, now.timeIntervalSince(last) < 30 {
            guard let url, url.scheme == "http" || url.scheme == "https" else { return }
            showErrorPage(WebKitErrorPage.processCrashed(url: url), for: url)
            return
        }
        navigationState.lastCrashReload = now
        webView.reload()
    }

    /// Reads the page's declared icons, reports the chosen one, then reports
    /// the visit -- the same order CEF delivers OnFaviconURLChange and
    /// OnLoadEnd in, which matters: FaviconLoader caches by host, so a hint
    /// that arrives after the first fetch is ignored.
    private func reportFinishedNavigation() {
        let generation = navigationState.generation
        webView.evaluateJavaScript(Self.faviconCandidatesScript) { [weak self] result, _ in
            guard let self, self.navigationState.generation == generation,
                  let url = self.webView.url?.absoluteString else { return }
            let candidates = (result as? [[String: Any]] ?? []).compactMap(FaviconCandidate.init)
            self.delegate?.engineTabDidChangeFaviconURL(FaviconCandidate.best(of: candidates))
            self.delegate?.engineTabDidCommitNavigation(url)
        }
    }

    // MARK: - Error pages

    /// Loaded with the failing URL as its base, so the omnibox, the tab and
    /// Try Again all keep pointing at the address the user asked for.
    var mainDocumentLoad: EngineMainDocumentLoad? { navigationState.mainDocumentLoad }

    private func showErrorPage(_ html: String, for url: URL) {
        navigationState.failedURL = url
        navigationState.errorPageNavigation = webView.loadHTMLString(html, baseURL: url)
    }

    /// Called from reload(): on an error page, retry the real address rather
    /// than re-rendering the error HTML. Returns false when there is
    /// nothing to retry and an ordinary reload should happen.
    func retryFailedNavigationIfShowingErrorPage() -> Bool {
        guard let failedURL = navigationState.failedURL, webView.url == failedURL else { return false }
        navigationState.failedURL = nil
        loadURL(failedURL.absoluteString)
        return true
    }

    /// Cancellations are routine (a newer navigation replaced this one, or
    /// the user pressed Stop). WebKit's "frame load interrupted" is its own
    /// cancel for a navigation turned into a download or cancelled by
    /// policy, and "plug-in handled load" means something else took it over.
    static func isBenignNavigationError(_ error: Error) -> Bool {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return true }
        if error.domain == "WebKitErrorDomain", error.code == 102 || error.code == 204 { return true }
        return false
    }

    private static func failingURL(of error: Error) -> URL? {
        let userInfo = (error as NSError).userInfo
        if let url = userInfo[NSURLErrorFailingURLErrorKey] as? URL { return url }
        if let string = userInfo[NSURLErrorFailingURLStringErrorKey] as? String { return URL(string: string) }
        return nil
    }

    // MARK: - External schemes

    /// Schemes the web view renders itself. Anything else (mailto:, tel:,
    /// zoommtg:, slack:, ...) belongs to another app. The app has no custom
    /// internal scheme of its own: the start page and the threat
    /// interstitial are data: URLs. An extension's own pages are served
    /// from chrome-extension: (see WebKitExtensionManager.pageScheme).
    private static let webSchemes: Set<String> = ["http", "https", "file", "about", "data", "blob", "javascript", "chrome-extension"]

    static func isExternalScheme(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        return !webSchemes.contains(scheme)
    }

    /// ExternalSchemePolicy decides: a clicked mailto:/tel: link opens
    /// straight away, every other app is asked about first (Zoom's and
    /// Teams' join pages redirecting themselves included), and a subframe
    /// nobody clicked in can't launch apps or spam prompts.
    private func openExternally(_ url: URL, navigationAction: WKNavigationAction) {
        recordExternalSchemeDiagnostic("openExternally", [
            "url": url.absoluteString,
            "app": NSWorkspace.shared.urlForApplication(toOpen: url)?.path ?? "none",
            "suppressed": navigationState.externalAppPromptsSuppressed,
            "showing": navigationState.externalAppPromptShowing,
        ])
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            NSLog("Browser: no application to open %@", url.scheme ?? "")
            return
        }
        let decision = ExternalSchemePolicy.decide(
            scheme: url.scheme ?? "",
            userClicked: Self.isUserClick(navigationAction),
            isMainFrame: Self.isMainFrameNavigation(navigationAction))
        recordExternalSchemeDiagnostic("decision", ["url": url.absoluteString, "decision": String(describing: decision)])
        switch decision {
        case .ignore:
            NSLog("Browser: ignored a subframe's unclicked link to %@", url.scheme ?? "")
        case .openDirectly:
            NSWorkspace.shared.open(url)
        case .askFirst:
            // Only as a sheet on the tab's own window, one at a time, and not
            // again after a Cancel. A background tab has no window, and the
            // app-modal fallback would block the whole app for a page the
            // user can't even see.
            guard let window = webView.window else {
                NSLog("Browser: ignored a background tab's link to %@", url.scheme ?? "")
                return
            }
            guard !navigationState.externalAppPromptsSuppressed else {
                NSLog("Browser: not asking again about %@ after a Cancel", url.scheme ?? "")
                return
            }
            guard !navigationState.externalAppPromptShowing else {
                NSLog("Browser: already asking about another app; dropped a link to %@", url.scheme ?? "")
                return
            }
            navigationState.externalAppPromptShowing = true
            let site = Self.requestingHost(of: navigationAction) ?? webView.url?.host ?? "This page"
            askToOpen(url, in: appURL, site: site, window: window)
        }
    }

    /// Puts up the "Open in another app?" sheet, once the window has no other
    /// sheet on it. Another sheet is often why the request is here at all: a
    /// sign-in page hands its code to the app the instant the passkey panel
    /// returns, while that panel is still attached. Dropping the request then
    /// leaves the page waiting for an app that was never told, so this waits
    /// for the sheet to end instead. `externalAppPromptShowing` stays set the
    /// whole time, so one request is in flight for the tab, waiting or shown.
    private func askToOpen(_ url: URL, in appURL: URL, site: String, window: NSWindow) {
        if window.attachedSheet != nil {
            NSLog("Browser: waiting for a sheet to close before asking to open %@", url.scheme ?? "")
            var tokens: [NSObjectProtocol] = []
            let stopObserving = {
                tokens.forEach(NotificationCenter.default.removeObserver)
                tokens.removeAll()
            }
            tokens.append(NotificationCenter.default.addObserver(
                forName: NSWindow.didEndSheetNotification, object: window, queue: .main
            ) { [weak self] _ in
                stopObserving()
                guard let self else { return }
                self.askToOpen(url, in: appURL, site: site, window: window)
            })
            tokens.append(NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                stopObserving()
                self?.navigationState.externalAppPromptShowing = false
            })
            return
        }
        let appName = FileManager.default.displayName(atPath: appURL.path)
        let alert = NSAlert()
        alert.messageText = "Open \u{201C}\(appName)\u{201D}?"
        alert.informativeText = "\(site) wants to open a link in \(appName)."
        alert.addButton(withTitle: "Open")
        alert.addButton(withTitle: "Cancel")
        recordExternalSchemeDiagnostic("presentSheet", ["url": url.absoluteString, "windowVisible": window.isVisible])
        alert.beginSheetModal(for: window) { [weak self] response in
            self?.recordExternalSchemeDiagnostic("sheetResponse", ["url": url.absoluteString, "response": response.rawValue])
            self?.navigationState.externalAppPromptShowing = false
            if response == .alertFirstButtonReturn {
                NSWorkspace.shared.open(url)
            } else {
                self?.navigationState.externalAppPromptsSuppressed = true
            }
        }
    }

    /// A click on a link or a form's submit button, as the engine saw it.
    /// WebKit reports a script's `a.click()` or `form.submit()` the same
    /// way, so where the private `_isUserInitiated` (WebKit's own
    /// user-gesture flag) is present it must also agree; without it, the
    /// navigation type alone is the best there is. A server redirect keeps
    /// the click's type and gesture, but the redirect's target was chosen by
    /// the server, not the user, so the private `_isRedirect` rules it out.
    static func isUserClick(_ navigationAction: WKNavigationAction) -> Bool {
        switch navigationAction.navigationType {
        case .linkActivated, .formSubmitted: break
        default: return false
        }
        if privateFlag("_isRedirect", of: navigationAction) == true { return false }
        return privateFlag("_isUserInitiated", of: navigationAction) ?? true
    }

    /// A private boolean on WKNavigationAction, or nil when this WebKit
    /// doesn't have it.
    private static func privateFlag(_ name: String, of navigationAction: WKNavigationAction) -> Bool? {
        guard navigationAction.responds(to: NSSelectorFromString(name)) else { return nil }
        return (navigationAction.value(forKey: name) as? Bool) ?? false
    }

    /// The host of the frame that asked -- an iframe's own, not the page
    /// around it, so the prompt names who is really asking.
    static func requestingHost(of navigationAction: WKNavigationAction) -> String? {
        guard let source = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo else { return nil }
        let host = source.securityOrigin.host
        return host.isEmpty ? nil : host
    }

    /// Both the frame asking and the frame being navigated are the top
    /// frame -- an iframe navigating the top page doesn't count.
    static func isMainFrameNavigation(_ navigationAction: WKNavigationAction) -> Bool {
        guard navigationAction.targetFrame?.isMainFrame != false else { return false }
        guard let source = navigationAction.value(forKey: "sourceFrame") as? WKFrameInfo else { return true }
        return source.isMainFrame
    }

    // MARK: - Certificates

    /// A refused certificate the user could trust: a TLS trust failure whose
    /// error carries the server's chain. A client-certificate error is not
    /// one, since no exception can fix it.
    private func certificateFailure(from error: NSError, url: URL) -> EngineCertificateFailure? {
        guard error.domain == NSURLErrorDomain,
              [NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate,
               NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid,
               NSURLErrorSecureConnectionFailed].contains(error.code),
              url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased(), !host.isEmpty,
              let value = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
              CFGetTypeID(value as CFTypeRef) == SecTrustGetTypeID()
        else { return nil }
        let trust = value as! SecTrust
        guard let fingerprint = Self.leafFingerprint(trust) else { return nil }
        return EngineCertificateFailure(url: url.absoluteString, host: host, fingerprint: fingerprint, serverTrust: trust)
    }

    static func leafFingerprint(_ trust: SecTrust) -> String? {
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return nil }
        return CertificateExceptions.fingerprint(ofDER: SecCertificateCopyData(leaf) as Data)
    }

    /// Accepts a server's certificate only when the delegate trusts it: the
    /// user trusted that exact certificate for that host, or an agent page
    /// named the host and it is this machine. Everything else takes WebKit's
    /// default handling, which refuses an untrusted certificate.
    ///
    /// WebKit asks for every connection, valid certificates too. One the
    /// system trusts also takes the default handling, so a page is never
    /// reported as loaded past a certificate error it did not have.
    private func handleServerTrust(_ challenge: URLAuthenticationChallenge,
                                   completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let host = challenge.protectionSpace.host.lowercased()
        guard let trust = challenge.protectionSpace.serverTrust,
              let fingerprint = Self.leafFingerprint(trust),
              delegate?.engineTabShouldTrustCertificate(host: host, fingerprint: fingerprint) == true
        else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let systemTrusts = SecTrustEvaluateWithError(trust, nil)
            DispatchQueue.main.async { [weak self] in
                guard let self, !systemTrusts else { return completionHandler(.performDefaultHandling, nil) }
                self.navigationState.certificatesAcceptedByException.insert(fingerprint)
                completionHandler(.useCredential, URLCredential(trust: trust))
            }
        }
    }

    // MARK: - HTTP authentication

    /// Basic/Digest get a username/password prompt, and server trust goes
    /// to handleServerTrust. Every other method takes WebKit's default
    /// handling.
    func webView(_ webView: WKWebView, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let method = challenge.protectionSpace.authenticationMethod
        if method == NSURLAuthenticationMethodServerTrust {
            handleServerTrust(challenge, completionHandler: completionHandler)
            return
        }
        guard method == NSURLAuthenticationMethodHTTPBasic || method == NSURLAuthenticationMethodHTTPDigest else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let space = challenge.protectionSpace
        let alert = NSAlert()
        alert.messageText = "Sign in to \(space.host)"
        var info = space.receivesCredentialSecurely
            ? "The server requires a username and password."
            : "The server requires a username and password. Your password will be sent unencrypted."
        if let realm = space.realm, !realm.isEmpty {
            info += "\n\nThe server says: \(realm)"
        }
        if challenge.previousFailureCount > 0 {
            info = "The username or password was incorrect. " + info
        }
        alert.informativeText = info
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")

        let usernameField = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        usernameField.placeholderString = "Username"
        usernameField.stringValue = challenge.proposedCredential?.user ?? ""
        let passwordField = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        passwordField.placeholderString = "Password"
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 54))
        accessory.addSubview(usernameField)
        accessory.addSubview(passwordField)
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = usernameField.stringValue.isEmpty ? usernameField : passwordField
        usernameField.nextKeyView = passwordField
        passwordField.nextKeyView = usernameField

        present(alert) { response in
            guard response == .alertFirstButtonReturn else {
                completionHandler(.cancelAuthenticationChallenge, nil)
                return
            }
            let credential = URLCredential(user: usernameField.stringValue, password: passwordField.stringValue, persistence: .forSession)
            completionHandler(.useCredential, credential)
        }
    }

    /// As a sheet on this tab's window when it has one; a background tab
    /// that isn't in a window falls back to an app-modal alert.
    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window = webView.window {
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(alert.runModal())
        }
    }

    // MARK: - Favicons

    /// Every declared icon link in document order. `link.href` is already
    /// resolved against the document's base URL.
    static let faviconCandidatesScript = """
    (() => Array.from(document.querySelectorAll('link[rel][href]')).map(l => ({
      rel: (l.getAttribute('rel') || '').toLowerCase(),
      href: l.href,
      type: (l.getAttribute('type') || '').toLowerCase()
    })))()
    """
}

/// One `<link>` the favicon script found.
struct FaviconCandidate {
    let rels: Set<String>
    let href: String
    let type: String

    init?(_ dictionary: [String: Any]) {
        guard let rel = dictionary["rel"] as? String, let href = dictionary["href"] as? String, !href.isEmpty else { return nil }
        rels = Set(rel.split(whereSeparator: \.isWhitespace).map(String.init))
        self.href = href
        type = dictionary["type"] as? String ?? ""
    }

    private var isIcon: Bool { rels.contains("icon") }
    private var isTouchIcon: Bool { rels.contains("apple-touch-icon") || rels.contains("apple-touch-icon-precomposed") }
    private var isSVG: Bool { type == "image/svg+xml" || href.lowercased().hasSuffix(".svg") }

    /// CEF hands over Chromium's favicon list and the app takes its first
    /// entry, which is the first `rel~=icon` in document order. SVG is
    /// passed over when anything else is declared, because FaviconLoader
    /// decodes through NSImage and a hint it can't decode means no icon at
    /// all rather than the /favicon.ico fallback. Touch icons are a last
    /// resort. nil lets FaviconLoader guess /favicon.ico.
    static func best(of candidates: [FaviconCandidate]) -> String? {
        let icons = candidates.filter(\.isIcon)
        if let icon = icons.first(where: { !$0.isSVG }) ?? icons.first { return icon.href }
        return candidates.first(where: \.isTouchIcon)?.href
    }
}

/// Self-contained HTML for load failures and renderer crashes. No network
/// resources and no script: the page runs with the failing site's origin as
/// its base, and must render when the network is exactly what's broken.
enum WebKitErrorPage {
    /// The "Visit Anyway…" link's host. `.invalid` never resolves, and
    /// WebKitTab cancels the navigation before it is sent.
    static let certificateExceptionHost = "browser-certificate-exception.invalid"

    static func loadFailure(error: NSError, url: URL, offersCertificateException: Bool = false) -> String {
        let host = url.host ?? url.absoluteString
        let (heading, explanation) = describe(error, host: host)
        return render(heading: heading, explanation: explanation, url: url,
                      detail: "\(error.localizedDescription) (\(error.domain) \(error.code))",
                      secondaryLink: offersCertificateException
                          ? ("Visit Anyway\u{2026}", "https://\(certificateExceptionHost)/visit") : nil)
    }

    static func httpError(status: Int, url: URL) -> String {
        let host = url.host ?? url.absoluteString
        let reason = EngineMainDocumentLoad.reason(status)
        return render(heading: "This page isn\u{2019}t working",
                      explanation: "\(host) answered with an error and sent no page to show.",
                      url: url, detail: "HTTP \(status) \(reason)")
    }

    static func processCrashed(url: URL) -> String {
        render(heading: "This page crashed",
               explanation: "The page stopped working, twice in a row. It may be using too much memory or hitting a bug.",
               url: url, detail: nil)
    }

    private static func describe(_ error: NSError, host: String) -> (String, String) {
        guard error.domain == NSURLErrorDomain else {
            return ("Can\u{2019}t open this page", "Something went wrong while loading \(host).")
        }
        switch error.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed,
             NSURLErrorInternationalRoamingOff:
            return ("You\u{2019}re not connected to the internet", "Check your network connection, then try again.")
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            return ("Can\u{2019}t find the server", "\(host) couldn\u{2019}t be found. Check the address for typos.")
        case NSURLErrorCannotConnectToHost:
            return ("Can\u{2019}t connect to the server", "\(host) refused the connection or isn\u{2019}t responding.")
        case NSURLErrorTimedOut:
            return ("The server took too long to respond", "\(host) didn\u{2019}t answer in time.")
        case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateHasBadDate,
             NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasUnknownRoot,
             NSURLErrorServerCertificateNotYetValid, NSURLErrorClientCertificateRejected,
             NSURLErrorClientCertificateRequired:
            return ("Can\u{2019}t establish a secure connection",
                    "The connection to \(host) isn\u{2019}t secure, so the page wasn\u{2019}t loaded. Someone may be impersonating the site, or its certificate is misconfigured.")
        case NSURLErrorUnsupportedURL, NSURLErrorBadURL:
            return ("Can\u{2019}t open this address", "This browser can\u{2019}t open that kind of link.")
        case NSURLErrorAppTransportSecurityRequiresSecureConnection:
            return ("Can\u{2019}t open this page", "\(host) can only be loaded over a secure connection.")
        default:
            return ("Can\u{2019}t open this page", "Something went wrong while loading \(host).")
        }
    }

    private static func render(heading: String, explanation: String, url: URL, detail: String?,
                               secondaryLink: (title: String, href: String)? = nil) -> String {
        let href = escape(url.absoluteString)
        let detailHTML = detail.map { "<p class=\"detail\">\(escape($0))</p>" } ?? ""
        let secondaryHTML = secondaryLink.map {
            "<a class=\"secondary\" href=\"\(escape($0.href))\">\(escape($0.title))</a>"
        } ?? ""
        // No <title>: an empty title makes the tab show the URL, and a real
        // one would overwrite the history entry's title for that URL.
        return """
        <!DOCTYPE html>
        <html><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <style>
        :root { color-scheme: light dark; --bg: #f5f5f7; --fg: #1d1d1f; --muted: #6e6e73; --accent: #0071e3; }
        @media (prefers-color-scheme: dark) { :root { --bg: #1c1c1e; --fg: #f5f5f7; --muted: #98989d; --accent: #0a84ff; } }
        html, body { margin: 0; height: 100%; background: var(--bg); color: var(--fg);
          font: 15px -apple-system, BlinkMacSystemFont, sans-serif; }
        main { max-width: 520px; margin: 0 auto; padding: 18vh 24px 24px; }
        h1 { font-size: 24px; font-weight: 600; margin: 0 0 12px; }
        p { line-height: 1.5; margin: 0 0 12px; }
        .url { color: var(--muted); word-break: break-all; }
        .detail { color: var(--muted); font-size: 13px; }
        a.button { display: inline-block; margin-top: 12px; padding: 8px 18px; border-radius: 8px;
          background: var(--accent); color: #fff; text-decoration: none; font-weight: 500; }
        a.secondary { display: inline-block; margin: 12px 0 0 16px; color: var(--muted); font-size: 13px; }
        </style></head>
        <body><main>
        <h1>\(escape(heading))</h1>
        <p>\(escape(explanation))</p>
        <p class="url">\(href)</p>
        \(detailHTML)
        <a class="button" href="\(href)">Try Again</a>\(secondaryHTML)
        </main></body></html>
        """
    }

    private static func escape(_ string: String) -> String {
        string
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }
}

/// Threat warnings the user has clicked through this session. In memory
/// only, like BRWThreatList.mm's own set: quitting brings every warning back.
extension WebKitEngine {
    private static var threatSessionBypasses: [String: Set<String>] = [:]

    static func addThreatSessionBypass(host: String, profileName: String) {
        threatSessionBypasses[profileName, default: []].insert(host.lowercased())
    }

    /// True when `host`, or any domain it is under, was bypassed in this
    /// profile -- the same host-or-ancestor match as the threat list itself.
    static func hasThreatSessionBypass(host: String, profileName: String) -> Bool {
        guard let bypassed = threatSessionBypasses[profileName], !bypassed.isEmpty else { return false }
        var candidate = Substring(host.lowercased())
        while true {
            if bypassed.contains(String(candidate)) { return true }
            guard let dot = candidate.firstIndex(of: ".") else { return false }
            candidate = candidate[candidate.index(after: dot)...]
        }
    }
}


/// Temporary diagnostics for the external-scheme path: one JSON array of
/// events at ~/Library/Logs/Browser/external-scheme-diagnostics.json.
extension WebKitTab {
    /// A private tab's navigations are a record of private browsing, so they
    /// never reach the diagnostics file.
    fileprivate func recordExternalSchemeDiagnostic(_ event: String, _ fields: [String: Any]) {
        guard webView.configuration.websiteDataStore.isPersistent else { return }
        ExternalSchemeDiagnostics.record(event, fields)
    }
}

/// Opt-in diagnostics for the external-scheme (app handoff) path. Off unless
/// the marker file `external-scheme-diagnostics.enabled` exists in the
/// profiles-root metadata directory (or `--external-scheme-diagnostics` is
/// passed), so a normal install never writes it. URLs lose their query and
/// fragment before they are written: OAuth and SSO redirects carry codes
/// there. The file keeps only the newest `maxRecords` entries.
enum ExternalSchemeDiagnostics {
    private static let markerName = "external-scheme-diagnostics.enabled"
    private static let fileName = "external-scheme-diagnostics.json"
    private static let maxRecords = 500
    private static let markerRecheckInterval: TimeInterval = 1

    private static let directory: String = {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        return ProfilesRootResolver.sessionAndProfilesMetadataDirectory(
            arguments: CommandLine.arguments, appSupportDirectory: appSupport
        )
    }()
    private static let markerPath = (directory as NSString).appendingPathComponent(markerName)
    private static let path = URL(fileURLWithPath: (directory as NSString).appendingPathComponent(fileName))
    private static let isForcedOnByArgument = CommandLine.arguments.contains("--external-scheme-diagnostics")
    private static var markerExists = false
    private static var markerCheckedAt: TimeInterval?
    private static var records: [[String: Any]]?
    private static var flushScheduled = false

    static var isEnabled: Bool {
        if isForcedOnByArgument { return true }
        let now = ProcessInfo.processInfo.systemUptime
        if let checkedAt = markerCheckedAt, now - checkedAt < markerRecheckInterval {
            return markerExists
        }
        markerCheckedAt = now
        markerExists = FileManager.default.fileExists(atPath: markerPath)
        return markerExists
    }

    static func record(_ event: String, _ fields: [String: Any]) {
        guard isEnabled else { return }
        var entry = fields.mapValues(redacted)
        entry["event"] = event
        entry["time"] = ISO8601DateFormatter().string(from: Date())
        entry["pid"] = ProcessInfo.processInfo.processIdentifier
        if records == nil {
            records = (try? Data(contentsOf: path))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [[String: Any]] } ?? []
        }
        records!.append(entry)
        if records!.count > maxRecords { records!.removeFirst(records!.count - maxRecords) }
        scheduleFlush()
    }

    /// One write per run-loop turn, however many decisions one navigation makes.
    private static func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.async {
            flushScheduled = false
            guard let records,
                  let data = try? JSONSerialization.data(withJSONObject: records, options: [.prettyPrinted, .sortedKeys])
            else { return }
            try? data.write(to: path, options: .atomic)
        }
    }

    private static func redacted(_ value: Any) -> Any {
        guard let string = value as? String,
              var components = URLComponents(string: string),
              components.scheme != nil
        else { return value }
        components.query = nil
        components.fragment = nil
        return components.string ?? value
    }
}
