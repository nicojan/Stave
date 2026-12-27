import Foundation
import WebKit

/// Builds the configuration every Stave page starts from.
@MainActor
public enum PageConfiguration {
    public static let faviconWorld = WKContentWorld.world(name: "StaveFavicon")
    public static let faviconHandlerName = "staveFavicon"
    /// Reports the page's icon. Stave decodes pictures only, never SVG (outside data, decoded inside the app), so an SVG icon is passed over for
    /// a picture the page also names: the smallest of at least 64 pixels, else the largest; else its touch icon; else `/favicon.ico`.
    static let faviconScript = #"""
    (() => {
      const links = [...document.querySelectorAll('link[rel~="icon" i]')].filter((l) => l.href && (!l.media || matchMedia(l.media).matches));
      const isPicture = (l) => /^https?:/.test(l.href) && l.type !== 'image/svg+xml' && !/\.svg$/i.test(new URL(l.href).pathname);
      const size = (l) => Math.max(0, ...(l.getAttribute('sizes') || '').split(/\s+/).map((s) => parseInt(s) || 0));
      const pictures = links.filter(isPicture).sort((a, b) => size(a) - size(b));
      const largest = pictures.length ? size(pictures[pictures.length - 1]) : 0;
      let icon = pictures.find((l) => size(l) >= 64) || pictures.find((l) => size(l) === largest);
      if (!icon && links.length) icon = [...document.querySelectorAll('link[rel~="apple-touch-icon" i]')].find(isPicture);
      window.webkit.messageHandlers.staveFavicon.postMessage(icon ? icon.href : new URL('/favicon.ico', location.href).href);
    })();
    """#
    /// WebKit drops a main-frame navigation to a `file:` URL outside the web process's read access before it asks the navigation delegate,
    /// so the policy never sees a click on such a link (decision 6, by-hand gap in Task 5). This isolated-world script reports the user's own
    /// plain click on a `file:` link in an opened file's page: trusted, left button, no ⌘/⌃/⌥, not cancelled by the page, opening in place.
    /// A script's navigation, a ⌘-click and a `target=_blank` link are never reported, so they stay silent.
    public static let fileLinkWorld = WKContentWorld.world(name: "StaveFileLink")
    public static let fileLinkHandlerName = "staveFileLink"
    static let fileLinkScript = """
    (() => { if (location.protocol !== 'file:') return; window.addEventListener('click', (e) => {
      if (!e.isTrusted || e.defaultPrevented || e.button !== 0 || e.metaKey || e.ctrlKey || e.altKey) return;
      const a = e.composedPath().find((n) => n instanceof Element && n.matches('a[href], area[href]'));
      if (!a || a.hasAttribute('download') || a.protocol !== 'file:') return;
      const t = (a.getAttribute('target') || '').toLowerCase();
      if (t && t !== '_self' && t !== '_top' && t !== '_parent') return;
      window.webkit.messageHandlers.staveFileLink.postMessage(a.href);
    }); })();
    """

    public static func make(
        store: WKWebsiteDataStore,
        ruleLists: [WKContentRuleList],
        applicationName: String,
        messageHandler: WKScriptMessageHandler,
        fileLinkHandler: WKScriptMessageHandler,
        developerExtras: Bool = true,
        blocksAutoplay: Bool = true
    ) -> WKWebViewConfiguration {
        let configuration = WKWebViewConfiguration()
        if developerExtras { enableDeveloperExtras(configuration) }
        configuration.websiteDataStore = store
        configuration.applicationNameForUserAgent = applicationName
        configuration.preferences.isElementFullscreenEnabled = true
        enablePictureInPicture(configuration)
        // Sound waits for a click in the page; silent video still plays by itself, as in Safari and Firefox.
        configuration.mediaTypesRequiringUserActionForPlayback = blocksAutoplay ? .audio : []
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        let content = WKUserContentController()
        content.addUserScript(WKUserScript(source: faviconScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: faviconWorld))
        content.add(messageHandler, contentWorld: faviconWorld, name: faviconHandlerName)
        content.addUserScript(WKUserScript(source: fileLinkScript, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: fileLinkWorld))
        content.add(fileLinkHandler, contentWorld: fileLinkWorld, name: fileLinkHandlerName)
        TypedText.install(in: content)
        for list in ruleLists { content.add(list) }
        configuration.userContentController = content
        return configuration
    }

    /// Picture in Picture is off in a web view until WebKit's private `allowsPictureInPictureMediaPlayback` preference is set (measured on macOS
    /// 27: without it no video supports the mode). Where the private setter is missing, nothing is set.
    static func enablePictureInPicture(_ configuration: WKWebViewConfiguration) {
        let preferences = configuration.preferences
        guard preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) else { return }
        preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
    }

    /// WebKit's private `developerExtrasEnabled` preference: Inspect Element in the page menu and the in-app Web Inspector (decision 14),
    /// with no setting, as in Chrome and Firefox. Where the private setter is missing, nothing is set and the Develop items stay disabled.
    public static func enableDeveloperExtras(_ configuration: WKWebViewConfiguration) {
        let preferences = configuration.preferences
        guard preferences.responds(to: PageTools.developerExtrasSetter) else { return }
        preferences.setValue(true, forKey: PageTools.developerExtrasKey)
    }
}
