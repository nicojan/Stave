import AppKit
import ChorusEngine
import Foundation
import StaveCore
import Testing
import WebKit

@testable import StaveWeb

// MARK: Fakes

@MainActor
final class FakeEvents: PageEvents {
    struct LinkedTab: Equatable {
        var opener: UUID
        var url: String
        var select: Bool
        var hasWebView: Bool
    }

    var linkedTabs: [LinkedTab] = []
    /// Each "Open Link in New Window": the opener tab and the link.
    var newWindowLinks: [(opener: UUID, url: String)] = []
    var popups: [WKWebView] = []
    var closed: [UUID] = []
    var externalQuestions: [(URL, String)] = []
    /// The tab and asking site passed with each external-app question.
    var externalAskers: [(tabID: UUID, host: String?)] = []
    /// The asking site of each "download several files" question, and the answer given.
    var severalDownloadsQuestions: [(tabID: UUID, host: String?)] = []
    var severalDownloadsAnswer = true
    /// The asking site of each "‹host› wants to download a file" question (a page Stave reopened by itself), and the answer given. Refused
    /// by default, as when the question can't be shown.
    var downloadQuestions: [(tabID: UUID, host: String?)] = []
    var downloadAnswer = false
    /// True: the question couldn't be asked (no sheet could be shown, or it came down): neither an allow nor a decline.
    var downloadCouldNotAsk = false
    /// True: the several-files question is held, as the app's queue holds a question it can't show yet, until the test answers it
    /// (`answerHeldSeveral`) or something drops it (`cancelWaitingQuestions`, `dropHeldSeveral`).
    var holdSeveralQuestion = false
    private var heldSeveral: CheckedContinuation<QuestionAnswer, Never>?
    var isSeveralQuestionHeld: Bool { heldSeveral != nil }
    /// Runs while a "wants to download a file" question is up.
    var whileAskingToDownload: (() async -> Void)?
    /// Runs while a "wants to download several files" question is up.
    var whileAskingSeveral: (() async -> Void)?
    var externalAnswer = false
    /// True: the app drops the question (`unasked`), as Bring It Here does.
    var externalDropped = false
    var mediaQuestions: [(host: String, camera: Bool, microphone: Bool)] = []
    var mediaAnswer: (allow: Bool, remember: Bool) = (false, false)
    /// Runs while the camera and microphone question is up.
    var whileAskingMedia: (() -> Void)?
    /// The tabs whose waiting questions the page host asked to drop (a main-frame commit, the page closed or unloaded).
    var cancelledTabs: [UUID] = []
    var alerts: [String] = []
    /// The asking frame's host passed with each alert, confirm and prompt.
    var dialogOrigins: [String?] = []
    var confirmAnswer = false
    var promptAnswer: String?
    var chosenFiles: [URL]?
    let downloads = DownloadList()
    var downloadsDirectory: URL
    /// Set by tests that want WebKit-made views adopted the way the app will (`host.adopt`).
    weak var host: PageHost?
    let writer = FakeWriter()

    init(downloadsDirectory: URL = FileManager.default.temporaryDirectory) {
        self.downloadsDirectory = downloadsDirectory
    }

    func openLinkedTab(opener: UUID, url: String, select: Bool, webView: WKWebView?) -> UUID? {
        linkedTabs.append(LinkedTab(opener: opener, url: url, select: select, hasWebView: webView != nil))
        let id = UUID()
        if let webView, let host {
            _ = host.adopt(webView, as: PageRequest(tabID: id, store: .privateSession(host.joinPrivateSession(profileID: UUID())), siteSettingsProfileID: nil, url: url, title: "", faviconURL: nil, interactionState: nil), writer: writer)
        }
        return id
    }

    func cancelWaitingQuestions(tabID: UUID) {
        cancelledTabs.append(tabID)
        dropHeldSeveral()
        onCancelWaiting?(tabID)
    }
    /// Lets a test wire the app's real queues to what the host reports.
    var onCancelWaiting: ((UUID) -> Void)?
    /// Tabs whose waiting sign-in questions alone were cancelled (a main-frame load failed).
    var cancelledAuthTabs: [UUID] = []
    /// The sites those cancels were for (`AuthChallenge.siteKey`), in the same order.
    var cancelledAuthSites: [String] = []
    func cancelWaitingAuthQuestions(tabID: UUID, site: String) {
        cancelledAuthTabs.append(tabID)
        cancelledAuthSites.append(site)
    }

    /// Each clicked file link inside an opened file's grant that opens a new tab.
    var linkedFiles: [(opener: UUID, file: URL, select: Bool)] = []

    func openLinkedFile(opener: UUID, file: URL, select: Bool) {
        linkedFiles.append((opener, file, select))
    }

    func openLinkInNewWindow(opener: UUID, url: String) {
        newWindowLinks.append((opener, url))
    }

    func openPopup(opener: UUID, webView: WKWebView, features: WKWindowFeatures) {
        popups.append(webView)
        _ = host?.adopt(webView, as: PageRequest(tabID: UUID(), store: .privateSession(host?.joinPrivateSession(profileID: UUID()) ?? UUID()), siteSettingsProfileID: nil, url: "", title: "", faviconURL: nil, interactionState: nil), writer: writer)
    }

    func closePage(_ tabID: UUID) { closed.append(tabID) }

    /// Runs while the question is "up" (before the answer returns).
    var whileConfirming: (() -> Void)?

    func confirmSeveralDownloads(tabID: UUID, host: String?) async -> QuestionAnswer {
        severalDownloadsQuestions.append((tabID, host))
        await whileAskingSeveral?()
        if holdSeveralQuestion { return await withCheckedContinuation { heldSeveral = $0 } }
        return severalDownloadsAnswer ? .allowed : .declined
    }

    func answerHeldSeveral(_ answer: QuestionAnswer) {
        let held = heldSeveral
        heldSeveral = nil
        held?.resume(returning: answer)
    }

    /// What the queue does to a question the system drops: it resolves with no answer.
    func dropHeldSeveral() { answerHeldSeveral(.unasked) }

    func confirmDownload(tabID: UUID, host: String?) async -> QuestionAnswer {
        downloadQuestions.append((tabID, host))
        await whileAskingToDownload?()
        if downloadCouldNotAsk { return .unasked }
        return downloadAnswer ? .allowed : .declined
    }

    func confirmExternalApp(tabID: UUID, host: String?, url: URL, appName: String) async -> QuestionAnswer {
        externalQuestions.append((url, appName))
        externalAskers.append((tabID, host))
        whileConfirming?()
        if externalDropped { return .unasked }
        return externalAnswer ? .allowed : .declined
    }

    func askMedia(tabID: UUID, host: String, camera: Bool, microphone: Bool) async -> (allow: Bool, remember: Bool) {
        mediaQuestions.append((host, camera, microphone))
        whileAskingMedia?()
        return mediaAnswer
    }

    /// Each sign-in question that was actually asked (shown), with its tab.
    var authQuestions: [(tabID: UUID, challenge: AuthChallenge)] = []
    /// nil: the user cancelled (unless `authDropped`).
    var authAnswer: AuthAnswer?
    /// True: the system dropped the question (no reply at all), so it is not the user's Cancel.
    var authDropped = false
    /// True: the tab isn't shown, so a sign-in question waits (as the app's queue holds it) until `showTab()`.
    var authHeld = false
    private var heldAuth: [CheckedContinuation<Void, Never>] = []
    var heldAuthCount: Int { heldAuth.count }
    /// Runs while the sign-in question is up.
    var whileAskingAuth: (() -> Void)?

    func showTab() {
        authHeld = false
        let waiting = heldAuth
        heldAuth = []
        for continuation in waiting { continuation.resume() }
    }

    func askAuth(tabID: UUID, challenge: AuthChallenge) async -> AuthReply? {
        if authHeld { await withCheckedContinuation { heldAuth.append($0) } }
        authQuestions.append((tabID, challenge))
        whileAskingAuth?()
        if authDropped { return nil }
        return authAnswer.map { .signedIn($0) } ?? .cancelled
    }

    /// True: `alert` waits until `releaseAlerts()`, as the app's does while the tab is hidden.
    var holdAlerts = false
    var heldAlerts: [CheckedContinuation<Void, Never>] = []
    func releaseAlerts() {
        let held = heldAlerts
        heldAlerts = []
        for continuation in held { continuation.resume() }
    }
    func alert(tabID: UUID, origin: String?, message: String) async {
        alerts.append(message)
        dialogOrigins.append(origin)
        if holdAlerts { await withCheckedContinuation { heldAlerts.append($0) } }
    }
    func confirm(tabID: UUID, origin: String?, message: String) async -> Bool { dialogOrigins.append(origin); return confirmAnswer }
    func prompt(tabID: UUID, origin: String?, message: String, defaultText: String?) async -> String? { dialogOrigins.append(origin); return promptAnswer }
    func chooseFiles(tabID: UUID, allowsMultiple: Bool, allowsDirectories: Bool) async -> [URL]? { chosenFiles }
    /// How often "Leave this page?" was asked, and the answer given.
    var leaveQuestions = 0
    var leaveAnswer = false
    /// Whether each question came from the user's own close or reload, and how long the user takes to answer.
    var leaveByUser: [Bool] = []
    var leaveDelay: Duration = .zero
    var shownForLeaving: [UUID] = []
    func confirmLeave(tabID: UUID, origin: String?, byUser: Bool) async -> Bool? {
        leaveQuestions += 1
        leaveByUser.append(byUser)
        try? await Task.sleep(for: leaveDelay)
        return leaveDropped ? nil : leaveAnswer
    }
    /// The question is dropped, as when its page moves on first.
    var leaveDropped = false
    /// False: no window can show the tab.
    var canShowForLeaving = true
    /// Runs as the tab is brought on screen for its question.
    var onShowForLeaving: (() -> Void)?
    func showForLeaving(tabID: UUID) -> Bool {
        shownForLeaving.append(tabID)
        onShowForLeaving?()
        return canShowForLeaving
    }
    /// False: no owner can be found for the page, so its downloads are refused.
    var hasOwner = true
    func downloadOwner(tabID: UUID) -> DownloadOwner? { hasOwner ? .profile(tabID) : nil }
}

/// A new-window action for `createWebViewWith`. (A `WKFrameInfo` subclass crashes outside WebKit, so
/// policy tests use `NavigationRequest` instead.)
final class FakeAction: WKNavigationAction {
    private let fakeRequest: URLRequest
    private let fakeType: WKNavigationType
    private let fakeModifiers: NSEvent.ModifierFlags

    init(_ url: String, type: WKNavigationType = .linkActivated, modifiers: NSEvent.ModifierFlags = []) {
        fakeRequest = URLRequest(url: URL(string: url)!)
        fakeType = type
        fakeModifiers = modifiers
        super.init()
    }

    override var request: URLRequest { fakeRequest }
    override var targetFrame: WKFrameInfo? { nil }
    override var navigationType: WKNavigationType { fakeType }
    override var modifierFlags: NSEvent.ModifierFlags { fakeModifiers }
}

final class FakeFeatures: WKWindowFeatures {
    private let fakeWidth: NSNumber?
    init(width: NSNumber? = nil) {
        fakeWidth = width
        super.init()
    }

    override var width: NSNumber? { fakeWidth }
    override var height: NSNumber? { nil }
}

@MainActor
final class FakeExternalApps {
    var app: URL?
    var opened: [URL] = []

    var seam: ExternalApps {
        ExternalApps(appFor: { [unowned self] _ in self.app }, open: { [unowned self] url in self.opened.append(url) })
    }
}

extension PageDelegate {
    /// Asks as WebKit does for a page whose top document is on `originHost` (the page's address is what the origin is checked against).
    func decideMedia(originHost: String, camera: Bool, microphone: Bool) async -> WKPermissionDecision {
        currentTopURL = { URL(string: "https://\(originHost)/") }
        return await mediaDecision(originHost: originHost, camera: camera, microphone: microphone)
    }
}

// MARK: Tests

extension WebKitTests {
@MainActor
@Suite("Page delegate")
struct PageDelegateTests {
    let clock = TestClock()
    let writer = FakeWriter()
    let settings = FakeSiteSettings()
    let events = FakeEvents()

    func makeHost() -> PageHost {
        let clock = clock
        let host = PageHost(
            stores: WebDataStores(),
            contentBlocker: ContentBlockerManager(),
            siteSettings: settings,
            applicationName: "Version/17.0 Safari/605.1.15",
            now: { clock.date }
        )
        host.events = events
        events.host = host
        return host
    }

    func request(_ tabID: UUID = UUID(), url: String = "", profile: UUID? = nil, title: String = "", state: Data? = nil) -> PageRequest {
        PageRequest(tabID: tabID, store: profile.map { .persistent($0) } ?? .privateSession(events.host?.joinPrivateSession(profileID: UUID()) ?? UUID()), siteSettingsProfileID: profile, url: url, title: title, faviconURL: nil, interactionState: state)
    }

    func delegate(of page: LivePage) throws -> PageDelegate {
        try #require(page.webView.navigationDelegate as? PageDelegate)
    }

    func waitUntil(seconds: Double = 20, _ condition: () -> Bool) async throws -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try await Task.sleep(for: .milliseconds(50))
        }
        // The main thread can stall past the deadline on a loaded CI runner; let the main-actor work queued meanwhile run before the last look.
        try await Task.sleep(for: .milliseconds(50))
        return condition()
    }

    func blockAllRuleList() async throws -> WKContentRuleList {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("StaveRuleLists-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try #require(WKContentRuleListStore(url: dir))
        let list = try await store.compileContentRuleList(forIdentifier: "blockAll", encodedContentRuleList: #"[{"trigger":{"url-filter":".*"},"action":{"type":"block"}}]"#)
        return try #require(list)
    }

    func tempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("StaveDownloads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: Navigation

    @Test func mainFramePolicyFollowsNavigationPolicy() async throws {
        let (allow, here) = PageDelegate.decision(for: "https://example.com", isMainFrame: true, userGesture: true, modifiers: [], targetsNewWindow: false)
        #expect(allow == .allow)
        #expect(here == .current)
        // Ruling R2: a page's own navigation to a refused scheme is refused silently.
        let (refused, _) = PageDelegate.decision(for: "file:///x", isMainFrame: true, userGesture: true, modifiers: [], targetsNewWindow: false)
        #expect(refused == .refuse(nil))

        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        #expect(delegate.decide(NavigationRequest("https://example.com")) == .allow)
        #expect(delegate.decide(NavigationRequest("file:///x")) == .cancel)
        #expect(delegate.decide(NavigationRequest("data:text/html,x", type: .other)) == .cancel)
        #expect(page.status.failure == nil)
        // A subframe may be data:, the main frame never.
        #expect(delegate.decide(NavigationRequest("data:text/html,x", isMainFrame: false, type: .other)) == .allow)

        // A typed address is the app's; a refused one shows the panel.
        host.loadTyped("file:///x", in: page.tabID)
        #expect(page.status.failure == .refused(url: "file:///x"))
        host.close(page.tabID)
    }

    @Test func commandClickOpensBackgroundTabBelowOpener() async throws {
        let (_, background) = PageDelegate.decision(for: "https://example.com", isMainFrame: true, userGesture: true, modifiers: .command, targetsNewWindow: false)
        #expect(background == .newTab(select: false))
        let (_, selected) = PageDelegate.decision(for: "https://example.com", isMainFrame: true, userGesture: true, modifiers: [.command, .shift], targetsNewWindow: false)
        #expect(selected == .newTab(select: true))

        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        let policy = delegate.decide(NavigationRequest("https://example.com/b", modifiers: .command))
        #expect(policy == .cancel)
        #expect(events.linkedTabs == [.init(opener: page.tabID, url: "https://example.com/b", select: false, hasWebView: false)])
        host.close(page.tabID)
    }

    @Test func blankTargetBecomesLinkedTab() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        let configuration = page.webView.configuration
        let made = delegate.webView(page.webView, createWebViewWith: configuration, for: FakeAction("https://example.com/new"), windowFeatures: FakeFeatures())
        let child = try #require(made)
        #expect(events.linkedTabs == [.init(opener: page.tabID, url: "https://example.com/new", select: true, hasWebView: true)])
        #expect(events.popups.isEmpty)
        #expect(child.configuration.websiteDataStore === configuration.websiteDataStore)
        #expect(child.configuration.userContentController === configuration.userContentController)
        // The adopted page is gated by its own delegate.
        #expect(child.navigationDelegate is PageDelegate)
        #expect(child.navigationDelegate !== delegate)
        host.close(page.tabID)
    }

    @Test func viewNotAdoptedByTheAppIsRefused() throws {
        let host = makeHost()
        let pageRequest = request() // joins its private session through the host, before the events forget the host
        events.host = nil
        let page = host.page(for: pageRequest, writer: writer)
        let delegate = try delegate(of: page)
        let made = delegate.webView(page.webView, createWebViewWith: page.webView.configuration, for: FakeAction("https://example.com/new"), windowFeatures: FakeFeatures())
        #expect(made == nil)
        host.close(page.tabID)
    }

    @Test func sizedWindowOpenBecomesPopup() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        let made = delegate.webView(page.webView, createWebViewWith: page.webView.configuration, for: FakeAction("https://example.com/p", type: .other), windowFeatures: FakeFeatures(width: 500))
        let popup = try #require(made)
        #expect(events.popups.count == 1)
        #expect(events.popups.first === popup)
        #expect(events.linkedTabs.isEmpty)
        host.close(page.tabID)
    }

    @Test func windowCloseClosesThePage() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        try delegate(of: page).webViewDidClose(page.webView)
        #expect(events.closed == [page.tabID])
        host.close(page.tabID)
    }

    @Test func processTerminationShowsCrashedNotReload() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<title>T</title>", baseURL: URL(string: "https://example.com/"))
        let loaded = try await waitUntil { page.status.title == "T" && !page.webView.isLoading }
        #expect(loaded)
        writer.calls.removeAll()
        try delegate(of: page).webViewWebContentProcessDidTerminate(page.webView)
        #expect(page.status.failure == .crashed)
        try await Task.sleep(for: .milliseconds(500))
        #expect(!page.webView.isLoading)
        #expect(!page.status.isLoading)
        #expect(page.status.failure == .crashed)
        #expect(writer.calls.isEmpty)
        host.close(page.tabID)
    }

    @Test func tlsFailureIsInsecure() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        let failing = URL(string: "https://bad.example.com/x")!
        let cancelled = NSError(domain: NSURLErrorDomain, code: NSURLErrorCancelled, userInfo: [NSURLErrorFailingURLErrorKey: failing])
        delegate.webView(page.webView, didFailProvisionalNavigation: nil, withError: cancelled)
        #expect(page.status.failure == nil)
        let interrupted = NSError(domain: "WebKitErrorDomain", code: 102, userInfo: [NSURLErrorFailingURLErrorKey: failing])
        delegate.webView(page.webView, didFailProvisionalNavigation: nil, withError: interrupted)
        #expect(page.status.failure == nil)
        let untrusted = NSError(domain: NSURLErrorDomain, code: NSURLErrorServerCertificateUntrusted, userInfo: [NSURLErrorFailingURLErrorKey: failing])
        delegate.webView(page.webView, didFailProvisionalNavigation: nil, withError: untrusted)
        #expect(page.status.failure == .insecure(host: "bad.example.com"))
        let offline = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet, userInfo: [NSURLErrorFailingURLErrorKey: failing, NSLocalizedDescriptionKey: "Offline."])
        delegate.webView(page.webView, didFail: nil, withError: offline)
        #expect(page.status.failure == .loadFailed(host: "bad.example.com", message: "Offline."))
        for code in [-1200, -1201, -1203, -1204, -1205, -1206] {
            #expect(PageDelegate.failure(for: NSError(domain: NSURLErrorDomain, code: code), fallbackURL: failing) == .insecure(host: "bad.example.com"))
        }
        host.close(page.tabID)
    }

    // MARK: R5: commits come from didCommit

    @Test func failedLoadKeepsStoredTitle() async throws {
        let host = makeHost()
        host.testRuleLists = [try await blockAllRuleList()]
        let page = host.page(for: request(url: "https://example.com/", title: "Stored"), writer: writer)
        // Wait on the failure itself with the helper's full timeout: a 5 s cap ran out once on a loaded macos-26 runner.
        let failed = try await waitUntil { page.status.failure != nil }
        #expect(failed)
        // Then give any late commit callback room to (wrongly) write before checking that nothing was written.
        try await Task.sleep(for: .milliseconds(300))
        #expect(page.status.failure != nil)
        #expect(writer.calls.isEmpty)
        host.close(page.tabID)
    }

    @Test func sameDocumentChangeKeepsTitle() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<title>T</title>", baseURL: URL(string: "https://example.com/"))
        let loaded = try await waitUntil { page.status.title == "T" && !page.webView.isLoading }
        #expect(loaded)
        writer.calls.removeAll()
        _ = try await page.webView.evaluateJavaScript("history.pushState({}, '', '/b'); 1")
        let moved = try await waitUntil { page.status.url == "https://example.com/b" }
        #expect(moved)
        // Wait for the expected write itself, not just any write, with the helper's full timeout.
        let expected = FakeWriter.Call.navigation(tabID: page.tabID, url: "https://example.com/b", title: "T", faviconURL: "https://example.com/favicon.ico")
        let written = try await waitUntil { writer.calls.contains(expected) }
        #expect(written)
        #expect(!writer.calls.contains { if case .navigation(_, _, "", _) = $0 { true } else { false } })
        host.close(page.tabID)
    }

    @Test func laterAllowedNavigationClearsFailure() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.status.failure = .loadFailed(host: "example.com", message: "x")
        page.webView.loadHTMLString("<title>T</title>", baseURL: URL(string: "https://example.com/"))
        let loaded = try await waitUntil { page.status.failure == nil && page.status.url == "https://example.com/" && !page.status.isLoading }
        #expect(loaded)
        host.close(page.tabID)
    }

    // MARK: R6: content blocking per site

    @Test func blockingFollowsTheSiteOnEachNavigation() async throws {
        try await withProfile { profile in
            let host = makeHost()
            settings.setDecision(profileID: profile, host: "example.com", key: .contentBlocking, .deny)
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)
            #expect(page.isContentBlockingOn)
            #expect(delegate.decide(NavigationRequest("https://www.example.com/a")) == .allow)
            #expect(!page.isContentBlockingOn)
            #expect(delegate.decide(NavigationRequest("https://example.com/b")) == .allow)
            #expect(!page.isContentBlockingOn)
            #expect(delegate.decide(NavigationRequest("https://example.org/")) == .allow)
            #expect(page.isContentBlockingOn)
            // A subframe doesn't change the page's site.
            #expect(delegate.decide(NavigationRequest("https://example.com/f", isMainFrame: false)) == .allow)
            #expect(page.isContentBlockingOn)

            // A real load reaches the delegate too.
            page.webView.loadSimulatedRequest(URLRequest(url: URL(string: "https://example.com/real")!), responseHTML: "<title>R</title>")
            let switched = try await waitUntil { page.status.title == "R" }
            #expect(switched)
            #expect(!page.isContentBlockingOn)
            host.close(page.tabID)
        }
    }

    @Test func sharedControllerIsLeftAlone() async throws {
        try await withProfile { profile in
            let host = makeHost()
            settings.setDecision(profileID: profile, host: "example.com", key: .contentBlocking, .deny)
            let opener = host.page(for: request(profile: profile), writer: writer)
            let openerDelegate = try delegate(of: opener)
            _ = openerDelegate.webView(opener.webView, createWebViewWith: opener.webView.configuration, for: FakeAction("https://example.com/new"), windowFeatures: FakeFeatures())
            // The opener and its linked tab share one content controller (ruling R10): switching lists
            // for one would switch them for both, so neither switches on its own.
            #expect(openerDelegate.decide(NavigationRequest("https://example.com/")) == .allow)
            #expect(opener.isContentBlockingOn)
            host.close(opener.tabID)
        }
    }

    func withProfile(_ body: (UUID) async throws -> Void) async throws {
        try await StoreCleanup.withProfile(body)
    }

    // MARK: External apps

    @Test func externalAppAsksThenOpens() async throws {
        let host = makeHost()
        let apps = FakeExternalApps()
        host.externalApps = apps.seam
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)

        // A page link with no app does nothing visible.
        #expect(delegate.decide(NavigationRequest("zoommtg://x")) == .cancel)
        await delegate.externalTask?.value
        #expect(page.status.failure == nil)
        #expect(events.externalQuestions.isEmpty)

        // Without a user gesture nothing is asked.
        apps.app = URL(fileURLWithPath: "/System/Applications/Mail.app")
        #expect(delegate.decide(NavigationRequest("mailto:a@example.com", type: .other)) == .cancel)
        #expect(events.externalQuestions.isEmpty)

        // Declined: nothing opens.
        #expect(delegate.decide(NavigationRequest("mailto:a@example.com")) == .cancel)
        await delegate.externalTask?.value
        #expect(events.externalQuestions.count == 1)
        #expect(events.externalQuestions.first?.1 == "Mail")
        #expect(apps.opened.isEmpty)

        // Within a second of a decline, a new request is dropped.
        _ = delegate.decide(NavigationRequest("mailto:a@example.com"))
        await delegate.externalTask?.value
        #expect(events.externalQuestions.count == 1)
        clock.date += PageDelegate.externalCooldown + 0.1

        // Accepted: it opens.
        events.externalAnswer = true
        _ = delegate.decide(NavigationRequest("mailto:a@example.com"))
        await delegate.externalTask?.value
        #expect(apps.opened == [URL(string: "mailto:a@example.com")!])

        // Typed, with no app: the panel says so.
        apps.app = nil
        host.loadTyped("zoommtg://x", in: page.tabID)
        await delegate.externalTask?.value
        #expect(page.status.failure == .noAppForLink(url: "zoommtg://x"))
        host.close(page.tabID)
    }

    @Test func externalPromptsAreSingleFlight() async throws {
        let host = makeHost()
        let apps = FakeExternalApps()
        apps.app = URL(fileURLWithPath: "/System/Applications/Mail.app")
        host.externalApps = apps.seam
        events.externalAnswer = true
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        // A script clicking a mailto: link in a loop: only the first request asks.
        #expect(delegate.decide(NavigationRequest("mailto:a@example.com")) == .cancel)
        #expect(delegate.decide(NavigationRequest("mailto:b@example.com")) == .cancel)
        await delegate.externalTask?.value
        #expect(events.externalQuestions.count == 1)
        #expect(apps.opened == [URL(string: "mailto:a@example.com")!])
        // Once answered (yes), the next request asks again.
        _ = delegate.decide(NavigationRequest("mailto:c@example.com"))
        await delegate.externalTask?.value
        #expect(events.externalQuestions.count == 2)
        host.close(page.tabID)
    }

    /// The question carries the asking tab (so only the window showing it asks) and the page's site, which the sheet names; a typed
    /// address names none.
    @Test func externalQuestionNamesTheAskingPage() async throws {
        let host = makeHost()
        let apps = FakeExternalApps()
        apps.app = URL(fileURLWithPath: "/System/Applications/Mail.app")
        host.externalApps = apps.seam
        let page = host.page(for: request(), writer: writer)
        page.status.url = "https://www.example.com/contact"
        let delegate = try delegate(of: page)
        _ = delegate.decide(NavigationRequest("mailto:a@example.com"))
        await delegate.externalTask?.value
        #expect(events.externalAskers.count == 1)
        #expect(events.externalAskers.first?.tabID == page.tabID)
        #expect(events.externalAskers.first?.host == "example.com")
        clock.date += PageDelegate.externalCooldown + 0.1
        host.loadTyped("mailto:b@example.com", in: page.tabID)
        await delegate.externalTask?.value
        #expect(events.externalAskers.count == 2)
        #expect(events.externalAskers.last?.tabID == page.tabID)
        #expect(events.externalAskers.last?.host == nil)
        host.close(page.tabID)
    }

    @Test func externalAppNotOpenedForAClosedTab() async throws {
        let host = makeHost()
        let apps = FakeExternalApps()
        apps.app = URL(fileURLWithPath: "/System/Applications/Mail.app")
        host.externalApps = apps.seam
        events.externalAnswer = true
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        events.whileConfirming = { host.close(page.tabID) }
        _ = delegate.decide(NavigationRequest("mailto:a@example.com"))
        await delegate.externalTask?.value
        #expect(events.externalQuestions.count == 1)
        #expect(apps.opened.isEmpty)
    }

    // MARK: Download links

    @Test func downloadLinkDownloads() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        #expect(delegate.decide(NavigationRequest("https://example.com/f.txt", shouldDownload: true)) == .download)
        #expect(delegate.decide(NavigationRequest("https://example.com/f.txt", isMainFrame: false, shouldDownload: true)) == .download)
        #expect(delegate.decide(NavigationRequest("blob:https://example.com/x", type: .other, shouldDownload: true)) == .download)
        // The policy still comes first.
        #expect(delegate.decide(NavigationRequest("file:///etc/hosts", shouldDownload: true)) == .cancel)
        // Ruling R11: a data: link marked as a download downloads; without the flag it stays refused.
        #expect(delegate.decide(NavigationRequest("data:text/csv,a,b", shouldDownload: true)) == .download)
        #expect(delegate.decide(NavigationRequest("data:text/csv,a,b", isMainFrame: false, type: .other, shouldDownload: true)) == .download)
        #expect(delegate.decide(NavigationRequest("data:text/csv,a,b")) == .cancel)
        #expect(delegate.decide(NavigationRequest("data:text/html,x", type: .other)) == .cancel)
        host.close(page.tabID)
    }

    /// A real `<a download>` blob link clicked by script lands in the downloads directory; the page stays.
    @Test func downloadLinkLandsInTheDirectory() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<title>T</title>", baseURL: URL(string: "https://example.com/"))
        let loaded = try await waitUntil { page.status.title == "T" && !page.webView.isLoading }
        #expect(loaded)
        let script = "const a = document.createElement('a'); a.href = URL.createObjectURL(new Blob(['hello'], {type: 'text/plain'})); a.download = 'note.txt'; document.body.appendChild(a); a.click(); 1"
        _ = try await page.webView.evaluateJavaScript(script)
        let finished = try await waitUntil {
            events.downloads.items(for: .profile(page.tabID)).contains { if case .finished = $0.state { true } else { false } }
        }
        #expect(finished)
        let item = try #require(events.downloads.items(for: .profile(page.tabID)).first)
        #expect(item.filename == "note.txt")
        #expect(try Data(contentsOf: dir.appendingPathComponent("note.txt")) == Data("hello".utf8))
        #expect(page.status.url == "https://example.com/")
        #expect(page.webView.title == "T")
        host.close(page.tabID)
    }

    /// Ruling R11: a real `<a download href="data:…">` clicked by script is saved, and the page stays.
    @Test func dataDownloadLinkLandsInTheDirectory() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<title>T</title>", baseURL: URL(string: "https://example.com/"))
        let loaded = try await waitUntil { page.status.title == "T" && !page.webView.isLoading }
        #expect(loaded)
        let script = "const a = document.createElement('a'); a.href = 'data:text/csv,a,b'; a.download = 'table.csv'; document.body.appendChild(a); a.click(); 1"
        _ = try await page.webView.evaluateJavaScript(script)
        let finished = try await waitUntil {
            events.downloads.items(for: .profile(page.tabID)).contains { if case .finished = $0.state { true } else { false } }
        }
        #expect(finished)
        let item = try #require(events.downloads.items(for: .profile(page.tabID)).first)
        #expect(item.filename == "table.csv")
        #expect(try Data(contentsOf: dir.appendingPathComponent("table.csv")) == Data("a,b".utf8))
        #expect(page.status.url == "https://example.com/")
        #expect(page.webView.title == "T")
        #expect(page.status.failure == nil)
        host.close(page.tabID)
    }

    // MARK: R5: a new document's URL is written on commit only

    @Test func crossDocumentURLIsWrittenOnlyOnCommit() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        // Each load's URL may be written only after the commit counter moved past where it was when
        // the load started; a write from the provisional url KVO would come before.
        var commitsAtStart = 0
        var newURL = ""
        var writtenEarly: [String] = []
        writer.onNavigation = { url in
            if url == newURL, page.commitCount == commitsAtStart { writtenEarly.append(url) }
        }
        let loads: [(String, () -> Void)] = [
            ("https://example.com/a", { page.webView.loadSimulatedRequest(URLRequest(url: URL(string: "https://example.com/a")!), responseHTML: "<title>A</title>") }),
            ("https://example.com/b", { page.webView.loadSimulatedRequest(URLRequest(url: URL(string: "https://example.com/b")!), responseHTML: "<title>B</title>") }),
            ("https://example.org/c", { page.webView.loadHTMLString("<title>C</title>", baseURL: URL(string: "https://example.org/c")) }),
        ]
        for (url, load) in loads {
            commitsAtStart = page.commitCount
            newURL = url
            load()
            let done = try await waitUntil { page.webView.url?.absoluteString == url && page.commitCount > commitsAtStart && !page.webView.isLoading }
            #expect(done)
            #expect(writer.calls.contains { if case .navigation(_, url, _, _) = $0 { true } else { false } })
        }
        #expect(writtenEarly.isEmpty)
        host.close(page.tabID)
    }

    // MARK: Panels

    /// Real JavaScript dialogs reach the delegate and then `events`.
    @Test func panelsGoToEvents() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<title>T</title>", baseURL: URL(string: "https://example.com/"))
        let loaded = try await waitUntil { page.status.title == "T" && !page.webView.isLoading }
        #expect(loaded)
        _ = try await page.webView.evaluateJavaScript("alert('hi'); 1")
        #expect(events.alerts == ["hi"])
        events.confirmAnswer = true
        #expect(try await page.webView.evaluateJavaScript("confirm('ok?')") as? Bool == true)
        events.promptAnswer = "x"
        #expect(try await page.webView.evaluateJavaScript("prompt('name?')") as? String == "x")
        #expect(events.dialogOrigins == ["example.com", "example.com", "example.com"])
        host.close(page.tabID)
    }

    /// A dialog from a frame is attributed to that frame, never to the top page: an opaque-origin (sandboxed srcdoc) frame names no site.
    @Test func dialogsNameTheAskingFrame() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let html = "<title>T</title><iframe sandbox='allow-scripts allow-modals' srcdoc=\"<script>alert('from frame')</script>\"></iframe>"
        page.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/"))
        let asked = try await waitUntil { events.alerts.contains("from frame") }
        #expect(asked)
        #expect(events.dialogOrigins.last == .some(nil))
        host.close(page.tabID)
    }

    @Test func dialogOriginIsTheSecurityOriginsHostOrNil() {
        #expect(PageDelegate.dialogOrigin(securityHost: "ads.example.net") == "ads.example.net")
        #expect(PageDelegate.dialogOrigin(securityHost: "") == nil)
    }

    // MARK: Media

    /// The origin WebKit passes is the page that asked; if the page's top document is on another site by the time the app looks (a commit
    /// slipped in between WebKit's call and this task), the question would name one site over another's page. Denied, nothing asked or kept.
    @Test func mediaForAnotherSitesPageIsDeniedWithoutAsking() async throws {
        try await withProfile { profile in
            let host = makeHost()
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)
            events.mediaAnswer = (true, true)
            delegate.currentTopURL = { URL(string: "https://meet.google.com/abc") }
            #expect(await delegate.mediaDecision(originHost: "evil.example", camera: true, microphone: false) == .deny)
            #expect(events.mediaQuestions.isEmpty)
            // A page with no address yet is no match either.
            delegate.currentTopURL = { nil }
            #expect(await delegate.mediaDecision(originHost: "evil.example", camera: true, microphone: false) == .deny)
            #expect(events.mediaQuestions.isEmpty)
            // A remembered allow doesn't grant a page that is on another site either.
            settings.setDecision(profileID: profile, host: "evil.example", key: .camera, .allow)
            delegate.currentTopURL = { URL(string: "https://meet.google.com/abc") }
            #expect(await delegate.mediaDecision(originHost: "evil.example", camera: true, microphone: false) == .deny)
            #expect(settings.decision(profileID: profile, host: "meet.google.com", key: .camera) == nil)
            host.close(page.tabID)
        }
    }

    /// The page moves to another site while the question is up: nothing is granted or remembered, even without a commit being seen yet.
    @Test func mediaAnswerAfterTheTopSiteChangedIsDeniedAndNotRemembered() async throws {
        try await withProfile { profile in
            let host = makeHost()
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)
            events.mediaAnswer = (true, true)
            var current = "https://evil.example/"
            delegate.currentTopURL = { URL(string: current) }
            events.whileAskingMedia = { current = "https://meet.google.com/abc" }
            #expect(await delegate.mediaDecision(originHost: "evil.example", camera: true, microphone: false) == .deny)
            #expect(settings.decision(profileID: profile, host: "evil.example", key: .camera) == nil)
            host.close(page.tabID)
        }
    }


    @Test func mediaUsesRememberedDecision() async throws {
        try await withProfile { profile in
            let host = makeHost()
            settings.setDecision(profileID: profile, host: "example.com", key: .camera, .allow)
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)

            #expect(await delegate.decideMedia(originHost: "www.example.com", camera: true, microphone: false) == .grant)
            #expect(events.mediaQuestions.isEmpty)

            // Camera and microphone together need both remembered.
            events.mediaAnswer = (true, true)
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: true) == .grant)
            #expect(events.mediaQuestions.count == 1)
            #expect(events.mediaQuestions.first?.host == "example.com")
            #expect(settings.decision(profileID: profile, host: "example.com", key: .microphone) == .allow)

            // Nothing stored: ask, and remember.
            #expect(await delegate.decideMedia(originHost: "example.org", camera: true, microphone: false) == .grant)
            #expect(events.mediaQuestions.count == 2)
            #expect(settings.decision(profileID: profile, host: "example.org", key: .camera) == .allow)

            // Not remembered: asked again next time.
            events.mediaAnswer = (false, false)
            #expect(await delegate.decideMedia(originHost: "example.net", camera: false, microphone: true) == .deny)
            #expect(settings.decision(profileID: profile, host: "example.net", key: .microphone) == nil)

            // Any remembered deny denies without asking.
            settings.setDecision(profileID: profile, host: "deny.example", key: .microphone, .deny)
            settings.setDecision(profileID: profile, host: "deny.example", key: .camera, .allow)
            let asked = events.mediaQuestions.count
            #expect(await delegate.decideMedia(originHost: "deny.example", camera: true, microphone: true) == .deny)
            #expect(events.mediaQuestions.count == asked)
            host.close(page.tabID)
        }
    }

    /// Decision 32: with "Remember for this site" ticked, Don't Allow is stored as Block for every key asked (the stopgap that stored nothing
    /// is over), and the next request is denied without a sheet.
    @Test func mediaDontAllowWithRememberStoresBlock() async throws {
        try await withProfile { profile in
            let host = makeHost()
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)
            events.mediaAnswer = (false, true)
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: true) == .deny)
            #expect(settings.decision(profileID: profile, host: "example.com", key: .camera) == .deny)
            #expect(settings.decision(profileID: profile, host: "example.com", key: .microphone) == .deny)
            // The next load is denied without asking, even if the user would now say yes.
            events.mediaAnswer = (true, true)
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: true) == .deny)
            #expect(events.mediaQuestions.count == 1)
            host.close(page.tabID)
        }
    }

    /// A Don't Allow without the box stores nothing, so the next load asks again.
    @Test func mediaDontAllowWithoutRememberStoresNothing() async throws {
        try await withProfile { profile in
            let host = makeHost()
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)
            events.mediaAnswer = (false, false)
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .deny)
            #expect(settings.decision(profileID: profile, host: "example.com", key: .camera) == nil)
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .deny)
            #expect(events.mediaQuestions.count == 2)
            host.close(page.tabID)
        }
    }

    /// A stored Block (set here as the site panel sets it) is undone by Ask, which removes the row: the next request asks again.
    @Test func mediaAskAfterBlockAsksAgain() async throws {
        try await withProfile { profile in
            let host = makeHost()
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)
            settings.setDecision(profileID: profile, host: "example.com", key: .camera, .deny)
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .deny)
            #expect(events.mediaQuestions.isEmpty)
            settings.setDecision(profileID: profile, host: "example.com", key: .camera, nil)
            events.mediaAnswer = (true, false)
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
            #expect(events.mediaQuestions.count == 1)
            host.close(page.tabID)
        }
    }

    /// The page navigated while the question was up: whoever answered, the answer is for a page that is gone. Nothing is remembered (an
    /// allow stored for the old host must not follow the tab to wherever it went) and nothing is granted.
    @Test func mediaAnswerAfterANavigationIsDeniedAndNotRemembered() async throws {
        try await withProfile { profile in
            let host = makeHost()
            let page = host.page(for: request(profile: profile), writer: writer)
            let delegate = try delegate(of: page)
            events.mediaAnswer = (true, true)
            events.whileAskingMedia = { page.committed() }
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .deny)
            #expect(settings.decision(profileID: profile, host: "example.com", key: .camera) == nil)
            // A page remade under the same tab is not the page that asked either.
            events.whileAskingMedia = { host.close(page.tabID); _ = host.page(for: self.request(page.tabID, profile: profile), writer: self.writer) }
            #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .deny)
            #expect(settings.decision(profileID: profile, host: "example.com", key: .camera) == nil)
            events.whileAskingMedia = nil // the closure holds the page and host
            host.close(page.tabID)
        }
    }

    @Test func pageEndingOrCommittingDropsItsWaitingQuestions() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        delegate.webView(page.webView, didCommit: nil)
        #expect(events.cancelledTabs == [page.tabID])
        host.unload(page.tabID)
        #expect(events.cancelledTabs == [page.tabID, page.tabID])
        let other = host.page(for: request(), writer: writer)
        host.close(other.tabID)
        #expect(events.cancelledTabs.last == other.tabID)
        #expect(events.cancelledTabs.count == 3)
    }

    /// Private windows of a profile share one session, so an answer remembered in one is the other's, until the last of them closes; the
    /// next private window then asks again.
    @Test func privateSessionMediaAnswersAreSharedWhileOpenAndGoAfterTheLastClose() async throws {
        let host = makeHost()
        let profile = UUID()
        let session = host.joinPrivateSession(profileID: profile)
        _ = host.joinPrivateSession(profileID: profile)
        let make = { PageRequest(tabID: UUID(), store: .privateSession(session), siteSettingsProfileID: nil, url: "", title: "", faviconURL: nil, interactionState: nil) }
        let first = host.page(for: make(), writer: writer)
        let second = host.page(for: make(), writer: writer)
        events.mediaAnswer = (true, true)
        #expect(await (try delegate(of: first)).decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(await (try delegate(of: second)).decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(events.mediaQuestions.count == 1)
        #expect(settings.values.isEmpty)
        // One window closes: the answer stays for the other.
        host.close(first.tabID)
        host.leavePrivateSession(profileID: profile)
        #expect(await (try delegate(of: second)).decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(events.mediaQuestions.count == 1)
        // The last closes: a new private window is a new session with no answers.
        host.close(second.tabID)
        host.leavePrivateSession(profileID: profile)
        let again = host.joinPrivateSession(profileID: profile)
        #expect(again != session)
        let fresh = host.page(for: PageRequest(tabID: UUID(), store: .privateSession(again), siteSettingsProfileID: nil, url: "", title: "", faviconURL: nil, interactionState: nil), writer: writer)
        #expect(await (try delegate(of: fresh)).decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(events.mediaQuestions.count == 2)
        host.close(fresh.tabID)
    }

    @Test func privateWindowMediaAnswersStayInMemory() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        events.mediaAnswer = (true, true)
        #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(await delegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(events.mediaQuestions.count == 1)
        #expect(settings.values.isEmpty)
        // Another private window doesn't share the answer.
        let other = host.page(for: request(), writer: writer)
        let otherDelegate = try self.delegate(of: other)
        #expect(await otherDelegate.decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(events.mediaQuestions.count == 2)
        host.close(page.tabID)
        host.close(other.tabID)
    }

    /// A closed private window's answers go: a later page on the same store key asks again.
    @Test func forgettingAPrivateWindowDropsItsMediaAnswers() async throws {
        let host = makeHost()
        let windowID = host.joinPrivateSession(profileID: UUID())
        let make = { PageRequest(tabID: UUID(), store: .privateSession(windowID), siteSettingsProfileID: nil, url: "", title: "", faviconURL: nil, interactionState: nil) }
        let page = host.page(for: make(), writer: writer)
        events.mediaAnswer = (true, true)
        #expect(await (try delegate(of: page)).decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(await (try delegate(of: page)).decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(events.mediaQuestions.count == 1)
        host.close(page.tabID)
        host.forgetPrivate(sessionID: windowID)
        let again = host.page(for: make(), writer: writer)
        #expect(await (try delegate(of: again)).decideMedia(originHost: "example.com", camera: true, microphone: false) == .grant)
        #expect(events.mediaQuestions.count == 2)
        host.close(again.tabID)
    }

    // MARK: Downloads

    @Test func downloadNamesAreSafe() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = makeHost()
        let first = await host.reserveDestination(for: "../../.zshrc", in: dir)
        #expect(first.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(first.lastPathComponent == "zshrc")
        try Data("x".utf8).write(to: first)
        // A file already in the folder (listed off the main thread) and a name reserved by a download still running both count.
        let second = await host.reserveDestination(for: "../../.zshrc", in: dir)
        #expect(second.lastPathComponent == "zshrc (2)")
        #expect(second.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        // Case-folded, as the default volume is.
        let third = await host.reserveDestination(for: "ZSHRC", in: dir)
        #expect(third.lastPathComponent == "ZSHRC (3)")
    }

    /// APFS treats a name typed composed or decomposed as the same file, so a decomposed name on disk collides with a composed suggestion.
    @Test func decomposedNameOnDiskCountsAsTaken() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let host = makeHost()
        let decomposed = "caf\u{0065}\u{0301}.txt"
        try Data("x".utf8).write(to: dir.appendingPathComponent(decomposed))
        let composed = await host.reserveDestination(for: "caf\u{00E9}.txt", in: dir)
        #expect(composed.lastPathComponent.hasSuffix(" (2).txt"), "\(composed.lastPathComponent)")
        // And two reservations that differ only in normalisation form don't collide.
        let a = await host.reserveDestination(for: "r\u{0065}\u{0301}sum\u{00E9}.pdf", in: dir)
        let b = await host.reserveDestination(for: "r\u{00E9}sum\u{0065}\u{0301}.pdf", in: dir)
        #expect(a != b)
        #expect(b.lastPathComponent.hasSuffix(" (2).pdf"))
    }

    /// A download ends while another one's folder listing is being read: the listing predates its file, so its name counts as taken.
    @Test func nameFreedDuringAFolderListingStaysTaken() throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let active = ActiveDownloads()
        let first = active.reserve("a.txt", in: dir, existing: [])
        let listing = active.beginListing() // the listing is read now: a.txt is not in it yet
        active.release(first) // the first download finishes (its file now exists, unseen by the listing)
        let second = active.reserve("a.txt", in: dir, existing: [], listing: listing)
        #expect(second.lastPathComponent == "a (2).txt")
        // With no listing in flight a freed name is free again.
        #expect(active.reserve("b.txt", in: dir, existing: []).lastPathComponent == "b.txt")
    }

    @Test func downloadLandsQuarantinedInTheDirectory() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        let source = URL(string: "data:application/octet-stream;base64,aGVsbG8=")!
        page.webView.startDownload(using: URLRequest(url: source)) { download in
            host.trackDownload(download, delegate: delegate)
        }
        let finished = try await waitUntil {
            events.downloads.items(for: .profile(page.tabID)).contains { if case .finished = $0.state { true } else { false } }
        }
        #expect(finished)
        let item = try #require(events.downloads.items(for: .profile(page.tabID)).first)
        guard case .finished(let file) = item.state else { return }
        #expect(file.deletingLastPathComponent().standardizedFileURL == dir.standardizedFileURL)
        #expect(try Data(contentsOf: file) == Data("hello".utf8))
        let values = try URL(fileURLWithPath: file.path).resourceValues(forKeys: [.quarantinePropertiesKey])
        #expect(values.quarantineProperties?[kLSQuarantineAgentNameKey as String] as? String == "Stave")
        host.close(page.tabID)
    }

    /// With no owner to file it under, the download is refused: no destination, no row.
    @Test func downloadWithNoOwnerIsRefused() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        events.hasOwner = false
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        let download = await page.webView.startDownload(using: URLRequest(url: URL(string: "data:text/plain,abc")!))
        let destination = await delegate.download(download, decideDestinationUsing: URLResponse(), suggestedFilename: "a.txt")
        #expect(destination == nil)
        #expect(events.downloads.items(for: .profile(page.tabID)).isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        host.close(page.tabID)
    }

    /// Starts an untracked download and drives the delegate by hand, so WebKit never writes; the test writes "WebKit's" bytes itself.
    func handDrivenDownload(_ host: PageHost, _ page: LivePage, name: String) async throws -> (row: UUID, destination: URL) {
        let delegate = try delegate(of: page)
        let download = await page.webView.startDownload(using: URLRequest(url: URL(string: "data:text/plain,abc")!))
        let destination = try #require(await delegate.download(download, decideDestinationUsing: URLResponse(), suggestedFilename: name))
        let row = try #require(events.downloads.items(for: .profile(page.tabID)).first { $0.filename == destination.lastPathComponent && $0.state == .running(fraction: nil) })
        return (row.id, destination)
    }

    /// Idle archiving leaves the tab of a running download alone, and only that tab.
    @Test func aRunningDownloadHoldsOnlyItsOwnTab() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let other = host.page(for: request(), writer: writer)
        let (row, _) = try await handDrivenDownload(host, page, name: "stuck.bin")
        #expect(host.tabsHeldOpen(among: [page.tabID, other.tabID]) == [page.tabID])
        events.downloads.cancel(row)
        #expect(host.tabsHeldOpen(among: [page.tabID, other.tabID]).isEmpty)
        host.close(page.tabID)
        host.close(other.tabID)
    }

    /// WebKit leaves the bytes it wrote at the destination when a download is cancelled (checked against a slow local server): cancelling a
    /// row removes that exact file once WebKit's first bytes made it ours, and nothing else in the folder.
    @Test func cancellingARowRemovesItsPartialFile() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let (row, destination) = try await handDrivenDownload(host, page, name: "partial.bin")
        try Data("half".utf8).write(to: destination) // what WebKit had written so far
        host.claimDownloadFile(row) // as on WebKit's first progress report
        let neighbour = dir.appendingPathComponent("keep.bin")
        try Data("keep".utf8).write(to: neighbour)
        events.downloads.cancel(row)
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        #expect(FileManager.default.fileExists(atPath: neighbour.path))
        host.close(page.tabID)
    }

    /// The name a cancel freed can go to the next download of the same file; nothing left over from the cancel ever deletes that one.
    @Test func aLaterDownloadOfTheSameNameKeepsItsFile() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let first = try await handDrivenDownload(host, page, name: "same.bin")
        try Data("half".utf8).write(to: first.destination)
        host.claimDownloadFile(first.row)
        events.downloads.cancel(first.row)
        let second = try await handDrivenDownload(host, page, name: "same.bin")
        #expect(second.destination == first.destination)
        try Data("second".utf8).write(to: second.destination)
        try await Task.sleep(for: .seconds(1)) // room for any late cancel completion
        #expect(try Data(contentsOf: second.destination) == Data("second".utf8))
        events.downloads.cancel(first.row) // a repeat cancel of the ended row does nothing
        #expect(FileManager.default.fileExists(atPath: second.destination.path))
        host.close(page.tabID)
    }

    /// A file at the destination that was never this download's (no bytes from WebKit seen), or that was swapped for another file after, is
    /// never deleted by a cancel.
    @Test func cancelNeverDeletesAForeignFile() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let unclaimed = try await handDrivenDownload(host, page, name: "foreign.bin")
        try Data("someone else's".utf8).write(to: unclaimed.destination)
        events.downloads.cancel(unclaimed.row)
        #expect(FileManager.default.fileExists(atPath: unclaimed.destination.path))

        let swapped = try await handDrivenDownload(host, page, name: "swapped.bin")
        try Data("half".utf8).write(to: swapped.destination)
        host.claimDownloadFile(swapped.row)
        // Another file takes the path (made while the old one still exists, so it is a different file).
        let other = dir.appendingPathComponent("incoming.tmp")
        try Data("replacement".utf8).write(to: other)
        try FileManager.default.removeItem(at: swapped.destination)
        try FileManager.default.moveItem(at: other, to: swapped.destination)
        events.downloads.cancel(swapped.row)
        #expect(try Data(contentsOf: swapped.destination) == Data("replacement".utf8))
        host.close(page.tabID)
    }

    @Test func cancellingARowCancelsItsDownloadAndKeepsOtherHandlers() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        var otherCancels: [UUID] = []
        events.downloads.onCancel = { otherCancels.append($0) }
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let delegate = try delegate(of: page)
        // Not tracked, so WebKit never asks for a destination; the delegate is driven by hand.
        let download = await page.webView.startDownload(using: URLRequest(url: URL(string: "data:text/plain,abc")!))
        let destination = await delegate.download(download, decideDestinationUsing: URLResponse(), suggestedFilename: "a.txt")
        #expect(destination?.lastPathComponent == "a.txt")
        let row = try #require(events.downloads.items(for: .profile(page.tabID)).first)
        #expect(host.activeDownload(row.id) === download)
        events.downloads.cancel(row.id)
        #expect(otherCancels == [row.id])
        #expect(host.activeDownload(row.id) == nil)
        host.close(page.tabID)
    }

    // MARK: Quarantine from the first byte

    private func quarantine(_ file: URL) -> [String: Any]? {
        (try? URL(fileURLWithPath: file.path).resourceValues(forKeys: [.quarantinePropertiesKey]))?.quarantineProperties
    }

    private func isQuarantined(_ file: URL) -> Bool {
        quarantine(file)?[kLSQuarantineAgentNameKey as String] as? String == "Stave"
    }

    /// The file is marked as soon as WebKit's first bytes make it Stave's, and a failed download leaves it marked.
    @Test func claimedFileIsQuarantinedAndStaysSoWhenTheDownloadFails() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let (row, destination) = try await handDrivenDownload(host, page, name: "half.bin")
        try Data("half".utf8).write(to: destination)
        #expect(!isQuarantined(destination))
        host.claimDownloadFile(row)
        #expect(isQuarantined(destination))
        let download = try #require(host.activeDownload(row))
        host.downloadFailed(download, message: "Network lost")
        #expect(isQuarantined(destination))
        #expect(events.downloads.items(for: .profile(page.tabID)).first { $0.id == row }?.state == .failed("Network lost"))
        host.close(page.tabID)
    }

    /// When the file can't be marked, a failed download removes its own claimed file rather than leave it unmarked.
    @Test func failedDownloadThatCantBeMarkedRemovesItsOwnFile() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        host.markDownload = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let page = host.page(for: request(), writer: writer)
        let (row, destination) = try await handDrivenDownload(host, page, name: "half.bin")
        try Data("half".utf8).write(to: destination)
        host.claimDownloadFile(row)
        let download = try #require(host.activeDownload(row))
        host.downloadFailed(download, message: "Network lost")
        #expect(!FileManager.default.fileExists(atPath: destination.path))
        host.close(page.tabID)
    }

    /// A finish whose mark fails removes the file (only when it is still this download's) and fails the row.
    @Test func finishThatCantBeMarkedFailsAndRemovesOnlyItsOwnFile() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        host.markDownload = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        let own = try await handDrivenDownload(host, page, name: "own.bin")
        try Data("all".utf8).write(to: own.destination)
        host.claimDownloadFile(own.row) // the first mark fails too, so the file is never marked
        host.downloadFinished(try #require(host.activeDownload(own.row)))
        #expect(!FileManager.default.fileExists(atPath: own.destination.path))
        let ownState = events.downloads.items(for: .profile(page.tabID)).first { $0.id == own.row }?.state
        #expect(ownState.map { if case .failed = $0 { true } else { false } } == true)

        // Swapped for another file after the claim: left alone.
        host.markDownload = { try Quarantine.mark($0, source: $1) }
        let swapped = try await handDrivenDownload(host, page, name: "swapped.bin")
        try Data("half".utf8).write(to: swapped.destination)
        host.claimDownloadFile(swapped.row)
        let other = dir.appendingPathComponent("incoming.tmp")
        try Data("replacement".utf8).write(to: other)
        try FileManager.default.removeItem(at: swapped.destination)
        try FileManager.default.moveItem(at: other, to: swapped.destination)
        host.markDownload = { _, _ in throw CocoaError(.fileWriteNoPermission) }
        host.downloadFinished(try #require(host.activeDownload(swapped.row)))
        #expect(try Data(contentsOf: swapped.destination) == Data("replacement".utf8))
        host.close(page.tabID)
    }

    /// A `data:` (or `blob:`) download names the page that made it as its source, not the data itself. (The source goes to the system's
    /// quarantine events database, not the file's attribute, so it is read at the seam.)
    @Test func dataDownloadQuarantineNamesThePage() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        let host = makeHost()
        var marked: [(file: URL, source: QuarantineSource?)] = []
        host.markDownload = { file, source in
            marked.append((file, source))
            try Quarantine.mark(file, source: source)
        }
        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<title>T</title>", baseURL: URL(string: "https://example.com/page"))
        let loaded = try await waitUntil { page.status.title == "T" && !page.webView.isLoading }
        #expect(loaded)
        let (row, destination) = try await handDrivenDownload(host, page, name: "data.txt")
        try Data("abc".utf8).write(to: destination)
        host.claimDownloadFile(row)
        #expect(marked.count == 1)
        #expect(marked.first?.file == destination)
        #expect(marked.first?.source?.download == URL(string: "https://example.com/page"))
        #expect(marked.first?.source?.page == URL(string: "https://example.com/page"))
        #expect(isQuarantined(destination))
        #expect(PageDelegate.quarantineSource(URL(string: "blob:https://example.com/1"), pageURL: URL(string: "https://example.com/")) == URL(string: "https://example.com/"))
        #expect(PageDelegate.quarantineSource(URL(string: "https://cdn.example.com/f.zip"), pageURL: URL(string: "https://example.com/")) == URL(string: "https://cdn.example.com/f.zip"))
        host.close(page.tabID)
    }

    // MARK: Several downloads

    /// A document's first download goes ahead; the second asks, naming the site; refused, the rest of the document's downloads are
    /// refused without asking; a new document starts over.
    @Test func secondDownloadOfADocumentAsks() async throws {
        let dir = try tempDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        events.downloadsDirectory = dir
        events.severalDownloadsAnswer = false
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.status.url = "https://files.example.com/list"
        let delegate = try delegate(of: page)
        func start(_ name: String) async -> URL? {
            let download = await page.webView.startDownload(using: URLRequest(url: URL(string: "data:text/plain,abc")!))
            return await delegate.download(download, decideDestinationUsing: URLResponse(), suggestedFilename: name)
        }
        #expect(await start("1.txt") != nil)
        #expect(events.severalDownloadsQuestions.isEmpty)
        #expect(await start("2.txt") == nil)
        #expect(events.severalDownloadsQuestions.count == 1)
        #expect(events.severalDownloadsQuestions.first?.tabID == page.tabID)
        #expect(events.severalDownloadsQuestions.first?.host == "files.example.com")
        #expect(await start("3.txt") == nil)
        #expect(events.severalDownloadsQuestions.count == 1)
        // Only the first went into the list.
        #expect(events.downloads.items(for: .profile(page.tabID)).map(\.filename) == ["1.txt"])

        page.committed() // a new document
        events.severalDownloadsAnswer = true
        #expect(await start("4.txt") != nil)
        #expect(await start("5.txt") != nil)
        #expect(await start("6.txt") != nil)
        #expect(events.severalDownloadsQuestions.count == 2)
        host.close(page.tabID)
    }
}
}
