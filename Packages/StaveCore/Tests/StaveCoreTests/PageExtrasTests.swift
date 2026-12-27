import Foundation
import Testing
@testable import StaveCore

struct HTTPSUpgradeTests {
    @Test func publicSitesAreTriedSecurelyFirst() {
        for url in ["http://example.com/", "http://EXAMPLE.com:80/a?b", "http://news.example.co.uk", "http://example.com./"] {
            #expect(HTTPSUpgrade.applies(to: url, isMainFrame: true, method: "GET"), "\(url)")
        }
    }

    /// A certificate is rare on these, so the try would only cost time; a form being sent must not be sent twice.
    @Test func localAddressesFormsAndFramesAreLeftAlone() {
        for url in [
            "https://example.com/", "http://localhost/", "http://localhost:3000/", "http://127.0.0.1/", "http://192.168.1.1/", "http://[::1]/", "http://nas/",
            "http://nas.local/", "http://router.lan/", "http://box.home.arpa/", "http://example.com:8080/", "file:///a", "", "http://",
        ] {
            #expect(!HTTPSUpgrade.applies(to: url, isMainFrame: true, method: "GET"), "\(url)")
        }
        #expect(!HTTPSUpgrade.applies(to: "http://example.com/", isMainFrame: true, method: "POST"))
        #expect(!HTTPSUpgrade.applies(to: "http://example.com/", isMainFrame: false, method: "GET"))
    }
}

struct CleanLinkTests {
    @Test func trackingGoesAndTheRestStaysAsWritten() {
        #expect(CleanLink.cleaned("https://example.com/a?utm_source=x&id=7&fbclid=abc#top") == "https://example.com/a?id=7#top")
        #expect(CleanLink.cleaned("https://example.com/?UTM_Medium=x") == "https://example.com/")
        // Order, empty values, repeats and percent-encoding are kept to the letter.
        #expect(CleanLink.cleaned("https://example.com/?q=a%20b+c&q=&flag&gclid=1&z=%E2%9C%93") == "https://example.com/?q=a%20b+c&q=&flag&z=%E2%9C%93")
    }

    @Test func addressesWithoutTrackingAreUntouched() {
        for url in ["https://example.com/?ref=home&v=dQw", "https://example.com/?", "https://example.com/a?utmost=1", "mailto:a@example.com?utm_source=x", "not a url", ""] {
            #expect(CleanLink.cleaned(url) == url)
        }
    }
}

struct TabSoundTests {
    @Test func mutedShowsUntilUnmuted() {
        #expect(TabSound.from(isPlaying: false, isMuted: false) == .silent)
        #expect(TabSound.from(isPlaying: true, isMuted: false) == .playing)
        #expect(TabSound.from(isPlaying: true, isMuted: true) == .muted)
        #expect(TabSound.from(isPlaying: false, isMuted: true) == .muted)
        #expect(TabSound.silent.symbol == nil && TabSound.playing.symbol != nil && TabSound.muted.symbol != nil)
        #expect(TabSound.playing.actionTitle == "Mute Tab" && TabSound.muted.actionTitle == "Unmute Tab")
        #expect(TabSound.muted.buttonLabel(title: "Radio") == "Unmute Radio")
    }
}

@MainActor
struct CleanAddressCommandTests {
    /// The command is offered only when it would copy something else than Copy Address does.
    @Test func offeredOnlyForAnAddressWithTracking() throws {
        let (store, _, _) = try makeTempStore()
        let profile = try store.ensureDefaultProfile()
        let home = try #require(try store.workspaces(profileID: profile.id).first)
        let model = try BrowserWindowModel(
            store: store, revision: StoreRevision(), livePages: LivePageRegistry(),
            state: WindowState(profileID: profile.id, workspaceID: home.id, selectedTabID: nil, frame: "", sortIndex: 0)
        )
        model.openTab(url: "https://example.com/?id=1")
        #expect(!model.commandCandidates().actions.contains(.copyCleanAddress))
        model.openTab(url: "https://example.com/?id=1&utm_source=mail")
        #expect(model.commandCandidates().actions.contains(.copyCleanAddress))
        #expect(model.perform(.action(.copyCleanAddress), mode: .currentTab) == .copy("https://example.com/?id=1"))
    }

    @Test func autoplaySettingIsOnUntilTurnedOff() throws {
        let (store, _, _) = try makeTempStore()
        #expect(try store.setting(SettingKeys.blocksAutoplay))
        try store.setSetting(SettingKeys.blocksAutoplay, false)
        #expect(try !store.setting(SettingKeys.blocksAutoplay))
    }
}
