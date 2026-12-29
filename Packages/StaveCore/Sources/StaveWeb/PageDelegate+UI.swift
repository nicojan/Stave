import AppKit
import Foundation
import StaveCore
import WebKit

/// Pop-ups, linked tabs, `window.close()`, JavaScript panels, file upload and camera/microphone.
extension PageDelegate {
    // MARK: New windows

    /// Follows `OpenRoute`. The new view is built from the configuration WebKit passes (required by WebKit;
    /// it carries `window.opener` and the opener's store). The app adopts it while `events` runs, which
    /// gives it its own delegate; a view left unadopted would load ungated, so it is refused instead.
    public func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // Taken first, so a choice is used by the request it was made for whatever happens below. The menu's request is `.other`;
        // a clicked `target=_blank` link neither takes nor discards it.
        let fromLinkMenu = navigationAction.navigationType == .other ? (webView as? PageWebView)?.takeLinkMenuChoice() : nil
        guard let page, !page.isClosed, let host, let events else { return nil }
        let url = navigationAction.request.url?.absoluteString ?? ""
        switch fromLinkMenu {
        case .newTab: return openLinkInNewTab(url, events: events)
        case .newWindow: return openLinkInNewWindow(url, events: events)
        case nil: break
        }
        let route = OpenRoute.route(width: windowFeatures.width?.doubleValue, height: windowFeatures.height?.doubleValue, popupRequested: false)
        let child = PageWebView(frame: .zero, configuration: configuration)
        if let pageView = webView as? PageWebView { child.now = pageView.now }
        switch route {
        case .sidebarTab:
            let modifiers = navigationAction.navigationType == .linkActivated ? navigationAction.modifierFlags : []
            let disposition = LinkDisposition.decide(command: modifiers.contains(.command), shift: modifiers.contains(.shift), targetsNewWindow: true)
            let select = if case .newTab(let select) = disposition { select } else { true }
            guard events.openLinkedTab(opener: tabID, url: url, select: select, webView: child) != nil else { return nil }
        case .popupWindow:
            events.openPopup(opener: tabID, webView: child, features: windowFeatures)
        }
        guard host.isAdopted(child) else { return nil }
        return child
    }

    /// "Open Link in New Tab" from the link menu opens a background tab the way ⌘-click does: the app makes a fresh page (its own
    /// content blocking for its site, no `window.opener`), and WebKit gets no view.
    private func openLinkInNewTab(_ url: String, events: PageEvents) -> WKWebView? {
        if NavigationPolicy.decide(url, isMainFrame: true, source: .page(userGesture: true)) == .allow {
            _ = events.openLinkedTab(opener: tabID, url: url, select: false, webView: nil)
        }
        return nil
    }

    /// "Open Link in New Window" from the link menu opens a real window, as in every browser: the app makes it and a fresh page for the link,
    /// and WebKit gets no view. A `target=_blank` click and `window.open` don't come here.
    private func openLinkInNewWindow(_ url: String, events: PageEvents) -> WKWebView? {
        if NavigationPolicy.decide(url, isMainFrame: true, source: .page(userGesture: true)) == .allow {
            events.openLinkInNewWindow(opener: tabID, url: url)
        }
        return nil
    }

    /// Only the tab's current page: one already unloaded (its delegate outlives it briefly) must not close the page that replaced it.
    public func webViewDidClose(_ webView: WKWebView) {
        guard let page, isOpen, let host, host.existingPage(tabID) === page else { return }
        if !host.pageReportedClose(tabID) { events?.closePage(tabID) }
    }

    /// WebKit's private call as a two-finger swipe back or forward begins: the user acting on the page, as the Back command is. Without it a
    /// restored page swiped back would record no visit and hold back its downloads.
    @objc(_webViewDidBeginNavigationGesture:)
    public func webViewDidBeginNavigationGesture(_ webView: WKWebView) {
        page?.userNavigated()
    }

    /// The fingers lift and the page is about to go back or forward: however long the swipe took, the user is the one leaving.
    @objc(_webViewWillEndNavigationGesture:withNavigationToBackForwardListItem:)
    public func webViewWillEndNavigationGesture(_ webView: WKWebView, item: WKBackForwardListItem?) {
        page?.userNavigated()
    }

    // MARK: JavaScript panels

    public func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        guard isOpen, let events else { return }
        pendingDialogs += 1
        defer { pendingDialogs -= 1 }
        await events.alert(tabID: tabID, origin: Self.dialogOrigin(of: frame), message: message)
    }

    public func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard isOpen, let events else { return false }
        pendingDialogs += 1
        defer { pendingDialogs -= 1 }
        return await events.confirm(tabID: tabID, origin: Self.dialogOrigin(of: frame), message: message)
    }

    public func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?, initiatedByFrame frame: WKFrameInfo) async -> String? {
        guard isOpen, let events else { return nil }
        pendingDialogs += 1
        defer { pendingDialogs -= 1 }
        return await events.prompt(tabID: tabID, origin: Self.dialogOrigin(of: frame), message: prompt, defaultText: defaultText)
    }

    /// WebKit's private `beforeunload` question; there is no public one, and without an answer here WebKit leaves the page and its unsaved work.
    /// WebKit asks only for a page the user has clicked or typed in. The page's own words are never shown, as in every browser.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    public func webView(_ webView: WKWebView, runBeforeUnloadConfirmPanelWithMessage message: String, initiatedBy frame: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        guard let page, isOpen, let events, let host else { return completionHandler(true) }
        let isClosing = host.isClosing(tabID)
        if hasAgreedToLeave, !isClosing { return completionHandler(true) }
        if host.isCalledOff(tabID) { return completionHandler(false) }
        let wasHidden = !page.isShown
        if isClosing, !events.showForLeaving(tabID: tabID) { return completionHandler(true) }
        if isClosing, wasHidden {
            // The page's process stands still until this is answered, so a tab only now on screen would stay blank behind the question. It is told
            // to stay for the moment, gets to draw, and is asked again.
            completionHandler(false)
            host.askAgainOnceDrawn(page)
            return
        }
        let origin = Self.dialogOrigin(of: frame)
        let isMainFrame = frame.isMainFrame
        let allowed = allowedCount, commits = page.commitCount
        host.leaveQuestions.insert(tabID)
        pendingDialogs += 1
        Task { @MainActor in
            let answer = await events.confirmLeave(tabID: tabID, origin: origin, byUser: isClosing || page.userJustLoaded)
            pendingDialogs -= 1
            // Dropped because the page went elsewhere meanwhile: what was asked about is gone, and a close the user asked for still stands.
            let leave = answer ?? (page.commitCount != commits)
            if leave, isMainFrame, !host.isClosing(tabID), allowed == allowedCount, mainFrameProvisional { hasAgreedToLeave = true }
            if !leave { stayed(from: allowed) }
            completionHandler(leave) // before the page may go
            if host.existingPage(tabID) === page { host.leaveAnswered(tabID, leave: leave, byUser: answer != nil) }
        }
    }

    public func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard isOpen, let events else { return nil }
        return await events.chooseFiles(tabID: tabID, allowsMultiple: parameters.allowsMultipleSelection, allowsDirectories: parameters.allowsDirectories)
    }

    /// The asking frame's host from its security origin; nil when it has none (an opaque origin such as a sandboxed or `about:blank` frame).
    /// Never reads `frame.request`: it is imported as non-optional but WebKit can return nil for it, and bridging that crashes.
    static func dialogOrigin(of frame: WKFrameInfo) -> String? {
        dialogOrigin(securityHost: frame.securityOrigin.host)
    }

    static func dialogOrigin(securityHost: String) -> String? {
        securityHost.isEmpty ? nil : securityHost
    }

    private var isOpen: Bool {
        guard let page else { return false }
        return !page.isClosed
    }

    // MARK: Camera and microphone

    /// WebKit's camera and microphone question, asked after macOS's own permission check. The async Swift name must be this one
    /// (`WK_SWIFT_ASYNC_NAME` in `WKUIDelegate.h`): an async method using the selector's labels matches nothing, and WebKit then shows its
    /// own prompt, which remembers nothing. `origin` is the top page's, so an embedded frame is asked about, and remembered under, the top
    /// site (as Chrome does for permissions a page delegates); JavaScript dialogs name the frame instead, on purpose.
    public func webView(_ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin, initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType) async -> WKPermissionDecision {
        let (camera, microphone) = switch type {
        case .camera: (true, false)
        case .microphone: (false, true)
        default: (true, true)
        }
        return await mediaDecision(originHost: origin.host, camera: camera, microphone: microphone)
    }

    /// Whether the page's current top document is on `site`. The origin WebKit passes is the top page's, so it must match: a commit can
    /// slip in between WebKit's call and this task, and the question would then name one site over another's page.
    private func isTopSite(_ site: String) -> Bool {
        topURL.flatMap { SiteHost.normalized($0.absoluteString) } == site
    }

    /// A remembered answer for every key asked grants; any remembered deny (a Block) denies without a sheet; otherwise the app asks. With
    /// "Remember for this site" ticked, an Allow is stored as Allow and a Don't Allow as Block, per key (plan 5, decision 32); without it
    /// nothing is stored and the next load asks again. The site panel and Settings ▸ Websites show a stored answer and set it back to Ask.
    func mediaDecision(originHost: String, camera: Bool, microphone: Bool) async -> WKPermissionDecision {
        guard let page, !page.isClosed, let host, let events, let site = SiteHost.normalized(originHost), isTopSite(site) else { return .deny }
        let keys: [SiteSettingKey] = (camera ? [.camera] : []) + (microphone ? [.microphone] : [])
        guard !keys.isEmpty else { return .deny }
        let remembered = keys.map { host.rememberedMedia(for: page, host: site, key: $0) }
        if remembered.contains(.deny) { return .deny }
        if remembered.allSatisfy({ $0 == .allow }) { return .grant }
        let commits = page.commitCount
        let answer = await events.askMedia(tabID: tabID, host: site, camera: camera, microphone: microphone)
        // The question may have waited, or been up, while the page navigated, was unloaded or remade: the answer is then for a page that
        // is gone, so nothing is remembered or granted (an allow must not be stored for the old host).
        guard !page.isClosed, host.existingPage(tabID) === page, page.commitCount == commits, isTopSite(site) else { return .deny }
        if answer.remember {
            for key in keys { host.rememberMedia(answer.allow ? .allow : .deny, for: page, host: site, key: key) }
        }
        return answer.allow ? .grant : .deny
    }

    // MARK: Web Inspector (decision 14)

    /// WebKit's private UI delegate call when a page's in-app inspector opens, from Develop or the page's Inspect Element. It would sit
    /// attached beside the page, where Stave's page host can't show it, so it moves to its own window once WebKit has finished attaching it.
    @objc(_webView:didAttachLocalInspector:)
    public func webViewDidAttachLocalInspector(_ webView: WKWebView, inspector: NSObject) {
        Task { @MainActor in PageTools.detachInspector(inspector) }
    }
}
