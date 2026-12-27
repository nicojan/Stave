import AppKit
import Observation
import StaveCore
import StaveWeb
import WebKit

/// Opens the store, restores one window per saved `WindowState`, and saves the set as it changes and on quit. Menu commands call into it.
/// Private windows are in `AppDelegate+Private.swift`, the menu bar's state in `AppDelegate+Menus.swift`; the members those files use are
/// internal rather than private for that reason only.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private(set) var environment: AppEnvironment?
    private(set) var controllers: [BrowserWindowController] = []
    /// Open private windows. Never in `WindowSession`, never saved, never restored.
    var privateControllers: [PrivateWindowController] = []
    private var isTerminating = false
    /// Pages are being asked whether Stave may quit.
    private var isAskingToQuit = false
    /// Every page agreed (or none was there to ask): nothing holds the quit back any more.
    private var hasAgreedToQuit = false
    /// True once every saved window is open. A launch that fails part-way must not save its partial set over the user's windows.
    private(set) var launchCompleted = false
    /// What the Workspaces menu and Settings show; refreshed when the key window, its workspaces or the ⌃1–9 setting change.
    let menuState = AppMenuState()
    var menuGeneration = 0
    var keyObservers: [NSObjectProtocol] = []
    /// The browser window that was key most recently; Settings' Websites picker starts on its profile (R2-L3).
    weak var lastKeyController: BrowserWindowController?
    /// Decides between the page and Stave for every shortcut, and runs the table's hidden keys (`startShortcutMonitor`).
    var shortcutMonitor: ShortcutKeyMonitor?
    private(set) var importCoordinator: ImportCoordinator?
    /// The pages' events go through this to their windows. Kept here: `PageHost` holds it weakly.
    private var pageEvents: PageEventsRouter?
    /// Archives idle tabs at launch (after the saved windows are restored) and every 15 minutes (decision 34).
    private var autoArchiveTimer: AutoArchiveTimer?
    /// Links and files from other apps that arrived before launch completed (decision 7); see `AppDelegate+Links.swift`.
    let pendingLinks = PendingLinks()
    /// Settings chosen while the database was opening (carried fix 4), and the action that opens the scene.
    private var settingsRequest = SettingsOpenRequest()
    private var openSettingsScene: (@MainActor () -> Void)?

    /// The default quit handler would refuse with a sheet up, and the first-run sheet cannot be dismissed, so ours ends the sheets first.
    func applicationWillFinishLaunching(_ notification: Notification) {
        // Stave has its own tabs: native window tabbing would add a second Show Next/Previous Tab (⌃⇧⇥) and "Merge All Windows" to the
        // Window menu. Set once, before any window opens.
        NSWindow.allowsAutomaticWindowTabbing = false
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleQuitEvent(_:withReplyEvent:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication)
        )
    }

    @objc private func handleQuitEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        quit()
    }

    /// Every way of quitting comes here: ⌘Q, the Dock and a logout (the quit event), and any other `terminate` through
    /// `applicationShouldTerminate`. Pages with unsaved work are asked before anything ends, one after the other, and "Cancel" on any of them
    /// keeps Stave open, as in every browser. Asking comes first on purpose: AppKit's own `.terminateLater` waits in a nested run loop, which
    /// never ends when it was entered from the main queue.
    func quit() {
        if NSApp.modalWindow != nil {
            // ⌘O's panel or an alert is running its own loop: end that, and quit from the ordinary one.
            NSApp.abortModal()
            perform(#selector(quitAfterModal), with: nil, afterDelay: 0, inModes: [.default])
            return
        }
        // Quit chosen again: show the question that is waiting.
        if isAskingToQuit { return pageEvents?.showWaitingLeaveQuestion() ?? () }
        // Pending page history is written while every page is still there, before any window closes.
        environment?.pageHost.flushAll()
        guard launchCompleted, let host = environment?.pageHost, !host.livePageIDs.isEmpty else { return endSheetsAndTerminate() }
        isAskingToQuit = true
        // The page on screen first: most often it is the one being worked in.
        let shown = [frontController?.shownPage?.tabID].compactMap { $0 }
        let order = shown + host.livePageIDs.filter { !shown.contains($0) }
        let places = controllers.map { ($0, $0.model.place) }
        Task { @MainActor in
            let agreed = await host.pagesAgreeToEnd(order)
            isAskingToQuit = false
            guard agreed else { return }
            // The questions may have taken windows to other workspaces; the next launch opens where the user was.
            for (controller, place) in places where !controller.isClosed { controller.model.go(to: place) }
            endSheetsAndTerminate()
        }
    }

    @objc private func quitAfterModal() { quit() }

    /// Quitting never waits on a sheet: every sheet on every window ends (an open file picker is a sheet, so it is cancelled), then the app
    /// terminates through the usual save path. An import in flight is one transaction, so quitting during it is atomic.
    private func endSheetsAndTerminate() {
        for controller in controllers { controller.sidebarPresenter.dismissAllSheets() }
        for window in NSApp.windows {
            var chain: [NSWindow] = []
            var next = window.attachedSheet
            while let sheet = next { chain.append(sheet); next = sheet.attachedSheet }
            for sheet in chain.reversed() {
                if let panel = sheet as? NSOpenPanel { panel.cancel(nil) }
                sheet.sheetParent?.endSheet(sheet, returnCode: .cancel)
            }
        }
        hasAgreedToQuit = true
        NSApp.terminate(nil)
    }

    /// A `terminate` that didn't come through `quit()` goes there first when there are pages to ask.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !hasAgreedToQuit, launchCompleted, environment?.pageHost.livePageIDs.isEmpty == false else { return .terminateNow }
        perform(#selector(quitAfterModal), with: nil, afterDelay: 0, inModes: [.default])
        return .terminateCancel
    }

    /// Opening the database can take long (a pre-migration copy and the migration of a large file), so it runs off the main actor and the
    /// launch continues here when it is done. Until then `environment` is nil and `launchCompleted` is false: links and files from other
    /// apps queue in `pendingLinks`, a Dock click and every menu command do nothing, and a quit saves no window state.
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor [weak self] in await self?.finishLaunching() }
    }

    private func finishLaunching() async {
        do {
            let environment = try await AppEnvironment.live(options: try DebugLaunchOptions.current)
            // Defensive only: `terminate` runs to process exit in one main-thread turn, so this task doesn't normally resume after a quit.
            // If it ever did, no window would open and nothing would be saved.
            guard !isTerminating else { return }
            let windows = try environment.store.restoredWindows()
            self.environment = environment
            menuState.shortcuts = environment.workspaceShortcuts
            menuState.compactMode = environment.compactMode
            menuState.searchEngine = environment.searchEngine
            menuState.externalLinks = environment.externalLinks
            menuState.historyRetention = environment.historyRetention
            menuState.downloadRetention = environment.downloadRetention
            menuState.autoArchive = environment.autoArchive
            let storeRemoval = makeStoreRemoval(environment) // one instance, so the launch retry and every deletion take turns
            menuState.settings = makeSettingsModel(environment, removal: storeRemoval)
            retryPendingStoreRemovals(storeRemoval)
            menuState.backups = environment.backups
            importCoordinator = ImportCoordinator(environment: environment, controllers: { [weak self] in self?.controllers ?? [] })
            let router = PageEventsRouter(
                environment: environment, controllers: { [weak self] in self?.controllers ?? [] },
                privateControllers: { [weak self] in self?.privateControllers ?? [] },
                openPrivateWindowForLink: { [weak self] source, opener, url in self?.openPrivateWindow(forLink: url, opener: opener, from: source) }
            )
            environment.pageHost.events = router
            pageEvents = router
            observeKeyWindow()
            for state in windows { try open(state, environment: environment) }
            launchCompleted = true
            menuState.launchCompleted = true
            // A tab a window shows when the window set is saved (and so at quit) counts as viewed then, for idle archiving.
            environment.session.selectedTabIDs = { [weak self] in self?.controllers.compactMap(\.model.selectedTabID) ?? [] }
            let archiveTimer = AutoArchiveTimer(environment: environment, controllers: { [weak self] in self?.controllers ?? [] })
            autoArchiveTimer = archiveTimer
            archiveTimer.start()
            archiveTimer.launchCompleted() // the saved windows are open and their selected tabs are registered
            presentFirstRunIfNeeded(environment)
            refreshWorkspaceMenu()
            environment.session.enableSaving() // a failed launch never reaches here, so it never writes
        } catch let failure as LaunchArguments.Failure {
            settingsLaunchFailed()
            presentLaunchArgumentFailure(failure)
            return
        } catch {
            settingsLaunchFailed()
            presentOpenFailure(error)
            return
        }
        controllers.first?.show()
        NSApp.activate(ignoringOtherApps: true)
        observeDefaultBrowser()
        openPendingLinks()
        settingsLaunchCompleted()
    }

    /// Settings… was chosen from the button the app menu shows while the database opens (or, racing the menu's rebuild, just after). Before
    /// launch completes it waits, as in Chrome, and opens once launch completes. `open` is SwiftUI's `openSettings`, captured by value.
    func chooseSettings(open: @escaping @MainActor () -> Void) {
        let step = settingsRequest.chosen(launchCompleted: launchCompleted)
        settingsRequest = step.request
        switch step.action {
        case .openNow: open(); NSApp.activate(ignoringOtherApps: true) // never through the menu item: it may still be this button
        case .wait: openSettingsScene = open
        case .none: break
        }
    }

    /// Launch finished: a waiting request is fulfilled on the next main-actor turn, after the launch body (and `openPendingLinks`) has
    /// finished, so the menu has rebuilt with SwiftUI's own Settings item and the window comes up in front of the browser windows.
    private func settingsLaunchCompleted() {
        let step = settingsRequest.launchCompleted()
        settingsRequest = step.request
        let fallback = openSettingsScene
        openSettingsScene = nil
        guard step.action == .openNow else { return }
        Task { @MainActor [weak self] in self?.openSettingsWindow(fallback: fallback) }
    }

    private func settingsLaunchFailed() {
        settingsRequest = settingsRequest.launchFailed()
        openSettingsScene = nil
    }

    /// Runs the app menu's Settings item (SwiftUI's own, by title or ⌘,) through public AppKit API; with none found, the stored `openSettings`.
    private func openSettingsWindow(fallback: (@MainActor () -> Void)?) {
        if let (menu, index) = settingsMenuItem() {
            menu.performActionForItem(at: index)
        } else if let fallback {
            fallback()
        } else {
            NSLog("Stave: Settings was chosen during the open but no way to open it was found")
            return
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    /// The item's title is ours or SwiftUI's own ("Settings…", or with three dots), or its key is ⌘,. Enablement is not required.
    private func isSettingsItem(_ item: NSMenuItem) -> Bool {
        let titles = [PageChromeText.settingsMenuItem, "Settings\u{2026}", "Settings..."]
        return titles.contains(item.title) || (item.keyEquivalent == "," && item.keyEquivalentModifierMask.contains(.command))
    }

    private func settingsMenuItem() -> (menu: NSMenu, index: Int)? {
        for top in NSApp.mainMenu?.items ?? [] {
            guard let menu = top.submenu else { continue }
            if let index = menu.items.firstIndex(where: { isSettingsItem($0) }) {
                return (menu, index)
            }
        }
        return nil
    }

    /// Stave stays open with no windows, as Safari, Chrome and Firefox do (decision 31). The last window closed stays in the saved set until
    /// another browser window opens (`open` drops it), so a quit with no window open restores it and a quit after ⌘N restores only the new one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// A Dock click with no browser window open, normal or private, opens one through the ⌘N path (Settings alone doesn't count). With only
    /// private windows open it brings the newest forward. With browser windows open, AppKit's usual handling applies.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard launchCompleted, controllers.isEmpty else { return true }
        if let privateWindow = privateControllers.last {
            privateWindow.show()
        } else {
            newWindow()
        }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        isTerminating = true
        autoArchiveTimer?.stop()
        // Links that arrived while the database was still opening are dropped by a quit (the user's own act); only the count is logged.
        let dropped = pendingLinks.failAll().count
        if dropped > 0 { NSLog("Stave: quit before launch completed; \(dropped) link(s) from other apps were not opened") }
        guard launchCompleted, let environment else { return }
        // Private windows leave nothing: their pages close unflushed, their pop-ups close, their stores and download rows go.
        for controller in privateControllers { controller.tearDown() }
        // "When Stave quits": the ended rows of the downloads list go (rows only; a running download is stopped at the next launch).
        environment.downloads.trimAtQuit()
        environment.pageHost.flushAll()
        for controller in controllers { controller.reportNow() }
        environment.sidebarWidth.saveIfChanged()
        do {
            try environment.session.saveNow()
        } catch {
            NSLog("Stave: could not save window state: \(error)")
        }
    }

    // MARK: - Menu commands

    /// ⌘N: a window on the front browser window's profile and workspace, with no tab selected. With no browser window open it starts from the
    /// last state the session knows, else from the saved windows. Nothing while a sheet (or a sheet on a sheet) is up on the key window.
    func newWindow() {
        guard let environment, launchCompleted, !keyWindowIsBusy(for: .newWindow) else { return }
        let front = frontController
        let base = front?.model.windowState ?? environment.session.states.last ?? (try? environment.store.restoredWindows().first) ?? nil
        guard let base else { return }
        let state = WindowState(
            profileID: base.profileID, workspaceID: base.workspaceID, selectedTabID: nil,
            frame: front?.cascadedFrame ?? "", sortIndex: 0
        )
        do {
            try open(state, environment: environment)
        } catch {
            NSLog("Stave: could not open a window: \(error)")
        }
    }

    /// "Open Link in New Window": a window on the opener tab's own profile and workspace, read from its stored record (not the front window's,
    /// and not the window `source` that happens to route the event: a pop-up's opener tab may be selected nowhere), with the link as its
    /// one tab and selected, in the opener's data store like any linked tab. The opener is checked before the window is made. If the window
    /// can't be made or can't take the link, the link opens as a tab in `source` instead of being lost.
    private func openWindow(forLink url: String, opener: UUID, from source: BrowserWindowController) {
        guard let environment, launchCompleted else { return }
        guard let home = try? environment.store.tabHome(forTab: opener) else {
            openAsTab(url, opener: opener, in: source)
            return
        }
        let base = source.model.windowState
        // An Essential belongs to a profile, not a workspace: it opens on the source window's workspace.
        let workspaceID = home.workspaceID ?? (base.profileID == home.profileID ? base.workspaceID : nil)
        guard let workspaceID else {
            openAsTab(url, opener: opener, in: source)
            return
        }
        let state = WindowState(profileID: home.profileID, workspaceID: workspaceID, selectedTabID: nil, frame: source.cascadedFrame, sortIndex: 0)
        do {
            let controller = try open(state, environment: environment)
            if controller.openLinkedTab(opener: opener, url: url, select: true, webView: nil) == nil {
                controller.window.close()
                openAsTab(url, opener: opener, in: source)
            }
        } catch {
            NSLog("Stave: could not open a window for a link: \(error)")
            openAsTab(url, opener: opener, in: source)
        }
    }

    private func openAsTab(_ url: String, opener: UUID, in source: BrowserWindowController) {
        if source.openLinkedTab(opener: opener, url: url, select: true, webView: nil) == nil {
            NSLog("Stave: could not open a link from a tab that is gone")
        }
    }

    /// ⌘T: the command bar on the key browser window, for a new tab.
    func newTab() {
        if let keyPrivate { if keyPrivate.window.attachedSheet == nil { keyPrivate.openCommandBar(.newTab) }; return }
        guard let controller = keyController, allowed(.newTab, on: controller) else { return }
        controller.openCommandBar(.newTab)
    }

    /// ⌘L: the command bar on the key browser window, prefilled with the selected tab's address.
    func openLocation() {
        if let keyPrivate { if keyPrivate.window.attachedSheet == nil { keyPrivate.openCommandBar(.currentTab) }; return }
        guard let controller = keyController, allowed(.openLocation, on: controller) else { return }
        controller.openCommandBar(.currentTab)
    }

    /// ⌘W: closes the selected tab when the key window is a browser window (or a sheet on one); otherwise closes the key window, as in any app.
    func closeSelectedTab() {
        if let keyPrivate {
            if keyPrivate.window.attachedSheet == nil, let id = keyPrivate.model.selectedTabID {
                keyPrivate.model.requestClose(id)
                if keyPrivate.model.selectedTabID != id { keyPrivate.focusSelectedPage() }
            }
            return
        }
        guard let controller = keyController else { NSApp.keyWindow?.performClose(nil); return }
        guard allowed(.closeTab, on: controller) else { return }
        controller.model.closeSelectedTab(pageHasKeyboard: controller.window.firstResponder is WKWebView)
    }

    /// ⇧⌘W: closes the browser window the key window belongs to; otherwise the key window itself.
    func closeWindow() {
        if let controller = keyController {
            guard allowed(.closeWindow, on: controller) else { return }
            controller.window.performClose(nil)
        } else {
            NSApp.keyWindow?.performClose(nil)
        }
    }

    /// ⌥⌘↑ / ⌥⌘↓: moves the key browser window's highlighted sidebar row one place up (-1) or down (+1). Nothing highlighted does nothing.
    func moveHighlightedRow(by delta: Int) {
        guard let controller = keyController, allowed(.moveRow, on: controller) else { return }
        controller.model.moveHighlighted(by: delta)
    }

    /// Workspaces ▸ Edit / Move / Delete: acts on the key browser window's current workspace.
    func performWorkspaceAction(_ action: WorkspaceAction) {
        guard let controller = keyController, allowed(.workspaceAction, on: controller) else { return }
        controller.sidebarPresenter.perform(action, on: controller.model.snapshot.workspace, in: controller.model)
    }

    /// Tab menu items: act on the key browser window's highlighted sidebar row or Essential (New Folder needs none).
    func performSidebarAction(_ action: SidebarAction) {
        guard let controller = keyController, allowed(.sidebarAction, on: controller) else { return }
        controller.sidebarPresenter.requestSidebarAction(action, on: controller.model.sidebarHighlight)
    }

    /// Tab ▸ Move to Workspace: sends the key browser window's highlighted tab to another workspace, as dropping it on that workspace's icon
    /// does. The selected tab takes the window with it.
    func moveHighlightedTab(to target: TabMoveTarget) {
        guard let controller = keyController, allowed(.sidebarAction, on: controller), let item = controller.model.sidebarHighlight else { return }
        controller.model.run(target, on: item)
    }

    /// View ▸ Show Archive: the archive sheet on the key browser window.
    func showArchive() {
        guard let controller = keyController, allowed(.showArchive, on: controller) else { return }
        controller.sidebarPresenter.openArchive(.menu)
    }

    /// History ▸ Show All History (⌘Y): the History view in place of the key browser window's page, or back to the page.
    func showAllHistory() {
        guard keyPrivate == nil, let controller = keyController, allowed(.showHistory, on: controller) else { return }
        controller.model.toggleHistory()
    }

    /// History ▸ Clear History…: asks for the range on the key browser window, then clears that window's profile's history.
    func clearHistory() {
        guard keyPrivate == nil, let controller = keyController, allowed(.showHistory, on: controller) else { return }
        controller.promptClearHistory()
    }

    /// File ▸ Import from Arc…: on the key browser window (else the front one). One import at a time; an open one is brought forward.
    func importFromArc() {
        guard launchCompleted, let controller = frontController else { return }
        importCoordinator?.open(on: controller, windowIsBusy: isBusy(controller) && !MenuCommandGate.allowedWhileSheetUp(.importFromArc))
    }

    // MARK: - Page commands

    /// View ▸ Back (⌘[), Forward (⌘]), Reload Page (⌘R) and Stop (⌘.): act on the key browser window's shown page; nothing while a sheet is up.
    func goBack() { if !privatePageCommand({ $0.goBack() }) { pageCommand { $0.goBack() } } }
    func goForward() { if !privatePageCommand({ $0.goForward() }) { pageCommand { $0.goForward() } } }
    func reloadPage() { if !privatePageCommand({ $0.reloadPage() }) { pageCommand { $0.reloadPage() } } }
    func stopLoading() { if !privatePageCommand({ $0.stopLoading() }) { pageCommand { $0.stopLoading() } } }
    /// View ▸ Content Blocking on This Site: switches blocking for the key window's shown page's site, which reloads. In a private window it
    /// applies to that page only and is never remembered.
    func toggleContentBlocking() { if !privatePageCommand({ $0.toggleContentBlocking() }) { pageCommand { $0.toggleContentBlocking() } } }

    // MARK: - Find (Edit ▸ Find, decision 11)

    /// ⌘F, ⌘G, ⇧⌘G and ⌘E act on the key window's shown page: never while a sheet is up or the History view is in place of the page.
    func showFind() { findCommand { $0.show() } }
    func findNext() { findCommand { $0.findAgain(backwards: false) } }
    func findPrevious() { findCommand { $0.findAgain(backwards: true) } }
    func useSelectionForFind() { findCommand { $0.useSelection() } }

    private func findCommand(_ run: (PageFind) -> Void) {
        if privatePageCommand({ run($0.find) }) { return }
        guard let controller = keyController, !isBusy(controller), !controller.model.isShowingHistory else { return }
        run(controller.find)
    }

    #if DEBUG
    /// Debug ▸ Crash Page Process: ends the key window's shown page's web content process through WebKit.
    func crashPage() { pageCommand { $0.crashPage() } }
    #endif

    private func pageCommand(_ run: (BrowserWindowController) -> Void) {
        guard let controller = keyController, !isBusy(controller) else { return }
        run(controller)
    }

    /// View ▸ Compact Mode (⌃⌘S): flips the setting through the store, so every window follows. Works with Settings key too.
    func toggleCompactMode() { environment?.compactMode.toggle() }

    // MARK: - Workspaces menu

    /// ⌃1–9 and the Workspaces menu items: the key browser window switches. With no browser window key (Settings, say) nothing happens.
    func switchWorkspace(to id: UUID) {
        guard let controller = keyController, allowed(.switchWorkspace, on: controller) else { return }
        controller.model.switchWorkspace(to: id)
    }

    /// Workspaces ▸ New Workspace…: opens the editor sheet on the key browser window.
    func newWorkspace() {
        guard let controller = keyController, allowed(.newWorkspace, on: controller) else { return }
        controller.sidebarPresenter.workspaceEditor = .create
    }

    /// True while a sheet is attached to the window, a file picker is open, or a sheet (first run, import, workspace editor, new profile) is about to show.
    func isBusy(_ controller: BrowserWindowController) -> Bool {
        let presenter = controller.sidebarPresenter
        return MenuCommandGate.isBusy(
            hasAttachedSheet: controller.window.attachedSheet != nil,
            isPicking: importCoordinator?.isPicking ?? false,
            hasPendingSheet: presenter.sheet != nil || presenter.workspaceEditor != nil || presenter.showNewProfile || presenter.pendingWorkspaceDelete != nil
                || presenter.showArchiveSheet
        )
    }

    /// A window-acting menu command runs unless a sheet is up and the gate says it must wait.
    private func allowed(_ command: MenuCommand, on controller: BrowserWindowController) -> Bool {
        !isBusy(controller) || MenuCommandGate.allowedWhileSheetUp(command)
    }

    /// Whether `command` must wait because the key window, browser or private, has a sheet up. False with no such window key (Settings).
    func keyWindowIsBusy(for command: MenuCommand) -> Bool {
        if let keyPrivate { return keyPrivate.window.attachedSheet != nil && !MenuCommandGate.allowedWhileSheetUp(command) }
        if let controller = keyController { return !allowed(command, on: controller) }
        return false
    }

    // MARK: - Windows

    /// The browser window that is key, or the one a key sheet is attached to, however deep the sheets nest (an alert over the archive sheet
    /// still names its window, so the sheet gate holds). Nil when the key window is something else (Settings).
    var keyController: BrowserWindowController? {
        guard let key = NSApp.keyWindow else { return nil }
        let root = Self.rootWindow(of: key)
        return controllers.first { $0.window === root }
    }

    /// The window at the bottom of `window`'s sheet chain: itself when it is not a sheet.
    static func rootWindow(of window: NSWindow) -> NSWindow {
        window.sheetParent.map(rootWindow(of:)) ?? window
    }

    /// The key browser window, else the browser window that was key most recently (Settings is key, say), else the main window, else any.
    var frontController: BrowserWindowController? {
        keyController
            ?? lastKeyController.flatMap { last in controllers.first { $0 === last } }
            ?? controllers.first { $0.window === NSApp.mainWindow }
            ?? controllers.first
    }

    /// Remembers the key browser window as it changes (called from the key-window observer).
    func noteKeyController() {
        if let key = keyController { lastKeyController = key }
    }

    @discardableResult
    func open(_ state: WindowState, environment: AppEnvironment) throws -> BrowserWindowController {
        let controller = try BrowserWindowController(
            state: state, environment: environment,
            onNewWindow: { [weak self] in self?.newWindow() },
            onImportFromArc: { [weak self] in self?.importFromArc() },
            onClose: { [weak self] closed in self?.windowClosed(closed) }
        )
        controller.onCompleteFirstRun = { [weak self, weak controller] engine, importArc in
            guard let self, let controller else { return }
            self.completeFirstRun(on: controller, engine: engine, importFromArc: importArc)
        }
        controller.onChooseAnotherFile = { [weak self] session in self?.importCoordinator?.chooseAnotherFile(for: session) }
        controller.peers = { [weak self] in self?.controllers ?? [] }
        controller.onOpenLinkInNewWindow = { [weak self] source, opener, url in self?.openWindow(forLink: url, opener: opener, from: source) }
        // A window kept because it was the last to close has no controller; the new window replaces it rather than joining it. Only after the
        // controller exists: a failed init must leave the saved set alone.
        environment.session.discardStates(exceptLive: Set(controllers.map { $0.model.windowID } + [controller.model.windowID]))
        controllers = controllers + [controller]
        controller.show()
        refreshWorkspaceMenu()
        return controller
    }

    private func windowClosed(_ closed: BrowserWindowController) {
        // A window closing because the app is quitting stays in the saved set.
        if !isTerminating, let environment {
            let isLast = controllers.count == 1
            environment.session.windowClosed(closed.model.windowID, isLast: isLast)
            if !isLast {
                do { try environment.session.saveNow() } catch { NSLog("Stave: could not save window state: \(error)") }
            } else {
                // Stave stays open with no browser window (decision 31). Every browser-window page is unloaded (flushed first), its
                // questions ended and its pop-ups closed, so a background tab's audio, camera or microphone stops as in Safari, Chrome and
                // Firefox. Private pages belong to their own windows, which close them.
                for id in environment.pageHost.persistentTabIDs { closed.tabUnloaded(id) }
            }
        }
        controllers = controllers.filter { $0 !== closed }
        refreshWorkspaceMenu()
    }
}
