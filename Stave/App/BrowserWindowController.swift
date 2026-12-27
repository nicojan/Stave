import AppKit
import Observation
import SwiftUI
import StaveCore
import StaveWeb
import WebKit

/// Owns one browser `NSWindow` and its `BrowserWindowModel`. Hands every state change to `WindowSession`, which saves once, 0.5 s after the last change.
/// It is the window's `PageLifecycle` and, through `PageEventsRouter`, its pages' `PageEvents` (see the `+Pages` and `+PageEvents` files).
@MainActor
final class BrowserWindowController: NSObject, NSWindowDelegate {
    private static let cascadeOffset: CGFloat = 24

    let model: BrowserWindowModel
    let window: NSWindow
    /// Lets the Workspaces menu ask this window's sidebar to open the workspace editor.
    let sidebarPresenter = SidebarPresenter()
    let environment: AppEnvironment
    private let onClose: (BrowserWindowController) -> Void
    /// What the content area reads besides the model and the page host.
    let pageViewState = PageViewState()
    /// The tab whose page this window last showed, so `markActive` is written once per showing.
    var shownTabID: UUID?
    /// What to load in a tab whose page did not exist yet (a typed address, an opened file, a refused link); the page is made empty and
    /// given it as its first load.
    var pendingLoads: [UUID: PendingLoad] = [:]
    /// Tabs the user just opened (⇧⌘T) whose page is not made yet: the next page made for each is user-opened (`tabOpenedByUser`).
    var openedByUserTabs: Set<UUID> = []
    /// Moves focus into the page once its web view is in this window.
    var focusTask: Task<Void, Never>?
    var snapshotTask: Task<Void, Never>?
    /// Find in page for the page this window shows (Edit ▸ Find, decision 11).
    private(set) lazy var find = PageFind(window: window, shownPage: { [weak self] in self?.shownPage }, focusPage: { [weak self] in self?.focusPage($0) }, cancelFocus: { [weak self] in self?.focusTask?.cancel() })
    /// Page questions shown as sheets on this window; each resolves when answered, or when its tab or this window closes.
    let prompts: PagePrompts
    /// Set by the app delegate: the first-run sheet's Continue, and the import sheet's "Choose Another File…".
    var onCompleteFirstRun: (SearchEngine, Bool) -> Void = { _, _ in }
    var onChooseAnotherFile: (ArcImportSession) -> Void = { _ in }
    /// Every open browser window (set by the app delegate), so a closed tab's questions end wherever they are up.
    var peers: () -> [BrowserWindowController] = { [] }
    /// Set by the app delegate: opens a new window on this window's profile and workspace for "Open Link in New Window" (this window, the
    /// link's opener tab, the link).
    var onOpenLinkInNewWindow: (BrowserWindowController, UUID, String) -> Void = { _, _, _ in }
    private(set) var isClosed = false
    /// The window's pages are being asked whether it may close.
    private var isAskingToClose = false
    /// True from the start of entering full screen until leaving it has finished.
    private var inFullScreen = false

    init(state: WindowState, environment: AppEnvironment, onNewWindow: @escaping () -> Void, onImportFromArc: @escaping () -> Void, onClose: @escaping (BrowserWindowController) -> Void) throws {
        let model = try BrowserWindowModel(
            store: environment.store, revision: environment.revision, livePages: environment.livePages, state: state
        )
        self.model = model
        self.environment = environment
        self.onClose = onClose
        window = NSWindow(
            contentRect: NSRect(origin: .zero, size: WindowFrameRestore.defaultSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered, defer: false
        )
        let host = environment.pageHost
        prompts = PagePrompts(window: window, pageHost: host, center: environment.pageQuestions, shows: { [weak model, weak host] tabID in
            guard let model, let host, model.selectedTabID == tabID, model.placement == .here else { return false }
            return host.existingPage(tabID) != nil
        })
        super.init()
        sidebarPresenter.newWindow = onNewWindow
        sidebarPresenter.importFromArc = onImportFromArc
        sidebarPresenter.pageSite = { [weak self] in self?.pageSite }
        sidebarPresenter.setContentBlocking = { [weak self] on in self?.setContentBlocking(on) }
        sidebarPresenter.pageHasKeyboard = { [weak self] in self?.window.firstResponder is WKWebView }
        sidebarPresenter.focusSelectedPage = { [weak self] in self?.focusSelectedPage() ?? false }
        configureWindow()
        place(savedFrame: state.frame)
        window.title = windowTitle
        reportNow()
        observeModel()
        observeCompact()
        model.pages = self
        model.loadTyped = { [weak self] tabID, url in self?.loadTyped(url, in: tabID) ?? false }
        observeRevision()
        observePage()
        observeFocusRequest()
        showSelected()
        model.websiteData = environment.websiteDataRemover
        model.siteIcons = environment.favicons
        model.downloads = environment.downloads
    }

    // MARK: - Window

    private func configureWindow() {
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.minSize = WindowFrameRestore.minimumSize
        window.delegate = self
        let pageActions = PageAreaActions(
            reload: { [weak self] in self?.reloadPage() },
            back: { [weak self] in self?.goBack() },
            openAgain: { [weak self] in self?.openAgain() },
            openDroppedFile: { [weak self] file in self?.openFile(file, origin: .commandBar) },
            clearHistory: { [weak self] in self?.promptClearHistory() },
            find: find
        )
        sidebarPresenter.drag.openDroppedFile = pageActions.openDroppedFile
        let hosting = NSHostingView(rootView: BrowserWindowView(model: model, presenter: sidebarPresenter, pageHost: environment.pageHost, downloads: environment.downloads, pageViewState: pageViewState, pageActions: pageActions, sidebarWidth: environment.sidebarWidth, shortcuts: environment.workspaceShortcuts, completeFirstRun: { [weak self] engine, importArc in self?.onCompleteFirstRun(engine, importArc) }, chooseAnotherFile: { [weak self] session in self?.onChooseAnotherFile(session) }).environment(\.favicons, environment.favicons))
        hosting.sizingOptions = [] // the window decides its size, not the SwiftUI content
        window.contentView = hosting
    }

    /// Applies the title bar for the compact-mode setting, then re-arms itself after each change.
    private func observeCompact() {
        applyTitleBar(underTitleBar: CompactLayout.contentUnderTitleBar(isCompact: model.isCompact))
        withObservationTracking {
            _ = model.isCompact
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                self.observeCompact()
            }
        }
    }

    /// Compact mode keeps a title bar of its own, so the traffic lights never sit over the page; otherwise the content runs under the
    /// transparent title bar (`CompactLayout`). A style change can resize the window to keep the content size, or leave the content view
    /// where it was, so the window keeps its frame and the content view is sized for the new style.
    /// In full screen, and while entering or leaving it, the style waits: full screen has no title bar either way, and
    /// `windowDidExitFullScreen` applies it.
    private func applyTitleBar(underTitleBar: Bool) {
        guard !inFullScreen, window.styleMask.contains(.fullSizeContentView) != underTitleBar else { return }
        let frame = window.frame
        if underTitleBar { window.styleMask.insert(.fullSizeContentView) } else { window.styleMask.remove(.fullSizeContentView) }
        window.setFrame(frame, display: false)
        window.contentView?.setFrameSize(window.contentRect(forFrameRect: window.frame).size)
        #if DEBUG
        if window.frame != frame || window.contentView?.frame.size != window.contentRect(forFrameRect: window.frame).size {
            NSLog("Stave: the title bar change left the window at \(window.frame) with content \(window.contentView?.frame ?? .zero)")
        }
        #endif
    }

    func windowWillEnterFullScreen(_ notification: Notification) { inFullScreen = true }
    func windowDidFailToEnterFullScreen(_ window: NSWindow) { leftFullScreen() }
    func windowWillExitFullScreen(_ notification: Notification) { inFullScreen = true }
    func windowDidExitFullScreen(_ notification: Notification) { leftFullScreen() }

    private func leftFullScreen() {
        inFullScreen = false
        applyTitleBar(underTitleBar: CompactLayout.contentUnderTitleBar(isCompact: model.isCompact))
    }

    /// The saved frame, restored by `WindowFrameRestore` (parse, minimum size, clamp to the screens); the default size, centred, when it is unusable.
    private func place(savedFrame: String) {
        if let rect = WindowFrameRestore.restore(savedFrame, visibleFrames: NSScreen.screens.map(\.visibleFrame)) {
            window.setFrame(rect, display: false)
        } else {
            // The frame, not the content size: in compact mode the content is shorter than the window by the title bar.
            window.setFrame(NSRect(origin: window.frame.origin, size: WindowFrameRestore.defaultSize), display: false)
            window.center()
        }
    }

    /// The frame string for a new window: this window's, nudged down and right so the two do not hide each other.
    var cascadedFrame: String {
        var rect = window.frame
        rect.origin.x += Self.cascadeOffset
        rect.origin.y -= Self.cascadeOffset
        return NSStringFromRect(rect)
    }

    private var windowTitle: String {
        WindowTitle.title(selectedTab: model.selectedTab, workspaceName: model.snapshot.workspace.name)
    }

    /// ⌘T and ⌘L (and the sidebar's address field and New Tab row) open the command bar in this window.
    func openCommandBar(_ mode: CommandBarMode) { sidebarPresenter.openCommandBar(mode, for: model) }

    func show() { window.makeKeyAndOrderFront(nil) }

    // MARK: - Reporting state

    /// Re-arms itself after each change: the model's state or title changed, so the session takes the new state and schedules its save.
    private func observeModel() {
        withObservationTracking {
            _ = model.windowState
            _ = windowTitle
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                self.window.title = self.windowTitle
                self.reportNow()
                self.observeModel()
            }
        }
    }

    /// Re-reads the store whenever any window writes to it (the shared revision changes). Re-arms itself after each change.
    private func observeRevision() {
        withObservationTracking {
            _ = environment.revision.value
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                self.model.reload()
                self.observeRevision()
            }
        }
    }

    /// Shows the selected tab's page whenever the selection, its placement or its address changes. Re-arms itself after each change.
    private func observePage() {
        withObservationTracking {
            _ = model.selectedTabID
            _ = model.placement
            _ = model.selectedTab?.url
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                self.showSelected()
                self.observePage()
            }
        }
    }

    /// Honours the model's focus requests (the History view's search field, or the page when the view closes). Re-arms itself after each.
    private func observeFocusRequest() {
        withObservationTracking {
            _ = model.focusRequest
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, !self.isClosed else { return }
                if let request = self.model.focusRequest { self.honour(request) }
                self.observeFocusRequest()
            }
        }
    }

    /// `.historySearch`: the window first takes the keyboard from whatever holds it (a sidebar list, a web view), which SwiftUI's focus
    /// can't always take on its own, then the History view focuses its field. `.page`: the selected tab's web view, once it is back in the
    /// window; with no page (a blank tab, no selection, the tab shown elsewhere) the focus stays where it is.
    private func honour(_ request: WindowFocusRequest) {
        switch request.target {
        case .historySearch:
            focusTask?.cancel()
            window.makeFirstResponder(nil)
            pageViewState.historySearchFocus = request.serial
        case .page:
            focusSelectedPage()
        }
    }

    /// False when the selected tab has no page here (a blank tab, no selection, the tab shown elsewhere).
    @discardableResult
    func focusSelectedPage() -> Bool {
        showSelected() // a newly selected tab's page may not be made yet; this is what `observePage` would do next anyway
        guard let id = model.selectedTabID, model.placement == .here, environment.pageHost.existingPage(id) != nil else { return false }
        focusPage(id)
        return true
    }

    /// Hands the window's current state to the session and schedules the save. Also used before quit and at close.
    /// The model's frame is assigned only when it differs: an equal assignment still notifies observers on Swift before 6.2, which would loop.
    func reportNow() {
        guard !isClosed else { return }
        syncFrame()
        environment.session.update(model.windowState)
        environment.session.scheduleSave()
    }

    private func syncFrame() {
        let current = NSStringFromRect(window.frame)
        if model.frame != current { model.frame = current }
    }

    // MARK: - NSWindowDelegate

    /// The bar belongs to the window it opened in; losing key (another window, Settings) closes it, so two windows never show a bar at once.
    func windowDidResignKey(_ notification: Notification) {
        sidebarPresenter.closeCommandBar()
        if let page = shownPage { environment.pageHost.captureSnapshot(page.tabID) }
    }

    func windowDidMove(_ notification: Notification) { frameChanged() }
    func windowDidResize(_ notification: Notification) { frameChanged() }

    private func frameChanged() {
        guard !isClosed else { return }
        syncFrame()
    }

    /// The user closes the window (its red button, ⇧⌘W): the pages that end with it may hold unsaved work and are asked first. That is the page
    /// on screen and its pop-ups, or, with the last browser window, every page of browser windows.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !isAskingToClose else { return false }
        guard !pagesEndingWithWindow.isEmpty else { return true }
        isAskingToClose = true
        let place = model.place
        Task { @MainActor in
            defer { isAskingToClose = false }
            // Read again after each round: another window may have closed meanwhile, which makes this the last one and its pages end too.
            var asked: Set<UUID> = []
            while !isClosed {
                let next = pagesEndingWithWindow.filter { !asked.contains($0) }
                if next.isEmpty { break }
                guard await environment.pageHost.pagesAgreeToEnd(next) else { return }
                asked.formUnion(next)
            }
            guard !isClosed else { return }
            model.go(to: place)
            window.close()
        }
        return false
    }

    private var pagesEndingWithWindow: [UUID] {
        let isLast = !peers().contains { $0 !== self && !$0.isClosed }
        if isLast { return environment.pageHost.persistentTabIDs }
        return shownPage.map { environment.popups.ids(openedBy: $0.tabID) + [$0.tabID] } ?? []
    }

    func windowWillClose(_ notification: Notification) {
        reportNow() // the last window stays in the saved set with its final frame and selection
        prompts.close()
        focusTask?.cancel()
        snapshotTask?.cancel()
        let shown = shownPage?.tabID
        isClosed = true
        model.windowWillClose()
        // No other window took the page over: nothing shows it now, so it is unloaded (flushed first) rather than left running, which
        // would keep a camera or microphone going (hibernation never unloads such a page). Its questions end and its pop-ups close, as
        // for any unloaded tab.
        if let shown, environment.livePages.owner(of: shown) == nil { tabUnloaded(shown) }
        onClose(self)
    }
}
