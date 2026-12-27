import AppKit
import Foundation
import StaveCore
import WebKit

/// The answer to a download question. `unasked` is not an answer: the question was dropped before the user chose (a new document committed,
/// the page closed, the tab was forgotten, the window closed, or, for the first-download question, the sheet came down). Only `declined` is
/// the user's No. A several-files question that can't be shown yet is not `unasked`: it is held until its tab is shown.
public enum QuestionAnswer: Sendable {
    case allowed, declined, unasked
}

extension QuestionAnswer {
    /// The external-app queue's reply: true is Open, false the user's Cancel, nil a question the system dropped.
    public init(externalAppReply reply: Bool?) {
        switch reply {
        case .some(true): self = .allowed
        case .some(false): self = .declined
        case .none: self = .unasked
        }
    }
}

/// What a page asks of the app: tabs, pop-ups, sheets and the downloads list (plan 3, Task 7).
@MainActor public protocol PageEvents: AnyObject {
    /// Nil: refused (opener gone). When `webView` is given, the app adopts it (`PageHost.adopt`) before returning.
    func openLinkedTab(opener: UUID, url: String, select: Bool, webView: WKWebView?) -> UUID?
    /// A clicked `file:` link inside the opener tab's opened-file grant that opens a new tab (⌘-click, `target=_blank`; decision 6): a new tab
    /// below the opener loads `file` through the opened-file path (`PageHost.loadFile`). The delegate has already checked the grant.
    func openLinkedFile(opener: UUID, file: URL, select: Bool)
    /// "Open Link in New Window" from the link menu: a new window with the link as its selected tab, on the opener tab's profile and
    /// workspace (a private opener gets a new private window). The URL is already judged. No web view is made for WebKit.
    func openLinkInNewWindow(opener: UUID, url: String)
    /// The app adopts `webView` (`PageHost.adopt`) before returning.
    func openPopup(opener: UUID, webView: WKWebView, features: WKWindowFeatures)
    /// `window.close()` from any page: a pop-up's window closes; a tab closes as with the close shortcut (it goes to the archive, as in
    /// Safari, where a script may close any tab).
    func closePage(_ tabID: UUID)
    /// "Open this link in ‹App›?" for the tab's page. `host`: the site of the frame that clicked (else the page's), named in the question; nil
    /// for a typed address. The question is the tab's: it waits while the tab is hidden and comes back when it is shown; the app drops it
    /// (`unasked`) when the page navigates, closes or moves to another window ("Bring It Here"). `declined` is the user's Cancel; only that
    /// starts the cooldown. The delegate opens the link only when the page is still the one that asked.
    func confirmExternalApp(tabID: UUID, host: String?, url: URL, appName: String) async -> QuestionAnswer
    /// "‹host› wants you to sign in" for an HTTP Basic, Digest, NTLM or default-method challenge. A question that can't be shown yet (the tab
    /// isn't shown, another sheet is up) waits until it can. `.cancelled`: the user pressed Cancel. Nil: the system dropped it (the tab went
    /// away, navigated or failed to load first). Either way nothing is sent; only the user's Cancel counts toward the cancel limit.
    func askAuth(tabID: UUID, challenge: AuthChallenge) async -> AuthReply?
    /// "‹host› wants to download several files" (Allow / Don't Allow), for a document's second download onward (`PageDownloadGate`). A
    /// question that can't be shown yet (the tab isn't shown, another sheet is up) is held until it can, as Chrome queues a tab's question
    /// until the tab is shown. `unasked` only when it is dropped: a new document committed, the page closed, the tab forgotten or the window
    /// closed.
    func confirmSeveralDownloads(tabID: UUID, host: String?) async -> QuestionAnswer
    /// "‹host› wants to download a file" (Allow / Don't Allow), for the first download of a page Stave reopened by itself, which nobody
    /// has acted on yet. Asked only while the tab is shown; otherwise `unasked`. Navigating takes its sheet down (`unasked`).
    func confirmDownload(tabID: UUID, host: String?) async -> QuestionAnswer
    /// "Allow ‹host› to use your camera?". A question that can't be shown yet (the tab isn't shown, another sheet is up) waits until it can
    /// (it is not denied at once). It resolves with deny, remembering nothing, when the tab goes away or the window closes. `remember` stores
    /// the answer, an Allow as Allow and a Don't Allow as Block (`mediaDecision`).
    func askMedia(tabID: UUID, host: String, camera: Bool, microphone: Bool) async -> (allow: Bool, remember: Bool)
    /// The tab's page went away (closed or unloaded) or committed a new main-frame document: the questions still waiting for it, and a media
    /// or sign-in sheet up for it, are dropped (denied or cancelled, remembering nothing). They never appear over a page that did not ask.
    func cancelWaitingQuestions(tabID: UUID)
    /// A main-frame load failed or was stopped before it committed: only the tab's HTTP sign-in questions about `site` (`AuthChallenge.siteKey`,
    /// the failed navigation's host) are dropped by the system. The page shown, its other questions and its other sites' sign-ins stay.
    func cancelWaitingAuthQuestions(tabID: UUID, site: String)
    /// `origin`: the host of the frame that asked (nil for a frame with no web origin), which the dialog names instead of the top page.
    func alert(tabID: UUID, origin: String?, message: String) async
    func confirm(tabID: UUID, origin: String?, message: String) async -> Bool
    func prompt(tabID: UUID, origin: String?, message: String, defaultText: String?) async -> String?
    /// "Leave this page?": the page has unsaved work and is closing, reloading or going elsewhere, because of the user (`byUser`: a close, a
    /// reload) or of something in the page. False keeps it. Nil: the question was dropped
    /// (the page went away or moved on first), so nobody chose.
    func confirmLeave(tabID: UUID, origin: String?, byUser: Bool) async -> Bool?
    /// The user is closing the tab and its page asks first: brings the tab and its window (or pop-up) to the front, so the question is seen. False: no window
    /// can show it.
    func showForLeaving(tabID: UUID) -> Bool
    func chooseFiles(tabID: UUID, allowsMultiple: Bool, allowsDirectories: Bool) async -> [URL]?
    /// Whose downloads list the page's download joins. Nil: no owner can be found, and the download is refused.
    func downloadOwner(tabID: UUID) -> DownloadOwner?
    var downloads: DownloadList { get }
    var downloadsDirectory: URL { get }
}

/// Finds and opens the app for a non-web link. A seam, so tests never launch apps.
@MainActor
struct ExternalApps {
    var appFor: (URL) -> URL?
    var open: (URL) -> Void

    static var system: ExternalApps {
        ExternalApps(
            appFor: { NSWorkspace.shared.urlForApplication(toOpen: $0) },
            open: { NSWorkspace.shared.open($0) }
        )
    }
}

/// What the delegate reads from a `WKNavigationAction`. A value, so tests can make one (WebKit's frame
/// objects can't be made outside WebKit).
struct NavigationRequest {
    var url: String
    var targetsNewWindow = false
    var isMainFrame = true
    var type: WKNavigationType = .linkActivated
    var modifiers: NSEvent.ModifierFlags = []
    /// An `<a download>` link.
    var shouldDownload = false
    /// The server sent the navigation under way on to this address.
    var isRedirect = false
    /// The host of the frame that started the navigation (a clicked link's frame), nil when WebKit gives none or the frame has no web
    /// origin. The external-app question names it (plan 5, decision 22).
    var sourceHost: String? { MainActor.assumeIsolated { sourceHostReader?() ?? fixedSourceHost } }
    private var fixedSourceHost: String?
    /// Reads the clicking frame only when asked (the external-app branch), never while the action is first read.
    private var sourceHostReader: (@MainActor () -> String?)?

    @MainActor init(_ action: WKNavigationAction) {
        url = action.request.url?.absoluteString ?? ""
        targetsNewWindow = action.targetFrame == nil
        isMainFrame = action.targetFrame?.isMainFrame ?? true
        type = action.navigationType
        modifiers = action.modifierFlags
        shouldDownload = action.shouldPerformDownload
        // WebKit's private flag; without it a redirect counts as a navigation of its own, and is at worst asked about once more.
        isRedirect = action.responds(to: NSSelectorFromString("_isRedirect")) && action.value(forKey: "_isRedirect") as? Bool == true
        // `action.sourceFrame` is imported as non-optional, but WebKit returns nil for app-started loads (a typed address, a restored
        // page, an opened file) and for new-window navigations on macOS before about 15.6, which traps in Swift (Apple forum threads
        // 806449 and 781748). So it is read through key-value coding, only in the external-app branch, and only its security origin is
        // used: `frame.request` is bridged to URLRequest and traps the same way.
        sourceHostReader = { [action] in
            guard let frame = action.value(forKey: "sourceFrame") as? WKFrameInfo else { return nil }
            return PageDelegate.dialogOrigin(securityHost: frame.securityOrigin.host)
        }
    }

    init(_ url: String, targetsNewWindow: Bool = false, isMainFrame: Bool = true, type: WKNavigationType = .linkActivated, modifiers: NSEvent.ModifierFlags = [], shouldDownload: Bool = false, sourceHost: String? = nil) {
        self.fixedSourceHost = sourceHost
        self.url = url
        self.targetsNewWindow = targetsNewWindow
        self.isMainFrame = isMainFrame
        self.type = type
        self.modifiers = modifiers
        self.shouldDownload = shouldDownload
    }
}

/// One page's navigation, UI and download delegate. Glue: every rule it applies lives in StaveCore.
/// The host keeps it alive (WebKit holds delegates weakly), and keeps it while a download it started runs.
/// WebKit finds these methods by selector and nothing warns about a misnamed one: add each new one to `delegateSelectors` in
/// `DelegateSelectorTests`.
@MainActor
public final class PageDelegate: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
    let tabID: UUID
    weak var page: LivePage?
    weak var host: PageHost?
    /// JavaScript dialogs this page asked that are not answered yet (their script waits on WebKit's completion handler). A page with one
    /// can't answer `requestMediaPlaybackState()`, so hibernation skips it.
    var pendingDialogs = 0
    private weak var ownEvents: PageEvents?
    /// The URL of the main-frame navigation last allowed, for failures whose error names no URL.
    var pendingURL: URL?
    /// The hosts of the subframe navigations allowed since the last main-frame commit, which may ask for HTTP credentials (`PageDelegate+Auth`).
    var allowedFrameHosts: [String] = []
    /// A main-frame navigation was allowed and has neither committed nor failed.
    var mainFrameProvisional = false
    /// How many main-frame navigations were allowed: a new value is a newer one.
    private(set) var allowedCount = 0
    /// WebKit started that navigation (or followed its redirect): `pendingURL`'s host may ask for credentials meanwhile. One that was allowed
    /// but stopped before it started gets no callback at all, so being allowed is not enough.
    var mainFrameStarted = false
    /// The started navigation that the one just allowed replaces, or redirects, and its site: when it proves replaced, its sign-in
    /// questions go, as Chrome drops the old prompt when a new main-frame navigation starts (`LoginTabHelper::DidStartNavigation`).
    private var superseded: (navigation: ObjectIdentifier, site: String)?
    /// The `WKNavigation` WebKit started for the navigation that is provisional now; nil until it starts (allowing a navigation clears it).
    /// A failure ends the provisional state only when it is this navigation's, so a replaced navigation's late cancel can't end its successor.
    var provisionalNavigation: ObjectIdentifier?
    /// This page's sign-in questions: one sheet per protection space, a cap on waiting ones, and a stop after repeated cancels.
    let authGate = AuthQuestionGate()
    /// The system proxy settings, read when a proxy challenge arrives. A seam for tests.
    var proxySettings: () -> [String: Any]? = { PageDelegate.systemProxySettings }
    /// Every load failure WebKit delivered, shown or not. Tests wait on it to know a late failure has arrived before checking for silence.
    private(set) var deliveredLoadFailures: [NSError] = []
    /// The latest external-app hand-off, kept so tests can wait for it.
    var externalTask: Task<Void, Never>?
    /// One external-app question at a time: a page clicking a `mailto:` link by script in a loop would
    /// otherwise stack sheets. Requests made while one is pending, or within the cooldown after a
    /// decline, are dropped.
    private var externalPending = false
    private var externalQuietUntil: Date?
    /// Counts the downloads of the page's current document, so a page can't save file after file with no click.
    private var downloadGate = PageDownloadGate()
    /// A download question is up for this page. Downloads that arrive meanwhile wait for its answer and follow it (as Chrome queues them
    /// behind the prompt); a new document or the page closing refuses them. `questionEpoch` changes then, so an answer for the old document
    /// can't disturb a newer question.
    private var downloadQuestionUp = false
    private var questionEpoch = 0
    private var waitingDownloads: [CheckedContinuation<WaitingDownloadOutcome, Never>] = []

    private enum WaitingDownloadOutcome { case allowed, refused, askSeveral }

    /// How many downloads wait behind a question (for tests).
    var waitingDownloadCount: Int { waitingDownloads.count }
    /// The user said Don't Allow to this page's "wants to download a file" while nobody had acted on it. A page Stave reopened that keeps
    /// reloading itself would otherwise ask on every load; the refusal holds for as long as the page awaits the user (the question is only
    /// ever asked of such a page, and a page made again gets a new delegate).
    private var declinedUntouchedDownload = false
    static let externalCooldown: TimeInterval = 1

    /// `events` may be nil; the host's `events` is used then.
    public init(page: LivePage, host: PageHost, events: PageEvents?) {
        tabID = page.tabID
        self.page = page
        self.host = host
        ownEvents = events
    }

    var events: PageEvents? { ownEvents ?? host?.events }

    /// Test seam: stands in for the page's top document address.
    var currentTopURL: (() -> URL?)?

    /// The address of the page's top document, which is what a camera or microphone question is checked against.
    var topURL: URL? { currentTopURL?() ?? (currentTopURL == nil ? page.flatMap { $0.lastCommittedURL.flatMap(URL.init(string:)) ?? $0.webView.url } : nil) }

    // MARK: Pure helpers

    /// The policy decision and link disposition for a navigation a page makes. A link that opens a new
    /// tab is judged as a main frame, whatever frame it was clicked in.
    /// `grantedFolder` is the tab's opened-file grant; it applies only to a link that opens in this tab (the grant is the tab's own).
    static func decision(for url: String, isMainFrame: Bool, userGesture: Bool, modifiers: NSEvent.ModifierFlags, targetsNewWindow: Bool, grantedFolder: String? = nil) -> (NavigationDecision, LinkDisposition) {
        let disposition = LinkDisposition.decide(command: modifiers.contains(.command), shift: modifiers.contains(.shift), targetsNewWindow: targetsNewWindow)
        let grant = disposition == .current && !targetsNewWindow ? grantedFolder : nil
        let decision = NavigationPolicy.decide(url, isMainFrame: isMainFrame || disposition != .current, source: .page(userGesture: userGesture, grantedFolder: grant))
        return (decision, disposition)
    }

    /// A link click, or a back/forward or reload to a history item allowed when it was made, counts as a
    /// user gesture; anything else (script, form submission, redirect) doesn't.
    static func hasUserGesture(_ type: WKNavigationType) -> Bool {
        switch type {
        case .linkActivated, .backForward, .reload: true
        default: false
        }
    }

    static let certificateErrorCodes: Set<Int> = [
        NSURLErrorSecureConnectionFailed,
        NSURLErrorServerCertificateHasBadDate,
        NSURLErrorServerCertificateUntrusted,
        NSURLErrorServerCertificateHasUnknownRoot,
        NSURLErrorServerCertificateNotYetValid,
        NSURLErrorClientCertificateRejected,
        NSURLErrorClientCertificateRequired,
    ]

    /// What a load error shows. Nil for a cancelled load and for one that became a download.
    static func failure(for error: Error, fallbackURL: URL?) -> PageFailure? {
        let error = error as NSError
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return nil }
        // WebKitErrorFrameLoadInterruptedByPolicyChange: the navigation became a download.
        if error.domain == "WebKitErrorDomain", error.code == 102 { return nil }
        let failingURL = (error.userInfo[NSURLErrorFailingURLErrorKey] as? URL)
            ?? (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap { URL(string: $0) }
            ?? fallbackURL
        let host = failingURL?.host ?? ""
        if error.domain == NSURLErrorDomain, certificateErrorCodes.contains(error.code) { return .insecure(host: host) }
        return .loadFailed(host: host, message: error.localizedDescription)
    }

    /// WebKit's failure for a main-frame load outside the web process's read access ("Ignoring request to load this main resource because it
    /// is outside the sandbox"), seen on macOS 27 as domain `WebKitInternal`, code 0, with no URL.
    /// Matched only while a file page is committed (`currentURL` is a file URL) in a tab with a grant, and only for an error that names no
    /// failing URL: `WebKitInternal`/0 is WebKit's generic internal error, so on a web page, or naming a URL, it still shows its panel.
    static func isOutsideReadAccess(_ error: Error, grantedFolder: String?, currentURL: URL?) -> Bool {
        let error = error as NSError
        guard grantedFolder != nil, currentURL?.isFileURL == true, error.domain == "WebKitInternal", error.code == 0 else { return false }
        return error.userInfo[NSURLErrorFailingURLErrorKey] == nil && error.userInfo[NSURLErrorFailingURLStringErrorKey] == nil
    }

    // MARK: Navigation

    public func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        let request = NavigationRequest(navigationAction)
        if request.isMainFrame, !request.targetsNewWindow, !request.isRedirect { hasAgreedToLeave = false }
        var policy = decide(request)
        if policy == .allow, leavesForAnotherSite(request), let host {
            let allowed = allowedCount
            if await host.mayLeave(tabID) {
                if allowed == allowedCount { hasAgreedToLeave = true }
            } else {
                stayed(from: allowed)
                policy = .cancel
            }
        }
        // A public site's `http` address is tried over `https` first; WebKit goes back to `http` by itself when that fails.
        if #available(macOS 15.2, *), policy == .allow, !request.targetsNewWindow,
           HTTPSUpgrade.applies(to: request.url, isMainFrame: request.isMainFrame, method: navigationAction.request.httpMethod ?? "GET") {
            preferences.preferredHTTPSNavigationPolicy = .automaticFallbackToHTTP
        }
        return (policy, preferences)
    }

    /// The page (and the user) agreed to the main-frame navigation now under way, so its redirects, and WebKit's own question where it does ask,
    /// aren't asked about again. It belongs to that one navigation: the next one, a commit or a failure ends it.
    var hasAgreedToLeave = false

    private func leavesForAnotherSite(_ navigation: NavigationRequest) -> Bool {
        guard navigation.isMainFrame, !navigation.targetsNewWindow, let shown = page?.lastCommittedURL else { return false }
        if navigation.isRedirect, hasAgreedToLeave { return false }
        return Self.processSite(navigation.url) != Self.processSite(shown)
    }

    /// What WebKit gives a web process of its own, near enough: scheme and host. A local file (no host) is a site too, so an opened file with
    /// unsaved work is asked before a web page replaces it.
    private static func processSite(_ url: String) -> String {
        "\(URLScheme.scheme(of: url) ?? "")://\(SiteHost.normalized(url) ?? "")"
    }

    func decide(_ navigation: NavigationRequest) -> WKNavigationActionPolicy {
        guard let page, !page.isClosed else { return .cancel }
        let url = navigation.url
        let targetsNewWindow = navigation.targetsNewWindow
        let opensHere = navigation.isMainFrame && !targetsNewWindow

        if opensHere, page.restorePending {
            return decideRestore(url, page: page)
        }
        if opensHere, let pending = page.pendingOpenedFile {
            page.pendingOpenedFile = nil
            if OpenedFile.path(ofFileURL: url) == pending { return decideOpenedFile(url, page: page) }
        }
        if opensHere, let dropped = droppedFile(url, page: page) {
            // WebKit's own navigation to a file dropped on the page: it loads through the opened-file path instead (decision 6).
            Task { @MainActor [weak host, tabID] in host?.loadFile(dropped, in: tabID) }
            return .cancel
        }
        if let linked = decideNewTabFileLink(navigation, page: page) { return linked }

        // Ruling R11: a `data:` link marked as a download is saved, never rendered, so the policy's
        // refusal of a data: page doesn't apply. Without the flag, data: stays refused.
        if navigation.shouldDownload, URLScheme.scheme(of: url) == "data" { return .download }

        let (decision, disposition) = Self.decision(
            for: url,
            isMainFrame: navigation.isMainFrame,
            userGesture: Self.hasUserGesture(navigation.type),
            modifiers: navigation.type == .linkActivated ? navigation.modifiers : [],
            targetsNewWindow: targetsNewWindow,
            grantedFolder: navigation.type == .linkActivated ? page.linkGrant : page.grantedFolder
        )
        switch decision {
        case .refuse(let failure):
            if opensHere, let failure { page.status.failure = failure }
            return .cancel
        case .askToOpenExternally(let address):
            startExternal(address, typed: false, askingHost: navigation.sourceHost)
            return .cancel
        case .allow:
            // An `<a download>` link the policy allows downloads, whatever frame or window it targets.
            if navigation.shouldDownload { return .download }
            // A new window goes on to `createWebViewWith`; a ⌘-click opens the tab here.
            if !targetsNewWindow, case .newTab(let select) = disposition {
                _ = events?.openLinkedTab(opener: tabID, url: url, select: select, webView: nil)
                return .cancel
            }
            if opensHere { allowMainFrame(url, page: page) }
            if !navigation.isMainFrame, !targetsNewWindow { noteAllowedFrame(url) }
            return .allow
        }
    }

    /// The navigation a restored `interactionState` starts is judged as restored (ruling R7).
    private func decideRestore(_ url: String, page: LivePage) -> WKNavigationActionPolicy {
        page.restorePending = false
        if case .refuse(let failure) = NavigationPolicy.decide(url, isMainFrame: true, source: .restored) {
            page.status.failure = failure ?? .refused(url: url)
            return .cancel
        }
        allowMainFrame(url, page: page)
        return .allow
    }

    /// The navigation `PageHost.loadFile` started, judged as the opened file against the tab's grant.
    private func decideOpenedFile(_ url: String, page: LivePage) -> WKNavigationActionPolicy {
        guard let folder = page.grantedFolder, NavigationPolicy.decide(url, isMainFrame: true, source: .openedFile(grantedFolder: folder)) == .allow else {
            page.status.failure = .refused(url: url)
            return .cancel
        }
        allowMainFrame(url, page: page)
        return .allow
    }

    /// A clicked `file:` link that opens a new tab (⌘-click, ⇧⌘-click, `target=_blank`) from a tab with an opened-file grant (decision 6):
    /// inside the grant the new tab opens it through the opened-file path, as a same-tab click opens in place; outside it this tab shows the
    /// refused panel, as a same-tab click does. Nil for anything else (no grant, not a click, not `file:`, opens here), which the policy judges.
    private func decideNewTabFileLink(_ navigation: NavigationRequest, page: LivePage) -> WKNavigationActionPolicy? {
        guard navigation.type == .linkActivated, let folder = page.linkGrant, URLScheme.scheme(of: navigation.url) == "file" else { return nil }
        let modifiers = navigation.modifiers
        let disposition = LinkDisposition.decide(command: modifiers.contains(.command), shift: modifiers.contains(.shift), targetsNewWindow: navigation.targetsNewWindow)
        guard case .newTab(let select) = disposition else { return nil }
        guard OpenedFile.isInside(navigation.url, grantedFolder: folder), let file = URL(string: navigation.url) else {
            page.status.failure = .refused(url: navigation.url)
            return .cancel
        }
        events?.openLinkedFile(opener: tabID, file: file, select: select)
        return .cancel
    }

    /// The HTML file just dropped on this page, when `url` is WebKit's navigation to it; nil otherwise (a script's `file:` navigation, a
    /// drop the page handled itself, a file that isn't HTML).
    private func droppedFile(_ url: String, page: LivePage) -> URL? {
        guard URLScheme.scheme(of: url) == "file", let webView = page.webView as? PageWebView,
              let dropped = webView.takeDroppedFile(matching: url), OpenedFile.isHTML(dropped) else { return nil }
        return dropped
    }

    /// A destination that is the committed address plus a `#fragment`: WebKit scrolls, nothing loads, and the page keeps its agent.
    static func isSameDocument(_ destination: String, as committed: String?) -> Bool {
        guard let committed, var target = URLComponents(string: destination), var shown = URLComponents(string: committed),
              target.fragment != nil else { return false }
        target.fragment = nil
        shown.fragment = nil
        return target.string == shown.string
    }

    /// A main-frame navigation that was allowed (and set its destination's agent and content blocking) but won't commit: back to the
    /// committed page's, so its later requests never carry the other site's agent or go unblocked for it.
    private func restoreCommittedSite(page: LivePage) {
        host?.updateUserAgent(for: page, navigatingTo: page.lastCommittedURL ?? "")
        if let committed = page.lastCommittedURL { host?.updateBlocking(for: page, navigatingTo: committed) }
    }

    /// Content blocking follows the site being opened, before its load starts (ruling R6).
    private func allowMainFrame(_ url: String, page: LivePage) {
        if let provisionalNavigation, let site = pendingSite { superseded = (provisionalNavigation, site) }
        pendingURL = URL(string: url)
        mainFrameProvisional = true
        mainFrameStarted = false
        allowedCount += 1
        provisionalNavigation = nil
        host?.updateBlocking(for: page, navigatingTo: url)
        // Set for what the navigation sends. On macOS 15 and 26 the first request of a page-started navigation is built before this runs and
        // still carries the previous agent (WebKit bug 313542, fixed in 27; accepted, a reload fixes it). A `#fragment` move on the shown page
        // loads nothing, so its agent stays.
        if !Self.isSameDocument(url, as: page.lastCommittedURL) { host?.updateUserAgent(for: page, navigatingTo: url) }
    }

    public func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        // A subframe never starts a download by itself.
        guard navigationResponse.isForMainFrame else { return navigationResponse.canShowMIMEType ? .allow : .cancel }
        if !navigationResponse.canShowMIMEType || Self.isAttachment(navigationResponse.response) {
            // The page stays as it was, so the agent allowed for the download's site goes back to the shown page's.
            if let page { restoreCommittedSite(page: page) }
            return .download
        }
        return .allow
    }

    private static func isAttachment(_ response: URLResponse) -> Bool {
        guard let http = response as? HTTPURLResponse,
              let disposition = http.value(forHTTPHeaderField: "Content-Disposition") else { return false }
        return disposition.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment")
    }

    public func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        host?.trackDownload(download, delegate: self)
    }

    public func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        host?.trackDownload(download, delegate: self)
    }

    public func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        page?.committed()
        // The old document's frames and the pending navigation are over: only the committed page's own site may ask for credentials now.
        mainFrameProvisional = false
        mainFrameStarted = false
        provisionalNavigation = nil
        superseded = nil
        hasAgreedToLeave = false
        host?.stopExpectingReport(tabID)
        host?.unansweredAsks[tabID] = nil // it was the old document's to answer
        allowedFrameHosts = []
        // Zoom follows the committed site, or goes back to 100 % (decision 12), so it never leaks to another site.
        if let page { host?.applyStoredZoom(to: page) }
        // As in Chrome, a question waiting for the old document is dropped when a new one commits.
        events?.cancelWaitingQuestions(tabID: tabID)
        refuseWaitingDownloads()
    }

    public func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        navigationStarted(navigation.map(ObjectIdentifier.init))
    }

    /// The user chose to stay on a page that was leaving. The navigation was allowed but never started, which WebKit reports to nobody, so the
    /// other site's content blocking and agent come off here.
    /// Only while the navigation allowed as number `allowed` is still the latest: one that replaced it keeps its own settings.
    func stayed(from allowed: Int) {
        guard allowed == allowedCount, mainFrameProvisional, !mainFrameStarted, let page, !page.isClosed else { return }
        mainFrameProvisional = false
        provisionalNavigation = nil
        restoreCommittedSite(page: page)
    }

    /// WebKit started the navigation the policy just allowed: from now on its failure, and only its failure, ends the provisional state.
    func navigationStarted(_ navigation: ObjectIdentifier?) {
        guard mainFrameProvisional else { return }
        // The same navigation again is a redirect of it, not a replacement.
        if superseded?.navigation != navigation { dropSupersededSignIns() }
        superseded = nil
        provisionalNavigation = navigation
        mainFrameStarted = true
    }

    /// The site of the main-frame navigation last allowed.
    private var pendingSite: String? { pendingURL.flatMap { SiteHost.normalized($0.absoluteString) } }

    private func dropSupersededSignIns() {
        guard let site = superseded?.site else { return }
        superseded = nil
        events?.cancelWaitingAuthQuestions(tabID: tabID, site: site)
    }

    public func webView(_ webView: WKWebView, didReceiveServerRedirectForProvisionalNavigation navigation: WKNavigation!) {
        navigationRedirected(navigation.map(ObjectIdentifier.init))
    }

    /// A server redirect re-runs the policy check, which clears the recorded navigation; WebKit then reports the redirect for the same
    /// navigation (no second start), so it is recorded again: its failure, a stop included, still ends the provisional state.
    func navigationRedirected(_ navigation: ObjectIdentifier?) {
        navigationStarted(navigation)
    }

    public func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        provisionalNavigationFailed(navigation.map(ObjectIdentifier.init), error: error)
    }

    /// The current navigation failing, with any error code (a stop, Esc or `window.stop()` is a cancel), ends the provisional state and drops
    /// the sign-ins waiting for its host. A cancel of a navigation that was already replaced drops only its own sign-ins: its successor is the one waiting.
    /// A failure we can't place (no navigation recorded) ends the state unless it is a cancel.
    func provisionalNavigationFailed(_ navigation: ObjectIdentifier?, error: Error) {
        let nsError = error as NSError
        let isCancel = nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled
        if let navigation, navigation == superseded?.navigation { dropSupersededSignIns() }
        let isCurrent: Bool
        if let navigation, let provisionalNavigation {
            isCurrent = navigation == provisionalNavigation
        } else {
            isCurrent = !isCancel
        }
        if isCurrent {
            let site = pendingSite
            mainFrameProvisional = false
            mainFrameStarted = false
            provisionalNavigation = nil
            hasAgreedToLeave = false
            if let site { events?.cancelWaitingAuthQuestions(tabID: tabID, site: site) }
            // A load that fails or is stopped leaves the committed page shown: its site's agent goes back on.
            if let page { restoreCommittedSite(page: page) }
        }
        loadFailed(error)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: Error) {
        deliveredLoadFailures.append(error as NSError)
        guard let page, !page.isClosed else { return }
        // WebKit's own drop of a `file:` navigation outside the opened file's read access, which names no URL and never reached `decide`. A
        // user's click on such a link already shows the refused panel (`PageHost.receivedFileLinkClick`); anything else stays silent.
        if Self.isOutsideReadAccess(error, grantedFolder: page.grantedFolder, currentURL: page.webView.url) { return }
        guard let failure = Self.failure(for: error, fallbackURL: pendingURL) else { return }
        page.status.failure = failure
    }

    /// Shows "This page stopped working". Never reloads by itself and writes nothing (Review Focus 5).
    public func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        page?.processTerminated()
    }

    // MARK: External apps

    /// `askingHost`: the frame that clicked, when WebKit gave it; the sheet names it, else the top page.
    func startExternal(_ address: String, typed: Bool, askingHost: String? = nil) {
        guard !externalPending else { return }
        if let quietUntil = externalQuietUntil, let now = host?.currentDate(), now < quietUntil { return }
        externalPending = true
        externalTask = Task { [weak self] in
            await self?.openExternally(address, typed: typed, askingHost: askingHost)
            self?.externalPending = false
        }
    }

    /// Asks before handing a link to its app. With no app, only a typed address says so. The question is the tab's (decision 22): it waits
    /// while the tab is hidden, and the app drops it when the page navigates or moves to another window; a dropped question opens nothing
    /// and is not the user's No, so it starts no cooldown.
    func openExternally(_ address: String, typed: Bool, askingHost: String? = nil) async {
        guard let host else { return }
        guard let url = URL(string: address), let app = host.externalApps.appFor(url) else {
            if typed, let page, !page.isClosed { page.status.failure = .noAppForLink(url: address) }
            return
        }
        guard let events, let asked = page, !asked.isClosed else { return }
        let commits = asked.commitCount
        // The sheet names the frame that clicked when it is known, else the top page; a typed address is the user's own, so none is named.
        let asking = typed ? nil : askingHost.flatMap { SiteHost.normalized($0) } ?? SiteHost.normalized(asked.status.shownURL)
        let confirmed = await events.confirmExternalApp(tabID: tabID, host: asking, url: url, appName: Self.appName(app))
        // The tab may have closed, or its page been replaced or navigated, while the question waited or was up.
        guard !asked.isClosed, host.existingPage(tabID) === asked, asked.commitCount == commits else { return }
        switch confirmed {
        case .allowed: host.externalApps.open(url)
        case .declined: externalQuietUntil = host.currentDate().addingTimeInterval(Self.externalCooldown)
        case .unasked: break // dropped by the system (for instance "Bring It Here"): not the user's No, so no cooldown
        }
    }

    static func appName(_ app: URL) -> String {
        let bundle = Bundle(url: app)
        let name = bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
            ?? bundle?.object(forInfoDictionaryKey: "CFBundleName") as? String
        return name ?? app.deletingPathExtension().lastPathComponent
    }

    // MARK: Downloads

    /// Every download a page starts comes through here, whatever started it (an attachment response, a type the page can't show, an
    /// `<a download>` link clicked by the user or by script): the document's first proceeds, later ones ask (`PageDownloadGate`). WebKit
    /// cancels a download given no destination.
    public func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        // No owner to file it under: refused.
        guard host != nil, let firstOwner = self.events?.downloadOwner(tabID: tabID) else { return nil }
        guard await mayDownload(), let directory = self.events?.downloadsDirectory, let folderCheck = host?.downloadsFolder else { return nil }
        // macOS's question about the folder comes now, off the main thread, not inside WebKit on it (`DownloadsFolderCheck`).
        let access = await folderCheck.access(directory)
        // The questions may have been up for a while: everything is looked up again.
        guard let host, let events else { return nil }
        // The tab or pop-up may have closed while macOS asked about the folder: a profile's download goes on. A private window's doesn't.
        var laterOwner = events.downloadOwner(tabID: tabID)
        if laterOwner == nil, case .profile = firstOwner { laterOwner = firstOwner }
        guard let owner = laterOwner else { return nil }
        // WebKit may have failed this download while its question was held: no row, no name.
        guard !host.downloadHasFailedBeforeBegin(download) else { return nil }
        guard access == .readable else {
            let rowID = events.downloads.begin(owner: owner, filename: DownloadFilename.sanitized(suggestedFilename), sourceHost: nil)
            events.downloads.fail(rowID, message: access == .refused ? PageText.downloadsFolderRefused : PageText.downloadsFolderUnavailable)
            return nil
        }
        // The folder that was checked, so no other folder's question can come up on the main thread.
        // A safe, unused, reserved name; if a file appears there before WebKit writes, WebKit fails the download rather than overwrite it.
        let destination = await host.reserveDestination(for: suggestedFilename, in: directory)
        // Checked again with no suspension before the row and the name are kept: a failure during the listing gives the name back.
        guard !host.downloadHasFailedBeforeBegin(download) else {
            host.releaseDestination(destination)
            return nil
        }
        let pageURL = page.flatMap { URL(string: $0.status.shownURL) }
        let downloadURL = Self.quarantineSource(download.originalRequest?.url ?? response.url, pageURL: pageURL)
        let source = QuarantineSource(download: downloadURL, page: pageURL)
        let rowID = events.downloads.begin(owner: owner, filename: destination.lastPathComponent, sourceHost: downloadURL?.host)
        host.beginDownload(download, delegate: self, rowID: rowID, list: events.downloads, destination: destination, source: source)
        return destination
    }

    /// Whether this download may go ahead: the document's first does, unless Stave reopened the page by itself and nobody has acted on it,
    /// when it asks first ("wants to download a file", as Safari does); a later one asks about several files. One question at a time:
    /// downloads that arrive while one is up wait for it and follow its answer. After an Allow on the first-download question the waiting
    /// ones go on to one several-files question that covers them all (the first of them asks it). The several-files answer holds for the
    /// rest of the document; the first-download answer is not kept, but the download counts as the document's first either way. A question
    /// that is dropped (`unasked`) refuses that download and records nothing.
    func mayDownload() async -> Bool {
        let navigation = page.map(\.commitCount)
        let untouched = page?.awaitsUserAction ?? false
        switch downloadGate.next(navigation: navigation, firstNeedsApproval: untouched) {
        case .proceed: return true
        case .refuse: return false
        case .askFirst:
            if declinedUntouchedDownload { return false }
            return downloadQuestionUp ? await waitForQuestion(navigation) : await askFirstDownload()
        case .ask:
            return downloadQuestionUp ? await waitForQuestion(navigation) : await askSeveralDownloads(navigation)
        }
    }

    private func askFirstDownload() async -> Bool {
        guard let events else { return false }
        downloadQuestionUp = true
        let epoch = questionEpoch
        let answer = await events.confirmDownload(tabID: tabID, host: page.flatMap { SiteHost.normalized($0.status.shownURL) })
        // Only a real Don't Allow sticks: a question that couldn't be asked is asked again.
        if answer == .declined { declinedUntouchedDownload = true }
        guard epoch == questionEpoch else { return answer == .allowed }
        if answer == .allowed {
            passQuestionOn()
        } else {
            endQuestion(with: .refused)
        }
        return answer == .allowed
    }

    private func askSeveralDownloads(_ navigation: Int?) async -> Bool {
        downloadQuestionUp = true
        let epoch = questionEpoch
        guard let events else {
            endQuestion(with: .refused)
            return false
        }
        let answer = await events.confirmSeveralDownloads(tabID: tabID, host: page.flatMap { SiteHost.normalized($0.status.shownURL) })
        // A dropped question refuses this download but is no answer: the gate records only the user's.
        if answer != .unasked { downloadGate.answer(allow: answer == .allowed, navigation: navigation) }
        if epoch == questionEpoch { endQuestion(with: answer == .allowed ? .allowed : .refused) }
        return answer == .allowed
    }

    /// Waits behind the question that is up. Resumed exactly once, by that question ending (or the document or page going away). A hand-off
    /// to ask about several files is honoured only if the page is still the one the download came from.
    private func waitForQuestion(_ navigation: Int?) async -> Bool {
        let epoch = questionEpoch
        let commits = page?.commitCount
        let outcome = await withCheckedContinuation { waitingDownloads.append($0) }
        switch outcome {
        case .allowed: return true
        case .refused: return false
        case .askSeveral:
            guard epoch == questionEpoch, commits == page?.commitCount else { return false }
            return await askSeveralDownloads(navigation)
        }
    }

    /// The question is over: every waiting download follows its answer.
    private func endQuestion(with outcome: WaitingDownloadOutcome) {
        downloadQuestionUp = false
        let waiting = waitingDownloads
        waitingDownloads = []
        for continuation in waiting { continuation.resume(returning: outcome) }
    }

    /// The first-download question was allowed: the first waiting download asks about several files for all of those waiting (the question
    /// stays "up"); with none waiting, nothing more is asked.
    private func passQuestionOn() {
        guard !waitingDownloads.isEmpty else {
            downloadQuestionUp = false
            return
        }
        waitingDownloads.removeFirst().resume(returning: .askSeveral)
    }

    /// A new document committed, or the page is going: downloads waiting for the question about the old one are refused, and a question
    /// still up no longer holds up the new document's.
    func refuseWaitingDownloads() {
        questionEpoch += 1
        endQuestion(with: .refused)
    }

    /// The URL the quarantine names as the file's source. A `data:` or `blob:` URL holds the file itself (or names nothing outside the
    /// page), so the page that made it is named instead.
    static func quarantineSource(_ source: URL?, pageURL: URL?) -> URL? {
        guard let source else { return pageURL }
        switch source.scheme?.lowercased() {
        case "data", "blob": return pageURL
        default: return source
        }
    }

    public func downloadDidFinish(_ download: WKDownload) {
        host?.downloadFinished(download)
    }

    public func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        host?.downloadFailed(download, message: error.localizedDescription)
    }
}
