import AppKit
import StaveCore
import WebKit

/// Something that ends a page, waiting for the page to agree: the user closing, resetting or removing its tab, or the page going to another
/// site. Exactly one of `proceed` and `declined` runs.
struct ClosingTab {
    /// The current wait; a later one replaces it.
    var token = UUID()
    /// The user is closing the tab; false for a page going elsewhere.
    let isUserClose: Bool
    /// The user is behind it: a close, or an address, reload, Back or Forward of theirs. A page can't replace it with a wish of its own.
    let byUser: Bool
    /// The tab lives on whatever the page answers (the page goes elsewhere, a window closes, Stave quits), so a late report must not close it.
    let keepsTab: Bool
    /// A dialog that came up in the page's way was dropped once already; a page that keeps putting them up doesn't get to stay for it.
    var hasDroppedDialog = false
    /// What was asked for, run once the page agrees.
    let proceed: @MainActor () -> Void
    /// The user chose to stay, the page went away, or something else was asked for instead.
    let declined: @MainActor () -> Void
}

/// Ending a page that may hold unsaved work. WebKit's private `_tryClose` (what Safari's own tabs use) runs the page's `beforeunload`, in which
/// the page may ask ("Leave this page?"). Where it is missing, pages end at once.
///
/// WebKit reports `webViewDidClose` when the page may close, but also when the page hasn't answered within 50 milliseconds (`tryCloseTimeoutDelay`
/// in `WebPageProxy.cpp`), which a page busy with a script misses. So that report decides nothing here. A script sent
/// right behind the question does (`closeFence`): the page runs the two in order, so when the script answers and no question came, there was
/// nothing to ask.
extension PageHost {
    private static let tryCloseSelector = NSSelectorFromString("_tryClose")
    /// How long after the user's own reload or typed address a leave question still counts as theirs.
    static let userLoadWindow: TimeInterval = 2

    /// WebKit's answer: true when nothing in the page needs to run first.
    static func tryClose(_ webView: WKWebView) -> Bool {
        guard webView.responds(to: tryCloseSelector), let method = webView.method(for: tryCloseSelector) else { return true }
        typealias TryClose = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method, to: TryClose.self)(webView, tryCloseSelector)
    }

    /// Whether what the user asked for may happen now. False: the page is being asked, and `proceed` runs when it agrees, or after `closeLimit`
    /// when it answers nothing (a hung page must not keep its tab).
    public func mayClose(_ tabID: UUID, then proceed: @escaping @MainActor () -> Void) -> Bool {
        mayEnd(tabID, ClosingTab(isUserClose: true, byUser: true, keepsTab: false, proceed: proceed, declined: {}))
    }

    /// Whether the page may go to another site. WebKit runs `beforeunload` itself when a page goes to its own site or reloads, but not when the
    /// next page gets another web process, which is every other site (measured on macOS 27): a link or a typed address would silently drop
    /// unsaved work.
    func mayLeave(_ tabID: UUID) async -> Bool {
        await agrees(tabID, isUserClose: false)
    }

    /// Whether every one of these pages may end, for something bigger than one tab: a window closing, Stave quitting, a workspace being deleted.
    /// They are asked in turn, and the first "stay" ends it; pages that had agreed by then stay open and usable.
    ///
    /// The user can go on working while a question waits: open a tab, type in one that had nothing to ask. So `pages` is read again after every
    /// round that showed a question or waited for a slow page, and the round is repeated until one does neither. Only a page the user chose to
    /// leave isn't asked twice (the next one in its tab is); one that still hasn't answered is asked again only after a question, which can be up for minutes. Pages that are slow
    /// every time don't hold things up for ever: after three rounds without a question it is done.
    public func pagesAgreeToEnd(_ pages: @MainActor () -> [UUID]) async -> Bool {
        var left: [UUID: Int] = [:], silent: Set<UUID> = [] // `left`: the document agreed to, as its page's commit count
        var quietRounds = 0
        while true {
            var showedQuestion = false, waited = false
            for id in pages() where !(silent.contains(id) && unansweredAsks[id] != nil) {
                guard let page = existingPage(id), left[id] != page.commitCount else { continue }
                let commits = page.commitCount
                await dropOtherDialogs(id)
                chosenToLeave.remove(id)
                let asked = ContinuousClock.now
                guard await agrees(id, isUserClose: true) else { return false }
                if chosenToLeave.remove(id) != nil {
                    left[id] = page.commitCount
                    showedQuestion = true
                } else {
                    let took = ContinuousClock.now - asked
                    if took >= endLimit { silent.insert(id) }
                    // A page that went elsewhere meanwhile is another page, and hasn't been asked.
                    if took > .milliseconds(500) || page.commitCount != commits { waited = true }
                }
            }
            quietRounds = showedQuestion ? 0 : quietRounds + 1
            if showedQuestion { silent = [] } else if !waited || quietRounds == 3 { return true }
        }
    }

    /// A page behind an unanswered `alert()` can't be asked: its script is stopped there. The dialog would go with the page anyway, so it is
    /// answered now, and the page gets to ask about its work.
    private func dropOtherDialogs(_ tabID: UUID) async {
        guard hasPendingDialog(tabID), !isAsking(tabID) else { return }
        events?.cancelWaitingQuestions(tabID: tabID)
        for _ in 0..<40 where hasPendingDialog(tabID) { try? await Task.sleep(for: .milliseconds(25)) }
    }

    private func agrees(_ tabID: UUID, isUserClose: Bool) async -> Bool {
        let byUser = isUserClose || existingPage(tabID)?.userJustLoaded == true
        return await withCheckedContinuation { continuation in
            let asked = ClosingTab(isUserClose: isUserClose, byUser: byUser, keepsTab: true, proceed: { continuation.resume(returning: true) }, declined: { continuation.resume(returning: false) })
            if mayEnd(tabID, asked) { continuation.resume(returning: true) }
        }
    }

    /// True: go ahead, and neither of `closing`'s closures runs.
    private func mayEnd(_ tabID: UUID, _ closing: ClosingTab) -> Bool {
        guard let page = existingPage(tabID), !page.isClosed, page.status.failure == nil, page.webView.url != nil else { return true }
        // What the user asked for stands: the page can't replace it by going somewhere else meanwhile, nor can their own link replace a close.
        if let current = closingTabs[tabID], current.byUser && !closing.byUser || current.isUserClose && !closing.isUserClose {
            closing.declined()
            return false
        }
        if isAsking(tabID) {
            // The question is up already, perhaps behind another tab or window: show it. Its answer settles this close too.
            // With no window left to show it, nobody can answer.
            if closing.isUserClose, events?.showForLeaving(tabID: tabID) != true { return true }
            replaceClosing(tabID, with: closing)
            return false
        }
        // Any other dialog blocks the page's script, so it can't be asked; the dialog is dropped with the page.
        if hasPendingDialog(tabID) { return true }
        // Already being asked: its answer settles the newer request too.
        if closingTabs[tabID] == nil {
            if closeAsker(page.webView) { return true }
            expectReport(tabID)
        }
        waitForClose(closing, tabID)
        return false
    }

    /// Whether the user is closing the tab and its page hasn't agreed yet.
    func isClosing(_ tabID: UUID) -> Bool { closingTabs[tabID]?.isUserClose ?? false }

    /// Whether "Leave this page?" is up or waiting, or the page is drawing before it is asked again. The wait for an answer never runs out then.
    private func isAsking(_ tabID: UUID) -> Bool { leaveQuestions.contains(tabID) || drawingTabs[tabID] != nil }

    /// Whether a question that comes now belongs to a close the user has called off: they answered "stay" to a question the page had put up
    /// before it got to Stave's.
    func isCalledOff(_ tabID: UUID) -> Bool { closingTabs[tabID] == nil && unansweredAsks[tabID] != nil }

    /// Drops what waits for the page, telling it so.
    func replaceClosing(_ tabID: UUID, with new: ClosingTab?) {
        let old = closingTabs[tabID]
        closingTabs[tabID] = new
        old?.declined()
    }

    /// WebKit reports the page closed. True when that only answers Stave's own question, which is settled elsewhere; false when the page closed
    /// itself (`window.close()`).
    func pageReportedClose(_ tabID: UUID) -> Bool {
        closesToReport.removeValue(forKey: tabID) != nil || closingTabs[tabID] != nil
    }

    /// How long after a question, or its answer (which starts WebKit's 50 ms again), WebKit may still report the page closed.
    private static let reportWindow: Duration = .milliseconds(150)

    private func expectReport(_ tabID: UUID) { closesToReport[tabID] = ContinuousClock.now + Self.reportWindow }

    /// The page answered "stay" (`after` it has got through that answer), or a new document is there: no report is expected once the window for
    /// one has passed. Not at once: a late one would then look like the page closing itself, and close the tab.
    func stopExpectingReport(_ tabID: UUID, after webView: WKWebView? = nil) {
        guard let expected = closesToReport[tabID] else { return }
        if webView == nil, ContinuousClock.now >= expected {
            closesToReport[tabID] = nil
            return
        }
        Task { @MainActor [weak self, closeFence] in
            if let webView { await closeFence(webView) }
            try? await Task.sleep(until: max(expected, ContinuousClock.now + (webView == nil ? .zero : Self.reportWindow)))
            if let self, self.closesToReport[tabID] == expected { self.closesToReport[tabID] = nil }
        }
    }

    @discardableResult
    private func finishClosing(_ tabID: UUID) -> Bool {
        guard let closing = closingTabs.removeValue(forKey: tabID) else { return false }
        closing.proceed()
        return true
    }

    /// "Leave this page?" was answered: what was asked for happens, or doesn't. `byUser` is false when the page went elsewhere under it.
    func leaveAnswered(_ tabID: UUID, leave: Bool, byUser: Bool = true) {
        leaveQuestions.remove(tabID)
        guard leave else {
            expectReport(tabID)
            stopExpectingReport(tabID, after: existingPage(tabID)?.webView)
            replaceClosing(tabID, with: nil)
            return
        }
        if byUser { chosenToLeave.insert(tabID) }
        finishClosing(tabID)
    }

    /// The page of a tab the user is closing was just brought on screen: once it has drawn (or half a second has passed; a covered window draws
    /// nothing), it is asked again. A question or dialog the page puts up by itself meanwhile comes first: "Leave this page?" settles the close
    /// (`leaveAnswered`), and after anything else the page is asked.
    func askAgainOnceDrawn(_ page: LivePage) {
        let tabID = page.tabID
        page.isShown = true
        let wait = UUID()
        drawingTabs[tabID] = wait
        Task { @MainActor [weak self] in
            await Self.drawn(page.webView, within: .milliseconds(500))
            while let self, self.drawingTabs[tabID] == wait, self.hasPendingDialog(tabID), !self.leaveQuestions.contains(tabID) {
                try? await Task.sleep(for: .milliseconds(50))
            }
            guard let self, self.drawingTabs[tabID] == wait else { return }
            self.drawingTabs[tabID] = nil
            guard self.existingPage(tabID) === page, !self.leaveQuestions.contains(tabID), let closing = self.closingTabs[tabID] else { return }
            if self.closeAsker(page.webView) {
                self.finishClosing(tabID)
            } else {
                self.expectReport(tabID)
                self.arm(closing, tabID)
            }
        }
    }

    private static func drawn(_ webView: WKWebView, within limit: Duration) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var isDone = false
            let finish: @MainActor () -> Void = {
                guard !isDone else { return }
                isDone = true
                continuation.resume()
            }
            Task { @MainActor in
                while webView.window == nil, !isDone { try? await Task.sleep(for: .milliseconds(20)) }
                _ = try? await webView.callAsyncJavaScript(
                    "await new Promise((r) => requestAnimationFrame(() => requestAnimationFrame(r)))", arguments: [:], in: nil, contentWorld: TypedText.world
                )
                finish()
            }
            Task { @MainActor in
                try? await Task.sleep(for: limit)
                finish()
            }
        }
    }

    private func waitForClose(_ closing: ClosingTab, _ tabID: UUID) {
        replaceClosing(tabID, with: closing)
        arm(closing, tabID)
    }

    /// Starts the wait (again).
    private func arm(_ closing: ClosingTab, _ tabID: UUID) {
        var armed = closing
        armed.token = UUID()
        closingTabs[tabID] = armed
        let current = armed, token = armed.token
        // Unseen pages can be slow to wake, and more is lost with a window's or all of Stave's pages: they get longer than a tab on screen.
        let page = existingPage(tabID)
        let limit = closing.keepsTab && closing.isUserClose || page?.isShown == false ? endLimit : closeLimit
        // Nothing asked: go ahead. A question on screen has all the time it needs, and its answer decides (`leaveAnswered`).
        let settle: @MainActor () -> Void = { [weak self] in
            guard let self, self.closingTabs[tabID]?.token == token, !self.isAsking(tabID) else { return }
            self.finishClosing(tabID)
        }
        if let webView = page?.webView {
            unansweredAsks[tabID] = token
            Task { @MainActor [weak self, closeFence] in
                await closeFence(webView)
                if let self, self.unansweredAsks[tabID] == token { self.unansweredAsks[tabID] = nil }
                settle()
            }
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            // The page isn't silent but stopped at an `alert()` of its own, with Stave's question behind it: the alert goes, and the page gets
            // its time again.
            if let self, self.closingTabs[tabID]?.token == token, !current.hasDroppedDialog, !self.isAsking(tabID), self.hasPendingDialog(tabID) {
                var again = current
                again.hasDroppedDialog = true
                self.arm(again, tabID)
                self.events?.cancelWaitingQuestions(tabID: tabID)
                return
            }
            settle()
        }
    }

    /// Returns once the page has got through everything sent to it before, or is gone.
    static func fence(_ webView: WKWebView) async {
        _ = try? await webView.callAsyncJavaScript("return 1", arguments: [:], in: nil, contentWorld: TypedText.world)
    }
}
