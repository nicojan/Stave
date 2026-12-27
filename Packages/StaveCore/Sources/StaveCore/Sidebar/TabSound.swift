import Foundation

/// What a tab's row says about its sound, as every browser does: a speaker while it plays, a crossed-out one for as long as it is muted.
public enum TabSound: Equatable, Sendable {
    case silent, playing, muted

    public static func from(isPlaying: Bool, isMuted: Bool) -> TabSound {
        if isMuted { return .muted }
        return isPlaying ? .playing : .silent
    }

    /// The row's button; nil when it shows none.
    public var symbol: String? {
        switch self {
        case .silent: nil
        case .playing: "speaker.wave.2.fill"
        case .muted: "speaker.slash.fill"
        }
    }

    /// What clicking does: the button's tooltip and the Tab menu's item, which is there for a silent tab too.
    public var actionTitle: String { self == .muted ? "Unmute Tab" : "Mute Tab" }

    /// The button's VoiceOver label.
    public func buttonLabel(title: String) -> String { self == .muted ? "Unmute \(title)" : "Mute \(title)" }
}
