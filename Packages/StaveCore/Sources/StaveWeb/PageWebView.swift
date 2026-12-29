import AppKit
import Foundation
import StaveCore
import WebKit

/// A page's web view: WebKit's, plus "Open Link in New Tab" in the link menu (walkthrough fix 4), and "Open Link in New Window" opening a
/// real window.
///
/// WebKit doesn't say which link a menu is for, so both items run WebKit's own "Open Link in New Window" (which asks the UI delegate for a
/// new web view with the link's request) and record the choice; `PageDelegate` then opens the link as a background tab, or in a new window,
/// instead. WebKit's own item is retargeted to this view, which records the choice and forwards to WebKit's original target and action.
public final class PageWebView: WKWebView {
    static let openInNewWindowItem = NSUserInterfaceItemIdentifier("WKMenuItemIdentifierOpenLinkInNewWindow")
    static let openInNewTabItem = NSUserInterfaceItemIdentifier("StaveOpenLinkInNewTab")
    /// How long a menu choice waits for WebKit's new-view request; after that a new view is the page's own (`window.open`).
    static let newTabChoiceLifetime: TimeInterval = 2

    /// What the link menu's last choice asked for.
    enum LinkMenuChoice: Equatable { case newTab, newWindow }

    /// Called on a click or key press in the page: the user acting on it.
    var onUserAction: (() -> Void)?
    /// Called on back and forward, which only the app's commands call.
    var onUserNavigation: (() -> Void)?
    /// Called on `reload()` and `reloadFromOrigin()`, which only the app's commands call; a page's `location.reload()` never comes here.
    var onUserReload: (() -> Void)?
    /// Called after each pinch or two-finger double tap event: WebKit changes `magnification` then without a change notice.
    var onMagnify: (() -> Void)?
    /// The host's clock, so tests can age a choice.
    var now: () -> Date = Date.init
    private var choice: (kind: LinkMenuChoice, at: Date)?
    /// WebKit's own "Open Link in New Window" target and action, kept while its item points at this view instead.
    private weak var webKitTarget: AnyObject?
    private var webKitAction: Selector?

    override public func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        // A new menu: any earlier choice WebKit never acted on is dead.
        choice = nil
        guard !menu.items.contains(where: { $0.identifier == Self.openInNewTabItem }),
              let index = menu.items.firstIndex(where: { $0.identifier == Self.openInNewWindowItem }) else { return }
        let newWindow = menu.items[index]
        // Keep WebKit's target and action, and point its item at this view so that choosing it is recorded. Not if it already points here.
        if newWindow.target !== self {
            webKitTarget = newWindow.target
            webKitAction = newWindow.action
            newWindow.target = self
            newWindow.action = #selector(openLinkInNewWindow(_:))
        }
        let item = NSMenuItem(title: PageText.openLinkInNewTab, action: #selector(openLinkInNewTab(_:)), keyEquivalent: "")
        item.identifier = Self.openInNewTabItem
        item.target = self
        item.representedObject = newWindow
        item.isEnabled = newWindow.isEnabled
        item.isHidden = newWindow.isHidden
        menu.insertItem(item, at: index)
    }

    @objc private func openLinkInNewTab(_ sender: NSMenuItem) {
        guard let newWindow = sender.representedObject as? NSMenuItem else { return }
        forward(newWindow, as: .newTab)
    }

    @objc private func openLinkInNewWindow(_ sender: NSMenuItem) {
        forward(sender, as: .newWindow)
    }

    /// Records the choice and runs WebKit's own action. WebKit's target reads the item it built (its tag and represented object), so that
    /// item is the sender.
    private func forward(_ webKitItem: NSMenuItem, as kind: LinkMenuChoice) {
        guard let action = webKitAction else { return }
        choice = (kind, now())
        if !NSApplication.shared.sendAction(action, to: webKitTarget, from: webKitItem) { choice = nil }
    }

    // MARK: The user acting on the page

    override public func mouseDown(with event: NSEvent) {
        onUserAction?()
        super.mouseDown(with: event)
    }

    override public func rightMouseDown(with event: NSEvent) {
        onUserAction?()
        super.rightMouseDown(with: event)
    }

    override public func otherMouseDown(with event: NSEvent) {
        onUserAction?()
        super.otherMouseDown(with: event)
    }

    override public func keyDown(with event: NSEvent) {
        onUserAction?()
        super.keyDown(with: event)
    }

    override public func magnify(with event: NSEvent) {
        super.magnify(with: event)
        onMagnify?()
    }

    override public func smartMagnify(with event: NSEvent) {
        super.smartMagnify(with: event)
        onMagnify?()
    }

    /// The page's process ended and nothing has loaded since. WebKit still takes every ⌘ key then, for a page that will never answer, so ⌘R and
    /// ⌘L would do nothing on the one page that needs them.
    var hasCrashed = false

    /// Whether a key offered to the page can come back. Not from a crashed page, nor from one stuck in a script: WebKit's private flag turns
    /// false once the page has owed an answer (a key press is enough) for three seconds, and true again when it answers.
    var answersKeys: Bool {
        guard !hasCrashed else { return false }
        guard responds(to: NSSelectorFromString("_webProcessIsResponsive")) else { return true }
        return value(forKey: "_webProcessIsResponsive") as? Bool ?? true
    }

    override public func performKeyEquivalent(with event: NSEvent) -> Bool {
        answersKeys ? super.performKeyEquivalent(with: event) : false
    }

    /// ⌘. and Escape once the page has left them alone (WebKit turns both into this command, so View ▸ Stop never sees its ⌘. while a page has
    /// the keyboard): they stop a loading page, as in every browser. With nothing loading the command goes on up as before.
    override public func cancelOperation(_ sender: Any?) {
        if isLoading {
            stopLoading()
        } else {
            nextResponder?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
        }
    }

    @discardableResult override public func reload() -> WKNavigation? {
        onUserReload?()
        return super.reload()
    }

    @discardableResult override public func reloadFromOrigin() -> WKNavigation? {
        onUserReload?()
        return super.reloadFromOrigin()
    }

    @discardableResult override public func goBack() -> WKNavigation? {
        onUserNavigation?()
        return super.goBack()
    }

    @discardableResult override public func goForward() -> WKNavigation? {
        onUserNavigation?()
        return super.goForward()
    }

    // MARK: Dropped files

    /// The files of the last drop on the page and when it came. WebKit opens a dropped file the page didn't take as a main-frame `file:`
    /// navigation; `PageDelegate` matches that navigation against this to send an HTML file through the opened-file path (decision 6).
    private var droppedFiles: (urls: [URL], at: Date)?

    override public func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let files = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL] ?? []
        droppedFiles = files.isEmpty ? nil : (files, now())
        return super.performDragOperation(sender)
    }

    /// The dropped file `url` names, when a drop came within `newTabChoiceLifetime`. At most once per drop.
    func takeDroppedFile(matching url: String) -> URL? {
        defer { droppedFiles = nil }
        guard let droppedFiles, now().timeIntervalSince(droppedFiles.at) <= Self.newTabChoiceLifetime,
              let path = OpenedFile.path(ofFileURL: url) else { return nil }
        return droppedFiles.urls.first { OpenedFile.resolved($0).path == path }
    }

    // MARK: The link menu

    /// What the link menu chose, when the new view WebKit is asking for comes from it. At most once per choice.
    func takeLinkMenuChoice() -> LinkMenuChoice? {
        defer { choice = nil }
        guard let choice, now().timeIntervalSince(choice.at) <= Self.newTabChoiceLifetime else { return nil }
        return choice.kind
    }
}
