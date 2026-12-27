import AppKit
import StaveCore
import Testing
import WebKit

@testable import StaveWeb

/// Real key events through a real page, monitor and menu, in a window that is never shown.
extension WebKitTests {
@MainActor
@Suite("Shortcut keys")
struct ShortcutKeyTests {
    @MainActor
    final class MenuTarget: NSObject {
        var ran: [String] = []
        @objc func run(_ sender: NSMenuItem) { ran.append(sender.title) }
    }

    /// Answers nothing, so its loads never end.
    @MainActor
    final class HangingScheme: NSObject, WKURLSchemeHandler {
        private(set) var hasStarted = false
        func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) { hasStarted = true }
        func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
    }

    /// One page with a monitor and a menu that holds every shown shortcut.
    @MainActor
    final class Bench {
        let webView: PageWebView
        let hanging = HangingScheme()
        let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        let target = MenuTarget()
        let menu = NSMenu()
        var hidden: [ShortcutCommand] = []
        private(set) var monitor: ShortcutKeyMonitor!
        private let previousMenu = NSApplication.shared.mainMenu
        private var time = ProcessInfo.processInfo.systemUptime

        init() {
            let configuration = WKWebViewConfiguration()
            configuration.setURLSchemeHandler(hanging, forURLScheme: "hang")
            webView = PageWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
            window.isReleasedWhenClosed = false
            let holder = NSMenuItem(), items = NSMenu()
            items.autoenablesItems = false
            for entry in StandardShortcuts.all where !entry.isHidden && entry.key != ShortcutKey.upArrow && entry.key != ShortcutKey.downArrow {
                let item = NSMenuItem(title: "\(entry.command)", action: #selector(MenuTarget.run(_:)), keyEquivalent: Self.keyEquivalent(entry))
                item.keyEquivalentModifierMask = Self.flags(entry.modifiers)
                item.target = target
                items.addItem(item)
            }
            holder.submenu = items
            menu.addItem(holder)
            // WebKit sends a declined key back through `NSApplication.sendEvent`, which reads the app's menu.
            NSApplication.shared.mainMenu = menu
            window.contentView = webView
            monitor = ShortcutKeyMonitor(
                runMenuItem: { [menu] in menu.performKeyEquivalent(with: $0) },
                runHidden: { [weak self] in self?.hidden.append($0.command); return true }
            )
            monitor.start()
        }

        func finish() {
            monitor.stop()
            NSApplication.shared.mainMenu = previousMenu
            window.close()
        }

        /// AppKit matches a shifted letter only against its capital, which is what SwiftUI gives the app's own items.
        static func keyEquivalent(_ entry: ShortcutEntry) -> String {
            if entry.key == ShortcutKey.tab { return "\t" }
            return entry.modifiers.contains(.shift) ? entry.key.uppercased() : entry.key
        }

        static func flags(_ modifiers: ShortcutModifiers) -> NSEvent.ModifierFlags {
            var flags: NSEvent.ModifierFlags = []
            if modifiers.contains(.command) { flags.insert(.command) }
            if modifiers.contains(.shift) { flags.insert(.shift) }
            if modifiers.contains(.option) { flags.insert(.option) }
            if modifiers.contains(.control) { flags.insert(.control) }
            return flags
        }

        /// Loads a page that records its keys and, when `keeps`, uses every one.
        func load(keeps: Bool) async throws {
            let script = "window.keys = []; addEventListener('keydown', (e) => { keys.push(e.key); if (\(keeps)) e.preventDefault(); }, true); window.ready = true;"
            webView.loadHTMLString("<body><script>\(script)</script></body>", baseURL: nil)
            for _ in 0..<200 {
                if try await webView.evaluateJavaScript("window.ready === true") as? Bool == true { break }
                try await Task.sleep(for: .milliseconds(25))
            }
            window.makeFirstResponder(webView)
        }

        /// Sends one press the way `NSApplication` does for a key window: the monitor, then the views, then the menus.
        func send(_ characters: String, code: UInt16, _ modifiers: ShortcutModifiers) throws {
            target.ran = []
            hidden = []
            time += 0.1
            var flags = Self.flags(modifiers)
            if characters == "\u{F702}" { flags.formUnion([.function, .numericPad]) } // as a real arrow key reports itself
            let characters = modifiers.contains(.shift) ? characters.uppercased() : characters
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: time, windowNumber: window.windowNumber, context: nil,
                characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code
            ))
            #expect(event.window === window)
            if !monitor.takes(event), !window.performKeyEquivalent(with: event) { _ = menu.performKeyEquivalent(with: event) }
        }

        /// Sends one press and returns the keys the page saw.
        func press(_ characters: String, code: UInt16, _ modifiers: ShortcutModifiers) async throws -> [String] {
            _ = try await webView.evaluateJavaScript("keys = []; 1")
            try send(characters, code: code, modifiers)
            // The page answers in its own process; a script call queued after the key comes back after the key's answer.
            var seen: [String] = []
            for _ in 0..<8 {
                seen = try await webView.evaluateJavaScript("keys") as? [String] ?? []
                try await Task.sleep(for: .milliseconds(20))
            }
            return seen
        }
    }

    @Test func aWebAppKeepsItsShortcuts() async throws {
        let bench = Bench()
        defer { bench.finish() }
        try await bench.load(keeps: true)
        let keys: [(String, UInt16, ShortcutModifiers)] = [
            ("[", 33, .command), ("]", 30, .command), (".", 47, .command), (",", 43, .command), ("y", 16, .command), ("d", 2, .command), ("r", 15, .command),
            ("2", 19, .command), ("=", 24, .command), ("2", 19, .control),
        ]
        for (key, code, modifiers) in keys {
            let seen = try await bench.press(key, code: code, modifiers)
            #expect(seen == [key], "\(key)")
            #expect(bench.target.ran.isEmpty && bench.hidden.isEmpty, "\(key) ran \(bench.target.ran) \(bench.hidden)")
        }
    }

    @Test func aPageCannotKeepTheKeysThatLeaveIt() async throws {
        let bench = Bench()
        defer { bench.finish() }
        try await bench.load(keeps: true)
        let keys: [(String, UInt16, ShortcutModifiers, ShortcutCommand)] = [
            ("t", 17, .command, .newTab), ("w", 13, .command, .closeTab), ("n", 45, .command, .newWindow), ("q", 12, .command, .quit),
            ("t", 17, [.command, .shift], .reopenClosedTab), ("w", 13, [.command, .shift], .closeWindow), ("\t", 48, .control, .nextTab),
        ]
        for (key, code, modifiers, command) in keys {
            let seen = try await bench.press(key, code: code, modifiers)
            #expect(seen.isEmpty, "\(command)")
            #expect(bench.target.ran == ["\(command)"], "\(command)")
        }
        #expect(try await bench.press("]", code: 30, [.command, .shift]).isEmpty)
        #expect(bench.hidden == [.nextTab])
    }

    @Test func aKeyThePageLeavesAloneIsStaves() async throws {
        let bench = Bench()
        defer { bench.finish() }
        try await bench.load(keeps: false)
        #expect(try await bench.press("2", code: 19, .command) == ["2"])
        #expect(bench.hidden == [.selectTab(2)], "once, after the page")
        #expect(try await bench.press("=", code: 24, .command) == ["="])
        #expect(bench.hidden == [.zoomIn])
        #expect(try await bench.press("[", code: 33, .command) == ["["])
        #expect(bench.target.ran == ["back"])
        #expect(try await bench.press("\u{F702}", code: 123, .command) == ["ArrowLeft"])
        #expect(bench.hidden == [.back])
    }

    /// WebKit turns ⌘. into Cancel, so the Stop menu item never sees it while a page has the keyboard; the page view stops the load itself.
    @Test func commandPeriodStopsALoadThePageDidNotClaim() async throws {
        for keeps in [true, false] {
            let bench = Bench()
            defer { bench.finish() }
            try await bench.load(keeps: keeps)
            bench.webView.load(URLRequest(url: try #require(URL(string: "hang://page"))))
            // WebKit ignores a stop sent before the load has really begun.
            for _ in 0..<400 where !bench.hanging.hasStarted { try await Task.sleep(for: .milliseconds(10)) }
            #expect(bench.webView.isLoading)
            #expect(try await bench.press(".", code: 47, .command) == ["."])
            for _ in 0..<(keeps ? 20 : 200) where bench.webView.isLoading { try await Task.sleep(for: .milliseconds(25)) } // WebKit stops in its own time
            #expect(bench.webView.isLoading == keeps, "superscript in Docs must not stop anything")
            bench.webView.stopLoading()
        }
    }

    /// A crashed page answers no key, so its shortcuts are Stave's: ⌘R is how the user gets it back.
    @Test func aCrashedPageTakesNoShortcuts() async throws {
        let bench = Bench()
        defer { bench.finish() }
        try await bench.load(keeps: true)
        bench.webView.hasCrashed = true
        _ = try await bench.press("r", code: 15, .command)
        #expect(bench.target.ran == ["reload"])
        _ = try await bench.press("2", code: 19, .command)
        #expect(bench.hidden == [.selectTab(2)])
    }

    /// A page stuck in a script takes the first press and never answers; once WebKit has given up on it, every shortcut is Stave's.
    @Test func aStuckPageLosesItsShortcuts() async throws {
        let bench = Bench()
        defer { bench.finish() }
        try await bench.load(keeps: true)
        #expect(bench.webView.answersKeys)
        bench.webView.evaluateJavaScript("for (;;) {}") { _, _ in }
        try bench.send("l", code: 37, .command)
        #expect(bench.target.ran.isEmpty)
        for _ in 0..<400 where bench.webView.answersKeys { try await Task.sleep(for: .milliseconds(25)) }
        #expect(!bench.webView.answersKeys)
        try bench.send("l", code: 37, .command)
        #expect(bench.target.ran == ["openLocation"])
        try bench.send("2", code: 19, .command)
        #expect(bench.hidden == [.selectTab(2)])
        bench.webView.perform(NSSelectorFromString("_killWebContentProcess"))
    }

    @Test func withoutThePageFocusedStaveActsAtOnce() async throws {
        let bench = Bench()
        defer { bench.finish() }
        try await bench.load(keeps: true)
        bench.window.makeFirstResponder(nil)
        #expect(try await bench.press("2", code: 19, .command).isEmpty)
        #expect(bench.hidden == [.selectTab(2)])
        #expect(try await bench.press("\u{F702}", code: 123, .command).isEmpty)
        #expect(bench.hidden.isEmpty, "⌘← is the caret's in Stave's own fields")
    }
}
}
