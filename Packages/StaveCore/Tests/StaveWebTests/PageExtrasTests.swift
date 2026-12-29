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

    /// A real pinch arrives as gesture events, and WebKit sends no change notice for its `magnification` then: Actual Size stayed off after
    /// one (seen by hand 2026-12-29).
    @Test func actualSizeUndoesATrackpadPinch() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        page.webView.frame = NSRect(x: 0, y: 0, width: 300, height: 200)
        window.contentView?.addSubview(page.webView)
        window.orderFrontRegardless()
        page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        #expect(try await waitUntil { !page.webView.isLoading && page.webView.url != nil })

        for (phase, amount) in [(.began, 0), (.changed, 0.4), (.changed, 0.4), (.ended, 0)] as [(NSEvent.Phase, CGFloat)] {
            page.webView.magnify(with: PinchEvent(phase: phase, amount: amount, in: window))
        }
        let zoomed = try await waitUntil(seconds: 5) { page.webView.magnification > 1 }
        if #unavailable(macOS 26), !zoomed {
            // CI's macOS 15 ignores a made-up pinch, so there is nothing to undo. `actualSizeWorksOnAPinchedPageReachedWithBack` still runs there.
            host.close(page.tabID)
            return
        }
        #expect(zoomed)
        #expect(try await waitUntil(seconds: 3) { page.isPinchZoomed })
        host.resetZoom(page.tabID)
        #expect(try await waitUntil(seconds: 3) { page.webView.magnification == 1 && !page.isPinchZoomed })
        host.close(page.tabID)
    }

    /// Going back to a page that was pinched brings its size back, which WebKit doesn't announce either.
    @Test func actualSizeWorksOnAPinchedPageReachedWithBack() async throws {
        let server = try await LoopbackServer()
        defer { server.stop() }
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        defer { host.close(page.tabID) }
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = page.webView
        window.orderFrontRegardless()
        for path in ["/one", "/two"] {
            page.webView.load(URLRequest(url: try #require(URL(string: server.url(path)))))
            #expect(try await waitUntil { page.status.committedURL == server.url(path) && !page.webView.isLoading })
            if path == "/one" { page.webView.magnification = 2 }
        }
        #expect(try await waitUntil(seconds: 3) { page.webView.magnification == 1 && !page.isPinchZoomed })
        page.webView.goBack()
        #expect(try await waitUntil { page.status.committedURL == server.url("/one") && page.webView.magnification > 1 })
        #expect(try await waitUntil(seconds: 3) { page.isPinchZoomed })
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
        host.markShown(page.tabID, true)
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

        // Stay, after thinking about it for longer than a silent page gets: the tab lives on.
        host.closeLimit = .milliseconds(200)
        events.leaveDelay = .milliseconds(1500)
        var closed = 0
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        try await settle { events.leaveQuestions == 1 }
        #expect(events.shownForLeaving == [page.tabID], "the question is brought to the user")
        #expect(!host.mayClose(page.tabID) { closed += 1 }, "closing again shows the question again")
        #expect(events.shownForLeaving.count == 2)
        try await settle { !host.isClosing(page.tabID) }
        try await settle(20) { closed > 0 }
        #expect(closed == 0 && events.closed.isEmpty && events.leaveQuestions == 1)

        // Leave: what the user asked for happens once.
        host.closeLimit = .seconds(5)
        events.leaveDelay = .zero
        events.leaveAnswer = true
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        try await settle { closed > 0 }
        try await settle(10) { closed > 1 }
        #expect(closed == 1 && events.closed.isEmpty)
        #expect(events.leaveByUser == [true, true])
    }

    /// A hidden tab is shown and gets to draw before its question is up (its process stands still while one waits), and is asked once.
    @Test func aHiddenPageIsShownBeforeItsQuestion() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        events.leaveAnswer = true
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        host.markShown(page.tabID, false)
        #expect(await host.pagesAgreeToEnd { [page.tabID] })
        #expect(events.shownForLeaving == [page.tabID, page.tabID], "shown first, then asked")
        #expect(events.leaveQuestions == 1)
    }

    /// The hidden page reloads itself as it comes on screen, so its own question goes up while Stave waits for it to draw. That question decides,
    /// however long the user takes: the tab never closes under it, and nothing is asked twice.
    @Test func aQuestionOfThePagesOwnWhileItIsBroughtBackDecides() async throws {
        for leaves in [false, true] {
            let host = makeHost()
            let events = FakeEvents()
            host.events = events
            host.closeLimit = .milliseconds(100)
            events.leaveAnswer = leaves
            events.leaveDelay = .milliseconds(1500)
            let (page, window) = try await editedPage(on: host)
            defer { window.close(); host.close(page.tabID) }
            host.markShown(page.tabID, false)
            events.onShowForLeaving = {
                events.onShowForLeaving = nil
                page.webView.evaluateJavaScript("location.reload(); 1") { _, _ in }
            }
            var closed = 0
            #expect(!host.mayClose(page.tabID) { closed += 1 })
            try await settle { events.leaveQuestions == 1 }
            try await Task.sleep(for: .milliseconds(1300))
            #expect(closed == 0 && host.isClosing(page.tabID), "closed under its question")
            try await settle { !host.isClosing(page.tabID) }
            try await settle(20) { closed > (leaves ? 1 : 0) }
            #expect(closed == (leaves ? 1 : 0) && events.leaveQuestions == 1)
            #expect(events.closed.isEmpty)
        }
    }

    /// The page's own reload question comes first and the user stays: the close behind it is off, so its question doesn't come up after all.
    @Test func stayingAlsoAnswersTheCloseBehindTheQuestion() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        // The page gets to its reload first: Stave's question is sent only once the reload's is up.
        events.leaveDelay = .milliseconds(200)
        var sent = false
        host.closeAsker = { webView in
            Task { @MainActor in
                try? await self.settle { events.leaveQuestions == 1 }
                #expect(!PageHost.tryClose(webView))
                sent = true
            }
            return false
        }
        host.closeFence = { webView in
            try? await self.settle { sent }
            await PageHost.fence(webView)
        }
        host.closeLimit = .seconds(5)
        page.webView.evaluateJavaScript("location.reload(); 1") { _, _ in }
        var closed = 0
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        try await settle { events.leaveQuestions == 1 && !host.isClosing(page.tabID) }
        try await settle(20) { events.leaveQuestions > 1 }
        #expect(events.leaveQuestions == 1 && closed == 0 && events.closed.isEmpty)
        // The next close asks as ever.
        try await settle { host.unansweredAsks.isEmpty }
        #expect(sent && host.unansweredAsks.isEmpty)
        host.closeAsker = PageHost.tryClose
        events.leaveAnswer = true
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        try await settle { closed > 0 }
        #expect(events.leaveQuestions == 2 && closed == 1)
    }

    /// A page being asked isn't unloaded for being idle: that would call off the user's quit without a word.
    @Test func aPageBeingAskedIsNotHibernated() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        defer { host.close(page.tabID) }
        page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        try await settle { page.status.committedURL != nil && !page.webView.isLoading }
        host.markShown(page.tabID, false)
        clock.date += HibernationPolicy.idleLimit + 1
        host.closeAsker = { _ in false }
        host.closeFence = { _ in try? await Task.sleep(for: .seconds(60)) } // a page stuck in a script
        var closed = 0
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        await host.hibernateIdle()
        #expect(host.existingPage(page.tabID) === page)
        #expect(host.tabsHeldOpen(among: [page.tabID]) == [page.tabID], "nor archived")
        try await settle { closed > 0 }
        #expect(closed == 1)
        await host.hibernateIdle()
        #expect(host.existingPage(page.tabID) == nil)
    }

    /// An `alert()` that comes up before the page gets to Stave's question hides it. The alert is dropped and the page asks: quitting under it
    /// would lose the work. While the page is being brought back, the alert is the user's to answer first.
    @Test(arguments: [true, false]) func anAlertInTheWayIsNotAnAnswer(isShown: Bool) async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        events.holdAlerts = true
        events.onCancelWaiting = { _ in events.releaseAlerts() }
        host.closeLimit = .milliseconds(400)
        host.endLimit = .milliseconds(400)
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        let raise = { page.webView.evaluateJavaScript("alert('hi')") { _, _ in } }
        if !isShown {
            host.markShown(page.tabID, false)
            events.onShowForLeaving = { events.onShowForLeaving = nil; raise() }
            host.endLimit = .seconds(3)
        }
        let ask = host.closeAsker
        host.closeAsker = { webView in
            if isShown, events.alerts.isEmpty { raise() }
            return ask(webView)
        }
        var ended: Bool?
        Task { @MainActor in ended = await host.pagesAgreeToEnd { [page.tabID] } }
        if !isShown {
            try await settle { host.hasPendingDialog(page.tabID) }
            host.endLimit = .milliseconds(200) // asking too early would drop the alert within the wait below
            try await Task.sleep(for: .milliseconds(1200))
            #expect(ended == nil && events.leaveQuestions == 0)
            events.releaseAlerts()
        }
        try await settle { ended != nil }
        #expect(ended == false && events.alerts == ["hi"] && events.leaveQuestions == 1)
    }

    /// The page never answered and another took its place: the new page's own question is its own, not one the user has called off.
    @Test func anOldPagesSilenceDoesNotAnswerForTheNext() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        host.closeAsker = { _ in false }
        host.closeFence = { _ in try? await Task.sleep(for: .seconds(60)) } // a page stuck in a script
        host.closeLimit = .milliseconds(50)
        #expect(await host.mayLeave(page.tabID))
        #expect(host.isCalledOff(page.tabID))
        try delegate(of: page).webView(page.webView, didCommit: nil)
        #expect(!host.isCalledOff(page.tabID))
        page.webView.reload()
        try await settle { events.leaveQuestions == 1 }
        #expect(events.leaveQuestions == 1)
    }

    /// One page takes its time without asking anything, and the user types in another meanwhile: that one is asked after all.
    @Test func workDoneWhileASlowPageIsWaitedForIsAskedAbout() async throws {
        let host = makeHost()
        let quick = UUID(), slow = UUID()
        for id in [quick, slow] {
            let page = host.page(for: request(id), writer: writer)
            page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
            try await settle { page.status.committedURL != nil }
        }
        defer { for id in [quick, slow] { host.close(id) } }
        var asked: [UUID] = []
        host.endLimit = .milliseconds(700)
        host.closeFence = { _ in try? await Task.sleep(for: .seconds(60)) }
        host.closeAsker = { webView in
            let id = host.existingPage(quick)?.webView === webView ? quick : slow
            asked.append(id)
            return id == quick
        }
        #expect(await host.pagesAgreeToEnd { [quick, slow] })
        #expect(asked == [quick, slow, quick])

        // The slow page comes first, and the user types in it while the other one's question is up: it is asked again.
        asked = []
        var hasAsked = false
        host.closeAsker = { webView in
            let id = host.existingPage(quick)?.webView === webView ? quick : slow
            asked.append(id)
            guard id == quick, !hasAsked else { return false }
            hasAsked = true
            host.leaveQuestions.insert(id)
            Task { @MainActor in host.leaveAnswered(id, leave: true) }
            return false
        }
        #expect(await host.pagesAgreeToEnd { [slow, quick] })
        #expect(asked == [slow, quick, slow])

        // It answers, only slowly, and every time: it is asked again, but not for ever.
        asked = []
        host.closeFence = { _ in try? await Task.sleep(for: .milliseconds(550)) }
        host.endLimit = .seconds(5)
        host.closeAsker = { webView in
            asked.append(host.existingPage(quick)?.webView === webView ? quick : slow)
            return false
        }
        #expect(await host.pagesAgreeToEnd { [slow] })
        #expect(asked == [slow, slow, slow])
    }

    /// A page busy for longer than the wait answers after all while another page is waited for: it isn't silent any more, so it is asked again
    /// and can save its work. One that is still stuck is not.
    @Test func aPageThatAnswersLateIsAskedAgain() async throws {
        let host = makeHost()
        let late = UUID(), stuck = UUID()
        for id in [late, stuck] {
            let page = host.page(for: request(id), writer: writer)
            page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
            try await settle { page.status.committedURL != nil }
        }
        defer { for id in [late, stuck] { host.close(id) } }
        var asked: [UUID] = []
        host.endLimit = .milliseconds(600)
        host.closeFence = { webView in try? await Task.sleep(for: host.existingPage(late)?.webView === webView ? .milliseconds(900) : .seconds(60)) }
        host.closeAsker = { webView in
            let id = host.existingPage(late)?.webView === webView ? late : stuck
            asked.append(id)
            guard id == late, asked.count > 1 else { return false }
            host.leaveQuestions.insert(id)
            Task { @MainActor in host.leaveAnswered(id, leave: false) }
            return false
        }
        #expect(await !host.pagesAgreeToEnd { [late, stuck] })
        #expect(asked == [late, stuck, late])
    }

    /// The user chose to leave a page, then went on to another in the same tab while a second tab's question was up: that one is asked too.
    @Test func leavingAPageSaysNothingAboutTheNextInItsTab() async throws {
        let host = makeHost()
        let first = UUID(), second = UUID()
        for id in [first, second] {
            let page = host.page(for: request(id), writer: writer)
            page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
            try await settle { page.status.committedURL != nil }
        }
        defer { for id in [first, second] { host.close(id) } }
        let firstPage = try #require(host.existingPage(first))
        let delegate = try delegate(of: firstPage)
        var asked: [UUID] = []
        host.closeAsker = { webView in
            let id = firstPage.webView === webView ? first : second
            asked.append(id)
            host.leaveQuestions.insert(id)
            Task { @MainActor in
                if id == second { delegate.webView(firstPage.webView, didCommit: nil) }
                host.leaveAnswered(id, leave: true)
            }
            return false
        }
        #expect(await host.pagesAgreeToEnd { [first, second] })
        #expect(asked == [first, second, first])
    }

    /// The same when the tab got a whole new page meanwhile (Back to Pinned Page), whose commits are counted from the start again.
    @Test func leavingAPageSaysNothingAboutOneMadeAgain() async throws {
        let host = makeHost()
        let first = UUID(), second = UUID()
        let open: @MainActor (UUID) async throws -> Void = { [self] id in
            let page = host.page(for: request(id), writer: writer)
            page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
            try await settle { page.status.committedURL != nil }
        }
        for id in [first, second] { try await open(id) }
        defer { for id in [first, second] { host.close(id) } }
        var asked: [UUID] = []
        host.closeAsker = { webView in
            let id = host.existingPage(first)?.webView === webView ? first : second
            asked.append(id)
            host.leaveQuestions.insert(id)
            Task { @MainActor in
                if id == second {
                    host.close(first)
                    try? await open(first)
                }
                host.leaveAnswered(id, leave: true)
            }
            return false
        }
        #expect(await host.pagesAgreeToEnd { [first, second] })
        #expect(asked == [first, second, first])
    }

    /// The page went elsewhere by itself while its question was up. The user didn't choose to leave the new one, so it is asked too.
    @Test func aPageThatMovedOnByItselfIsAskedAgain() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        try await settle { page.status.committedURL != nil }
        defer { host.close(page.tabID) }
        let delegate = try delegate(of: page)
        var asks = 0
        host.closeAsker = { webView in
            asks += 1
            guard asks == 1 else { return true }
            host.leaveQuestions.insert(page.tabID)
            Task { @MainActor in
                delegate.webView(webView, didCommit: nil)
                host.leaveAnswered(page.tabID, leave: true, byUser: false)
            }
            return false
        }
        #expect(await host.pagesAgreeToEnd { [page.tabID] })
        #expect(asks == 2)
    }

    /// WebKit gives a page 50 ms to answer and then reports it closed. A page that is asleep or busy for longer still gets to ask.
    @Test func aSlowPageStillGetsToAsk() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        for busy in [150, 600] {
            events.leaveQuestions = 0
            page.webView.evaluateJavaScript("setTimeout(() => { const end = Date.now() + \(busy); while (Date.now() < end); }, 0); 1") { _, _ in }
            try await Task.sleep(for: .milliseconds(30))
            var closed = 0
            #expect(!host.mayClose(page.tabID) { closed += 1 })
            try await settle { events.leaveQuestions > 0 && !host.isClosing(page.tabID) }
            try await settle(10) { closed > 0 }
            #expect(events.leaveQuestions == 1 && closed == 0, "busy for \(busy) ms")
            #expect(events.closed.isEmpty)
        }
    }

    private func stallMainThread() { usleep(120_000) }

    /// WebKit's 50 ms start again with the answer. "Cancel" while Stave or the page is busy must not turn into a close, and the page can still
    /// close itself afterwards.
    @Test func cancelNeverClosesTheTab() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        // The main thread also stalls while the answer is on its way, so WebKit's timer is overdue when it gets back.
        let fence = host.closeFence
        host.closeFence = { [self] webView in stallMainThread(); await fence(webView) }
        for _ in 0..<3 {
            events.leaveQuestions = 0
            #expect(!host.mayClose(page.tabID) { Issue.record("Stave closed the tab after Cancel") })
            try await settle { events.leaveQuestions == 1 && !host.isClosing(page.tabID) }
            stallMainThread() // the main thread stalls as the sheet goes
            try await settle(16) { !events.closed.isEmpty }
            #expect(events.closed.isEmpty)
        }
        try await settle { host.closesToReport.isEmpty }
        let delegate = try delegate(of: page)
        // Straight after "stay", WebKit's late report; much later, the page's own `window.close()`.
        host.closesToReport[page.tabID] = ContinuousClock.now
        host.leaveAnswered(page.tabID, leave: false)
        delegate.webViewDidClose(page.webView)
        #expect(events.closed.isEmpty)
        try await settle { host.closesToReport.isEmpty }
        delegate.webViewDidClose(page.webView)
        #expect(events.closed == [page.tabID])
    }

    /// A page that reloads itself asks as itself, not as the user, so its questions can be stopped (`PageDialogCoordinator.leave`). Staying
    /// puts back the settings of the site on screen when a link was leaving for another.
    @Test func aPageLeavingByItselfIsNotTheUser() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        _ = try? await page.webView.evaluateJavaScript("location.reload(); 1")
        try await settle { events.leaveQuestions == 1 }
        #expect(events.leaveByUser == [false])
        _ = try? await page.webView.evaluateJavaScript("location.href = 'https://other.example/'; 1")
        try await settle { events.leaveQuestions == 2 }
        #expect(events.leaveByUser == [false, false])
        let delegate = try delegate(of: page)
        try await settle { !delegate.mainFrameProvisional }
        #expect(!delegate.mainFrameProvisional && page.blockingHost == "example.com")
        #expect(try await page.webView.evaluateJavaScript("document.querySelector('input').value") as? String == "a", "Cancel keeps the work")
        page.webView.reload()
        try await settle { events.leaveQuestions == 3 }
        #expect(events.leaveByUser.last == true)
    }

    /// WebKit asks nothing when the next page is another site's, so Stave does: once, for a typed address too, and Leave goes there.
    @Test func leavingForAnotherSiteAsksOnce() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        host.testRuleLists = []
        let server = try await LoopbackServer()
        defer { server.stop() }
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        host.loadTyped(server.url("/next"), in: page.tabID)
        try await settle { events.leaveQuestions == 1 }
        #expect(events.leaveByUser == [true])
        try await settle(10) { !server.requests.isEmpty }
        #expect(server.requests.isEmpty && page.status.committedURL == "https://example.com/")

        events.leaveAnswer = true
        host.loadTyped(server.url("/next"), in: page.tabID)
        try await settle { page.status.committedURL == server.url("/next") }
        #expect(page.status.committedURL == server.url("/next"))
        #expect(events.leaveQuestions == 2)
        #expect(events.closed.isEmpty, "leaving is not closing")
    }

    /// Quitting, or closing a window: pages are asked in turn, one "stay" stops it, and no tab closes over it.
    @Test func severalPagesAreAskedInTurn() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (first, firstWindow) = try await editedPage(on: host)
        let (second, secondWindow) = try await editedPage(on: host)
        defer { for window in [firstWindow, secondWindow] { window.close() }; for page in [first, second] { host.close(page.tabID) } }
        #expect(await !host.pagesAgreeToEnd({ [first.tabID, second.tabID] }))
        #expect(events.leaveQuestions == 1 && events.shownForLeaving == [first.tabID])
        events.leaveAnswer = true
        #expect(await host.pagesAgreeToEnd({ [first.tabID, UUID(), second.tabID] }))
        #expect(events.leaveQuestions == 3 && events.closed.isEmpty)
        #expect(events.leaveByUser.allSatisfy { $0 })
        // With no window to ask in, quitting must not wait for an answer nobody can give.
        events.leaveAnswer = false
        events.canShowForLeaving = false
        #expect(await host.pagesAgreeToEnd({ [first.tabID] }))
        #expect(events.leaveQuestions == 3)
    }

    /// "Leave" is for one navigation. What the user types while it is still loading is asked about again: by ⌘W, and by the next link.
    @Test func agreeingToLeaveIsForOneNavigation() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        let delegate = try delegate(of: page)
        delegate.hasAgreedToLeave = true // a slow page elsewhere is on its way
        host.closeLimit = .seconds(5)
        #expect(!host.mayClose(page.tabID) {})
        try await settle { events.leaveQuestions == 1 && !host.isClosing(page.tabID) }
        #expect(events.leaveQuestions == 1)
        _ = try? await page.webView.evaluateJavaScript("location.href = 'https://example.com/next'; 1")
        try await settle { events.leaveQuestions == 2 }
        #expect(events.leaveQuestions == 2 && !delegate.hasAgreedToLeave)
        #expect(page.status.committedURL == "https://example.com/")
    }

    /// The page moved on by itself while the user's close was being asked about: the question is gone, the close isn't. Dropped with the page
    /// still there, nobody chose, so it stays.
    @Test func aDroppedQuestionKeepsTheUsersClose() async throws {
        for movedOn in [true, false] {
            let host = makeHost()
            let events = FakeEvents()
            host.events = events
            events.leaveDelay = .milliseconds(400)
            events.leaveDropped = true
            host.closeLimit = .milliseconds(200)
            let (page, window) = try await editedPage(on: host)
            defer { window.close(); host.close(page.tabID) }
            var closed = 0
            #expect(!host.mayClose(page.tabID) { closed += 1 })
            try await settle { events.leaveQuestions == 1 }
            if movedOn { page.committed() }
            try await settle { !host.isClosing(page.tabID) }
            try await settle(10) { closed > 0 }
            #expect(closed == (movedOn ? 1 : 0))
        }
    }

    /// A page in an opened file has no host; a typed web address still asks about its unsaved work, and so does `http` to `https`.
    @Test func everyChangeOfSiteCounts() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("leave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("notes.html")
        try "<p>x</p>".write(to: file, atomically: true, encoding: .utf8)
        for opensFile in [true, false] {
            let shown = opensFile ? "a file" : "http://a.example/", next = "https://a.example/"
            let host = makeHost()
            let page = host.page(for: request(), writer: writer)
            defer { host.close(page.tabID) }
            var asked = 0
            host.closeAsker = { _ in asked += 1; return true }
            if opensFile { host.loadFile(file, in: page.tabID) } else { page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: shown)) }
            try await settle { page.status.committedURL != nil }
            #expect(page.status.committedURL != nil)
            asked = 0
            host.loadTyped(next, in: page.tabID)
            try await settle { asked > 0 }
            #expect(asked == 1, "\(shown)")
            page.webView.stopLoading()
        }
    }

    /// The user's typed address stands against a navigation the page starts meanwhile.
    @Test func aPageCannotReplaceTheUsersAddress() async throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        defer { host.close(page.tabID) }
        page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        try await settle { page.status.committedURL != nil }
        host.closeAsker = { _ in false }
        host.closeFence = { _ in try? await Task.sleep(for: .seconds(60)) } // a page stuck in a script
        host.closeLimit = .milliseconds(300)
        page.userStartedLoad()
        async let typed = host.mayLeave(page.tabID)
        try await settle { host.closingTabs[page.tabID] != nil }
        clock.date += PageHost.userLoadWindow + 1
        #expect(await !host.mayLeave(page.tabID))
        #expect(await typed)
    }

    /// While one page's question waits, the user types in a tab that had nothing to ask, and opens another: both are asked before anything ends.
    @Test func workDoneWhileAQuestionWaitsIsAskedAbout() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        events.leaveAnswer = true
        events.leaveDelay = .milliseconds(300)
        let clean = UUID(), asks = UUID(), opened = UUID()
        for id in [clean, asks, opened] {
            let page = host.page(for: request(id), writer: writer)
            page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
            try await settle { page.status.committedURL != nil }
        }
        defer { for id in [clean, asks, opened] { host.close(id) } }
        // Stands in for WebKit: a page holding work asks, is answered, and reports.
        var holdsWork: Set<UUID> = [asks]
        var askedPages: [UUID] = []
        host.closeAsker = { webView in
            guard let id = [clean, asks, opened].first(where: { host.existingPage($0)?.webView === webView }), holdsWork.contains(id) else { return true }
            askedPages.append(id)
            host.leaveQuestions.insert(id)
            Task { @MainActor in
                holdsWork.formUnion([clean, opened]) // meanwhile, the user works on
                try? await Task.sleep(for: .milliseconds(50))
                host.leaveAnswered(id, leave: true)
                _ = host.pageReportedClose(id)
            }
            return false
        }
        #expect(await host.pagesAgreeToEnd { holdsWork.contains(opened) ? [clean, asks, opened] : [clean, asks] })
        #expect(askedPages.first == asks && Set(askedPages) == [clean, asks, opened] && askedPages.count == 3)
    }

    /// A hidden page stopped at its `alert()` still gets to ask about its unsaved work when Stave quits.
    @Test func aPageBehindAnAlertIsStillAsked() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        events.holdAlerts = true
        events.onCancelWaiting = { _ in events.releaseAlerts() } // as the app's queue answers a dropped alert
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        page.webView.evaluateJavaScript("alert('hi')") { _, _ in }
        try await settle { host.hasPendingDialog(page.tabID) }
        #expect(host.hasPendingDialog(page.tabID))
        #expect(await !host.pagesAgreeToEnd({ [page.tabID] }))
        #expect(events.leaveQuestions == 1)
    }

    /// The page answers only after the wait ran out and the navigation went ahead: its late report doesn't close the tab. A page that really
    /// closes itself still does.
    @Test func aLateAnswerAboutLeavingDoesNotCloseTheTab() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        host.closeAsker = { _ in false }
        host.closeFence = { _ in try? await Task.sleep(for: .seconds(60)) } // a page stuck in a script
        host.closeLimit = .milliseconds(50)
        #expect(await host.mayLeave(page.tabID))
        let delegate = try delegate(of: page)
        delegate.webViewDidClose(page.webView)
        #expect(events.closed.isEmpty)
        delegate.webViewDidClose(page.webView)
        #expect(events.closed == [page.tabID])
    }

    /// ⌘W stands: the page can't swap the user's close for a navigation of its own.
    @Test func aPageCannotReplaceTheUsersClose() async throws {
        let host = makeHost()
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        host.closeAsker = { _ in false }
        host.closeFence = { _ in try? await Task.sleep(for: .seconds(60)) } // a page stuck in a script
        host.closeLimit = .milliseconds(150)
        var closed = 0
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        #expect(await !host.mayLeave(page.tabID))
        try await settle { closed > 0 }
        #expect(closed == 1)
    }

    /// Staying ends only the navigation asked about: a newer one keeps its own state.
    @Test func stayingLeavesANewerNavigationAlone() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        defer { host.close(page.tabID) }
        let delegate = try delegate(of: page)
        _ = delegate.decide(NavigationRequest("https://b.example/"))
        let first = delegate.allowedCount
        _ = delegate.decide(NavigationRequest("https://c.example/"))
        delegate.stayed(from: first)
        #expect(delegate.mainFrameProvisional)
        delegate.stayed(from: delegate.allowedCount)
        #expect(!delegate.mainFrameProvisional)
    }

    /// Back is the user leaving, so its question is always asked, whatever the page did before.
    @Test func goingBackIsTheUserLeaving() throws {
        let host = makeHost()
        let page = host.page(for: request(), writer: writer)
        defer { host.close(page.tabID) }
        #expect(!page.userJustLoaded)
        _ = page.webView.goBack()
        #expect(page.userJustLoaded)
        clock.date += PageHost.userLoadWindow + 1
        #expect(!page.userJustLoaded)
    }

    /// The user closes the tab while the page's own question about going elsewhere is up: the answer closes the tab, and the other navigation
    /// is over.
    @Test func closingWhileThePageIsLeavingCloses() async throws {
        let host = makeHost()
        let events = FakeEvents()
        host.events = events
        events.leaveDelay = .milliseconds(400)
        events.leaveAnswer = true
        host.closeLimit = .milliseconds(300)
        let (page, window) = try await editedPage(on: host)
        defer { window.close(); host.close(page.tabID) }
        _ = try? await page.webView.evaluateJavaScript("location.href = 'https://other.example/'; 1")
        try await settle { events.leaveQuestions == 1 }
        var closed = 0
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        try await settle { closed > 0 }
        #expect(closed == 1 && events.leaveQuestions == 1)
        #expect(page.status.committedURL == "https://example.com/")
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
        host.markShown(page.tabID, false)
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
        #expect(host.mayClose(blank.tabID) {})
        host.close(blank.tabID)
        #expect(host.mayClose(UUID()) {}, "no page")

        let page = host.page(for: request(), writer: writer)
        page.webView.loadHTMLString("<p>x</p>", baseURL: URL(string: "https://example.com/"))
        try await settle { page.status.committedURL != nil }
        host.closeAsker = { _ in false }
        host.closeFence = { _ in try? await Task.sleep(for: .seconds(60)) } // a page stuck in a script
        host.closeLimit = .milliseconds(100)
        var closed = 0
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        #expect(!host.mayClose(page.tabID) { closed += 1 })
        try await settle { closed > 0 }
        try await settle(10) { closed > 1 }
        #expect(closed == 1)
        host.close(page.tabID)
    }
}

/// A trackpad's magnify event. AppKit has no way to make one, and the raw event fields behind it mean different things on different systems.
private final class PinchEvent: NSEvent {
    private let step: (phase: NSEvent.Phase, amount: CGFloat, window: NSWindow)

    init(phase: NSEvent.Phase, amount: CGFloat, in window: NSWindow) {
        step = (phase, amount, window)
        super.init()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("not decoded") }

    override var type: NSEvent.EventType { .magnify }
    override var phase: NSEvent.Phase { step.phase }
    override var momentumPhase: NSEvent.Phase { [] }
    override var magnification: CGFloat { step.amount }
    override var window: NSWindow? { step.window }
    override var windowNumber: Int { step.window.windowNumber }
    override var locationInWindow: NSPoint { NSPoint(x: 100, y: 100) }
    override var modifierFlags: NSEvent.ModifierFlags { [] }
    override var timestamp: TimeInterval { ProcessInfo.processInfo.systemUptime }
}
