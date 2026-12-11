import AppKit

/// A small, engine-agnostic bitmask of permission kinds this app's UI
/// actually prompts for -- mirrors BRWPermissionKind (BRWBrowser.h) 1:1; see
/// CEFEngineAdapter.swift's translation and BRWClientHandler.mm's own
/// translation from CEF's much larger permission type enums. Only what
/// browser-12m.2 covers: camera, microphone, geolocation, notifications.
struct EnginePermissionKind: OptionSet {
    let rawValue: Int
    static let camera = EnginePermissionKind(rawValue: 1 << 0)
    static let microphone = EnginePermissionKind(rawValue: 1 << 1)
    static let geolocation = EnginePermissionKind(rawValue: 1 << 2)
    static let notifications = EnginePermissionKind(rawValue: 1 << 3)
}

/// Mirrors BRWWindowOpenDisposition (BRWBrowser.h) 1:1 -- see
/// CEFEngineAdapter.swift's translation and
/// EngineTabDelegate.engineTabDidRequestNewTab's own doc comment.
enum EngineWindowOpenDisposition {
    case foregroundTab
    case backgroundTab
    case newWindow
    case newPopup
}

/// Which developer-tools panel to bring forward when opening them. Engines
/// that cannot select a panel open whatever they last showed.
enum DevToolsPanel {
    /// Whatever the tools last showed (Elements the first time).
    case `default`
    case console
    case elements
}

/// Where a tab's developer tools live. Bottom/right/left dock them into the
/// tab's own content area; `window` is the engine's own separate window.
enum DevToolsDockSide: String, CaseIterable {
    case bottom
    case right
    case left
    case window
}

/// Per-tab navigation/state/download/permission callbacks -- the
/// engine-agnostic counterpart of the bridge's BRWBrowserDelegate
/// (Objective-C protocol, CEF-specific naming). One EngineTab has at most
/// one delegate.
protocol EngineTabDelegate: AnyObject {
    func engineTabDidChangeTitle(_ title: String)
    func engineTabDidChangeURL(_ url: String)
    func engineTabDidChangeFaviconURL(_ faviconURL: String?)
    func engineTabDidChangeLoadingState(_ isLoading: Bool, canGoBack: Bool, canGoForward: Bool)

    /// Fires as soon as a main-frame navigation is requested, before it
    /// commits (browser-7z5) -- see BRWBrowser.h's
    /// -browserWillStartMainFrameNavigationTo: for the exact CEF timing
    /// (OnBeforeBrowse, the earliest point a navigation can be observed).
    /// The optimistic-UI signal: a click should show feedback instantly,
    /// not wait for the real navigation to actually commit.
    func engineTabWillStartMainFrameNavigation(_ url: String)

    /// Asked before a main-frame navigation -- the first request and each
    /// redirect hop -- is sent. Returning false cancels it in this engine
    /// before anything reaches the network, so the tab can load it in the
    /// other engine instead without the site seeing the request twice.
    /// A cancelled navigation gets no will-start call.
    func engineTabShouldStartMainFrameNavigation(_ url: String) -> Bool

    /// Overall page-loading progress, 0.0-1.0 -- see BRWBrowser.h's
    /// -browserDidUpdateLoadingProgress: for the real CEF signal this
    /// mirrors (a genuine percentage, not a fake/eased approximation).
    func engineTabDidUpdateLoadingProgress(_ progress: Double)

    /// Fired once per successfully-completed top-level (main-frame)
    /// navigation -- see BRWBrowser.h's -browserDidCommitNavigation: (which
    /// this mirrors) for exactly what counts. This is the history-recording
    /// signal -- see Tab.swift / BrowserWindowController.
    func engineTabDidCommitNavigation(_ url: String)

    func engineTabDidBeginDownload(id: Int64, url: String, suggestedName: String, destinationPath: String)
    func engineTabDidUpdateDownload(id: Int64, receivedBytes: Int64, totalBytes: Int64, isComplete: Bool, isCancelled: Bool, isInterrupted: Bool)

    /// A page at `requestingOrigin` wants permission for `kinds` (e.g.
    /// camera and microphone together, for one getUserMedia call -- see
    /// BRWBrowser.h's -browserDidRequestPermission:... for why a bundled
    /// media request is always one combined ask). `promptId` correlates
    /// with a later `engineTabDidDismissPermissionRequest` if the request
    /// goes away before the user answers. Call `decision` at most once, on
    /// the main thread, with true to allow or false to deny -- never after
    /// a matching dismiss for the same `promptId`.
    func engineTabDidRequestPermission(_ kinds: EnginePermissionKind, promptId: UInt64, requestingOrigin: String, decision: @escaping (Bool) -> Void)

    /// The request identified by `promptId` no longer needs an answer --
    /// see BRWBrowser.h's -browserDidDismissPermissionRequest:.
    func engineTabDidDismissPermissionRequest(_ promptId: UInt64)

    /// Result update for a search started via find(_:forward:matchCase:
    /// findNext:) -- see BRWBrowser.h's -browserDidUpdateFindResultWithMatchCount:...
    /// for the exact semantics (delivered repeatedly, not just once).
    func engineTabDidUpdateFindResult(matchCount: Int, activeMatchOrdinal: Int, isFinalUpdate: Bool)

    /// A page called `window.cefQuery({request: ...})` via the generic
    /// JS<->native channel (browser-ojh.1) -- see BRWBrowser.h's
    /// -browserDidReceivePageMessage:requestId:isMainFrame:frameURL: for the exact contract,
    /// including that `requestId` must eventually reach
    /// respondToPageMessage(requestId:success:response:) below exactly once
    /// or the page's promise never resolves. `source` is the engine's own
    /// account of which frame sent it -- the only part of a page message
    /// that can be trusted (see PageMessagePolicy).
    func engineTabDidReceivePageMessage(_ request: String, requestId: Int64, source: PageMessageSource)

    /// Fires once per top-level navigation at "document-start" timing --
    /// see BRWBrowser.h's -browserDidStartMainFrameLoadWithURL: for the exact CEF
    /// guarantee (after commit, before the new document's own scripts run).
    /// The right moment to executeJavaScript(_:) a script that needs to run
    /// before the page's own code does.
    func engineTabDidStartMainFrameLoad()

    /// The user chose "Look Up Image" from the native context menu over an
    /// image (browser-5kq.2) -- see BRWBrowser.h's
    /// -browserDidRequestVisualLookUpForImageURL:pageURL: for what `imageURL`/
    /// `pageURL` actually are.
    func engineTabDidRequestVisualLookUp(imageURL: String, pageURL: String)

    /// The user chose "View Page Source" from the native context menu -- see
    /// BRWBrowser.h's -browserDidRequestViewSourceForPageURL: for why this is
    /// a callback the shell answers rather than something the engine does
    /// for itself. The handler is expected to open the page's source in a
    /// new tab.
    func engineTabDidRequestViewSource(pageURL: String)

    /// The user chose "Site Information…" from the engine's native context
    /// menu. The handler shows the site card for this tab. Only engines with
    /// EngineCapabilities.customContextMenuItems ever send it.
    func engineTabDidRequestSiteInformation()

    /// What EngineTab.securityStatus() would report has changed outside a
    /// loading-state change -- insecure content that arrived after the page
    /// finished loading, say. Only engines that can observe that send it;
    /// CEF has no such callback, so its status is re-read on load changes.
    func engineTabDidChangeSecurityState()

    /// The user chose "Peek Link" from the engine's context menu over a link.
    /// The handler opens `url` in a peek over this tab's page.
    func engineTabDidRequestPeekLink(url: String)

    /// The user chose "Copy Image" from the native context menu over an image
    /// (browser-5kq.13) -- see BRWBrowser.h's
    /// -browserDidRequestCopyImageForImageURL:pageURL:. The handler is
    /// expected to get the bytes via EngineTab.downloadImage(url:completion:)
    /// on the same tab, not by fetching `imageURL` itself.
    func engineTabDidRequestCopyImage(imageURL: String, pageURL: String)

    /// The user chose "Copy Image Link" from the native context menu over an
    /// image (browser-5kq.13) -- `imageURL` is the image's own source URL,
    /// the only thing this command needs.
    func engineTabDidRequestCopyImageLink(imageURL: String)

    /// The user chose "Download Image" from the native context menu over an
    /// image (browser-5kq.14) -- see BRWBrowser.h's
    /// -browserDidRequestDownloadImageForImageURL:. Handled by starting a
    /// real engine download (EngineTab.startDownload(url:)) so it flows
    /// through the same DownloadCoordinator/DownloadStore path as any
    /// page-initiated download, rather than writing bytes to disk privately.
    func engineTabDidRequestDownloadImage(imageURL: String)

    /// The engine wants `url` opened somewhere other than the current tab --
    /// either because the page asked for a new browsing context (a
    /// target="_blank" link or window.open() call) or because the user
    /// Cmd/Cmd+Shift/Shift/middle-clicked an ordinary <a href>. The
    /// disposition already accounts for the click's modifiers; see
    /// BRWBrowser.h's -browserDidRequestNewTabForURL:disposition: for the
    /// full contract and the two distinct CEF callbacks behind it.
    func engineTabDidRequestNewTab(url: String, disposition: EngineWindowOpenDisposition)

    /// The page opened a new browsing context (window.open() or a
    /// target="_blank" link) and the engine created the new tab itself,
    /// already linked to this one -- so the popup's `window.opener` is set
    /// and it can postMessage back, which OAuth sign-in flows depend on.
    /// The receiver must adopt `popup` synchronously (keep a strong
    /// reference and attach it to a host view) or it is lost. Engines that
    /// can only reopen a popup by URL use engineTabDidRequestNewTab instead.
    func engineTabDidCreatePopup(_ popup: EnginePopupTab, disposition: EngineWindowOpenDisposition)

    /// The page called window.close() and the engine allowed it (engines
    /// only allow it for a script-opened window, or one with a single
    /// history entry). Closes this one tab -- never its whole window, which
    /// may hold other tabs.
    func engineTabDidRequestClose()

    /// The content blocker cancelled a resource request to an ad/tracker
    /// domain -- see BRWBrowser.h's
    /// -browserDidBlockRequestToTracker:onPageHost: for the exact CEF-side
    /// signal this mirrors. Fired once per blocked request; the toolbar
    /// badge's count is a running tally of these.
    ///
    /// `trackerDomain` is the block list entry that matched, not the
    /// request's own host, so one tracker's many subdomains report as one
    /// tracker. `pageHost` is the tab's main-frame host captured at the
    /// moment of the block rather than when this arrives, so a block that
    /// lands after the next navigation started is still attributed to the
    /// page that actually made it (browser-e7r). Either may be empty when
    /// the underlying URL had no parseable host.
    func engineTabDidBlockRequest(trackerDomain: String, pageHost: String)

    /// The engine opened this tab's developer tools on its own -- from its
    /// own context menu's Inspect Element, say -- rather than because
    /// showDevTools(panel:dockSide:in:) was called. Delivered before the tools are
    /// placed anywhere, so the receiver can call showDevTools(panel:dockSide:in:)
    /// from inside this callback to claim them for its dock container.
    /// Also delivered, harmlessly, for opens the receiver asked for itself.
    func engineTabDevToolsDidOpen()

    /// This tab's developer tools closed, including from their own UI
    /// (the close button, or closing their separate window).
    func engineTabDevToolsDidClose()

    /// The user picked a dock side from inside the developer tools' own UI.
    /// The receiver should move its dock container to match; the tools
    /// themselves have already moved.
    func engineTabDevToolsDidRequestDockSide(_ side: DevToolsDockSide)

    /// The user chose the engine's own context-menu Inspect Element at
    /// `point` (in the tab's web content view's coordinates). The receiver
    /// opens the tools where it wants them and answers with
    /// inspectElement(at:), passing `point` unchanged. An engine that claims
    /// its tools through engineTabDevToolsDidOpen() instead never sends it.
    func engineTabDidRequestInspectElement(at point: NSPoint)

    /// While EngineTab.setAutoResize is on, the page's preferred size
    /// changed to `size` (points). The receiver sizes the tab's host view;
    /// the engine does not. A size outside the bounds given can arrive
    /// (the first report can be the view's size before layout), so the
    /// receiver clamps it.
    func engineTabDidAutoResize(to size: NSSize)

    /// Asked when the engine judges a server's certificate not valid.
    /// Returning true accepts it, because the user trusted this exact
    /// certificate (`fingerprint`, the leaf's SHA-256) for `host` earlier.
    /// Asked for subresources too, not only the main frame.
    func engineTabShouldTrustCertificate(host: String, fingerprint: String) -> Bool

    /// A main-frame load stopped because of the server's certificate and
    /// nothing trusted it. The receiver keeps it, so the user can look at
    /// the certificate and trust it.
    func engineTabDidRefuseCertificate(_ failure: EngineCertificateFailure)

    /// The user asked, from the engine's own error page, to visit the site
    /// the last refused certificate belongs to. The receiver confirms with
    /// the user before it trusts anything.
    func engineTabDidRequestCertificateException()
}

extension EngineTabDelegate {
    func engineTabShouldStartMainFrameNavigation(_ url: String) -> Bool { true }
    func engineTabDidAutoResize(to size: NSSize) {}
    func engineTabShouldTrustCertificate(host: String, fingerprint: String) -> Bool { false }
    func engineTabDidRefuseCertificate(_ failure: EngineCertificateFailure) {}
    func engineTabDidRequestCertificateException() {}
}

/// A main-frame load the engine refused because of the server's
/// certificate -- see EngineTabDelegate.engineTabDidRefuseCertificate.
struct EngineCertificateFailure {
    /// The address that failed to load.
    let url: String
    /// Lowercased.
    let host: String
    /// Lowercase hex SHA-256 of the leaf certificate's DER encoding
    /// (CertificateExceptions.fingerprint(ofDER:)).
    let fingerprint: String
    /// The chain, for the system certificate viewer.
    let serverTrust: SecTrust?
}

/// One tab's engine-side browser surface -- the engine-agnostic counterpart
/// of whatever concrete rendering engine backs it. UI code (Tab.swift and
/// everything above it) programs against this protocol only, never against
/// an engine-specific type, per AGENTS.md's engine-agnostic-UI principle.
/// Conformers: CEFTab (Sources/App/Engine/CEFEngineAdapter.swift), a thin
/// wrapper around the bridge's BRWBrowser, and WebKitTab
/// (Sources/App/Engine/WebKitEngineAdapter.swift), a WKWebView wrapper.
extension Notification.Name {
    /// Posted with the EngineTab as `object` when the process rendering its
    /// page ends -- a crash, or the system reclaiming a hidden tab's memory.
    static let engineTabContentProcessDidTerminate = Notification.Name("EngineTabContentProcessDidTerminate")
}

protocol EngineTab: AnyObject {
    var delegate: EngineTabDelegate? { get set }
    /// Agent control for this tab's page, or nil when the engine has none.
    var automation: EngineTabAutomation? { get }
    /// How the last main-frame document load ended: its HTTP status, or why
    /// it never arrived. Lets an agent command say that a page it opened is
    /// a server's error, not the page it asked for.
    var mainDocumentLoad: EngineMainDocumentLoad? { get }
    /// The process rendering this tab's page, for memory diagnostics. Nil
    /// when the engine can't say (CEF), or the tab has no process yet.
    var contentProcessIdentifier: pid_t? { get }
    func loadURL(_ url: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func close()

    /// Opens (or brings forward) this tab's developer tools on `panel`, or
    /// moves already-open tools. `container` is the view docked tools must
    /// fill, owned and laid out by the app: the engine never sizes the page
    /// itself. `dockSide` says where that container sits relative to the
    /// page, for the tools' own dock-side controls; `.window` (or a nil
    /// container) means the engine's own separate window. An engine without
    /// EngineCapabilities.devToolsDocking ignores both and always uses its
    /// own window.
    func showDevTools(panel: DevToolsPanel, dockSide: DevToolsDockSide, in container: NSView?)

    /// Closes this tab's developer tools, docked or not. Safe when closed.
    func closeDevTools()

    /// Whether this tab's developer tools are open, as far as the engine
    /// knows -- including while they are still loading.
    var isDevToolsOpen: Bool { get }

    /// Turns on the tools' element picker, so the next click on the page
    /// selects that element in the Elements panel. Call after
    /// showDevTools(panel:dockSide:in:); an engine without a picker just shows the
    /// Elements panel.
    func startElementPicker()

    /// Reveals the element at `point` (in the tab's web content view's own
    /// coordinates, as a context-menu click reports it) in the Elements
    /// panel. Call after showDevTools(panel:dockSide:in:).
    func inspectElement(at point: NSPoint)

    /// Overrides this tab's viewport to a fixed device size/scale, the same
    /// effect as DevTools' own device toolbar (browser-6hi.2) -- see
    /// BRWBrowser.h's -setResponsiveDesignModeWithWidth:... for why this
    /// works without opening DevTools' own UI at all.
    func setResponsiveDesignMode(width: Int, height: Int, deviceScaleFactor: Double, mobile: Bool)

    /// Turns off any override set by setResponsiveDesignMode(...) -- safe to
    /// call even if none is currently active.
    func clearResponsiveDesignMode()

    /// This tab's current CPU usage as a percentage of one core
    /// (browser-7jz.4) -- see BRWBrowser.h's -cpuUsagePercent for the real
    /// CefTaskManager-backed mechanism and why 0 is the safe default.
    func cpuUsagePercent() -> Double

    /// Mutes/unmutes this tab's audio output (browser-rhi.4) -- see
    /// BRWBrowser.h's -setAudioMuted: for why this is a real, direct CEF
    /// call rather than a JS workaround.
    func setAudioMuted(_ muted: Bool)

    /// Sets this tab's page zoom (browser-5kq.15). `level` is Chromium's
    /// *logarithmic* zoom level, not a percentage: the on-screen scale factor
    /// is pow(1.2, level), so 0 is exactly 100%. Use PageZoom (PageZoom.swift)
    /// to convert between a human-facing factor and this level rather than
    /// doing the arithmetic at a call site. See BRWBrowser.h's -setZoomLevel:.
    ///
    /// How far a zoom *spreads* is an engine property, not a guarantee of this
    /// protocol, and the two current conformers genuinely differ: CEF scopes it
    /// per host per profile (measured -- see BRWBrowser.h's -setZoomLevel:,
    /// which is why Tab never caches a factor), WKWebView's pageZoom is per web
    /// view. Callers must therefore treat zoomLevel() below as the only source
    /// of truth for "what is this tab at right now".
    func setZoomLevel(_ level: Double)

    /// Reads back the engine's own current zoom level for this tab, in the
    /// same logarithmic units setZoomLevel(_:) takes -- see BRWBrowser.h's
    /// -zoomLevel. 0 (i.e. 100%) when there's no engine-side browser yet.
    func zoomLevel() -> Double

    /// How the visible page arrived, as far as the engine knows. nil when
    /// the engine has nothing to say (no page yet, or not an http(s) page).
    /// A snapshot, read on demand. Changes arrive as
    /// EngineTabDelegate.engineTabDidChangeSecurityState() where the engine
    /// can observe them, and otherwise with each loading-state change.
    func securityStatus() -> EngineSecurityStatus?

    /// Drops every "visit anyway" decision the engine itself remembers for
    /// this tab's profile, so a certificate exception the user removed stops
    /// applying now rather than at the next launch.
    func forgetCertificateDecisions()

    /// Opens the engine's native print dialog for this tab's current page --
    /// see BRWBrowser.h's -print for what "native" actually means in this
    /// Alloy-style app (browser-5kq.6).
    func print()

    /// Exports the current page to a PDF at `path` with the engine's default
    /// print settings -- see BRWBrowser.h's -printToPDFWithPath:completion:
    /// for exactly what's left at defaults. `completion` runs exactly once,
    /// on the main thread, with whether it succeeded and the same `path` back.
    func printToPDF(path: String, completion: @escaping (Bool, String) -> Void)

    /// Fetches and decodes the image at `url` through *this tab's* own
    /// engine-side network stack, yielding PNG bytes -- see BRWBrowser.h's
    /// -downloadImageAtURL:completion: for why this is not interchangeable
    /// with a URLSession fetch of the same URL (the page's cookies), and for
    /// what the decode step does to animated/undecodable formats.
    /// `completion` runs exactly once, on the main thread; `pngData` is nil
    /// on any failure.
    func downloadImage(url: String, completion: @escaping (_ pngData: Data?, _ httpStatusCode: Int) -> Void)

    /// Starts a real, user-visible download of `url` originating from this
    /// tab -- see BRWBrowser.h's -startDownloadForURL: for why this reaches
    /// the same engineTabDidBeginDownload/engineTabDidUpdateDownload
    /// callbacks a page-initiated download does, which is the entire point
    /// (browser-5kq.14). Fire-and-forget; progress and failure arrive
    /// through those callbacks, not a completion block.
    func startDownload(url: String)

    /// Searches the current page -- see BRWBrowser.h's -find:forward:
    /// matchCase:findNext: for CEF's exact semantics (browser-5kq.5).
    /// Results arrive via EngineTabDelegate.engineTabDidUpdateFindResult.
    func find(_ searchText: String, forward: Bool, matchCase: Bool, findNext: Bool)

    /// Cancels any in-progress search -- see BRWBrowser.h's -stopFinding:.
    func stopFinding(clearSelection: Bool)

    /// Executes `code` as JavaScript, fire-and-forget -- see BRWBrowser.h's
    /// -executeJavaScript: for why this genuinely has no result path at all
    /// (browser-5kq.1).
    func executeJavaScript(_ code: String)

    /// Stylesheets keyed by site (a registrable domain such as
    /// `example.com`, covering its subdomains too). Every main-frame document
    /// this tab loads from then on gets its site's sheet from document start,
    /// before first paint wherever the engine can promise that; the current
    /// document is updated straight away. Replaces any earlier call's map --
    /// pass [:] to remove them all. See SiteStyleSheetScript.
    func setSiteStyleSheets(_ sheetsBySite: [String: String])

    /// Retrieves the current page's serialized HTML source -- see
    /// BRWBrowser.h's -getPageSourceWithCompletion: for the real, native CEF
    /// API this wraps and why it exists alongside the fire-and-forget
    /// executeJavaScript(_:) above.
    func getPageSource(completion: @escaping (String?) -> Void)

    /// Answers a page message previously delivered via
    /// engineTabDidReceivePageMessage(_:requestId:source:) -- see BRWBrowser.h's
    /// -respondToPageMessageWithId:success:response: for the exact contract
    /// (in particular, that `requestId` is global across every tab, not
    /// scoped to whichever EngineTab this is called on).
    func respondToPageMessage(requestId: Int64, success: Bool, response: String)

    /// Lays the page out at its own preferred size, between `minSize` and
    /// `maxSize` (points), and reports each change through
    /// EngineTabDelegate.engineTabDidAutoResize(to:), for a page that sizes
    /// its container (an extension's action popup). May be called before
    /// the page has loaded. Only where `EngineCapabilities.pageAutoResize`.
    func setAutoResize(enabled: Bool, minSize: NSSize, maxSize: NSSize)
}

extension EngineTab {
    /// No agent control (see `EngineCapabilities.agentControl`).
    var automation: EngineTabAutomation? { nil }

    /// No page-driven sizing (see `EngineCapabilities.pageAutoResize`).
    func setAutoResize(enabled: Bool, minSize: NSSize, maxSize: NSSize) {}

    /// Nothing remembered by the engine itself.
    func forgetCertificateDecisions() {}
}

/// The end of one main-frame document load. `sequence` grows with every
/// load in the process, so a caller can tell whether a load ended since it
/// last looked.
struct EngineMainDocumentLoad: Equatable {
    let sequence: Int
    let url: String
    /// The response's status; nil for a document that came with no HTTP
    /// response (about:, data:, file:) or never arrived.
    let httpStatus: Int?
    /// Why the document never arrived (DNS, refused connection, TLS), in
    /// the engine's words. nil when a response arrived, whatever its status.
    let error: String?

    private static var lastSequence = 0

    init(url: String, httpStatus: Int?, error: String? = nil) {
        Self.lastSequence += 1
        sequence = Self.lastSequence
        self.url = url
        self.httpStatus = httpStatus
        self.error = error
    }

    /// "HTTP 431 Request Header Fields Too Large", or the load error, when
    /// the page is not what was asked for; nil for a page that loaded.
    var problem: String? {
        if let error { return "the page did not load: \(error)" }
        guard let httpStatus, httpStatus >= 400 else { return nil }
        return "the server answered HTTP \(httpStatus) \(Self.reason(httpStatus))"
    }

    /// Foundation names these only "client error".
    private static let newerReasons = [
        421: "Misdirected Request", 422: "Unprocessable Content", 425: "Too Early",
        426: "Upgrade Required", 428: "Precondition Required", 429: "Too Many Requests",
        431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
    ]

    static func reason(_ status: Int) -> String {
        newerReasons[status] ?? HTTPURLResponse.localizedString(forStatusCode: status).capitalized
    }
}

/// Drives one tab's page the way a user would, from inside the engine:
/// synthetic input reaches the page itself, never the OS, so it never moves
/// the real pointer, takes keyboard focus or activates the app. Reaches only
/// the page of the tab it belongs to. Every completion runs on the main
/// thread.
protocol EngineTabAutomation: AnyObject {
    /// Reads CSS viewport dimensions without granting transient user activation.
    func measureViewport(completion: @escaping (Result<CGSize, EngineAutomationError>) -> Void)
    /// Uses one native image pixel per CSS pixel for an explicitly sized
    /// automation viewport. The caller sizes the host view separately.
    func setExactViewport(_ size: CGSize, completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    /// Makes the page behave as if its window were focused, so focus, typing
    /// and caret logic work while the window is in the background.
    func prepare(completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    /// Evaluates `expression` in the page's main frame, awaiting a promise,
    /// and returns its JSON-compatible value (nil for undefined or null).
    func evaluate(_ expression: String, completion: @escaping (Result<Any?, EngineAutomationError>) -> Void)
    /// Moves the page's own pointer to `point` (CSS pixels from the
    /// viewport's top-left).
    func mouseMove(to point: CGPoint, completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    /// A left click at `point` (CSS pixels from the viewport's top-left).
    func click(at point: CGPoint, clickCount: Int, completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    /// Scrolls as a wheel turned over `point` would.
    func scroll(at point: CGPoint, deltaX: Double, deltaY: Double, completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    /// Types `text` into whatever has focus, as an input method would.
    func insertText(_ text: String, completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    func pressKey(_ key: EngineAutomationKey, modifiers: EngineAutomationModifiers, completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    /// A PNG of the visible page (or the whole document) at device
    /// resolution.
    func screenshot(fullPage: Bool, completion: @escaping (Result<Data, EngineAutomationError>) -> Void)
    /// Starts delivering JPEG frames each time the page repaints, with the
    /// engine's own timestamp in seconds. One screencast per tab at a time.
    func startScreencast(quality: Int, onFrame: @escaping (_ jpeg: Data, _ timestamp: TimeInterval) -> Void, completion: @escaping (Result<Void, EngineAutomationError>) -> Void)
    func stopScreencast()
    /// Answers the page's JavaScript dialogs and file choosers in place of
    /// the user, so none is shown and none blocks the page. nil shows them
    /// as usual. An engine that cannot intercept them ignores it.
    var dialogHandler: ((EngineAutomationDialog) -> EngineAutomationDialogAnswer)? { get set }
    /// Lets the page open new tabs with no user gesture: from script, a
    /// timer, or several from one click. The popup scheme checks still
    /// apply. Reads back what the engine applied, which can stay false
    /// where it cannot be scoped to this tab alone.
    var allowsPopupsWithoutGesture: Bool { get set }
}

extension EngineTabAutomation {
    func measureViewport(completion: @escaping (Result<CGSize, EngineAutomationError>) -> Void) {
        evaluate("[window.innerWidth, window.innerHeight]") { result in
            completion(result.flatMap(Self.viewportSize))
        }
    }

    static func viewportSize(_ value: Any?) -> Result<CGSize, EngineAutomationError> {
        guard let dimensions = value as? [Double], dimensions.count == 2,
              dimensions.allSatisfy({ $0.isFinite && $0 > 0 }) else {
            return .failure(EngineAutomationError("the engine returned invalid CSS viewport dimensions"))
        }
        return .success(CGSize(width: dimensions[0], height: dimensions[1]))
    }

    var dialogHandler: ((EngineAutomationDialog) -> EngineAutomationDialogAnswer)? {
        get { nil }
        set {}
    }
}

enum EngineAutomationDialog {
    case alert(message: String)
    case confirm(message: String)
    case prompt(message: String, defaultText: String?)
    case fileChooser(allowsMultiple: Bool, allowsDirectories: Bool)
}

enum EngineAutomationDialogAnswer {
    /// OK, with the text a prompt returns.
    case accept(text: String?)
    case dismiss
    /// The files a file chooser returns.
    case files([URL])
}

struct EngineAutomationError: Error, CustomStringConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

struct EngineAutomationModifiers: OptionSet {
    let rawValue: Int
    static let alt = EngineAutomationModifiers(rawValue: 1 << 0)
    static let control = EngineAutomationModifiers(rawValue: 1 << 1)
    static let command = EngineAutomationModifiers(rawValue: 1 << 2)
    static let shift = EngineAutomationModifiers(rawValue: 1 << 3)
}

/// A key as DOM KeyboardEvent names it: `key` ("Enter", "a"), `code`
/// ("Enter", "KeyA"), the Windows virtual key code Chromium-based engines
/// route on, and the text it types, if any.
struct EngineAutomationKey {
    let key: String
    let code: String
    let keyCode: Int
    let text: String?

    /// Named keys plus any single printable character; nil for anything else.
    init?(name: String) {
        let named: [String: (String, Int, String?)] = [
            "Enter": ("Enter", 13, "\r"), "Escape": ("Escape", 27, nil), "Tab": ("Tab", 9, nil),
            "Backspace": ("Backspace", 8, nil), "Delete": ("Delete", 46, nil), "Space": ("Space", 32, " "),
            "ArrowLeft": ("ArrowLeft", 37, nil), "ArrowUp": ("ArrowUp", 38, nil),
            "ArrowRight": ("ArrowRight", 39, nil), "ArrowDown": ("ArrowDown", 40, nil),
            "Home": ("Home", 36, nil), "End": ("End", 35, nil),
            "PageUp": ("PageUp", 33, nil), "PageDown": ("PageDown", 34, nil),
        ]
        if let match = named.first(where: { $0.key.caseInsensitiveCompare(name) == .orderedSame }) {
            let (code, keyCode, text) = match.value
            self.key = match.key == "Space" ? " " : match.key
            self.code = code
            self.keyCode = keyCode
            self.text = text
            return
        }
        guard name.count == 1, let scalar = name.unicodeScalars.first, scalar.value >= 0x20 else { return nil }
        let upper = name.uppercased()
        key = name
        if let ascii = upper.unicodeScalars.first?.value, (65...90).contains(ascii) {
            code = "Key\(upper)"
            keyCode = Int(ascii)
        } else if let ascii = upper.unicodeScalars.first?.value, (48...57).contains(ascii) {
            code = "Digit\(upper)"
            keyCode = Int(ascii)
        } else {
            code = ""
            keyCode = 0
        }
        text = name
    }
}

/// A tab the engine created on its own for a page-opened popup, before it
/// has anywhere to draw -- see EngineTabDelegate.engineTabDidCreatePopup.
protocol EnginePopupTab: EngineTab {
    /// Puts the tab's view into `hostView`, sized to fill it and tracking
    /// its size from then on. Called once, by whoever adopts the popup.
    func attach(to hostView: NSView)
}

/// The engine's own account of the visible page's connection -- see
/// EngineTab.securityStatus(). What it means to the user is BrowserCore's
/// ConnectionSecurity's decision, not the engine's.
struct EngineSecurityStatus {
    /// The page came over TLS.
    var isSecureConnection: Bool
    /// The engine judged the server's certificate not valid.
    var hasCertificateError: Bool
    /// Some of the page was fetched over plain http.
    var hasInsecureContent: Bool
    /// The server's certificate chain, for the system certificate viewer.
    /// nil when the connection was not secure or the engine can't supply it.
    var serverTrust: SecTrust?
}

/// What an engine can actually do, for UI that would otherwise offer a
/// command the engine cannot carry out. UI reads a tab's own
/// `Tab.capabilities` (or `Engines.capabilities(for:)`) rather than asking
/// which engine is running.
struct EngineCapabilities {
    /// A developer-tools window opened from inside the app, including
    /// right-click Inspect Element. When false, showDevTools(panel:dockSide:in:)
    /// explains how to inspect the page from another app instead.
    var inAppDevTools: Bool
    /// showDevTools(panel:dockSide:in:) puts docked tools into the container
    /// it is given. When false the engine always uses its own window, so the
    /// app offers no dock sides.
    var devToolsDocking: Bool = false
    /// Docked tools draw their own dock-side and close controls. When false
    /// (CEF's embedded front-end runs without any), the app's dock pane adds
    /// a header bar carrying them.
    var devToolsHasOwnChrome: Bool = false
    /// setResponsiveDesignMode(...) actually resizes the viewport.
    var responsiveDesignMode: Bool
    /// cpuUsagePercent() reports a real per-tab figure rather than 0.
    var perTabCPUUsage: Bool
    /// setAudioMuted(_:) silences just that tab.
    var perTabAudioMute: Bool
    /// The native context menu carries this app's own items (Look Up Image,
    /// Copy Image, View Page Source and so on).
    var customContextMenuItems: Bool
    /// setBackgroundTabPolicy(_:) changes how hidden tabs are treated. When
    /// false the engine has no such control, and the setting is not offered.
    var backgroundTabPolicy: Bool = false
    /// The engine's own view turns a two-finger trackpad swipe into back
    /// and forward. When false, SwipeNavigationController does it instead.
    var nativeSwipeNavigation: Bool = false
    /// Chrome extensions can be installed and run -- `extensions` on the
    /// engine is non-nil.
    var webExtensions: Bool = false
    /// An extension's toolbar button is only what its manifest declares: the
    /// extension cannot set a badge, title or icon per tab, and a press is
    /// never reported to it (`action.onClicked`); only a popup page opens.
    var extensionActionsAreStatic: Bool = false
    /// Installing, removing, enabling, disabling or updating an extension
    /// reaches this engine's tabs only after the app relaunches.
    var extensionChangesNeedRelaunch: Bool = false
    /// setAutoResize(enabled:minSize:maxSize:) sizes the page to its
    /// content and reports it, so the app can host an extension's action
    /// popup in this engine itself.
    var pageAutoResize: Bool = false
    /// Tabs offer `automation`, so the `browser page` CLI commands work.
    var agentControl: Bool = false
    /// The engine shows the system passkey sheet (Touch ID, iCloud
    /// Keychain) by itself. When false, `PasskeyPageScript` and
    /// `PlatformPasskeyBroker` provide it.
    var systemPasskeys: Bool = false
}

/// How hard the engine works to save memory in tabs the user can't see.
/// Ordered from most memory saved to most responsive.
enum BackgroundTabPolicy: String, CaseIterable {
    /// Hidden tabs stop running. The system can reclaim their memory, and
    /// a reclaimed tab reloads when it is shown again.
    case saveMemory
    /// Hidden tabs keep running at a reduced rate and stay loaded.
    case balanced
    /// Hidden tabs run as if they were visible.
    case keepReady
}

/// One of the app's rendering engines. Both run in the same process (see
/// `Engines`), and each tab picks one. The raw values are the
/// `--engine cef|webkit` spellings and RoutingCore's `SiteEngine` raw values,
/// so the three convert by raw value. Exhaustive by design -- adding a third
/// engine means updating this enum and `Engines`, and nothing else in
/// Sources/App.
enum EngineChoice: String, CaseIterable {
    case cef
    case webkit

    /// The user-facing name.
    var displayName: String {
        switch self {
        case .cef: return "Chromium"
        case .webkit: return "WebKit"
        }
    }

    /// The other engine, for "Reopen in ...".
    var other: EngineChoice { self == .cef ? .webkit : .cef }
}

/// One profile's content-blocking configuration -- the engine-agnostic
/// counterpart of the bridge's BRWProfileBlockingSettings (BRWContentBlocker.h),
/// itself a thin carrier for BlockListCore's BlockingSettings. Exists so
/// ContentBlockerCoordinator (Sources/App/Blocking) never needs to import a
/// BRW* bridge type directly -- see AGENTS.md's engine-agnostic-UI principle.
struct EngineProfileBlockingSettings {
    let enabled: Bool
    let allowlistedHosts: [String]
}

/// One profile's threat-warning configuration -- the engine-agnostic
/// counterpart of the bridge's BRWProfileThreatSettings (BRWThreatList.h).
struct EngineProfileThreatSettings {
    let enabled: Bool
}

/// One cookie as an engine reports it. Deliberately has no value: a cookie's
/// value never leaves the engine layer, so nothing built on this type can
/// print, log or send one.
struct EngineCookie {
    let engine: EngineChoice
    let domain: String
    let path: String
    let name: String
    /// Nil for a session cookie.
    let expires: Date?
    let httpOnly: Bool
    let secure: Bool
    /// "lax", "strict" or "none"; nil when the cookie names no policy.
    let sameSite: String?
}

/// What clearing a profile's site storage did in one engine.
struct EngineSiteDataReport {
    let engine: EngineChoice
    var cleared: [String]
    var notCleared: [(what: String, reason: String)]
    /// True when an attempt to clear something failed, as opposed to a known
    /// limitation (nothing to attempt it on, or something the engine cannot
    /// do for one site), which is only listed in `notCleared`.
    var failed: Bool = false
}

/// An engine could not do a site-data operation at all. `reason` is written
/// for the person running the command: no paths, no internal errors.
enum EngineSiteDataError: Error {
    case unavailable(String)
}

/// Process-wide engine lifecycle + tab creation. A protocol with static
/// requirements rather than an instance type, since the underlying engine
/// API this wraps is itself entirely static/class-level.
///
/// Conformers: CEFEngine (Sources/App/Engine/CEFEngineAdapter.swift), a thin
/// wrapper around the bridge's BRWEngine/BRWApplication, and WebKitEngine
/// (Sources/App/Engine/WebKitEngineAdapter.swift). Both run side by side;
/// nothing outside Engine/ names either -- it goes through `Engines`.
protocol BrowserEngine {
    /// Must run before anything touches NSApplication.shared -- see
    /// main.swift and the CEF adapter's own doc comment for why.
    static func bootstrapApplication()

    /// Read at the point of use rather than cached: a capability may only
    /// become known at runtime.
    static var capabilities: EngineCapabilities { get }

    static func initialize(profilesRootPath: String) -> Bool

    /// `profileId` (the profile's stable UUID) is what actually scopes the
    /// engine-side cache/storage directory (browser-ojw) -- keyed by id, not
    /// `profileName`, so a later profile rename never needs to move it or
    /// leave an already-open tab pointing at stale storage. `profileName` is
    /// kept only for name-keyed, in-memory-only mechanisms (content-blocking
    /// snapshot lookups) that a rename simply rebuilds fresh -- see the CEF
    /// adapter/BRWBrowser.h for exactly where each is used.
    ///
    /// `runsExtensions` false builds a tab the profile's extensions never
    /// reach: no content scripts, no extension API, no extension pages (see
    /// ExtensionIsolationPolicy). The tab decides it (Tab.runsExtensions);
    /// an engine with extensions must honor it for the tab's whole life.
    static func createTab(profileName: String, profileId: String, hostView: NSView, initialURL: String, runsExtensions: Bool) -> EngineTab

    /// Creates a tab for a Private Browsing window (browser-12m.1): backed by
    /// an engine context with no persisted profile identity at all -- not
    /// just an empty/throwaway `profileName`, an actually distinct in-memory
    /// context per call, so no two private tabs (even in the same window)
    /// share cookies/storage with each other or with any real profile. See
    /// the CEF adapter for exactly what "in-memory" means for CEF.
    static func createPrivateTab(hostView: NSView, initialURL: String) -> EngineTab

    /// Registers the block the app uses to close every window it owns as
    /// part of quitting -- see the CEF adapter for why this ordering matters
    /// for a CEF-backed engine specifically.
    static func setWindowCloseHandler(_ handler: @escaping () -> Void)

    /// Whether the engine's own termination sequence (see
    /// setWindowCloseHandler) is currently in progress.
    static var isTerminating: Bool { get }

    /// Whether every browser's context menu should offer "Look Up Image"
    /// over an image (browser-5kq.2) -- see BRWBrowser.h's
    /// +setVisualLookUpAvailable: for why this is process-wide rather than
    /// per-tab. Call once, before creating the first tab, with whatever
    /// VisionKit.ImageAnalyzer.isSupported reports.
    static func setVisualLookUpAvailable(_ available: Bool)

    /// Applies to every open tab and every tab created afterwards. A no-op
    /// when `capabilities.backgroundTabPolicy` is false.
    static func setBackgroundTabPolicy(_ policy: BackgroundTabPolicy)

    /// Where completed downloads are written (browser-5kq.14) -- process-
    /// wide, set once at launch before any tab exists. See BrowserCore's
    /// `ProfilesRootResolver.downloadsDirectory` for the rule: the user's
    /// real `~/Downloads` normally, contained under an explicit
    /// `--profiles-root` when one was passed, so an isolated test launch
    /// can't drop files into the real Downloads folder.
    static func setDownloadDirectory(_ path: String)

    /// Publishes a fresh content-blocking snapshot -- the shared blocked-
    /// domain list plus every existing profile's settings -- for the engine
    /// to enforce on its own resource-load path (browser-12m.5.1). See the
    /// CEF adapter for the exact atomic-swap contract this wraps
    /// (BRWContentBlocker.h's +updateWithBlockedDomains:profileSettings:).
    /// Call from the main thread at launch and any time the shared list or
    /// a profile's BlockingSettings changes -- see ContentBlockerCoordinator.
    static func updateContentBlocking(domains: [String], profileSettings: [String: EngineProfileBlockingSettings])

    /// Registers the Swift closure that renders a blocked-navigation warning
    /// page for a given host and the original URL that was blocked
    /// (browser-12m.6) -- see the CEF adapter for the exact contract
    /// (BRWThreatList.h's +setInterstitialPageBuilder:). Call once, from the
    /// main thread, before any tab can navigate -- see ThreatListCoordinator.start().
    static func setThreatInterstitialBuilder(_ builder: @escaping (_ host: String, _ originalURL: String) -> String)

    /// Publishes a fresh threat-warning snapshot -- the shared threat-domain
    /// list plus every existing profile's settings (browser-12m.6). See the
    /// CEF adapter for the exact contract (BRWThreatList.h's
    /// +updateWithThreatDomains:profileSettings:). Call from the main thread
    /// at launch and any time the shared list or a profile's
    /// ThreatWarningSettings changes -- see ThreatListCoordinator.
    static func updateThreatBlocking(domains: [String], profileSettings: [String: EngineProfileThreatSettings])

    /// The engine's extension system, where it has one -- see
    /// EngineCapabilities.webExtensions.
    static var extensions: EngineExtensionManager? { get }

    /// The engine's own extension runtime when it runs the install list
    /// another engine's `extensions` owns, rather than having one of its
    /// own. See `CombinedExtensionManager`.
    static var extensionRuntime: FollowerExtensionRuntime? { get }

    /// Every cookie the engine holds for the profile (never a private
    /// window's). `completion` runs on the main thread, exactly once.
    static func listCookies(profileId: String, completion: @escaping (Result<[EngineCookie], EngineSiteDataError>) -> Void)

    /// Deletes the profile's cookies `scope` covers and reports the ones it
    /// deleted. `completion` runs on the main thread, exactly once.
    static func deleteCookies(profileId: String, scope: SiteDataScope, completion: @escaping (Result<[EngineCookie], EngineSiteDataError>) -> Void)

    /// Clears the profile's non-cookie site storage (local storage, IndexedDB,
    /// service workers, caches, ...) for `scope`, and says what it could not
    /// clear and why. Never touches cookies. `completion` runs on the main
    /// thread, exactly once.
    static func clearSiteStorage(profileId: String, scope: SiteDataScope, completion: @escaping (EngineSiteDataReport) -> Void)
}

extension BrowserEngine {
    static var extensions: EngineExtensionManager? { nil }
    static var extensionRuntime: FollowerExtensionRuntime? { nil }
}
