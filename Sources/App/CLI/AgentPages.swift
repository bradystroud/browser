import AppKit

/// Whether the `browser page` commands work at all. Off by default: with it
/// on, any program running as this user can open a window in a signed-in
/// profile and act in it. The CLI can never turn it on -- only Settings, or
/// `--allow-agent-control` on the app's own command line.
enum AgentControlPreference {
    private static let key = "AgentControlEnabled"

    static var isEnabledInSettings: Bool {
        get { AppPreferencesStore.current.bool(forKey: key) }
        set { AppPreferencesStore.current.set(newValue, forKey: key) }
    }

    static var isEnabled: Bool {
        isEnabledInSettings || CommandLine.arguments.contains("--allow-agent-control")
    }
}

/// One tab an agent controls: the first tab of a window `browser page open`
/// created, or a tab a page in that window opened (a popup, a target=name or
/// _blank link), which gets its own id. Commands act on the page's own tab,
/// never on whichever tab happens to be in front, so a page keeps its handle
/// after it opens another.
final class AgentPage {
    let id: String
    weak var controller: BrowserWindowController?
    private weak var pinnedTab: Tab?
    /// The page that opened this one, for a page that is a popup.
    let openedBy: String?
    /// Draw a pointer where synthetic clicks land, for recordings: the
    /// engine's own input has no visible pointer.
    var showsCursor = false
    var recorder: AgentRecorder?
    /// Follows the visible tab when a page opens a new tab in this agent window.
    var requestedViewport: CGSize?
    weak var viewportAutomation: EngineTabAutomation?
    /// How a confirm() or prompt() is answered. An alert has only OK.
    var acceptsDialogs = false
    /// Whether the page may open tabs with no user gesture
    /// (`--allow-popups`). The pages of one window always agree: on WebKit a
    /// popup shares its opener's preferences.
    var allowsPopups = false
    /// Hosts this page may load past a certificate error, from
    /// `--allow-insecure-host`, for the rest of its life. Only while a host
    /// is this machine (AgentInsecureHostPolicy); never the user's saved
    /// exceptions.
    var insecureHosts: Set<String> = []
    /// Listed hosts already reported as refused, so each is said once.
    var refusedInsecureHosts: Set<String> = []
    var promptText: String?
    /// Files the next file chooser gets, set by `page upload`.
    var uploadFiles: [URL] = []
    /// What the page did on its own since the last command reported it:
    /// dialogs answered and file choosers opened.
    var events: [String] = []
    /// Where the page was when a command last saw it, so a page that closed
    /// on its own can still say where it had got to.
    var lastSeenURL = ""
    /// When the window closed, if it has; set by the window itself, so a
    /// close the agent never asked for is still explained.
    private(set) var closedAt: Date?
    private var closeObserver: NSObjectProtocol?
    /// Set only by the user, with the Stop button on the window's agent
    /// strip; no command can change it. While it is set every command on
    /// this page is refused, and a command already running ends at its next
    /// step instead of acting.
    var isStoppedByUser = false
    /// Where a recording the Stop button ended was saved.
    var recordingSavedByStop: String?

    init(id: String, controller: BrowserWindowController, tab: Tab?, openedBy: String? = nil) {
        self.id = id
        self.controller = controller
        self.pinnedTab = tab
        self.openedBy = openedBy
        if let window = controller.window {
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
                self?.markClosed()
            }
        }
    }

    /// Its tab closed, or its whole window did.
    func markClosed() {
        guard closedAt == nil else { return }
        if let url = pinnedTab?.urlString, !url.isEmpty { lastSeenURL = url }
        closedAt = Date()
    }

    var isClosed: Bool { closedAt != nil || tab == nil }

    func owns(_ tab: Tab) -> Bool { pinnedTab === tab }

    deinit {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
    }

    var tab: Tab? {
        guard closedAt == nil, let tab = pinnedTab, controller?.tabs.contains(where: { $0 === tab }) == true else { return nil }
        return tab
    }

    /// Brings the page's tab to the front of its window before a command:
    /// screenshots, recordings and WebKit's input all act on the visible tab.
    func bringToFront() {
        guard let controller, let tab, controller.activeTab !== tab,
              let index = controller.tabs.firstIndex(where: { $0 === tab }) else { return }
        controller.selectTab(at: index)
    }

    /// The answer to every command while the user has stopped this page.
    var stoppedExplanation: String {
        let recording = recordingSavedByStop.map { " The recording was stopped and its frames saved in \($0)." } ?? ""
        return "The user stopped the agent in \(id) with the Stop button in its window. Do not retry or try to work around it: ask the user what they want. Only they can resume it.\(recording)"
    }

    /// Why a command on this page can no longer run, once its window is gone.
    var closedExplanation: String {
        let seconds = closedAt.map { Int(Date().timeIntervalSince($0)) }
        let when = seconds.map { $0 < 2 ? "just now" : "\($0) s ago" } ?? "earlier"
        let at = lastSeenURL.isEmpty ? "" : " while at \(AgentPages.shown(lastSeenURL))"
        return "\(id) closed \(when)\(at): its tab or window was closed by the page (window.close()), by `browser page close`, or by the user. Open a new page with `browser page open`."
    }

    /// The visible tab's automation, set to answer the page's dialogs here
    /// rather than show them: a dialog left open blocks the page, and every
    /// command after it would wait.
    var automation: EngineTabAutomation? {
        guard let automation = tab?.browser?.automation else { return nil }
        if automation.dialogHandler == nil {
            automation.dialogHandler = { [weak self] dialog in self?.answer(dialog) ?? .dismiss }
        }
        if automation.allowsPopupsWithoutGesture != allowsPopups {
            automation.allowsPopupsWithoutGesture = allowsPopups
        }
        return automation
    }

    private func answer(_ dialog: EngineAutomationDialog) -> EngineAutomationDialogAnswer {
        let verdict = acceptsDialogs ? "accepted" : "dismissed"
        switch dialog {
        case .alert(let message):
            events.append("alert \"\(message)\" (closed)")
            return .accept(text: nil)
        case .confirm(let message):
            events.append("confirm \"\(message)\" (\(verdict); `browser page dialogs \(id) \(acceptsDialogs ? "dismiss" : "accept")` changes this)")
            return acceptsDialogs ? .accept(text: nil) : .dismiss
        case .prompt(let message, let defaultText):
            let text = promptText ?? defaultText ?? ""
            events.append("prompt \"\(message)\" (\(acceptsDialogs ? "answered \"\(text)\"" : verdict))")
            return acceptsDialogs ? .accept(text: text) : .dismiss
        case .fileChooser(let allowsMultiple, _):
            guard !uploadFiles.isEmpty else {
                events.append("file chooser opened and was cancelled; `browser page upload` gives it files")
                return .dismiss
            }
            let files = allowsMultiple ? uploadFiles : Array(uploadFiles.prefix(1))
            uploadFiles = []
            events.append("file chooser given \(files.map(\.lastPathComponent).joined(separator: ", "))")
            return .files(files)
        }
    }
}

/// The `page-*` commands of CLIServer. Every one reaches only windows in
/// `pages` -- windows an agent opened here -- never the user's own.
/// Everything runs on the main thread, and `completion` is called exactly
/// once.
enum AgentPages {
    private static var pages: [String: AgentPage] = [:]
    /// Pages whose window has gone, kept so the next command on one says
    /// what happened instead of "no such page".
    private static var closedPages: [String: AgentPage] = [:]
    private static var nextNumber = 1
    /// How long a page counts as settled for `--wait-idle`: no request in
    /// flight and no DOM change for this long.
    private static let idleQuietInterval: TimeInterval = 0.5

    private static let defaultOpenTimeout: TimeInterval = 30
    private static let defaultWaitTimeout: TimeInterval = 15
    private static let pollInterval: TimeInterval = 0.1
    /// Long enough for the drawn cursor's own move transition to finish.
    private static let cursorMoveDelay: TimeInterval = 0.45

    /// Whether `tab` is in a window an agent controls. The password manager
    /// never fills one.
    static func controls(_ tab: Tab) -> Bool {
        pages.values.contains { $0.controller?.tabs.contains { $0 === tab } ?? false }
    }

    typealias Completion = (CLIResponse) -> Void

    /// How long a command may run when it sets no --timeout of its own. A
    /// command that waits gets its wait's timeout plus `commandGrace`, so
    /// the wait's own, clearer error comes first.
    private static let defaultCommandLimit: TimeInterval = 60
    private static let commandGrace: TimeInterval = 5

    /// Answers once: with the command's result, or with an error when it has
    /// run past its limit. Nothing in the engine promises a callback (a page
    /// busy in a modal loop never answers a snapshot), and an agent left
    /// waiting on the socket can do nothing at all.
    private static func limited(_ command: String, _ args: [String: String], _ completion: @escaping Completion) -> Completion {
        let timeout = args["timeout"].flatMap(Double.init).map { $0 / 1000 }
        // `type --delay` takes as long as it was asked to.
        let typing = (args["delay"].flatMap(Double.init) ?? 0) / 1000 * Double(args["text"]?.count ?? 0)
        let limit = (timeout.map { $0 + commandGrace } ?? defaultCommandLimit) + typing
        var answered = false
        let once: Completion = { response in
            guard !answered else { return }
            answered = true
            completion(response)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) {
            let name = command.hasPrefix("page-") ? String(command.dropFirst(5)) : command
            once(.failure("\(name) gave no answer in \(Int(limit)) s, so it was stopped. The page may still be busy; pass --timeout MS to wait longer."))
        }
        return once
    }

    /// Ids sort by number, so p10 comes after p9.
    private static func pageNumber(_ page: AgentPage) -> Int { Int(page.id.dropFirst()) ?? 0 }

    static func handle(_ request: CLIRequest, completion: @escaping Completion) {
        guard AgentControlPreference.isEnabled else {
            return completion(.failure(
                "Agent control is off. Turn on Settings > Privacy > Agents in Browser (or launch it with --allow-agent-control)."))
        }
        guard Engines.anyEngine({ $0.agentControl }) else {
            return completion(.failure("No engine here has agent control."))
        }
        prune()
        let args = request.args
        let completion = limited(request.command, args, completion)
        switch request.command {
        case "page-open": open(args, completion: completion)
        case "page-list": list(completion: completion)
        default:
            guard let id = args["id"], !id.isEmpty else { return completion(.failure("\(request.command) requires a page id")) }
            guard let page = pages[id], page.controller != nil else {
                if let closed = closedPages[id] { return completion(.failure(closed.closedExplanation)) }
                return completion(.failure("No agent page \(id). `browser page list` shows the open ones; only pages opened with `browser page open` can be controlled."))
            }
            guard !page.isStoppedByUser else {
                page.controller?.agentIndicator?.update(activity: activityDescription(request))
                return completion(.failure(page.stoppedExplanation))
            }
            var completion = reporting(page, completion)
            if request.command == "page-click" { completion = afterPopupGrace(completion) }
            applyIdentity(args, to: page.controller)
            page.bringToFront()
            page.controller?.agentIndicator?.update(pageId: page.id)
            page.controller?.agentIndicator?.update(activity: activityDescription(request))
            switch request.command {
            case "page-resize":
                guard page.recorder == nil else {
                    return completion(.failure("Stop the recording before resizing its page."))
                }
                do {
                    guard let size = try CLIPageSize.parse(args, requiresViewport: true) else {
                        return completion(.failure("page resize requires --viewport WxH."))
                    }
                    guard let automation = page.automation else {
                        return completion(.failure("The page has no automation engine."))
                    }
                    automation.setExactViewport(CGSize(width: size.width, height: size.height)) { result in
                        switch result {
                        case .success:
                            guard page.closedAt == nil, pages[page.id] === page, let controller = page.controller else {
                                return completion(.failure(page.closedExplanation))
                            }
                            do { try controller.resizeAgentPage(size) }
                            catch { return completion(.failure(error.localizedDescription)) }
                            page.requestedViewport = CGSize(width: size.width, height: size.height)
                            page.viewportAutomation = automation
                            completion(CLIResponse(ok: true, message: "Resized \(page.id).", page: info(page)))
                        case .failure(let error): completion(.failure(String(describing: error)))
                        }
                    }
                } catch { completion(.failure(error.localizedDescription)) }
            case "page-close": close(page, completion: completion)
            case "page-show", "page-hide":
                let headless = request.command == "page-hide"
                page.controller?.present(headless ? .headless : .headed)
                if !headless, args["focus"] == "true" {
                    // The one time an agent window may take the keyboard: the
                    // agent asked for the user, who has to act in it now.
                    page.controller?.window?.makeKeyAndOrderFront(nil)
                    AppActivation.activate()
                    return completion(CLIResponse(ok: true, message: "\(page.id) is on screen and has focus.", page: info(page)))
                }
                completion(CLIResponse(ok: true, message: headless ? "\(page.id) is headless." : "\(page.id) is on screen. It did not take focus; `--focus` gives it the keyboard.", page: info(page)))
            case "page-navigate": navigate(page, args, completion: completion)
            case "page-reload": reload(page, args, completion: completion)
            case "page-wait": wait(page, args, defaultTimeout: defaultWaitTimeout, completion: completion)
            case "page-snapshot": snapshot(page, args, completion: completion)
            case "page-click": click(page, args, completion: completion)
            case "page-hover": hover(page, args, completion: completion)
            case "page-type": type(page, args, completion: completion)
            case "page-press": press(page, args, completion: completion)
            case "page-dialogs": setDialogs(page, args, completion: completion)
            case "page-popups": setPopups(page, args, completion: completion)
            case "page-popup": popup(from: page, args, completion: completion)
            case "page-upload": upload(page, args, completion: completion)
            case "page-select": select(page, args, completion: completion)
            case "page-scroll": scroll(page, args, completion: completion)
            case "page-eval": evaluate(page, args, completion: completion)
            case "page-screenshot": screenshot(page, args, completion: completion)
            case "page-record-start": startRecording(page, args, completion: completion)
            case "page-record-stop": stopRecording(page, completion: completion)
            default: completion(.failure("unknown command: \(request.command)"))
            }
        }
    }

    /// The agent strip's Stop and Resume button. Stopping also ends a
    /// recording, keeping the frames taken so far, because a recording is the
    /// agent watching the page.
    static func setStoppedByUser(_ stopped: Bool, in controller: BrowserWindowController) {
        controller.agentIndicator?.setStopped(stopped)
        for page in pages.values where page.controller === controller {
            setStoppedByUser(stopped, page: page, in: controller)
        }
    }

    private static func setStoppedByUser(_ stopped: Bool, page: AgentPage, in controller: BrowserWindowController) {
        page.isStoppedByUser = stopped
        guard stopped else {
            page.recordingSavedByStop = nil
            return
        }
        if let recorder = page.recorder {
            page.recorder = nil
            controller.agentIndicator?.isRecording = false
            recorder.automation?.stopScreencast()
            page.recordingSavedByStop = recorder.directory.path
            recorder.finish { _ in }
        }
    }

    /// The agent's tool, session name and model, which the CLI sends with
    /// every command (`AgentIdentity` in browser-cli).
    private static func applyIdentity(_ args: [String: String], to controller: BrowserWindowController?) {
        controller?.agentIndicator?.update(
            agentTool: args["agent-tool"], name: args["agent-name"], model: args["agent-model"])
    }

    // MARK: - Pages

    /// What the agent window's strip shows for a command: its name and
    /// target, never typed text or a script, which may be private.
    private static func activityDescription(_ request: CLIRequest) -> String {
        let name = request.command.hasPrefix("page-") ? String(request.command.dropFirst(5)) : request.command
        let args = request.args
        switch request.command {
        case "page-click", "page-hover", "page-type", "page-select", "page-upload":
            let target = [args["ref"], args["selector"], args["text-target"].map { "\"\($0.prefix(40))\"" }]
                .compactMap { $0 }.first { !$0.isEmpty }
            return [name, target].compactMap { $0 }.joined(separator: " ")
        case "page-press":
            return [name, args["key"].map { keyDescription($0, args["modifiers"]) }].compactMap { $0 }.joined(separator: " ")
        case "page-navigate":
            let host = args["url"].flatMap { URL(string: $0)?.host }
            return [name, host].compactMap { $0 }.joined(separator: " ")
        default:
            return name.replacingOccurrences(of: "-", with: " ")
        }
    }

    /// Adds what the page did on its own during the command to its result.
    private static func reporting(_ page: AgentPage, _ completion: @escaping Completion) -> Completion {
        { response in
            let deliver: Completion = { response in
                guard response.page != nil else { return completion(response) }
                measuredInfo(page) { measured in
                    var result = response
                    var measured = measured
                    // How the main document arrived is known only to the command.
                    measured.httpStatus = response.page?.httpStatus
                    measured.loadError = response.page?.loadError
                    result.page = measured
                    completion(result)
                }
            }
            if let url = page.tab?.urlString, !url.isEmpty { page.lastSeenURL = url }
            guard !page.events.isEmpty else { return deliver(response) }
            var response = response
            response.pageEvents = page.events
            let lines = page.events.map { "Page: \($0)" }.joined(separator: "\n")
            page.events = []
            if response.ok {
                response.message = [response.message, lines].compactMap { $0 }.joined(separator: "\n")
            } else {
                response.error = [response.error, lines].compactMap { $0 }.joined(separator: "\n")
            }
            deliver(response)
        }
    }

    private static func prune() {
        for (id, page) in pages {
            guard let controller = page.controller, WindowManager.shared.windowControllers.contains(where: { $0 === controller }),
                  !page.isClosed else {
                page.markClosed()
                page.recorder?.cancel()
                pages[id] = nil
                closedPages[id] = page
                continue
            }
        }
    }

    private static func list(completion: @escaping Completion) {
        let ordered = pages.values.sorted { pageNumber($0) < pageNumber($1) }
        guard !ordered.isEmpty else {
            return completion(CLIResponse(ok: true, message: "0 page(s)", pages: []))
        }
        var result: [String: CLIPageInfo] = [:]
        for page in ordered {
            measuredInfo(page) { measured in
                result[page.id] = measured
                if result.count == ordered.count {
                    completion(CLIResponse(ok: true, message: "\(result.count) page(s)",
                                           pages: ordered.compactMap { result[$0.id] }))
                }
            }
        }
    }

    private static func measuredInfo(_ page: AgentPage, completion: @escaping (CLIPageInfo) -> Void) {
        guard let automation = page.automation else { return completion(info(page)) }
        var finished = false
        let deliver: (CGSize?) -> Void = { viewport in
            guard !finished else { return }
            finished = true
            completion(info(page, viewport: viewport))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { deliver(nil) }
        automation.measureViewport { result in
            guard case .success(let size) = result, size.width.isFinite, size.height.isFinite,
                  size.width > 0, size.height > 0 else { return deliver(nil) }
            deliver(size)
        }
    }

    /// A URL as it appears in a message. The full URL stays in the
    /// response's `page`; a data: or long signed URL would otherwise fill
    /// the agent's context with one line.
    static func shown(_ url: String, limit: Int = 200) -> String {
        guard url.count > limit else { return url }
        return "\(url.prefix(limit))… (\(url.count) characters)"
    }

    private static func info(_ page: AgentPage, viewport: CGSize? = nil) -> CLIPageInfo {
        let tab = page.tab
        let url = tab.map { $0.urlString.isEmpty ? "about:blank" : $0.urlString } ?? ""
        var info = CLIPageInfo(
            id: page.id,
            profileName: page.controller?.profile.name ?? "",
            isPrivate: page.controller?.isPrivate ?? false,
            url: url,
            title: tab?.title ?? "",
            isLoading: tab?.isLoading ?? false,
            isHeadless: page.controller?.agentPresentation == .headless,
            engine: tab?.engine.rawValue,
            openedBy: page.openedBy,
            zoomFactor: tab?.zoomFactor ?? 1,
            viewportWidth: viewport.map { Double($0.width) },
            viewportHeight: viewport.map { Double($0.height) })
        if certificateExceptionNote(page) != nil { info.certificateException = true }
        return info
    }

    /// Makes every tab a page opens in an agent window a page of its own.
    private final class TabObserver: TabLifecycleObserver {
        func tabLifecycleEvent(_ event: TabLifecycleEvent, tab: Tab, in controller: BrowserWindowController) {
            switch event {
            case .opened: AgentPages.adopt(tab, in: controller)
            case .closed: AgentPages.tabClosed(tab)
            default: break
            }
        }
    }
    private static let tabObserver = TabObserver()

    private static func adopt(_ tab: Tab, in controller: BrowserWindowController) {
        let inWindow = pages.values.filter { $0.controller === controller && !$0.isClosed }
        // A window's first tab is adopted by `open` itself; `opened` can
        // fire again for a tab already known (TabLifecycleEvent.opened).
        guard let first = inWindow.min(by: { pageNumber($0) < pageNumber($1) }),
              !inWindow.contains(where: { $0.owns(tab) }) else { return }
        // A popup knows its opener. A URL-only new tab (a ⌘-click) does
        // not, and `opened` fires before it is activated, so the tab in
        // front is the one whose link it was.
        let opener = inWindow.first { $0.tab?.isOpener(of: tab) == true }
            ?? inWindow.first { $0.tab === controller.activeTab }
            ?? first
        let page = AgentPage(id: "p\(nextNumber)", controller: controller, tab: tab, openedBy: opener.id)
        nextNumber += 1
        page.showsCursor = opener.showsCursor
        page.acceptsDialogs = opener.acceptsDialogs
        page.promptText = opener.promptText
        page.allowsPopups = opener.allowsPopups
        page.insecureHosts = opener.insecureHosts
        page.isStoppedByUser = opener.isStoppedByUser
        pages[page.id] = page
        _ = page.automation
        opener.events.append("opened \(page.id) as a new tab; its commands take \(page.id), and \(opener.id) stays on this page")
    }

    private static func tabClosed(_ tab: Tab) {
        for (id, page) in pages where page.owns(tab) {
            page.markClosed()
            page.recorder?.cancel()
            page.recorder = nil
            pages[id] = nil
            closedPages[id] = page
        }
    }

    private static func open(_ args: [String: String], completion: @escaping Completion) {
        let insecureHosts: Set<String>
        switch requestedInsecureHosts(args) {
        case .success(let hosts): insecureHosts = hosts
        case .failure(let refusal): return completion(.failure(refusal.description))
        }
        if let openerId = args["opener"] {
            guard let opener = pages[openerId], !opener.isClosed else {
                return completion(.failure(closedPages[openerId]?.closedExplanation ?? "No agent page \(openerId) to open from."))
            }
            guard !opener.isStoppedByUser else { return completion(.failure(opener.stoppedExplanation)) }
            return popup(from: opener, args, completion: reporting(opener, completion))
        }
        let size: CLIPageSize?
        do { size = try CLIPageSize.parse(args) }
        catch { return completion(.failure(error.localizedDescription)) }
        let url = args["url"].flatMap { $0.isEmpty ? nil : $0 } ?? "about:blank"
        if let refusal = extensionPageRefusal(url) { return completion(.failure(refusal)) }
        let profile: Profile
        var profileCreationNote = ""
        let isPrivate = args["private"] == "true"
        if isPrivate {
            profile = Profile(id: "\(Profile.privateIdPrefix)\(UUID().uuidString)", name: "Private", colorHex: "#3a3a3c")
        } else if let name = args["profile"] {
            guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return completion(.failure("--profile requires a non-blank name."))
            }
            if ProfileManager.shared.profile(named: name) == nil { profileCreationNote = " (created)" }
            profile = ProfileManager.shared.profileOrCreate(named: name)
        } else {
            profile = ProfileManager.shared.fallbackProfile
        }
        let engine = EngineRulesStore.shared.decide(url: url, trigger: .newTab, currentEngine: nil, override: nil).engine
        if !isPrivate, let refusal = extensionRefusal(profile: profile, engine: engine) { return completion(.failure(refusal)) }

        let controller = WindowManager.shared.openNewWindow(
            profile: profile, initialURL: url, isPrivate: isPrivate, activateApp: false,
            agentPresentation: args["headless"] == "true" ? .headless : .headed)
        if !isPrivate, let actual = controller.activeTab?.engine, actual != engine,
           let refusal = extensionRefusal(profile: profile, engine: actual) {
            controller.window?.close()
            return completion(.failure(refusal))
        }
        if let size {
            do { try controller.resizeAgentPage(size) }
            catch {
                controller.window?.close()
                return completion(.failure(error.localizedDescription))
            }
        }

        TabLifecycleCenter.shared.addObserver(tabObserver)
        let page = AgentPage(id: "p\(nextNumber)", controller: controller, tab: controller.activeTab)
        nextNumber += 1
        controller.agentIndicator?.update(pageId: page.id)
        applyIdentity(args, to: controller)
        page.showsCursor = args["cursor"] == "true"
        page.acceptsDialogs = args["dialogs"] == "accept"
        page.allowsPopups = args["allow-popups"] == "true"
        page.insecureHosts = insecureHosts
        pages[page.id] = page
        page.automation?.prepare { _ in }
        let completion = reporting(page, completion)

        let finishOpen = {
            guard args["no-wait"] != "true" else {
                return completion(CLIResponse(ok: true, message: "Opened \(page.id) in profile '\(profile.name)'\(profileCreationNote).", page: info(page)))
            }
            let loaded = reportingLoad(page, since: nil, completion)
            wait(page, args, defaultTimeout: defaultOpenTimeout) { response in
                guard response.ok else {
                    return loaded(CLIResponse(ok: false, error: "Opened \(page.id), but: \(response.error ?? "the wait failed")", page: info(page)))
                }
                loaded(CLIResponse(ok: true, message: "Opened \(page.id) in profile '\(profile.name)'\(profileCreationNote): \(shown(info(page).url))", page: info(page)))
            }
        }
        let failViewport: (EngineAutomationError) -> Void = { error in
            close(page) { _ in
                completion(.failure("Could not open an exact viewport: \(error.message). The agent window was closed."))
            }
        }
        if let size, size.isViewport {
            awaitLiveAutomation(page, timeout: defaultOpenTimeout) { result in
                switch result {
                case .failure(let error):
                    failViewport(error)
                case .success(let automation):
                    // Preparation proves the native browser exists, without waiting for its document to load.
                    // Apply the viewport once: an unsupported native API is a permanent failure, not startup lag.
                    automation.setExactViewport(CGSize(width: size.width, height: size.height)) { result in
                        switch result {
                        case .success:
                            page.requestedViewport = CGSize(width: size.width, height: size.height)
                            page.viewportAutomation = automation
                            finishOpen()
                        case .failure(let error):
                            failViewport(error)
                        }
                    }
                }
            }
        } else { finishOpen() }
    }

    private static func awaitLiveAutomation(
        _ page: AgentPage,
        timeout: TimeInterval,
        completion: @escaping (Result<EngineTabAutomation, EngineAutomationError>) -> Void
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        func poll() {
            guard page.closedAt == nil, page.controller != nil, pages[page.id] === page else {
                return completion(.failure(EngineAutomationError(page.closedExplanation)))
            }
            guard let automation = page.automation else {
                return completion(.failure(EngineAutomationError("\(page.id)'s engine has no automation.")))
            }
            automation.prepare { result in
                guard page.closedAt == nil, page.controller != nil, pages[page.id] === page else {
                    return completion(.failure(EngineAutomationError(page.closedExplanation)))
                }
                switch result {
                case .success: completion(.success(automation))
                case .failure(let error):
                    guard Date() < deadline else {
                        return completion(.failure(EngineAutomationError("Timed out after \(Int(timeout * 1000)) ms waiting for \(page.id)'s live engine: \(error)")))
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval, execute: poll)
                }
            }
        }
        poll()
    }

    // MARK: - Certificate exceptions for local dev hosts

    /// The hosts `--allow-insecure-host` names, each checked to be this
    /// machine now. The check runs again at every certificate error, since
    /// what a name resolves to can change.
    private static func requestedInsecureHosts(_ args: [String: String]) -> Result<Set<String>, AgentInsecureHostPolicy.HostError> {
        guard let value = args["allow-insecure-host"] else { return .success([]) }
        do {
            let hosts = try AgentInsecureHostPolicy.parseHosts(value)
            for host in hosts.sorted() {
                if case .refuse(let why) = AgentInsecureHostPolicy.check(host: host, resolve: LoopbackHost.resolve) {
                    return .failure(AgentInsecureHostPolicy.HostError(insecureHostRefusal(why)))
                }
            }
            return .success(hosts)
        } catch let error as AgentInsecureHostPolicy.HostError {
            return .failure(error)
        } catch {
            return .failure(AgentInsecureHostPolicy.HostError(String(describing: error)))
        }
    }

    private static func insecureHostRefusal(_ why: String) -> String {
        "Refused --allow-insecure-host: \(why). It works only for a host on this machine: localhost, *.localhost, "
            + "127.0.0.0/8, ::1, or a name that resolves only to those (for example through /etc/hosts)."
    }

    /// Adds the command's `--allow-insecure-host` hosts to the page's list.
    /// Answers the refusal when one is not this machine.
    private static func addInsecureHosts(_ args: [String: String], to page: AgentPage) -> String? {
        switch requestedInsecureHosts(args) {
        case .success(let hosts):
            page.insecureHosts.formUnion(hosts)
            page.refusedInsecureHosts.subtract(hosts)
            return nil
        case .failure(let refusal):
            return refusal.description
        }
    }

    /// Whether `tab`'s agent page may load past a certificate error on
    /// `host` (Tab.engineTabShouldTrustCertificate, for a window that does
    /// not use the user's exceptions). A listed host that is no longer only
    /// this machine is refused, and the page's next result says why.
    static func trustsInsecureHost(_ host: String, in tab: Tab) -> Bool {
        guard let page = pages.values.first(where: { $0.owns(tab) })
                ?? pages.values.first(where: { $0.controller?.tabs.contains { $0 === tab } == true }),
              !page.insecureHosts.isEmpty
        else { return false }
        switch AgentInsecureHostPolicy.decide(host: host, allowList: page.insecureHosts, resolve: LoopbackHost.resolve) {
        case .notListed:
            return false
        case .trust:
            return true
        case .refuse(let why):
            let key = LoopbackHost.normalized(host)
            if page.refusedInsecureHosts.insert(key).inserted {
                page.events.append("certificate error on \(key) not accepted. \(insecureHostRefusal(why))")
            }
            return false
        }
    }

    /// Says so when the page on screen loaded past a certificate error.
    /// Only an agent's `--allow-insecure-host` can do that in its window,
    /// so only a listed host is considered.
    ///
    /// The engine's own flag is not enough: a tab that reuses a connection
    /// another tab of the profile already accepted gets no certificate
    /// challenge, so WebKit never marks it. The page's certificate is
    /// checked here as well.
    private static func certificateExceptionNote(_ page: AgentPage) -> String? {
        guard let tab = page.tab, let status = tab.browser?.securityStatus(), status.isSecureConnection,
              let host = SiteIdentity.host(forURLString: tab.urlString) else { return nil }
        // Chromium's own error page for a refused certificate reports a
        // certificate error too, so a failed load never counts.
        guard page.insecureHosts.contains(LoopbackHost.normalized(host)), tab.browser?.mainDocumentLoad?.error == nil,
              status.hasCertificateError || status.serverTrust.map({ !systemTrusts($0, host: host) }) == true
        else { return nil }
        return "Note: \(host) loaded with a certificate exception (--allow-insecure-host; its certificate is not valid for this host, accepted because \(host) is this machine)."
    }

    /// certificateExceptionNote, once the engine can tell. A WebKit popup
    /// is ready for its page's script before WebKit reports how it was
    /// secured, so a page on a listed https host is asked again for a short
    /// time. Any other page answers at once.
    private static func awaitCertificateExceptionNote(_ page: AgentPage, completion: @escaping (String?) -> Void) {
        let deadline = Date().addingTimeInterval(1.5)
        func poll() {
            let note = certificateExceptionNote(page)
            guard note == nil, Date() < deadline, let url = page.tab.flatMap({ URL(string: $0.urlString) }),
                  url.scheme?.lowercased() == "https", let host = url.host,
                  page.insecureHosts.contains(LoopbackHost.normalized(host))
            else { return completion(note) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1, execute: poll)
        }
        poll()
    }

    /// Whether the system trusts the chain in `trust` for `host`, judged
    /// again here with the host named, whatever policy the engine left on it.
    private static func systemTrusts(_ trust: SecTrust, host: String) -> Bool {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], !chain.isEmpty else { return false }
        var check: SecTrust?
        guard SecTrustCreateWithCertificates(chain as CFArray, SecPolicyCreateSSL(true, host as CFString), &check) == errSecSuccess,
              let check else { return false }
        return SecTrustEvaluateWithError(check, nil)
    }

    /// Agent pages and the profile's extensions never meet (see
    /// ExtensionIsolationPolicy); the tab refuses an extension page too, but
    /// silently, so the command says why first.
    private static func extensionPageRefusal(_ url: String) -> String? {
        guard ExtensionIsolationPolicy.isExtensionURL(url), !CommandLineArgs.allowsAgentExtensions else { return nil }
        return "Agent pages never open extension pages (\(shown(url, limit: 80))), and extensions do not run in them. "
            + "To test an extension, launch a scratch instance with --profiles-root <dir> \(ExtensionIsolationPolicy.allowAgentExtensionsFlag)."
    }

    /// Closes the page's tab, or its whole window when no other page is in it.
    private static func close(_ page: AgentPage, completion: @escaping Completion) {
        page.recorder?.cancel()
        page.recorder = nil
        pages[page.id] = nil
        let others = pages.values.contains { $0.controller === page.controller && !$0.isClosed }
        if others, let controller = page.controller, let tab = page.tab,
           let index = controller.tabs.firstIndex(where: { $0 === tab }) {
            controller.closeTab(at: index)
        } else {
            page.controller?.window?.close()
        }
        completion(CLIResponse(ok: true, message: "Closed \(page.id)."))
    }

    private static func reload(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let tab = page.tab else { return completion(.failure("\(page.id) has no tab")) }
        if let refusal = addInsecureHosts(args, to: page) { return completion(.failure(refusal)) }
        let before = tab.browser?.mainDocumentLoad?.sequence
        tab.reload()
        guard args["no-wait"] != "true" else { return completion(CLIResponse(ok: true, message: "Reloading \(shown(info(page).url)).", page: info(page))) }
        let loaded = reportingLoad(page, since: before, completion)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            wait(page, args, defaultTimeout: defaultOpenTimeout, completion: loaded)
        }
    }

    private static func navigate(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let url = args["url"], !url.isEmpty, let tab = page.tab else { return completion(.failure("navigate requires a url")) }
        if let refusal = extensionPageRefusal(url) { return completion(.failure(refusal)) }
        if let refusal = addInsecureHosts(args, to: page) { return completion(.failure(refusal)) }
        let before = tab.browser?.mainDocumentLoad?.sequence
        tab.load(url: url)
        guard args["no-wait"] != "true" else { return completion(CLIResponse(ok: true, message: "Loading \(url).", page: info(page))) }
        let loaded = reportingLoad(page, since: before, completion)
        // The old document is still there for a moment; let the load start
        // before the first poll can see it as complete.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            wait(page, args, defaultTimeout: defaultOpenTimeout, completion: loaded)
        }
    }

    /// Adds how the main document's load ended to an open, navigate or
    /// reload result: its HTTP status for --json, and in words when the
    /// page is a server error or never arrived. A page that loaded empty
    /// with HTTP 431 otherwise looks like a page that loaded, until a wait
    /// times out. Only a load that ended after `before` counts, so an old
    /// page's status is never reported for a new one.
    private static func reportingLoad(_ page: AgentPage, since before: Int?, _ completion: @escaping Completion) -> Completion {
        { response in
            guard let load = page.tab?.browser?.mainDocumentLoad, load.sequence != before else { return completion(response) }
            var response = response
            response.page?.httpStatus = load.httpStatus
            response.page?.loadError = load.error
            if let note = certificateExceptionNote(page) {
                if response.ok {
                    response.message = [response.message, note].compactMap { $0 }.joined(separator: " ")
                } else {
                    response.error = [response.error, note].compactMap { $0 }.joined(separator: " ")
                }
            }
            if let problem = load.problem {
                let note = "Warning: \(problem) for \(shown(load.url)), so this is not the page that was asked for."
                if response.ok {
                    response.message = [response.message, note].compactMap { $0 }.joined(separator: " ")
                } else {
                    response.error = [response.error, note].compactMap { $0 }.joined(separator: " ")
                }
            }
            completion(response)
        }
    }

    /// An agent page never runs the profile's extensions. Where an engine
    /// loads them into every tab of a profile, with no way to keep one tab
    /// out (Chromium's, see Engines.extensionsReachEveryTab), the page cannot
    /// open there at all.
    private static func extensionRefusal(profile: Profile, engine: EngineChoice) -> String? {
        guard !CommandLineArgs.allowsAgentExtensions,
              Engines.extensionsReachEveryTab(engine: engine, profileId: profile.id) else { return nil }
        return "Profile '\(profile.name)' runs extensions in \(engine.displayName) tabs, and they would run in this agent page too. "
            + "Open it with --private, in a profile without \(engine.displayName) extensions, or in another engine. "
            + "To test an extension, launch a scratch instance with --profiles-root <dir> --allow-agent-extensions."
    }

    // MARK: - Engine access

    /// The page's tab automation, made ready to act (focus emulated) first.
    private static func automation(
        _ page: AgentPage,
        completion: @escaping Completion,
        then body: @escaping (EngineTabAutomation) -> Void
    ) {
        guard !page.isStoppedByUser else { return completion(.failure(page.stoppedExplanation)) }
        guard let tab = page.tab else { return completion(.failure("\(page.id) has no tab")) }
        // Per tab: the page's engine was picked by the engine rules when it
        // opened, and an agent's tab stays in it (Tab.holdsEngine).
        guard tab.capabilities.agentControl else {
            return completion(.failure("\(page.id)'s engine (\(tab.engine.rawValue)) has no agent control"))
        }
        if page.requestedViewport != nil {
            awaitLiveAutomation(page, timeout: defaultOpenTimeout) { result in
                switch result {
                case .failure(let error): completion(.failure(error.message))
                case .success(let automation):
                    guard !page.isStoppedByUser else { return completion(.failure(page.stoppedExplanation)) }
                    applyRequestedViewport(page, automation: automation, completion: completion, then: body)
                }
            }
        } else {
            guard let automation = page.automation else {
                return completion(.failure("\(page.id)'s tab has no live page yet"))
            }
            automation.prepare { result in
                if case .failure(let error) = result { return completion(.failure(error.message)) }
                guard !page.isStoppedByUser else { return completion(.failure(page.stoppedExplanation)) }
                body(automation)
            }
        }
    }

    private static func applyRequestedViewport(
        _ page: AgentPage,
        automation: EngineTabAutomation,
        completion: @escaping Completion,
        then body: @escaping (EngineTabAutomation) -> Void
    ) {
        guard let viewport = page.requestedViewport, page.viewportAutomation !== automation else { return body(automation) }
        automation.setExactViewport(viewport) { result in
            switch result {
            case .success:
                page.viewportAutomation = automation
                body(automation)
            case .failure(let error): completion(.failure(error.message))
            }
        }
    }

    private static func run(
        _ automation: EngineTabAutomation,
        _ body: String,
        completion: @escaping Completion,
        then: @escaping (Any?) -> Void
    ) {
        automation.evaluate(AgentPageScript.call(body)) { result in
            switch result {
            case .failure(let error): completion(.failure(pageError(error)))
            case .success(let value): then(value)
            }
        }
    }

    /// A script error as the page threw it, without the engine's own
    /// "Error: " prefix: the CLI adds its own.
    private static func pageError(_ error: EngineAutomationError) -> String {
        error.message.hasPrefix("Error: ") ? String(error.message.dropFirst(7)) : error.message
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ value: Any?) -> T? {
        guard let value, JSONSerialization.isValidJSONObject(value) || value is [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: value) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    private static func targetLiteral(_ args: [String: String]) -> String? {
        let ref = args["ref"].flatMap { $0.isEmpty ? nil : $0 }
        let selector = args["selector"].flatMap { $0.isEmpty ? nil : $0 }
        let text = args["text-target"].flatMap { $0.isEmpty ? nil : $0 }
        let role = args["role"].flatMap { $0.isEmpty ? nil : $0 }
        guard ref != nil || selector != nil || text != nil else { return nil }
        return AgentPageScript.target(ref: ref, selector: selector, text: text, role: role)
    }

    private struct TargetPoint: Decodable {
        let x: Double
        let y: Double
        let obscured: Bool
        let password: Bool
        /// The element's document is served from this machine.
        let loopback: Bool
        let element: CLIPageElement
        /// How many elements the target matched; this is the best-ranked.
        let matches: Int

        /// " (1 of 3 matches)" when the target was ambiguous.
        var matchesNote: String { matches > 1 ? " (1 of \(matches) matches)" : "" }
    }

    /// Scrolls the target into view and finds where to click it.
    private static func locate(
        _ automation: EngineTabAutomation,
        _ target: String,
        completion: @escaping Completion,
        then: @escaping (TargetPoint) -> Void
    ) {
        run(automation, "const r = A.resolveInfo(\(target)); const p = A.point(r.el); p.matches = r.matches; return p;", completion: completion) { value in
            guard let point = decode(TargetPoint.self, value) else { return completion(.failure("could not locate the target")) }
            then(point)
        }
    }

    /// Moves the drawn cursor first when the page shows one, so a recording
    /// sees the pointer travel before the click lands.
    /// Every pointer action passes through here just before it acts, so it
    /// is also where a Stop that came in during the locate is honoured.
    private static func moveCursor(
        _ page: AgentPage,
        _ automation: EngineTabAutomation,
        to point: TargetPoint,
        completion: @escaping Completion,
        then: @escaping () -> Void
    ) {
        let act = {
            guard !page.isStoppedByUser else { return completion(.failure(page.stoppedExplanation)) }
            then()
        }
        guard page.showsCursor else { return act() }
        automation.evaluate(AgentPageScript.call("A.cursor(\(point.x), \(point.y), false); return true;")) { _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + cursorMoveDelay, execute: act)
        }
    }

    private static func pressCursor(_ page: AgentPage, _ automation: EngineTabAutomation, at point: TargetPoint) {
        guard page.showsCursor else { return }
        automation.evaluate(AgentPageScript.call("A.cursor(\(point.x), \(point.y), true); setTimeout(() => A.cursor(\(point.x), \(point.y), false), 150); return true;")) { _ in }
    }

    // MARK: - Reading

    private static func snapshot(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        let maxText = args["max-text"].flatMap(Int.init) ?? 20000
        let maxElements = args["max-elements"].flatMap(Int.init) ?? 800
        automation(page, completion: completion) { automation in
            run(automation, "return A.snapshot(\(maxText), \(maxElements));", completion: completion) { value in
                guard let snapshot = decode(CLIPageSnapshot.self, value) else {
                    return completion(.failure("the page returned an unreadable snapshot"))
                }
                completion(CLIResponse(
                    ok: true,
                    message: "\(snapshot.elements.count) element(s)",
                    page: info(page),
                    snapshot: snapshot))
            }
        }
    }

    private static func evaluate(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let expression = args["expression"], !expression.isEmpty else { return completion(.failure("eval requires an expression")) }
        automation(page, completion: completion) { automation in
            let finish = { (result: Result<Any?, EngineAutomationError>) in
                switch result {
                case .failure(let error): completion(.failure(pageError(error)))
                case .success(let value):
                    let json = CLIJSONValue(foundation: value)
                    completion(CLIResponse(ok: true, message: render(json), value: json))
                }
            }
            // An expression first; statements (`a(); return b`) do not parse
            // as one, so they are run again as the body of a function.
            automation.evaluate(jsonSafe(expression, asStatements: false)) { result in
                if case .failure(let error) = result, error.message.contains("SyntaxError") {
                    // The function body's own error is the real one, unless
                    // the code is no valid JavaScript at all.
                    return automation.evaluate(jsonSafe(expression, asStatements: true)) { retry in
                        if case .failure(let retryError) = retry, retryError.message.contains("SyntaxError") { return finish(result) }
                        finish(retry)
                    }
                }
                finish(result)
            }
        }
    }

    /// `expression`, with a value JSON cannot carry made into one it can:
    /// an element becomes its HTML (cut short), a function its source, and
    /// a cycle "[Circular]". A returned promise is awaited. As statements,
    /// the code is a function body and its `return` is the value.
    private static func jsonSafe(_ expression: String, asStatements: Bool) -> String {
        let evaluation = asStatements
            ? "await (async () => {\n\(expression)\n})()"
            : "await (\n\(expression)\n)"
        return """
        (async () => {
          const value = \(evaluation);
          const seen = new WeakSet();
          const node = (n) => {
            const html = n.outerHTML ?? n.textContent ?? n.nodeName;
            return html.length > 2000 ? html.slice(0, 1999) + '…' : html;
          };
          const replace = (key, v) => {
            if (typeof v === 'function') return String(v);
            if (typeof v === 'bigint') return v.toString();
            if (typeof Node !== 'undefined' && v instanceof Node) return node(v);
            if (v && typeof v === 'object') {
              if (seen.has(v)) return '[Circular]';
              seen.add(v);
            }
            return v;
          };
          const text = JSON.stringify(value, replace);
          return text === undefined ? null : JSON.parse(text);
        })()
        """
    }

    private static func render(_ value: CLIJSONValue) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        guard let data = try? encoder.encode(value) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Waiting

    private enum Condition {
        case loaded
        case selector(String, gone: Bool)
        case text(String, gone: Bool)
        case script(String)
        case urlContains(String)
        /// No request in flight and no DOM change for the interval.
        case idle(TimeInterval)
    }

    /// Waits for the page to finish loading, then for every condition in
    /// `args` at once: `selector`, `text`, `js` (truthy), `url` (contains),
    /// with `gone` turning the selector/text ones into "until it is gone".
    private static func wait(_ page: AgentPage, _ args: [String: String], defaultTimeout: TimeInterval, completion: @escaping Completion) {
        let gone = args["gone"] == "true"
        var conditions: [Condition] = [.loaded]
        if let selector = args["wait-selector"], !selector.isEmpty { conditions.append(.selector(selector, gone: gone)) }
        if let text = args["wait-text"], !text.isEmpty { conditions.append(.text(text, gone: gone)) }
        if let script = args["wait-js"], !script.isEmpty { conditions.append(.script(script)) }
        if let url = args["wait-url"], !url.isEmpty { conditions.append(.urlContains(url)) }
        if args["wait-idle"] == "true" { conditions.append(.idle(idleQuietInterval)) }
        let timeout = args["timeout"].flatMap(Double.init).map { $0 / 1000 } ?? defaultTimeout
        let deadline = Date().addingTimeInterval(timeout)

        func poll() {
            guard page.controller != nil else { return completion(.failure(page.closedExplanation)) }
            guard !page.isStoppedByUser else { return completion(.failure(page.stoppedExplanation)) }
            check(page, conditions[...]) { met in
                if met {
                    return completion(CLIResponse(ok: true, message: "Ready: \(shown(info(page).url))", page: info(page)))
                }
                guard Date() < deadline else {
                    let waits = conditions.map(describe).joined(separator: ", ")
                    return completion(CLIResponse(ok: false, error: "Timed out after \(Int(timeout * 1000)) ms waiting on \(page.id) for \(waits). It is at \(shown(info(page).url)).", page: info(page)))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval, execute: poll)
            }
        }
        poll()
    }

    private static func describe(_ condition: Condition) -> String {
        switch condition {
        case .loaded: return "the page to load"
        case .selector(let selector, let gone): return "selector \(selector) \(gone ? "to go" : "to show")"
        case .text(let text, let gone): return "text \"\(text)\" \(gone ? "to go" : "to show")"
        case .script(let script): return "\(script) to be true"
        case .urlContains(let fragment): return "a URL with \(fragment)"
        case .idle(let interval): return "the page to be idle for \(Int(interval * 1000)) ms"
        }
    }

    /// Runs `body`, then with `--wait-idle` waits for the page to settle
    /// before reporting, so the result describes the page after the action.
    private static func thenSettle(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion, _ body: @escaping (@escaping Completion) -> Void) {
        guard args["wait-idle"] == "true" else { return body(completion) }
        body { response in
            guard response.ok else { return completion(response) }
            let started = Date()
            var waitArgs = args
            for key in ["wait-selector", "wait-text", "wait-js", "wait-url"] { waitArgs[key] = nil }
            wait(page, waitArgs, defaultTimeout: defaultWaitTimeout) { settled in
                var response = response
                response.page = info(page)
                let elapsed = String(format: "%.1f", Date().timeIntervalSince(started))
                if settled.ok {
                    response.message = [response.message, "Settled after \(elapsed) s at \(shown(info(page).url))."].compactMap { $0 }.joined(separator: " ")
                    completion(response)
                } else {
                    completion(CLIResponse(ok: false, error: [response.message, settled.error].compactMap { $0 }.joined(separator: " "), page: info(page), element: response.element))
                }
            }
        }
    }

    private static func check(_ page: AgentPage, _ conditions: ArraySlice<Condition>, completion: @escaping (Bool) -> Void) {
        guard let condition = conditions.first else { return completion(true) }
        guard let tab = page.tab, let automation = page.automation else { return completion(false) }
        let next = { (met: Bool) in
            met ? check(page, conditions.dropFirst(), completion: completion) : completion(false)
        }
        // An error here is usually a document being replaced mid-poll: not
        // met yet, try again.
        let ask = { (body: String) in
            automation.evaluate(AgentPageScript.call(body)) { result in
                if case .success(let value) = result { next((value as? Bool) == true) } else { next(false) }
            }
        }
        switch condition {
        case .loaded:
            guard !tab.isLoading else { return completion(false) }
            // A WebKit tab can sit on its first, empty about:blank document,
            // complete and not loading, before its real load starts. That is
            // only "loaded" when about:blank is what was asked for.
            let wantsBlank = tab.urlString.isEmpty || tab.urlString == "about:blank"
            ask("return document.readyState === 'complete' && (\(wantsBlank) || location.href !== 'about:blank');")
        case .selector(let selector, let gone):
            ask("return A.has(\(AgentPageScript.literal(selector)), null) !== \(gone);")
        case .text(let text, let gone):
            ask("return A.has(null, \(AgentPageScript.literal(text))) !== \(gone);")
        case .script(let script):
            ask("return !!(await (async () => (\(script)))());")
        case .urlContains(let fragment):
            next(tab.urlString.contains(fragment))
        case .idle(let interval):
            ask("return A.idle(\(Int(interval * 1000))).idle;")
        }
    }

    // MARK: - Acting

    private static func click(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let target = targetLiteral(args) else { return completion(.failure("click requires a ref, --selector or --text")) }
        thenSettle(page, args, completion: completion) { completion in
            automation(page, completion: completion) { automation in
                locate(automation, target, completion: completion) { point in
                    moveCursor(page, automation, to: point, completion: completion) {
                        pressCursor(page, automation, at: point)
                        automation.click(at: CGPoint(x: point.x, y: point.y), clickCount: args["double"] == "true" ? 2 : 1) { result in
                            if case .failure(let error) = result { return completion(.failure(error.message)) }
                            let note = point.obscured ? " (another element covers its centre, which got the click)" : ""
                            completion(CLIResponse(ok: true, message: "Clicked \(describe(point.element))\(point.matchesNote)\(note).", element: point.element, matches: point.matches))
                        }
                    }
                }
            }
        }
    }

    private static func hover(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let target = targetLiteral(args) else { return completion(.failure("hover requires a ref, --selector or --text")) }
        automation(page, completion: completion) { automation in
            locate(automation, target, completion: completion) { point in
                moveCursor(page, automation, to: point, completion: completion) {
                    automation.mouseMove(to: CGPoint(x: point.x, y: point.y)) { result in
                        if case .failure(let error) = result { return completion(.failure(error.message)) }
                        // The tooltip the hover would show is drawn outside
                        // the page, so it is reported here instead.
                        var notes: [String] = []
                        if let title = point.element.title { notes.append("title: \"\(title)\"") }
                        if let description = point.element.description { notes.append("described as: \"\(description)\"") }
                        if let shortcut = point.element.shortcut { notes.append("shortcut: \(shortcut)") }
                        let detail = notes.isEmpty ? "" : " (\(notes.joined(separator: "; ")))"
                        completion(CLIResponse(ok: true, message: "Hovering \(describe(point.element))\(point.matchesNote)\(detail).", element: point.element, matches: point.matches))
                    }
                }
            }
        }
    }

    private struct FocusState: Decodable {
        let password: Bool
        let loopback: Bool
        let element: CLIPageElement?
    }

    /// Why typing into a password field is refused, or nil when it may go
    /// ahead. `--allow-password` lets a local test password in, and only on
    /// a page served from this machine, so no real site's password field is
    /// ever typed into. A saved password is never what gets typed: the text
    /// is the agent's own.
    private static func passwordRefusal(password: Bool, loopback: Bool, _ args: [String: String]) -> String? {
        guard password else { return nil }
        guard args["allow-password"] == "true" else {
            return "Refused: the focused field is a password field. Agents never type into password fields, except a test password on localhost with --allow-password."
        }
        guard loopback else {
            return "Refused: --allow-password works only on a page served from this machine (localhost, *.localhost, 127.0.0.1, ::1)."
        }
        return nil
    }

    private static func focusState(_ automation: EngineTabAutomation, completion: @escaping Completion, then: @escaping (FocusState) -> Void) {
        run(automation, """
            const el = A.deepActive();
            return {password: A.isPassword(el), loopback: A.onLoopback(el), element: el && el !== document.body && el !== document.documentElement ? A.describe(el) : null};
            """, completion: completion) { value in
            guard let state = decode(FocusState.self, value) else { return completion(.failure("could not read the focused element")) }
            then(state)
        }
    }

    private static func type(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let text = args["text"] else { return completion(.failure("type requires text")) }
        let delay = (args["delay"].flatMap(Double.init) ?? 0) / 1000
        thenSettle(page, args, completion: completion) { completion in
            automation(page, completion: completion) { automation in
                let typeIntoFocus = {
                    focusState(automation, completion: completion) { state in
                        if let refusal = passwordRefusal(password: state.password, loopback: state.loopback, args) { return completion(.failure(refusal)) }
                        let afterClear = {
                            insert(page, text, into: automation, delay: delay) { result in
                                if case .failure(let error) = result { return completion(.failure(error.message)) }
                                let done = {
                                    completion(CLIResponse(ok: true, message: "Typed \(text.count) character(s)\(state.element.map { " into \(describe($0))" } ?? "").", element: state.element))
                                }
                                guard args["submit"] == "true", let enter = EngineAutomationKey(name: "Enter") else { return done() }
                                automation.pressKey(enter, modifiers: []) { _ in done() }
                            }
                        }
                        guard args["clear"] == "true" else { return afterClear() }
                        run(automation, """
                            const el = A.deepActive();
                            if (el && typeof el.select === 'function') el.select(); else (el ? el.ownerDocument : document).execCommand('selectAll');
                            return true;
                            """, completion: completion) { _ in
                            guard text.isEmpty, let backspace = EngineAutomationKey(name: "Backspace") else { return afterClear() }
                            automation.pressKey(backspace, modifiers: []) { _ in afterClear() }
                        }
                    }
                }
                guard let target = targetLiteral(args) else { return typeIntoFocus() }
                locate(automation, target, completion: completion) { point in
                    if let refusal = passwordRefusal(password: point.password, loopback: point.loopback, args) { return completion(.failure(refusal)) }
                    moveCursor(page, automation, to: point, completion: completion) {
                        pressCursor(page, automation, at: point)
                        automation.click(at: CGPoint(x: point.x, y: point.y), clickCount: 1) { result in
                            if case .failure(let error) = result { return completion(.failure(error.message)) }
                            typeIntoFocus()
                        }
                    }
                }
            }
        }
    }

    /// The whole string at once, or one character at a time `delay` apart,
    /// which is what a recording of someone typing looks like.
    private static func insert(
        _ page: AgentPage,
        _ text: String,
        into automation: EngineTabAutomation,
        delay: TimeInterval,
        completion: @escaping (Result<Void, EngineAutomationError>) -> Void
    ) {
        guard delay > 0, text.count > 1 else {
            return text.isEmpty ? completion(.success(())) : automation.insertText(text, completion: completion)
        }
        var remaining = Substring(text)
        func next() {
            guard let character = remaining.first else { return completion(.success(())) }
            guard !page.isStoppedByUser else { return completion(.failure(EngineAutomationError(page.stoppedExplanation))) }
            remaining = remaining.dropFirst()
            automation.insertText(String(character)) { result in
                if case .failure = result { return completion(result) }
                DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: next)
            }
        }
        next()
    }

    private static func press(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let name = args["key"], let key = EngineAutomationKey(name: name) else {
            return completion(.failure("press requires a key: Enter, Escape, Tab, Backspace, Delete, Space, ArrowUp/Down/Left/Right, Home, End, PageUp, PageDown, or one character"))
        }
        var modifiers: EngineAutomationModifiers = []
        for part in (args["modifiers"] ?? "").lowercased().split(separator: ",") {
            switch part.trimmingCharacters(in: .whitespaces) {
            case "cmd", "command", "meta": modifiers.insert(.command)
            case "ctrl", "control": modifiers.insert(.control)
            case "alt", "option", "opt": modifiers.insert(.alt)
            case "shift": modifiers.insert(.shift)
            default: return completion(.failure("unknown modifier '\(part)'"))
            }
        }
        thenSettle(page, args, completion: completion) { completion in
            automation(page, completion: completion) { automation in
                focusState(automation, completion: completion) { state in
                    // Named keys only move or submit; a character would type.
                    if key.text != nil, key.key != "Enter",
                       let refusal = passwordRefusal(password: state.password, loopback: state.loopback, args) {
                        return completion(.failure(refusal))
                    }
                    automation.pressKey(key, modifiers: modifiers) { result in
                        if case .failure(let error) = result { return completion(.failure(error.message)) }
                        completion(CLIResponse(ok: true, message: "Pressed \(keyDescription(name, args["modifiers"]))."))
                    }
                }
            }
        }
    }

    /// "Ctrl+Alt+Shift+Cmd+K": the key with the modifiers that were sent,
    /// so a log of commands shows the whole chord.
    private static func keyDescription(_ key: String, _ modifiers: String?) -> String {
        let parts = Set((modifiers ?? "").lowercased().split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
        var names: [String] = []
        if !parts.isDisjoint(with: ["ctrl", "control"]) { names.append("Ctrl") }
        if !parts.isDisjoint(with: ["alt", "option", "opt"]) { names.append("Alt") }
        if parts.contains("shift") { names.append("Shift") }
        if !parts.isDisjoint(with: ["cmd", "command", "meta"]) { names.append("Cmd") }
        names.append(key == " " ? "Space" : key)
        return names.joined(separator: "+")
    }

    /// How long a click waits for a tab it opened to become a page: WebKit
    /// opens one after the click itself is done.
    private static let popupGrace: TimeInterval = 0.3

    private static func afterPopupGrace(_ completion: @escaping Completion) -> Completion {
        { response in
            guard response.ok else { return completion(response) }
            DispatchQueue.main.asyncAfter(deadline: .now() + popupGrace) { completion(response) }
        }
    }

    private static func setPopups(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let mode = args["mode"], ["allow", "block"].contains(mode) else { return completion(.failure("popups takes allow or block")) }
        let allow = mode == "allow"
        let inWindow = pages.values.filter { $0.controller === page.controller && !$0.isClosed }
        for other in inWindow {
            other.allowsPopups = allow
            _ = other.automation
        }
        let ids = inWindow.sorted { pageNumber($0) < pageNumber($1) }.map(\.id).joined(separator: ", ")
        guard page.automation?.allowsPopupsWithoutGesture == allow else {
            return completion(.failure("\(page.id)'s engine could not change this here (an extension's page shares its settings with every page of the extension)."))
        }
        completion(CLIResponse(ok: true, message: allow
            ? "\(ids) may now open tabs with no click. Each one becomes a page of its own."
            : "\(ids) may now open a tab only from a click."))
    }

    /// Opens a page from `page`, as its own `window.open(url, name)`, so the
    /// new page shares its browsing-context group on WebKit. Answers with
    /// the new page, or says which existing tab the name reused.
    private static func popup(from page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let url = args["url"], !url.isEmpty else { return completion(.failure("popup requires a url")) }
        if let refusal = extensionPageRefusal(url) { return completion(.failure(refusal)) }
        // On the opener, so the new page starts with it (addPage).
        if let refusal = addInsecureHosts(args, to: page) { return completion(.failure(refusal)) }
        let name = args["name"] ?? "_blank"
        let known = Set(pages.keys)
        let allowed = page.allowsPopups
        page.allowsPopups = true
        func restore() {
            page.allowsPopups = allowed
            _ = page.automation
            for other in pages.values where other.openedBy == page.id && !known.contains(other.id) { other.allowsPopups = allowed }
        }
        page.bringToFront()
        automation(page, completion: { restore(); completion($0) }) { automation in
            let script = "return !!window.open(\(AgentPageScript.literal(url)), \(AgentPageScript.literal(name)));"
            run(automation, script, completion: { restore(); completion($0) }) { value in
                let deadline = Date().addingTimeInterval(5)
                func poll() {
                    if let opened = pages.values.first(where: { !known.contains($0.id) && $0.openedBy == page.id }) {
                        restore()
                        page.events.removeAll { $0.hasPrefix("opened \(opened.id) ") }
                        let label = name == "_blank" ? "" : " named \"\(name)\""
                        let respond: Completion = { response in
                            guard response.ok else {
                                return completion(CLIResponse(ok: false, error: "Opened \(opened.id) from \(page.id), but: \(response.error ?? "the wait failed")", page: info(opened)))
                            }
                            awaitCertificateExceptionNote(opened) { note in
                                let message = "Opened \(opened.id)\(label) from \(page.id): \(shown(info(opened).url))"
                                completion(CLIResponse(ok: true, message: [message, note].compactMap { $0 }.joined(separator: " "), page: info(opened)))
                            }
                        }
                        guard args["no-wait"] != "true" else { return respond(CLIResponse(ok: true)) }
                        return wait(opened, args, defaultTimeout: defaultOpenTimeout, completion: respond)
                    }
                    guard Date() < deadline else {
                        restore()
                        if value as? Bool == true, name != "_blank" {
                            return completion(CLIResponse(ok: true, message: "\(page.id) already had a tab named \"\(name)\" and loaded \(url) in it. `page list` shows which page it is."))
                        }
                        return completion(.failure("\(page.id) opened no tab: the engine refused window.open for \(url)."))
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + pollInterval, execute: poll)
                }
                poll()
            }
        }
    }

    private static func setDialogs(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        switch args["answer"] {
        case "accept": page.acceptsDialogs = true
        case "dismiss": page.acceptsDialogs = false
        default: return completion(.failure("dialogs takes accept or dismiss"))
        }
        if let text = args["prompt-text"] { page.promptText = text }
        completion(CLIResponse(ok: true, message: "\(page.id) now \(page.acceptsDialogs ? "accepts" : "dismisses") confirm() and prompt() dialogs."))
    }

    /// The app's own data (every profile's cookies, saved passwords and
    /// history) and the login keychains never go to a page.
    private static func isPrivateToTheApp(_ url: URL) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let refused = [
            CommandLineArgs.profilesRootPath(),
            CommandLineArgs.sessionAndProfilesMetadataDirectory(),
            home.appendingPathComponent("Library/Keychains").path,
        ].map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path + "/" }
        let path = url.resolvingSymlinksInPath().path
        return refused.contains { path.hasPrefix($0) }
    }

    /// Clicks the target with `files` ready for the file chooser it opens.
    private static func upload(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        let paths = (args["files"] ?? "").split(separator: "\n").map(String.init)
        guard !paths.isEmpty else { return completion(.failure("upload requires at least one file")) }
        guard targetLiteral(args) != nil else { return completion(.failure("upload requires the ref, --selector or --text of what opens the file chooser")) }
        var files: [URL] = []
        for path in paths {
            var isDirectory: ObjCBool = false
            guard path.hasPrefix("/"), FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), !isDirectory.boolValue,
                  FileManager.default.isReadableFile(atPath: path) else {
                return completion(.failure("\(path) is not a readable file (give an absolute path)"))
            }
            let url = URL(fileURLWithPath: path)
            guard !isPrivateToTheApp(url) else { return completion(.failure("Refused: \(path) is the browser's own data or a keychain.")) }
            files.append(url)
        }
        page.uploadFiles = files
        click(page, args) { response in
            // The chooser asks while the click is handled; give it a moment.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                guard response.ok else {
                    page.uploadFiles = []
                    return completion(response)
                }
                guard page.uploadFiles.isEmpty else {
                    page.uploadFiles = []
                    return completion(CLIResponse(ok: false, error: "The click opened no file chooser. Target the file input itself, or the button that opens it.", element: response.element))
                }
                completion(response)
            }
        }
    }

    private static func select(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let target = targetLiteral(args), let value = args["value"] else {
            return completion(.failure("select requires a target and a value"))
        }
        automation(page, completion: completion) { automation in
            run(automation, """
                const el = A.resolve(\(target));
                if (el.tagName !== 'SELECT') throw new Error('not a <select>: click it, then click the option in the list it shows');
                const want = \(AgentPageScript.literal(value));
                const options = Array.from(el.options);
                const option = options.find(o => o.value === want) || options.find(o => o.text.trim().toLowerCase() === want.toLowerCase());
                if (!option) throw new Error('no option ' + want + '; options: ' + options.map(o => o.text.trim()).join(', '));
                el.value = option.value;
                el.dispatchEvent(new Event('input', {bubbles: true}));
                el.dispatchEvent(new Event('change', {bubbles: true}));
                return A.describe(el);
                """, completion: completion) { result in
                let element = decode(CLIPageElement.self, result)
                completion(CLIResponse(ok: true, message: "Selected \(value).", element: element))
            }
        }
    }

    private static func scroll(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        automation(page, completion: completion) { automation in
            if let target = targetLiteral(args) {
                return locate(automation, target, completion: completion) { point in
                    completion(CLIResponse(ok: true, message: "Scrolled \(describe(point.element)) into view.", element: point.element))
                }
            }
            let deltaY = args["dy"].flatMap(Double.init) ?? 600
            let deltaX = args["dx"].flatMap(Double.init) ?? 0
            run(automation, "return [innerWidth / 2, innerHeight / 2];", completion: completion) { value in
                let centre = value as? [Double] ?? [400, 300]
                automation.scroll(at: CGPoint(x: centre[0], y: centre[1]), deltaX: deltaX, deltaY: deltaY) { result in
                    if case .failure(let error) = result { return completion(.failure(error.message)) }
                    completion(CLIResponse(ok: true, message: "Scrolled by \(Int(deltaY)) px."))
                }
            }
        }
    }

    private static func describe(_ element: CLIPageElement) -> String {
        element.name.isEmpty ? "\(element.ref) (\(element.role))" : "\(element.ref) \(element.role) \"\(element.name)\""
    }

    // MARK: - Capture

    private static func screenshot(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard let path = args["path"], path.hasPrefix("/") else { return completion(.failure("screenshot requires an absolute --out path")) }
        automation(page, completion: completion) { automation in
            automation.screenshot(fullPage: args["full-page"] == "true") { result in
                switch result {
                case .failure(let error):
                    completion(.failure(error.message))
                case .success(let png):
                    do {
                        let url = URL(fileURLWithPath: path)
                        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try png.write(to: url)
                        let size = NSBitmapImageRep(data: png).map { " (\($0.pixelsWide)×\($0.pixelsHigh))" } ?? ""
                        completion(CLIResponse(ok: true, message: "Saved \(path)\(size).", path: path))
                    } catch {
                        completion(.failure("could not write \(path): \(error.localizedDescription)"))
                    }
                }
            }
        }
    }

    private static func startRecording(_ page: AgentPage, _ args: [String: String], completion: @escaping Completion) {
        guard page.recorder == nil else { return completion(.failure("\(page.id) is already recording")) }
        guard let directory = args["dir"], directory.hasPrefix("/") else { return completion(.failure("record start requires an absolute --out directory")) }
        let quality = min(100, max(10, args["quality"].flatMap(Int.init) ?? 90))
        let recorder: AgentRecorder
        do {
            recorder = try AgentRecorder(directory: URL(fileURLWithPath: directory))
        } catch {
            return completion(.failure("could not create \(directory): \(error.localizedDescription)"))
        }
        if args["cursor"] == "true" { page.showsCursor = true }
        automation(page, completion: completion) { automation in
            automation.startScreencast(quality: quality, onFrame: { jpeg, timestamp in
                recorder.add(jpeg, timestamp: timestamp)
            }) { result in
                if case .failure(let error) = result { return completion(.failure(error.message)) }
                page.recorder = recorder
                recorder.automation = automation
                page.controller?.agentIndicator?.isRecording = true
                completion(CLIResponse(ok: true, message: "Recording \(page.id) into \(directory).", path: directory))
            }
        }
    }

    private static func stopRecording(_ page: AgentPage, completion: @escaping Completion) {
        guard let recorder = page.recorder else { return completion(.failure("\(page.id) is not recording")) }
        page.recorder = nil
        page.controller?.agentIndicator?.isRecording = false
        recorder.automation?.stopScreencast()
        recorder.finish { result in
            switch result {
            case .failure(let error):
                completion(.failure(error.localizedDescription))
            case .success(let count):
                let directory = recorder.directory.path
                completion(CLIResponse(
                    ok: true,
                    message: """
                        Wrote \(count) frame(s) to \(directory). Make a video with:
                          ffmpeg -f concat -safe 0 -i '\(directory)/frames.ffconcat' -vf 'fps=30,scale=trunc(iw/2)*2:trunc(ih/2)*2,format=yuv420p' -c:v libx264 -crf 18 out.mp4
                        """,
                    path: directory,
                    frameCount: count))
            }
        }
    }
}

/// Writes one recording's screencast frames as numbered JPEGs, then an
/// ffconcat list that holds each frame for as long as the page showed it:
/// the engine sends a frame only when the page repaints.
final class AgentRecorder {
    let directory: URL
    weak var automation: EngineTabAutomation?
    private let queue = DispatchQueue(label: "com.browser.AgentRecorder")
    private var frames: [(name: String, timestamp: TimeInterval)] = []
    private var cancelled = false

    init(directory: URL) throws {
        self.directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func add(_ jpeg: Data, timestamp: TimeInterval) {
        queue.async {
            guard !self.cancelled else { return }
            let name = String(format: "frame-%06d.jpg", self.frames.count + 1)
            guard (try? jpeg.write(to: self.directory.appendingPathComponent(name))) != nil else { return }
            self.frames.append((name, timestamp))
        }
    }

    func cancel() {
        automation?.stopScreencast()
        queue.async { self.cancelled = true }
    }

    /// On the main thread, with the frame count.
    func finish(completion: @escaping (Result<Int, Error>) -> Void) {
        let stoppedAt = Date().timeIntervalSince1970
        queue.async {
            self.cancelled = true
            var list = "ffconcat version 1.0\n"
            for (index, frame) in self.frames.enumerated() {
                let end = index + 1 < self.frames.count ? self.frames[index + 1].timestamp : max(stoppedAt, frame.timestamp + 0.04)
                list += "file '\(frame.name)'\nduration \(String(format: "%.4f", max(0.001, end - frame.timestamp)))\n"
            }
            // The concat demuxer ignores the last entry's duration unless
            // the file is listed once more.
            if let last = self.frames.last { list += "file '\(last.name)'\n" }
            let result = Result<Int, Error> {
                try list.write(to: self.directory.appendingPathComponent("frames.ffconcat"), atomically: true, encoding: .utf8)
                return self.frames.count
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
