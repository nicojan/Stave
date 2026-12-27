import Foundation
import Testing
import WebKit

@testable import StaveWeb
import StaveCore

/// Answers once the first navigation finishes or fails.
@MainActor
private final class LoadWaiter: NSObject, WKNavigationDelegate {
    private(set) var finished = false

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finished = true }
}

extension WebKitTests {
@MainActor
@Suite("Page tools")
struct PageToolsTests {
    /// A web view on a throwaway in-memory store, loaded with a local HTML string; nil when it never finished loading.
    fileprivate func loadedWebView(_ html: String, delegate: LoadWaiter) async throws -> WKWebView? {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: configuration)
        webView.navigationDelegate = delegate
        webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/"))
        // A generous deadline, not a time bound: CI runners load WebKit pages in parallel and slowly.
        let deadline = Date().addingTimeInterval(60)
        while !delegate.finished && Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        return delegate.finished ? webView : nil
    }

    @Test func findsInLocalHTML() async throws {
        let delegate = LoadWaiter()
        let loaded = try await loadedWebView("<!doctype html><title>Invented</title><p>alpha beta alpha</p>", delegate: delegate)
        let webView = try #require(loaded)
        #expect(await PageTools.find("alpha", backwards: false, in: webView) == .found)
        #expect(await PageTools.find("alpha", backwards: false, in: webView) == .found) // the second match, then it wraps
        #expect(await PageTools.find("alpha", backwards: true, in: webView) == .found)
        #expect(await PageTools.find("ALPHA", backwards: false, in: webView) == .found) // case doesn't matter, as in Safari
        #expect(await PageTools.find("gamma", backwards: false, in: webView) == .notFound)
        #expect(await PageTools.find("", backwards: false, in: webView) == .notFound)
    }

    /// ⌘E reads the page's selection from Stave's own script world; nil with nothing selected.
    @Test func selectedTextReadsTheSelection() async throws {
        let delegate = LoadWaiter()
        let loaded = try await loadedWebView("<!doctype html><title>Invented</title><p id=p>alpha beta</p>", delegate: delegate)
        let webView = try #require(loaded)
        #expect(await PageTools.selectedText(in: webView) == nil)
        _ = try await webView.evaluateJavaScript("getSelection().selectAllChildren(document.getElementById('p')); 0")
        #expect(await PageTools.selectedText(in: webView) == "alpha beta")
    }

    /// Text selected in a password field never reaches the find bar, where it would be readable; a plain field's does.
    @Test func selectedTextLeavesPasswordsAlone() async throws {
        let delegate = LoadWaiter()
        let loaded = try await loadedWebView(
            "<!doctype html><title>Invented</title><input id=plain value='alpha'><input id=secret type=password value='hunter'>", delegate: delegate
        )
        let webView = try #require(loaded)
        _ = try await webView.evaluateJavaScript("document.getElementById('plain').select(); 0")
        #expect(await PageTools.selectedText(in: webView) == "alpha")
        _ = try await webView.evaluateJavaScript("document.getElementById('secret').select(); 0")
        #expect(await PageTools.selectedText(in: webView) == nil)
    }

    /// Fields that only look or act like password fields, one inside a shadow tree, and one the page shows in the clear.
    @Test(arguments: [
        "<input id=f style='-webkit-text-security: disc' value='1234'>",
        "<input id=f autocomplete='current-password' value='hunter'>",
        "<div id=h></div><script>h.attachShadow({mode: 'open'}).innerHTML = \"<input id=f type=password value='hunter'>\"</script>",
    ]) func selectedTextLeavesDisguisedPasswordsAlone(_ field: String) async throws {
        let delegate = LoadWaiter()
        let loaded = try await loadedWebView("<!doctype html><title>Invented</title>\(field)", delegate: delegate)
        let webView = try #require(loaded)
        let selected = try await webView.evaluateJavaScript(
            "(() => { const f = (window.h?.shadowRoot ?? document).getElementById('f'); f.focus(); f.select(); return f.selectionEnd; })()"
        ) as? Int
        #expect((selected ?? 0) > 0)
        #expect(await PageTools.selectedText(in: webView) == nil)
    }

    /// A whole book selected isn't copied out of the page: the find field keeps 1,000 characters.
    @Test func selectedTextIsCappedInThePage() async throws {
        let delegate = LoadWaiter()
        let loaded = try await loadedWebView("<!doctype html><title>Invented</title><p id=p></p>", delegate: delegate)
        let webView = try #require(loaded)
        _ = try await webView.evaluateJavaScript("p.textContent = 'a'.repeat(200000); getSelection().selectAllChildren(p); 0")
        let text = try #require(await PageTools.selectedText(in: webView))
        #expect(text.count >= FindState.maxQueryLength && text.count <= 20_000)
    }

    /// Decision 13: the print job is named after the page and prints what the web view shows. The operation is made, never run: no print job
    /// is ever sent from a test.
    @Test func printOperationNamesThePage() async throws {
        let delegate = LoadWaiter()
        let loaded = try await loadedWebView("<!doctype html><title>Invented</title><p>alpha</p>", delegate: delegate)
        let webView = try #require(loaded)
        let operation = PageTools.print(webView, title: "Invented Title")
        #expect(operation.jobTitle == "Invented Title")
        #expect(operation.showsPrintPanel)
        #expect(operation.view?.frame.isEmpty == false)
    }

    /// Decision 14: the Develop items need WebKit's private inspector and the page's `developerExtrasEnabled`; without the preference they
    /// stay disabled.
    @Test func inspectorNeedsDeveloperExtras() {
        let on = WKWebViewConfiguration()
        PageConfiguration.enableDeveloperExtras(on)
        let inspectable = WKWebView(frame: .zero, configuration: on)
        #expect(PageTools.hasDeveloperExtras(inspectable))
        #expect(PageTools.canShowInspector(inspectable))
        #expect(PageTools.canShowPageSource(inspectable))
        let plain = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        #expect(!PageTools.hasDeveloperExtras(plain))
        #expect(!PageTools.canShowInspector(plain))
        #expect(!PageTools.canShowPageSource(plain))
        // `isInspectable` stays off: the in-app inspector doesn't need it (decision 14).
        #expect(!inspectable.isInspectable)
    }
}
}
