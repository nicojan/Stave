import AppKit
import Observation
import StaveCore
import StaveWeb
import SwiftUI
import WebKit

/// Owns one private window (⇧⌘N, plan 3 decision 15): a `PrivateWindowModel` in memory, the non-persistent website data store its profile's private windows share
/// (`.privateSession(sessionID)`), and the pages, pop-ups, questions and download rows of its tabs. Nothing it does reaches the store: its
/// pages write to the model only, site settings are never read or written (`siteSettingsProfileID: nil`), and the window is never handed to
/// `WindowSession` and is not restorable. Closing it (or quitting) closes every page without a flush, closes their pop-ups, ends their
/// questions, then drops the data store and the download rows.
@MainActor
final class PrivateWindowController: NSObject, NSWindowDelegate {
    let model: PrivateWindowModel
    let window: NSWindow
    let presenter = SidebarPresenter()
    let prompts: PagePrompts
    private let environment: AppEnvironment
    private let onClose: (PrivateWindowController) -> Void
    /// What to load in a tab whose page did not exist yet (a typed address, an opened file); the page is made empty and given it as its
    /// first load.
    private var pendingLoads: [UUID: PendingLoad] = [:]
    private var focusTask: Task<Void, Never>?
    private(set) var isClosed = false
    /// The window's pages are being asked whether it may close.
    private var isAskingToClose = false
    /// This window's favicons, in memory only: nothing of a private window is written to disk, and they go with the window (decision 10).
    private let favicons = FaviconLoader(cacheFolder: nil)
    /// Find in page, as in a browser window (Safari finds in private windows too). Its text stays in memory with the window.
    private(set) lazy var find = PageFind(window: window, shownPage: { [weak self] in self?.shownPage }, focusPage: { [weak self] in self?.focusPage($0) }, cancelFocus: { [weak self] in self?.focusTask?.cancel() })

    var windowID: UUID { model.windowID }
    /// The profile this window was opened from. Private windows of a profile share one throwaway session while any is open, as in Chrome and
    /// Firefox: one non-persistent store, and one set of in-memory camera and microphone answers.
    let profileID: UUID
    /// The shared session's ID: the key of its store. Joined at init, left once at tear-down.
    private let sessionID: UUID

    init(environment: AppEnvironment, profileID: UUID, near parent: NSWindow?, onClose: @escaping (PrivateWindowController) -> Void) {
        // Read once, never written: a search engine picked in this window stays in it.
        let searchEngine = Self.read(SettingKeys.searchEngine, from: environment.store) ?? nil
        let edge = Self.read(SettingKeys.newTabEdge, from: environment.store) ?? SettingKeys.newTabEdge.defaultValue
        let model = PrivateWindowModel(searchEngine: searchEngine, newTabEdge: edge)
        self.model = model
        self.environment = environment
        self.onClose = onClose
        self.profileID = profileID
        sessionID = environment.pageHost.joinPrivateSession(profileID: profileID)
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: WindowFrameRestore.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        let host = environment.pageHost
        prompts = PagePrompts(window: window, pageHost: host, center: environment.pageQuestions, shows: { [weak model, weak host] tabID in
            guard let model, let host, model.selectedTabID == tabID else { return false }
            return host.existingPage(tabID) != nil
        })
        super.init()
        configureWindow(near: parent)
        model.pages = self
        model.loadTyped = { [weak self] tabID, url in self?.loadTyped(url, in: tabID) ?? false }
        presenter.pageHasKeyboard = { [weak self] in self?.window.firstResponder is WKWebView }
        presenter.focusSelectedPage = { [weak self] in self?.focusSelectedPage() ?? false }
        observeModel()
    }

    private static func read<Value: Codable & Sendable & Equatable>(_ key: SettingKey<Value>, from store: OrganizationStore) -> Value? {
        do {
            return try store.setting(key)
        } catch {
            NSLog("Stave: could not read a setting for a private window: \(error)")
            return nil
        }
    }

    // MARK: - Window

    private func configureWindow(near parent: NSWindow?) {
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = WindowFrameRestore.minimumSize
        window.delegate = self
        window.title = PrivateWindowText.windowTitle(selected: nil)
        let actions = PageAreaActions(
            reload: { [weak self] in self?.reloadPage() }, back: { [weak self] in self?.goBack() },
            openAgain: { [weak self] in self?.openAgain() }, openDroppedFile: { [weak self] file in self?.openFile(file) },
            find: find
        )
        let focusSelected: () -> Void = { [weak self] in self?.focusSelectedPage() }
        let hosting = NSHostingView(rootView: PrivateWindowView(
            model: model, presenter: presenter, pageHost: environment.pageHost, downloads: environment.downloads,
            sidebarWidth: environment.sidebarWidth.width, actions: actions, focusSelectedPage: focusSelected
        ).environment(\.favicons, favicons))
        hosting.sizingOptions = []
        window.contentView = hosting
        if let parent {
            var frame = parent.frame
            frame.origin.x += 24
            frame.origin.y -= 24
            window.setFrame(frame, display: false)
        } else {
            window.center()
        }
    }

    func show() { window.makeKeyAndOrderFront(nil) }

    /// ⌘T and ⌘L: the bar with only the typed row.
    func openCommandBar(_ mode: CommandBarMode) { presenter.openCommandBar(mode, for: model) }

    /// Re-arms itself after each change: the selection or its address changed, so the window shows that tab's page and title.
    private func observeModel() {
        withObservationTracking {
            _ = model.selectedTabID
            _ = model.selectedTab
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                self.showSelected()
                self.observeModel()
            }
        }
    }

    // MARK: - Pages

    var pageHost: PageHost { environment.pageHost }

    /// The selected tab's page, if it has one.
    var shownPage: LivePage? { model.selectedTabID.flatMap { pageHost.existingPage($0) } }

    /// Whether the page (a tab or a pop-up opened from one) belongs to this window.
    func owns(_ pageID: UUID) -> Bool {
        let tab = environment.popups.openerTab(of: pageID)
        return model.tabs.contains { $0.id == tab }
    }

    /// Gives the selected tab its page: the existing one, or a new one on this window's private store that loads the tab's address (a page
    /// hibernation unloaded comes back this way, without its history). A blank tab gets no page until something is typed for it.
    private func showSelected() {
        window.title = PrivateWindowText.windowTitle(selected: model.selectedTab)
        guard !isClosed, let tab = model.selectedTab else { return }
        let pending = pendingLoads.removeValue(forKey: tab.id)
        if pageHost.existingPage(tab.id) == nil {
            guard pending != nil || !tab.url.isEmpty else { return }
            let fresh = pending != nil
            _ = pageHost.page(for: request(tabID: tab.id, url: fresh ? "" : tab.url, title: fresh ? "" : tab.title, openedByUser: fresh), writer: self)
        }
        if let pending { pending.run(in: tab.id, host: pageHost) }
        pageHost.markShown(tab.id, true)
        prompts.mayAskAgain() // a camera or microphone question for this tab may have been waiting for it to be shown
    }

    private func request(tabID: UUID, url: String, title: String, openedByUser: Bool) -> PageRequest {
        PageRequest(
            tabID: tabID, store: .privateSession(sessionID), siteSettingsProfileID: nil,
            url: url, title: title, faviconURL: nil, interactionState: nil, openedByUser: openedByUser
        )
    }

    /// The model's `loadTyped`; as in a browser window, focus then moves into the page.
    private func loadTyped(_ url: String, in tabID: UUID) -> Bool {
        load(.typed(url), in: tabID)
    }

    /// File ▸ Open File… or a drop in this window: a new selected private tab, loaded through `.openedFile` (decision 6).
    func openFile(_ file: URL) {
        let tabID = model.open(url: "", below: nil, select: true)
        load(.file(file), in: tabID)
    }

    /// "Open Again" on a file tab (a file page hibernation unloaded comes back as one): reloads it through the opened-file path.
    func openAgain() {
        guard let page = shownPage, case .fileNotReopened(let address)? = page.status.failure,
              let file = URL(string: address), file.isFileURL else { return }
        pageHost.loadFile(file, in: page.tabID)
    }

    @discardableResult
    private func load(_ pending: PendingLoad, in tabID: UUID) -> Bool {
        if pageHost.existingPage(tabID) != nil {
            pending.run(in: tabID, host: pageHost)
        } else if model.selectedTabID == tabID {
            pendingLoads[tabID] = pending
            showSelected()
        } else {
            return false
        }
        presenter.pageWillTakeFocus()
        focusPage(tabID)
        return true
    }

    /// Gives the selected tab's page the keyboard (a clicked row, ⌘1–9, ⌃Tab, the bar closing); false when it has none.
    @discardableResult
    func focusSelectedPage() -> Bool {
        showSelected()
        guard let id = model.selectedTabID, pageHost.existingPage(id) != nil else { return false }
        focusPage(id)
        return true
    }

    private func focusPage(_ tabID: UUID) {
        focusTask?.cancel()
        focusTask = Task { @MainActor [weak self] in
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(25))
                guard let self, !Task.isCancelled, !self.isClosed, self.presenter.commandBar == nil,
                      let page = self.pageHost.existingPage(tabID) else { return }
                if page.webView.window === self.window {
                    self.window.makeFirstResponder(page.webView)
                    return
                }
            }
        }
    }

    // MARK: - Page commands

    func goBack() { shownPage?.webView.goBack() }
    func goForward() { shownPage?.webView.goForward() }
    func stopLoading() { shownPage?.webView.stopLoading() }

    func reloadPage() {
        guard let page = shownPage else { return }
        page.userStartedLoad()
        if page.webView.url != nil {
            page.webView.reload()
        } else if NavigationPolicy.decide(page.status.url, isMainFrame: true, source: .stored) == .allow, let url = URL(string: page.status.url) {
            page.webView.load(URLRequest(url: url))
        }
    }

    /// Switches blocking for this page only: a private page has no profile, so nothing is remembered for the site.
    func toggleContentBlocking() {
        guard let page = shownPage else { return }
        pageHost.setContentBlocking(!pageHost.isContentBlockingOn(for: page), for: page.tabID)
    }

    // MARK: - Events (routed here by `PageEventsRouter`)

    /// A link that opens a new tab lands below its opener in this window, never in a browser window and never stored.
    func openLinkedTab(opener: UUID, url: String, select: Bool, webView: WKWebView?) -> UUID? {
        guard NavigationPolicy.decide(url, isMainFrame: true, source: .page(userGesture: true)) == .allow else { return nil }
        let id = model.open(url: url, below: opener, select: false)
        let request = request(tabID: id, url: url, title: "", openedByUser: pageHost.linkOpenedByUser(opener: opener))
        if let webView {
            // Its opener can draw in it before it loads: the row names no site until its own page commits.
            model.update(id, url: url, title: DisplayText.newTabTitle, faviconURL: nil)
            _ = pageHost.adopt(webView, as: request, writer: self)
        } else {
            _ = pageHost.page(for: request, writer: self)
        }
        if select {
            model.select(id)
            focusSelectedPage()
        }
        return id
    }

    /// A clicked file link inside an opened file's grant that opens a new tab (decision 6): a private tab below the opener, loaded through the
    /// opened-file path.
    func openLinkedFile(opener: UUID, file: URL, select: Bool) {
        let id = model.open(url: "", below: opener, select: false)
        _ = pageHost.page(for: request(tabID: id, url: "", title: "", openedByUser: true), writer: self)
        pageHost.loadFile(file, in: id)
        if select {
            model.select(id)
            focusSelectedPage()
        }
    }

    /// A sized `window.open`: a pop-up owned by the opener tab, which closes with it (and with this window).
    func openPopup(opener: UUID, webView: WKWebView, features: WKWindowFeatures) {
        PopupWindowController.open(opener: opener, webView: webView, features: features, near: window, environment: environment)
    }

    /// `window.close()` from any of this window's tabs closes that tab (a private window has no archive: the tab just goes, as its window's
    /// tabs all do when it closes).
    func closePage(_ tabID: UUID) {
        let pageHadKeyboard = window.firstResponder is WKWebView
        model.close(tabID)
        if pageHadKeyboard { focusSelectedPage() }
    }

    // MARK: - Closing

    /// Ends every page of the window and drops what it held. Runs once: at window close, or at quit.
    func tearDown() {
        guard !isClosed else { return }
        isClosed = true
        focusTask?.cancel()
        prompts.close()
        for tab in model.tabs {
            environment.popups.closeAll(openedBy: tab.id)
            pageHost.close(tab.id)
        }
        pendingLoads = [:]
        // `close` also drops each page's snapshot, kept even for a page hibernation unloaded. The session's store and media answers go with
        // the last private window of the profile; while another is open they stay.
        pageHost.leavePrivateSession(profileID: profileID)
        // Running downloads stop and their partial files go; finished files stay in ~/Downloads. Then the rows go.
        environment.downloads.cancelRunning(owner: .privateWindow(windowID))
        environment.downloads.dropOwner(.privateWindow(windowID))
    }

    /// The user closes the window: every page of it ends for good, so those with unsaved work are asked first.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isAskingToClose else { return false }
        guard !livePages.isEmpty else { return true }
        isAskingToClose = true
        Task { @MainActor in
            let agreed = await pageHost.pagesAgreeToEnd({ self.livePages })
            isAskingToClose = false
            if agreed, !isClosed { window.close() }
        }
        return false
    }

    /// The window's tabs that have a page, and their pop-ups.
    private var livePages: [UUID] {
        model.tabs.flatMap { environment.popups.ids(openedBy: $0.id) + [$0.id] }.filter { pageHost.existingPage($0) != nil }
    }

    func windowWillClose(_ notification: Notification) {
        tearDown()
        onClose(self)
    }
}

// MARK: - PageLifecycle

extension PrivateWindowController: PageLifecycle {
    /// The tab is gone: its questions end, its pop-ups close, and its page closes without a flush.
    func tabClosed(_ id: UUID) {
        prompts.end { $0.tabID == id }
        prompts.forget(id)
        find.forget(id)
        environment.popups.closeAll(openedBy: id)
        pendingLoads[id] = nil
        pageHost.close(id)
    }

    func tabUnloaded(_ id: UUID) {}

    /// The page stays live but is no longer shown, so hibernation may unload it later.
    func tabDeselected(_ id: UUID) {
        prompts.hide(id)
        pageHost.markShown(id, false)
    }

    /// The user closes the tab: its page may hold unsaved work, and is asked first.
    /// So may its pop-ups, which close with it.
    func tabMayClose(_ id: UUID, then proceed: @escaping @MainActor () -> Void) -> Bool {
        let finish: @MainActor () -> Void = { [weak self] in
            let pageHadKeyboard = self?.window.firstResponder is WKWebView
            proceed()
            if pageHadKeyboard { self?.focusSelectedPage() }
        }
        let popups = environment.popups.ids(openedBy: id)
        guard !popups.isEmpty else { return pageHost.mayClose(id, then: finish) }
        Task { @MainActor [pageHost, environment] in
            if await pageHost.pagesAgreeToEnd({ environment.popups.ids(openedBy: id) + [id] }) { finish() }
        }
        return false
    }

    func tabNavigated(_ id: UUID) {}
    /// Nothing reopens into a private window (it has no archive); its new tabs are user-opened already.
    func tabOpenedByUser(_ id: UUID) {}
}

// MARK: - PageWriter

/// A private page writes to the window's model only: its address and title show in the tab list, and its history stays in the web view.
extension PrivateWindowController: PageWriter {
    func writeNavigation(tabID: UUID, url: String, title: String, faviconURL: String?) {
        model.update(tabID, url: url, title: title, faviconURL: faviconURL)
    }

    func writeInteractionState(tabID: UUID, _ state: Data?) {}
    /// A private window keeps no history (its pages carry no profile, so these are never called; they write nothing regardless).
    func recordVisit(profileID: UUID, url: String, title: String, at date: Date) {}
    func updateVisitTitle(profileID: UUID, url: String, title: String) {}
}
