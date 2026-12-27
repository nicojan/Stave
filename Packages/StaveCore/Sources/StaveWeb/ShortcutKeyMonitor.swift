import AppKit
import StaveCore
import WebKit

/// Applies `ShortcutRouter` to the app's key presses. A local event monitor sees each press before any view, and sees it again when the page
/// it went to leaves it alone (WebKit sends the same event through `NSApplication.sendEvent` a second time).
@MainActor
public final class ShortcutKeyMonitor {
    /// The kVK_ANSI digit key codes (the top row, then the keypad).
    private static let digits: [UInt16: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9,
        83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9,
    ]

    private static let namedKeys: [UInt16: String] = [
        48: ShortcutKey.tab, 123: ShortcutKey.leftArrow, 124: ShortcutKey.rightArrow, 125: ShortcutKey.downArrow, 126: ShortcutKey.upArrow,
    ]

    private var router = ShortcutRouter()
    private var monitor: Any?
    /// Runs the menu item with the event's key; true when one took it.
    private let runMenuItem: (NSEvent) -> Bool
    /// Runs a hidden entry's command; false when it can't run now.
    private let runHidden: (ShortcutEntry) -> Bool

    public init(runMenuItem: @escaping (NSEvent) -> Bool, runHidden: @escaping (ShortcutEntry) -> Bool) {
        self.runMenuItem = runMenuItem
        self.runHidden = runHidden
    }

    public func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.takes(event) ?? false } ? nil : event
        }
    }

    public func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    /// True when the press was used up here, and nothing else should get it.
    func takes(_ event: NSEvent) -> Bool {
        let modifiers = Self.modifiers(of: event)
        let press = ShortcutPress(timestamp: event.timestamp, keyCode: event.keyCode, modifiers: modifiers, isRepeat: event.isARepeat)
        switch router.route(Self.entry(for: event, modifiers: modifiers), press: press, keyboard: Self.keyboard(in: event.window)) {
        case .passOn: return false
        case .runMenuItem: return runMenuItem(event)
        case .runHidden(let entry): return runHidden(entry)
        case .drop: return true
        }
    }

    static func keyboard(in window: NSWindow?) -> KeyboardPlace {
        guard let page = window?.firstResponder as? WKWebView, (page as? PageWebView)?.answersKeys != false else { return .elsewhere }
        return page.fullscreenState == .notInFullscreen ? .page : .fullScreenPage
    }

    /// The key is read with the ⌘ map, as AppKit's menus do, so "Dvorak – QWERTY ⌘" reads ⌘] as "]" (not Dvorak's key); that read also ignores
    /// Shift, so ⇧⌘] reads "]". Falls back to the unmodified read when AppKit has no ⌘ reading. The arrows and Tab are read by key code: the ⌘
    /// map gives control characters for them.
    static func entry(for event: NSEvent, modifiers: ShortcutModifiers) -> ShortcutEntry? {
        guard !modifiers.isDisjoint(with: [.command, .control]) else { return nil }
        if let key = namedKeys[event.keyCode] { return StandardShortcuts.entry(key: key, modifiers: modifiers) }
        guard let key = event.characters(byApplyingModifiers: .command) ?? event.charactersIgnoringModifiers else { return nil }
        return StandardShortcuts.entry(key: key, modifiers: modifiers, digit: digits[event.keyCode])
    }

    static func modifiers(of event: NSEvent) -> ShortcutModifiers {
        let flags = event.modifierFlags
        var result: ShortcutModifiers = []
        if flags.contains(.command) { result.insert(.command) }
        if flags.contains(.shift) { result.insert(.shift) }
        if flags.contains(.option) { result.insert(.option) }
        if flags.contains(.control) { result.insert(.control) }
        return result
    }
}
