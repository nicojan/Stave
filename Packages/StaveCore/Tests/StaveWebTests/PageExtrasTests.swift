import AppKit
import StaveCore
import Testing
import WebKit

@testable import StaveWeb

/// Page behaviour borrowed from other browsers: gestures, Picture in Picture, autoplay, tab sound and "Leave this page?".
extension WebKitTests.PageDelegateTests {
    @Test func pagesSwipePinchAndOfferPictureInPicture() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        #expect(page.webView.allowsBackForwardNavigationGestures)
        #expect(page.webView.allowsMagnification)
        #expect(page.webView.configuration.mediaTypesRequiringUserActionForPlayback == .audio)
        #expect(page.webView.configuration.preferences.value(forKey: "allowsPictureInPictureMediaPlayback") as? Bool == true)
        host.close(page.tabID)

        host.blocksAutoplay = { false }
        let open = host.page(for: request(), writer: writer)
        #expect(open.webView.configuration.mediaTypesRequiringUserActionForPlayback == [])
        host.close(open.tabID)
    }

    @Test func actualSizeUndoesAPinch() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.webView.magnification = 2
        #expect(page.isPinchZoomed)
        host.resetZoom(page.tabID)
        #expect(page.webView.magnification == 1 && !page.isPinchZoomed)
        host.close(page.tabID)
    }

    /// WebKit's own muted state follows the tab, and a page made again for a muted tab starts muted.
    @Test func muteFollowsTheTab() throws {
        let host = makeHost()
        let request = request()
        let page = host.page(for: request, writer: writer)
        #expect(host.canMute(page.tabID))
        host.toggleMute(page.tabID)
        #expect(host.sound(of: page.tabID) == .muted)
        #expect(page.webView.value(forKey: "_mediaMutedState") as? Int == 1)
        host.unload(page.tabID)
        #expect(host.sound(of: page.tabID) == .silent, "no page, no sound")
        let again = host.page(for: request, writer: writer)
        #expect(again !== page && again.isMuted)
        host.toggleMute(again.tabID)
        #expect(again.webView.value(forKey: "_mediaMutedState") as? Int == 0)
        host.close(again.tabID)
    }

    // MARK: Leave this page?

    /// A page with unsaved work, in a window that is never shown, clicked and typed in (WebKit asks only for a page the user has used).
    private func editedPage(on host: PageHost) async throws -> (LivePage, NSWindow) {
        let page = host.page(for: request(), writer: writer)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = page.webView
        let html = "<input style='position:absolute;inset:0;width:300px;height:200px'><script>addEventListener('beforeunload', (e) => e.preventDefault());</script>"
        page.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/"))
        for _ in 0..<200 where page.webView.isLoading || page.status.committedURL == nil { try await Task.sleep(for: .milliseconds(25)) }
        window.makeFirstResponder(page.webView)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let event = try #require(NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 50, y: 50), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
            ))
            if type == .leftMouseDown { page.webView.mouseDown(with: event) } else { page.webView.mouseUp(with: event) }
        }
        let key = try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, characters: "a", charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0
        ))
        page.webView.keyDown(with: key)
        for _ in 0..<200 {
            if try await page.webView.evaluateJavaScript("document.querySelector('input').value") as? String == "a" { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        return (page, window)
    }

    private func settle(_ limit: Int = 200, until done: () -> Bool) async throws {
        for _ in 0..<limit where !done() { try await Task.sleep(for: .milliseconds(25)) }
    }

    @Test func closingAPageWithUnsavedWorkAsksFirst() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }

        // Stay: the tab lives on past the limit a silent page gets.
        host.closeLimit = .milliseconds(200)
        #expect(!host.mayClose(page.tabID))
        try await settle { events.leaveQuestions == 1 }
        #expect(events.leaveQuestions == 1)
        try await settle(20) { !events.closed.isEmpty }
        #expect(events.closed.isEmpty && !host.isClosing(page.tabID))

        // Leave: WebKit closes the page, once.
        host.closeLimit = .seconds(5)
        events.leaveAnswer = true
        #expect(!host.mayClose(page.tabID))
        try await settle { !events.closed.isEmpty }
        #expect(events.leaveQuestions == 2)
        #expect(events.closed == [page.tabID])
    }

    @Test func reloadingAPageWithUnsavedWorkAsksFirst() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        page.webView.reload()
        try await settle { events.leaveQuestions == 1 }
        #expect(events.leaveQuestions == 1)
        #expect(try await page.webView.evaluateJavaScript("document.querySelector('input').value") as? String == "a", "Cancel keeps the work")
    }

    /// Text the user typed keeps a hidden page loaded; text a script put there, or a field emptied since (a sent chat message), doesn't.
    @Test func typedTextKeepsAPageLoaded() async throws {
        let host = makeHost()
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        #expect(await PageHost.isBusyWithMedia(page.webView))
        #expect(await host.busyTabs(among: [page.tabID]) == [page.tabID])
        _ = try await page.webView.evaluateJavaScript("document.querySelector('input').value = ''; 1")
        #expect(await !PageHost.isBusyWithMedia(page.webView))
        _ = try await page.webView.evaluateJavaScript("const i = document.createElement('input'); i.value = 'x'; document.body.append(i); i.dispatchEvent(new Event('input', { bubbles: true })); 1")
        #expect(await !PageHost.isBusyWithMedia(page.webView))
    }

    /// A hung page can't keep its tab, a second close while it is asked is one close, and a page with nothing loaded closes at once.
    @Test func aPageThatNeverAnswersStillCloses() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let blank = host.page(for: request(), writer: writer)
        #expect(host.mayClose(blank.tabID))
        host.close(blank.tabID)
        #expect(host.mayClose(UUID()), "no page")

        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        try await settle { page.status.committedURL != nil }
        host.closeAsker = { _ in false }
        host.closeLimit = .milliseconds(100)
        #expect(!host.mayClose(page.tabID))
        #expect(!host.mayClose(page.tabID))
        try await settle { !events.closed.isEmpty }
        #expect(events.closed == [page.tabID])
        host.close(page.tabID)
    }
}
