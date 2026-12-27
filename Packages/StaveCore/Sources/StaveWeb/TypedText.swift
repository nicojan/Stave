import WebKit

/// Whether a page holds text the user typed and hasn't sent, which unloading or archiving its tab would lose. Chrome leaves such tabs loaded
/// too. The script lives in its own world, where the page can't see or change it, and answers only yes or no: no text leaves the page.
@MainActor
enum TypedText {
    static let world = WKContentWorld.world(name: "StaveTypedText")

    /// Remembers the fields the user (never a script) typed in. A field counts while it is still in the page and still holds something, so a
    /// chat box emptied by sending its message no longer does. Choices and search boxes don't count: they are no work to lose, and most pages keep
    /// them filled.
    private static let script = """
    (() => { const fields = new Set(); addEventListener('input', (e) => { if (e.isTrusted) fields.add(e.composedPath()[0]); }, true);
      globalThis.staveHoldsTypedText = () => { for (const f of fields) {
        if (!f.isConnected) { fields.delete(f); continue; }
        if (!['checkbox', 'radio', 'range', 'color', 'search', 'select-one', 'select-multiple'].includes(f.type) && String(f.value ?? f.textContent ?? '').trim()) return true;
      } return false; };
    })();
    """

    static func install(in content: WKUserContentController) {
        content.addUserScript(WKUserScript(source: script, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
    }

    /// The main frame's answer; false when the page can't say.
    static func isHeld(by webView: WKWebView) async -> Bool {
        let answer = try? await webView.callAsyncJavaScript("return globalThis.staveHoldsTypedText?.() === true", arguments: [:], in: nil, contentWorld: world)
        return answer as? Bool ?? false
    }
}
