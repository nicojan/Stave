import AppKit
import StaveCore
import StaveWeb
import WebKit

/// The one `PageEvents` of the app (`PageHost.events`, held weakly there, so the app delegate keeps it). Each event goes to the window that
/// owns the page's tab (`LivePageRegistry.owner(of:)`); with no owner, to the frontmost window of the same profile. With no window at all,
/// every question resolves to its safe answer (refuse, deny, cancel) so a page is never left waiting. A pop-up's page (an ID in
/// `PopupRegistry`) asks on its own pop-up window; its links and pop-ups go to the window of the sidebar tab that opened it. A private
/// window's pages (its tabs and their pop-ups) have no store tab and no registry owner: they go to that private window, and a private page
/// whose window is gone is refused rather than handed to a browser window.
@MainActor
final class PageEventsRouter: PageEvents {
    private let environment: AppEnvironment
    /// The tabs brought on screen to ask about leaving, the latest last.
    private var waitingToLeave: [UUID] = []
    private let controllers: () -> [BrowserWindowController]
    private let privateControllers: () -> [PrivateWindowController]
    /// Opens a new private window beside the given one, with the link as its selected tab; the tab is the link's opener.
    private let openPrivateWindowForLink: (PrivateWindowController, UUID, String) -> Void

    init(
        environment: AppEnvironment, controllers: @escaping () -> [BrowserWindowController], privateControllers: @escaping () -> [PrivateWindowController],
        openPrivateWindowForLink: @escaping (PrivateWindowController, UUID, String) -> Void
    ) {
        self.environment = environment
        self.controllers = controllers
        self.privateControllers = privateControllers
        self.openPrivateWindowForLink = openPrivateWindowForLink
    }

    /// The private window that owns the page (a tab, or a pop-up opened from one).
    private func privateController(for pageID: UUID) -> PrivateWindowController? {
        privateControllers().first { !$0.isClosed && $0.owns(pageID) }
    }

    /// Whether the page (or the tab behind a pop-up) lives on a private session's store. Such a page never reaches a browser window.
    private func isPrivatePage(_ pageID: UUID) -> Bool {
        for id in [pageID, popups.openerTab(of: pageID)] {
            if case .privateSession? = environment.pageHost.existingPage(id)?.store { return true }
        }
        return false
    }

    /// The owner window of the tab's page, else the frontmost window on the page's profile, else the frontmost window.
    private func controller(for tabID: UUID) -> BrowserWindowController? {
        guard !isPrivatePage(tabID) else { return nil }
        let all = controllers()
        if let owner = environment.livePages.owner(of: tabID), let found = all.first(where: { $0.model.windowID == owner }) { return found }
        let profileID = environment.pageHost.existingPage(tabID)?.siteSettingsProfileID
        let sameProfile = all.filter { profileID == nil || $0.model.snapshot.profile.id == profileID }
        // A tab no window shows belongs best in a window whose sidebar lists it.
        let listing = sameProfile.filter { $0.model.holds(tabID) }
        let candidates = listing.isEmpty ? sameProfile : listing
        for window in NSApp.orderedWindows {
            if let found = candidates.first(where: { $0.window === window }) { return found }
        }
        return candidates.first
    }

    private var popups: PopupRegistry { environment.popups }

    /// Links from a pop-up land below its opener tab (decision 6).
    func openLinkedTab(opener: UUID, url: String, select: Bool, webView: WKWebView?) -> UUID? {
        let tab = popups.openerTab(of: opener)
        if let owner = privateController(for: tab) { return owner.openLinkedTab(opener: tab, url: url, select: select, webView: webView) }
        return controller(for: tab)?.openLinkedTab(opener: tab, url: url, select: select, webView: webView)
    }

    /// A file link from an opened file (decision 6): the window that owns the opener tab, private or not, opens it below that tab.
    func openLinkedFile(opener: UUID, file: URL, select: Bool) {
        let tab = popups.openerTab(of: opener)
        if let owner = privateController(for: tab) {
            owner.openLinkedFile(opener: tab, file: file, select: select)
        } else {
            controller(for: tab)?.openLinkedFile(opener: tab, file: file, select: select)
        }
    }

    /// "Open Link in New Window": from a pop-up the opener is its opener tab. A private page's link opens a new private window, never a
    /// browser window; any other, a new browser window on the opener tab's window's profile and workspace.
    func openLinkInNewWindow(opener: UUID, url: String) {
        let tab = popups.openerTab(of: opener)
        if let owner = privateController(for: tab) {
            openPrivateWindowForLink(owner, tab, url)
        } else if let owner = controller(for: tab) {
            owner.openLinkInNewWindow(opener: tab, url: url)
        }
    }

    /// `opener` may itself be a pop-up; the window of its opener tab makes the new one.
    func openPopup(opener: UUID, webView: WKWebView, features: WKWindowFeatures) {
        if let owner = privateController(for: opener) {
            owner.openPopup(opener: opener, webView: webView, features: features)
            return
        }
        controller(for: popups.openerTab(of: opener))?.openPopup(opener: opener, webView: webView, features: features)
    }

    /// `window.close()`: a pop-up closes its window; a tab closes as with the close shortcut.
    func closePage(_ tabID: UUID) {
        if let popup = popups.popup(tabID) {
            popup.close()
        } else if let owner = privateController(for: tabID) {
            owner.closePage(tabID)
        } else {
            controller(for: tabID)?.closePage(tabID)
        }
    }

    /// The sheets for a page: its pop-up's, else its window's.
    private func prompts(for tabID: UUID) -> PagePrompts? {
        popups.popup(tabID)?.prompts ?? privateController(for: tabID)?.prompts ?? controller(for: tabID)?.prompts
    }

    /// Waits in the app-wide queue until the window or pop-up showing the tab can ask, and goes back to waiting when the tab is hidden
    /// (decision 22). False when the user cancels, or when the system drops it (the page navigated or moved to another window, closed or
    /// unloaded), which opens nothing.
    func confirmExternalApp(tabID: UUID, host: String?, url: URL, appName: String) async -> QuestionAnswer {
        await environment.pageQuestions.askExternalApp(pageHost: environment.pageHost, tabID: tabID, host: host, url: url, appName: appName)
    }

    /// Waits in the app-wide queue until the window or pop-up showing the tab can ask (held, not refused; decision 29). `.unasked` only
    /// when the system drops it: a new document, the page closing, the tab forgotten or the window closing.
    func confirmSeveralDownloads(tabID: UUID, host: String?) async -> QuestionAnswer {
        switch await environment.pageQuestions.askSeveralDownloads(pageHost: environment.pageHost, tabID: tabID, host: host) {
        case .allow?: .allowed
        case .dontAllow?: .declined
        case nil: .unasked
        }
    }

    /// Asked on the window or pop-up showing the tab: only while the tab is shown, else `unasked`.
    func confirmDownload(tabID: UUID, host: String?) async -> QuestionAnswer {
        guard let prompts = prompts(for: tabID) else { return .unasked }
        return await prompts.confirmDownload(tabID: tabID, host: host)
    }

    /// Waits in the app-wide queue until the window or pop-up showing the tab can ask; denied when the asking page is gone first.
    func askMedia(tabID: UUID, host: String, camera: Bool, microphone: Bool) async -> (allow: Bool, remember: Bool) {
        await environment.pageQuestions.ask(pageHost: environment.pageHost, tabID: tabID, host: host, camera: camera, microphone: microphone)
    }

    /// Waits in the app-wide queue until the window or pop-up showing the tab can ask; nil (nothing sent) when the system drops it (the asking page is gone first); the user's Cancel is `.cancelled`.
    func askAuth(tabID: UUID, challenge: AuthChallenge) async -> AuthReply? {
        await environment.pageQuestions.askAuth(pageHost: environment.pageHost, tabID: tabID, challenge: challenge)
    }

    /// The tab's page went away or navigated: its waiting camera, microphone and sign-in questions are denied or cancelled.
    func cancelWaitingQuestions(tabID: UUID) {
        environment.pageQuestions.cancel(tabID: tabID)
        // The document the find bars searched is gone too.
        for controller in controllers() { controller.find.documentChanged(tabID) }
        for controller in privateControllers() { controller.find.documentChanged(tabID) }
    }

    func cancelWaitingAuthQuestions(tabID: UUID, site: String) {
        environment.pageQuestions.cancelAuth(tabID: tabID, site: site)
    }

    /// JavaScript dialogs wait in the app-wide queue until the window or pop-up showing the tab can ask (decision 21), as in Chrome and
    /// Firefox; a navigation or the page closing resolves them with their safe answer.
    func alert(tabID: UUID, origin: String?, message: String) async {
        await environment.pageQuestions.alert(pageHost: environment.pageHost, tabID: tabID, origin: origin, message: message)
    }

    func confirm(tabID: UUID, origin: String?, message: String) async -> Bool {
        await environment.pageQuestions.confirm(pageHost: environment.pageHost, tabID: tabID, origin: origin, message: message)
    }

    func prompt(tabID: UUID, origin: String?, message: String, defaultText: String?) async -> String? {
        await environment.pageQuestions.prompt(pageHost: environment.pageHost, tabID: tabID, origin: origin, message: message, defaultText: defaultText)
    }

    func confirmLeave(tabID: UUID, origin: String?, byUser: Bool) async -> Bool? {
        defer { waitingToLeave.removeAll { $0 == tabID } }
        return await environment.pageQuestions.confirmLeave(pageHost: environment.pageHost, tabID: tabID, origin: origin, byUser: byUser)
    }

    /// A tab whose profile no window shows any more goes to the front browser window, which switches to it.
    func showForLeaving(tabID: UUID) -> Bool {
        waitingToLeave = waitingToLeave.filter { $0 != tabID } + [tabID]
        if let popup = popups.popup(tabID) {
            popup.window.bringToUser()
            return true
        }
        if let owner = privateController(for: tabID) {
            owner.model.select(tabID)
            owner.window.bringToUser()
            return true
        }
        guard !isPrivatePage(tabID) else { return false }
        return (controller(for: tabID) ?? controllers().first)?.showForLeaving(tabID: tabID) ?? false
    }

    /// Brings the last "Leave this page?" back to the user, for a second ⌘Q.
    func showWaitingLeaveQuestion() {
        if let tabID = waitingToLeave.last(where: environment.pageHost.hasPendingDialog) { _ = showForLeaving(tabID: tabID) }
    }

    func chooseFiles(tabID: UUID, allowsMultiple: Bool, allowsDirectories: Bool) async -> [URL]? {
        guard let prompts = prompts(for: tabID) else { return nil }
        return await prompts.chooseFiles(tabID: tabID, allowsMultiple: allowsMultiple, allowsDirectories: allowsDirectories)
    }

    /// The page's profile; a page already gone falls back to its tab's profile in the store (a pop-up's: its opener tab's). With
    /// none of those, nil: the download is refused rather than filed under an owner that doesn't exist.
    func downloadOwner(tabID: UUID) -> DownloadOwner? {
        // A private page's download is listed in its window only, and its row goes when the window closes.
        if let owner = privateController(for: tabID) { return .privateWindow(owner.windowID) }
        if isPrivatePage(tabID) {
            NSLog("Stave: refused a download from a private page whose window is gone")
            return nil
        }
        if let profileID = environment.pageHost.existingPage(tabID)?.siteSettingsProfileID { return .profile(profileID) }
        let tab = popups.openerTab(of: tabID)
        if let profileID = environment.pageHost.existingPage(tab)?.siteSettingsProfileID { return .profile(profileID) }
        do {
            return .profile(try environment.store.profileID(forTab: tab))
        } catch {
            NSLog("Stave: refused a download with no owner: \(error)")
            return nil
        }
    }

    var downloads: DownloadList { environment.downloads }

    var downloadsDirectory: URL { AppEnvironment.downloadsDirectory }
}
