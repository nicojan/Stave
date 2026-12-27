import AppKit
import StaveCore
import WebKit

/// Watches WebKit's private `_isPlayingAudio`, the flag Safari draws its tab speaker from: false for silent and paused media. It is in no public
/// header, so it is observed by name, and only where the web view has it; without it no speaker shows.
final class PlayingAudioObserver: NSObject {
    static let key = "_isPlayingAudio"
    private let webView: WKWebView
    private let onChange: @MainActor (Bool) -> Void
    private var isObserving = true

    @MainActor
    init?(webView: WKWebView, onChange: @escaping @MainActor (Bool) -> Void) {
        guard webView.responds(to: NSSelectorFromString(Self.key)) else { return nil }
        self.webView = webView
        self.onChange = onChange
        super.init()
        webView.addObserver(self, forKeyPath: Self.key, options: [.initial, .new], context: nil)
    }

    @MainActor
    func stop() {
        guard isObserving else { return }
        isObserving = false
        webView.removeObserver(self, forKeyPath: Self.key)
    }

    // swiftlint:disable:next block_based_kvo
    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let isPlaying = (change?[.newKey] as? NSNumber)?.boolValue ?? false
        let onChange = onChange
        Task { @MainActor in onChange(isPlaying) }
    }
}

/// WebKit's private page mute (`_setPageMuted:`), which Safari's tab mute uses. Where it is missing, no tab can be muted.
@MainActor
enum PageMute {
    private static let setter = NSSelectorFromString("_setPageMuted:")
    /// `_WKMediaAudioMuted` and `_WKMediaNoneMuted`: sound only, never the camera or microphone.
    private static let audioMuted: UInt = 1

    static func isAvailable(on webView: WKWebView) -> Bool { webView.responds(to: setter) }

    static func set(_ muted: Bool, on webView: WKWebView) {
        guard isAvailable(on: webView), let method = webView.method(for: setter) else { return }
        typealias Setter = @convention(c) (AnyObject, Selector, UInt) -> Void
        unsafeBitCast(method, to: Setter.self)(webView, setter, muted ? audioMuted : 0)
    }
}

extension PageHost {
    /// The tab's sound for its row and the Tab menu; silent with no live page.
    public func sound(of tabID: UUID) -> TabSound {
        existingPage(tabID).map { TabSound.from(isPlaying: $0.isPlayingAudio, isMuted: $0.isMuted) } ?? .silent
    }

    public func canMute(_ tabID: UUID) -> Bool {
        existingPage(tabID).map { PageMute.isAvailable(on: $0.webView) } ?? false
    }

    /// Mutes the tab or lets it be heard again. The choice stays with the tab while Stave runs, also when its page is unloaded and made again.
    public func toggleMute(_ tabID: UUID) {
        guard let page = existingPage(tabID), canMute(tabID) else { return }
        let muted = !page.isMuted
        page.setMuted(muted)
        if muted { mutedTabs.insert(tabID) } else { mutedTabs.remove(tabID) }
    }
}
