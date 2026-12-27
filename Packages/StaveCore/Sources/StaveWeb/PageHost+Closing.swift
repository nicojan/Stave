import AppKit
import StaveCore
import WebKit

/// Closing a tab whose page may hold unsaved work. WebKit's private `_tryClose` (what Safari's own tabs use) runs the page's `beforeunload`: the
/// page may ask ("Leave this page?"), and WebKit then reports `webViewDidClose`, which closes the tab the usual way. Where it is missing, tabs
/// close at once.
extension PageHost {
    private static let tryCloseSelector = NSSelectorFromString("_tryClose")

    /// WebKit's answer: true when nothing in the page needs to run first.
    static func tryClose(_ webView: WKWebView) -> Bool {
        guard webView.responds(to: tryCloseSelector), let method = webView.method(for: tryCloseSelector) else { return true }
        typealias TryClose = @convention(c) (AnyObject, Selector) -> Bool
        return unsafeBitCast(method, to: TryClose.self)(webView, tryCloseSelector)
    }

    /// Whether the user's close may go ahead now. False: the page is being asked, and the tab closes when it agrees, or after `closeLimit` when it
    /// answers nothing (a hung page must not keep its tab).
    public func mayClose(_ tabID: UUID) -> Bool {
        guard let page = existingPage(tabID), !page.isClosed, page.status.failure == nil, page.webView.url != nil else { return true }
        guard closingTabs[tabID] == nil else { return false } // already being asked
        if closeAsker(page.webView) { return true }
        waitForClose(tabID)
        return false
    }

    /// Whether the user asked to close this tab and its page hasn't agreed yet.
    public func isClosing(_ tabID: UUID) -> Bool { closingTabs[tabID] != nil }

    /// "Leave this page?" was answered. Staying ends the close; leaving gives WebKit another `closeLimit` to report it.
    func leaveAnswered(_ tabID: UUID, leave: Bool) {
        guard closingTabs[tabID] != nil else { return }
        if leave { waitForClose(tabID) } else { closingTabs[tabID] = nil }
    }

    private func waitForClose(_ tabID: UUID) {
        let token = UUID()
        closingTabs[tabID] = token
        let limit = closeLimit
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: limit)
            // A question on screen, or waiting for its tab to be shown, has all the time it needs.
            guard let self, self.closingTabs[tabID] == token, !self.hasPendingDialog(tabID) else { return }
            self.closingTabs[tabID] = nil
            self.events?.closePage(tabID)
        }
    }
}
