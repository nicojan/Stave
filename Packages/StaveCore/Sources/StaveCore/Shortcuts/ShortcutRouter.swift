import Foundation

/// Who gets a shortcut first while a web page has the keyboard.
public enum ShortcutPrecedence: Sendable, Equatable {
    /// Stave acts and the page never sees the key, so no page can keep the user from closing a tab or leaving.
    case browser
    /// The page is offered the key and Stave acts only when the page leaves it alone, so a web app's own shortcuts (Google Docs' ⌘[ and
    /// ⌘., Sheets' ⌘2) win over Stave's.
    case page
}

extension ShortcutCommand {
    /// The commands Chrome keeps for itself (`kReservedCommandIds`: new and closed tabs and windows, the next and previous tab, Quit);
    /// Firefox marks nearly the same ones reserved. Everything else is the page's first, as in both.
    public var precedence: ShortcutPrecedence {
        switch self {
        case .newTab, .newWindow, .newPrivateWindow, .closeTab, .closeWindow, .reopenClosedTab, .nextTab, .previousTab, .quit: .browser
        default: .page
        }
    }

    /// Holding the key down must not open a pile of tabs or windows (Chrome drops these repeats too).
    var ignoresRepeats: Bool {
        switch self {
        case .newTab, .newWindow, .newPrivateWindow: true
        default: false
        }
    }
}

/// One key press, as far as telling it apart from another goes. WebKit sends a press the page left alone through the app a second time, as
/// the same event.
public struct ShortcutPress: Equatable, Sendable {
    public let timestamp: TimeInterval
    public let keyCode: UInt16
    public let modifiers: ShortcutModifiers
    public let isRepeat: Bool

    public init(timestamp: TimeInterval, keyCode: UInt16, modifiers: ShortcutModifiers, isRepeat: Bool = false) {
        self.timestamp = timestamp; self.keyCode = keyCode; self.modifiers = modifiers; self.isRepeat = isRepeat
    }
}

/// Where the keyboard is when a key arrives.
public enum KeyboardPlace: Sendable, Equatable {
    /// The sidebar, a text field of Stave's, Settings: anywhere but a web page.
    case elsewhere
    case page
    /// A page showing an element full screen: it gets every key but ⌘Q first, as in Chrome.
    case fullScreenPage
}

/// Decides what the app does with a key press before AppKit sends it on.
public struct ShortcutRouter: Sendable {
    public enum Route: Equatable, Sendable {
        /// Leave the event alone: the page, a text field or the menus get it.
        case passOn
        /// Run the menu item with this key now, ahead of the page.
        case runMenuItem
        /// Run a command whose key no menu item shows.
        case runHidden(ShortcutEntry)
        /// Swallow the event.
        case drop
    }

    /// The hidden shortcuts offered to a page and not seen again yet, oldest first. Seeing one again means the page left it alone. A slow page
    /// can owe answers for several (⌘= held down); one it kept never comes back, so only the newest `offeredLimit` are remembered.
    private var offered: [ShortcutPress] = []
    private static let offeredLimit = 32

    public init() {}

    public mutating func route(_ entry: ShortcutEntry?, press: ShortcutPress, keyboard: KeyboardPlace) -> Route {
        let wasOffered = offered.contains(press)
        if wasOffered { offered = offered.filter { $0 != press } }
        guard let entry else { return .passOn }
        if press.isRepeat, entry.command.ignoresRepeats { return .drop }
        switch keyboard {
        case .elsewhere:
            return entry.isHidden && !entry.isPageOnly ? .runHidden(entry) : .passOn
        case .page, .fullScreenPage:
            let browserFirst = entry.command.precedence == .browser && (keyboard == .page || entry.command == .quit)
            if browserFirst { return entry.isHidden ? .runHidden(entry) : .runMenuItem }
            // A shown key needs no help: WebKit resends what the page left alone, and the menus take it then.
            guard entry.isHidden else { return .passOn }
            if wasOffered { return .runHidden(entry) }
            offered = Array((offered + [press]).suffix(Self.offeredLimit))
            return .passOn
        }
    }
}
