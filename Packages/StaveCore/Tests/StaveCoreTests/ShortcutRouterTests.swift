import Foundation
import Testing
@testable import StaveCore

/// Stave's shortcuts never take a key a web app uses, and no web app can take the keys that leave it.
struct ShortcutRouterTests {
    /// The Mac shortcuts Google lists for Docs, Sheets and Slides that share a key with one of Stave's (support.google.com/docs/answer/179738,
    /// 181110 and 1696717, read 2026-12-27).
    static let googleKeys: [(key: String, modifiers: ShortcutModifiers, use: String)] = [
        ("[", .command, "Docs: decrease indent"), ("]", .command, "Docs: increase indent"), (".", .command, "Docs: superscript"),
        (",", .command, "Docs: subscript"), ("y", .command, "Docs: repeat; Sheets, Slides: redo"), ("d", .command, "Sheets: fill down; Slides: duplicate"),
        ("r", .command, "Sheets: fill right"), ("e", .command, "Sheets: collapse an array formula"), ("f", .command, "find"),
        ("g", .command, "find again"), ("g", [.command, .shift], "find previous"), ("o", .command, "open"), ("p", .command, "print"),
        ("0", .command, "zoom 100%"), ("+", .command, "zoom in"), ("=", .command, "zoom in"), ("-", .command, "zoom out"),
        ("2", .command, "Sheets: bold"), ("3", .command, "Sheets: italic"), ("4", .command, "Sheets: underline"), ("5", .command, "Sheets: strikethrough"),
        ("2", .control, "Sheets: bold"), ("3", .control, "Sheets: italic"), ("4", .control, "Sheets: underline"), ("5", .control, "Sheets: strikethrough"),
        (ShortcutKey.leftArrow, .command, "start of line"), (ShortcutKey.rightArrow, .command, "end of line"),
        // "Holding ⌃⌘, press a then s": the second key of the chord arrives as ⌃⌘S.
        ("s", [.control, .command], "Docs: verbalize selection formatting"),
    ]

    private func press(at time: TimeInterval = 1, code: UInt16 = 19, _ modifiers: ShortcutModifiers = .command, isRepeat: Bool = false) -> ShortcutPress {
        ShortcutPress(timestamp: time, keyCode: code, modifiers: modifiers, isRepeat: isRepeat)
    }

    private func entry(_ key: String, _ modifiers: ShortcutModifiers = .command) throws -> ShortcutEntry {
        try #require(StandardShortcuts.entry(key: key, modifiers: modifiers))
    }

    @Test func everyKeyGoogleUsesIsOfferedToThePageFirst() throws {
        for (key, modifiers, use) in Self.googleKeys {
            let entry = try entry(key, modifiers)
            #expect(entry.command.precedence == .page, "\(use)")
            var router = ShortcutRouter()
            #expect(router.route(entry, press: press(modifiers), keyboard: .page) == .passOn, "\(use)")
        }
    }

    /// The other direction: exactly Chrome's reserved commands, so a page can't trap the user.
    @Test func theKeysThatLeaveAPageAreStavesFirst() {
        let kept = Set(StandardShortcuts.all.map(\.command).filter { $0.precedence == .browser })
        #expect(kept == [.newTab, .newWindow, .newPrivateWindow, .closeTab, .closeWindow, .reopenClosedTab, .nextTab, .previousTab, .quit])
    }

    @Test func aKeptKeyRunsAheadOfThePage() throws {
        var router = ShortcutRouter()
        #expect(router.route(try entry("w"), press: press(), keyboard: .page) == .runMenuItem)
        let hidden = try entry("]", [.shift, .command])
        #expect(router.route(hidden, press: press(), keyboard: .page) == .runHidden(hidden))
        #expect(router.route(try entry("w"), press: press(), keyboard: .elsewhere) == .passOn, "the menu takes it as usual")
    }

    @Test func aHiddenKeyRunsOnlyOnceThePageLeavesIt() throws {
        var router = ShortcutRouter()
        let two = try entry("2")
        #expect(router.route(two, press: press(), keyboard: .page) == .passOn)
        #expect(router.route(two, press: press(), keyboard: .page) == .runHidden(two), "the same press again: the page left it alone")
        #expect(router.route(two, press: press(), keyboard: .page) == .passOn, "used up")
        // A page that keeps the key never sends it back, and the next press is offered afresh.
        #expect(router.route(two, press: press(at: 2), keyboard: .page) == .passOn)
        #expect(router.route(two, press: press(at: 3), keyboard: .page) == .passOn)
        #expect(router.route(two, press: press(at: 3), keyboard: .page) == .runHidden(two))
    }

    /// A slow page answers late: presses overlap, with each other and with plain typing, and none is lost.
    @Test func overlappingPressesAllCount() throws {
        var router = ShortcutRouter()
        let zoom = try entry("=")
        #expect(router.route(zoom, press: press(at: 1, code: 24), keyboard: .page) == .passOn)
        #expect(router.route(zoom, press: press(at: 2, code: 24), keyboard: .page) == .passOn)
        #expect(router.route(nil, press: press(at: 3, code: 0, []), keyboard: .page) == .passOn)
        #expect(router.route(zoom, press: press(at: 1, code: 24), keyboard: .page) == .runHidden(zoom))
        #expect(router.route(zoom, press: press(at: 2, code: 24), keyboard: .page) == .runHidden(zoom))
        #expect(router.route(zoom, press: press(at: 2, code: 24), keyboard: .page) == .passOn, "each only once")
    }

    /// Presses the page kept are forgotten in time instead of piling up.
    @Test func keptPressesDoNotPileUp() throws {
        var router = ShortcutRouter()
        let zoom = try entry("=")
        for time in 1...100 { _ = router.route(zoom, press: press(at: Double(time), code: 24), keyboard: .page) }
        #expect(router.route(zoom, press: press(at: 1, code: 24), keyboard: .page) == .passOn)
        #expect(router.route(zoom, press: press(at: 100, code: 24), keyboard: .page) == .runHidden(zoom))
    }

    @Test func withoutAPageHiddenKeysRunAtOnceExceptTheCaretKeys() throws {
        var router = ShortcutRouter()
        let two = try entry("2")
        #expect(router.route(two, press: press(), keyboard: .elsewhere) == .runHidden(two))
        // ⌘← in the command bar moves the caret and never goes back.
        let left = try entry(ShortcutKey.leftArrow)
        #expect(router.route(left, press: press(), keyboard: .elsewhere) == .passOn)
        #expect(router.route(left, press: press(), keyboard: .page) == .passOn)
        #expect(router.route(left, press: press(), keyboard: .page) == .runHidden(left))
        #expect(left.command == .back)
    }

    @Test func aFullScreenPageGetsEverythingButQuitFirst() throws {
        var router = ShortcutRouter()
        #expect(router.route(try entry("w"), press: press(), keyboard: .fullScreenPage) == .passOn)
        #expect(router.route(try entry("q"), press: press(), keyboard: .fullScreenPage) == .runMenuItem)
        let next = try entry("]", [.shift, .command])
        #expect(router.route(next, press: press(), keyboard: .fullScreenPage) == .passOn)
        #expect(router.route(next, press: press(), keyboard: .fullScreenPage) == .runHidden(next))
    }

    @Test func holdingNewTabOrWindowOpensOne() throws {
        for place in [KeyboardPlace.page, .elsewhere, .fullScreenPage] {
            var router = ShortcutRouter()
            #expect(router.route(try entry("t"), press: press(isRepeat: true), keyboard: place) == .drop)
            #expect(router.route(try entry("n", [.command, .shift]), press: press(isRepeat: true), keyboard: place) == .drop)
        }
        var router = ShortcutRouter()
        #expect(router.route(try entry("w"), press: press(isRepeat: true), keyboard: .page) == .runMenuItem)
    }

    /// AZERTY types "é" for ⌘2; the key's printed digit still names the tab. A layout whose digit key types another shortcut keeps that one.
    @Test func digitsWorkOnLayoutsThatNeedShiftForThem() {
        #expect(StandardShortcuts.entry(key: "é", modifiers: .command, digit: 2)?.command == .selectTab(2))
        #expect(StandardShortcuts.entry(key: "-", modifiers: .command, digit: 6)?.command == .zoomOut)
        #expect(StandardShortcuts.entry(key: "é", modifiers: [.command, .option], digit: 2) == nil)
        #expect(StandardShortcuts.entry(key: "é", modifiers: .command) == nil)
    }
}

/// Going to a tab on purpose gives its page the keyboard, so the page's shortcuts are the page's; walking the sidebar with the arrows doesn't.
@MainActor
struct TabFocusTests {
    private func makeModel() throws -> (BrowserWindowModel, [UUID]) {
        let (store, _, _) = try makeTempStore()
        let profile = try store.ensureDefaultProfile()
        let home = try #require(try store.workspaces(profileID: profile.id).first)
        let model = try BrowserWindowModel(
            store: store, revision: StoreRevision(), livePages: LivePageRegistry(),
            state: WindowState(profileID: profile.id, workspaceID: home.id, selectedTabID: nil, frame: "", sortIndex: 0)
        )
        for name in ["a", "b", "c"] { model.openTab(url: "https://\(name).example/") }
        return (model, model.tabsInSidebarOrder)
    }

    /// The target asked for by `act`, nil when it asked for nothing.
    private func asked(_ model: BrowserWindowModel, _ act: () -> Void) -> WindowFocusTarget? {
        let before = model.focusRequest
        act()
        return model.focusRequest == before ? nil : model.focusRequest?.target
    }

    @Test func goingToATabFocusesItsPage() throws {
        let (model, ids) = try makeModel()
        #expect(asked(model) { model.clickSidebarRow(.tab(ids[1])) } == .page)
        #expect(asked(model) { model.clickSidebarRow(.tab(ids[1])) } == .page, "clicking the selected tab too")
        #expect(asked(model) { model.selectTab(number: 1) } == .page)
        #expect(asked(model) { model.selectAdjacentTab(1) } == .page)
        #expect(asked(model) { model.closeSelectedTab() } == .page)
        #expect(asked(model) { model.reopenLastClosed() } == .page)
        #expect(asked(model) { model.selectTab(number: 8) } == nil, "past the end")
    }

    @Test func walkingTheSidebarKeepsTheKeyboardThere() throws {
        let (model, ids) = try makeModel()
        model.select(ids[0])
        #expect(asked(model) { model.select(ids[1]) } == nil)
        model.sidebarHighlight = .tab(ids[1])
        #expect(asked(model) { model.closeHighlightedTab() } == nil)
        #expect(asked(model) { model.clickSidebarRow(.folder(UUID())) } == nil)
    }

    /// The History view closes when the user arrows onto a tab, and the list still keeps the keyboard.
    @Test func walkingOutOfHistoryKeepsTheKeyboardInTheList() throws {
        let (model, ids) = try makeModel()
        model.select(ids[0])
        model.showHistory()
        #expect(asked(model) { model.select(ids[1], keepsKeyboard: true) } == nil)
        #expect(!model.isShowingHistory)
        model.showHistory()
        #expect(asked(model) { model.select(ids[0]) } == .page)
    }

    /// A folder clicked earlier stays highlighted while the user works in the page; ⌘W then means the page's tab.
    @Test func closeMeansTheSelectedTabWhileThePageHasTheKeyboard() throws {
        let (model, ids) = try makeModel()
        model.select(ids[0])
        model.sidebarHighlight = .folder(UUID())
        model.closeSelectedTab()
        #expect(model.tabsInSidebarOrder == ids)
        model.closeSelectedTab(pageHasKeyboard: true)
        #expect(model.tabsInSidebarOrder == Array(ids.dropFirst()))
    }

    @MainActor
    private final class Refusing: PageLifecycle {
        var asked: [UUID] = []
        var agreed: [@MainActor () -> Void] = []
        func tabMayClose(_ id: UUID, then proceed: @escaping @MainActor () -> Void) -> Bool { asked.append(id); agreed.append(proceed); return false }
        var askedTogether: @MainActor () -> [UUID] = { [] }
        func tabsMayEnd(_ ids: @escaping @MainActor () -> [UUID], then proceed: @escaping @MainActor () -> Void) { askedTogether = ids; agreed.append(proceed) }
        func tabClosed(_ id: UUID) {}
        func tabUnloaded(_ id: UUID) {}
        func tabDeselected(_ id: UUID) {}
        func tabNavigated(_ id: UUID) {}
        func tabOpenedByUser(_ id: UUID) {}
    }

    /// A page in another workspace asks something: the window goes there. A tab that is gone can't be shown.
    @Test func revealingATabSwitchesToItsWorkspace() throws {
        let (model, ids) = try makeModel()
        let home = model.snapshot.workspace.id
        model.createWorkspace(name: "Other", icon: "", colorHex: "#336699")
        #expect(model.snapshot.workspace.id != home)
        #expect(model.reveal(ids[1], profileID: model.snapshot.profile.id))
        #expect(model.snapshot.workspace.id == home && model.selectedTabID == ids[1])
        #expect(!model.reveal(UUID(), profileID: nil))
    }

    /// A question took the window to another workspace; afterwards it is back where the user was, or as near as what is left allows.
    @Test func theWindowComesBackAfterAQuestion() throws {
        let (model, ids) = try makeModel()
        model.createWorkspace(name: "Other", icon: "", colorHex: "#336699")
        model.openTab(url: "https://other.example/")
        let place = model.place
        #expect(model.reveal(ids[0], profileID: nil))
        #expect(model.place != place)
        model.go(to: place)
        #expect(model.place == place)
        #expect(model.reveal(ids[0], profileID: nil))
        model.deleteWorkspace(place.workspaceID)
        let now = model.place
        model.go(to: place)
        #expect(model.place == now, "that workspace is gone")
        #expect(model.lastError == nil)
    }

    /// Deleting a workspace waits for its pages, and does nothing when one is to stay.
    @Test func deletingAWorkspaceAsksItsPages() throws {
        let (model, ids) = try makeModel()
        let home = model.snapshot.workspace.id
        model.createWorkspace(name: "Other", icon: "", colorHex: "#336699")
        let pages = Refusing()
        model.pages = pages
        model.requestDeleteWorkspace(home)
        #expect(Set(pages.askedTogether()) == Set(ids))
        // A tab opened there while a question waits is asked too.
        model.switchWorkspace(to: home)
        model.openTab(url: "https://later.example/")
        let later = try #require(model.selectedTabID)
        #expect(Set(pages.askedTogether()) == Set(ids + [later]))
        #expect(model.workspaces.contains { $0.id == home })
        pages.agreed[0]()
        #expect(!model.workspaces.contains { $0.id == home })
    }

    /// Every way the user closes a tab asks its page first; the page's own closing (`close`) goes ahead.
    @Test func everyUserCloseAsksThePage() throws {
        let (model, ids) = try makeModel()
        let pages = Refusing()
        model.pages = pages
        model.select(ids[0])
        model.sidebarHighlight = .tab(ids[0])
        #expect(asked(model) { model.closeSelectedTab() } == nil)
        model.closeHighlightedTab()
        model.run(.closeTab, on: .tab(ids[0]))
        _ = model.perform(.action(.closeTab), mode: .currentTab)
        #expect(pages.asked == Array(repeating: ids[0], count: 4))
        #expect(model.tabsInSidebarOrder == ids)
        pages.agreed[0]()
        #expect(!model.tabsInSidebarOrder.contains(ids[0]))
    }

    /// Removing a pinned tab, or sending it back to its pinned page, ends its page too, and does what was asked only once the page agrees.
    @Test func removingAndResettingAPinnedTabAskThePage() throws {
        let (model, ids) = try makeModel()
        model.pin(ids[0], folderID: nil)
        let pages = Refusing()
        model.pages = pages
        model.run(.backToPinnedPage, on: .tab(ids[0]))
        model.run(.removeFromPinned, on: .tab(ids[0]))
        #expect(pages.asked == [ids[0], ids[0]])
        #expect(model.tabsInSidebarOrder.contains(ids[0]))
        pages.agreed[1]()
        #expect(!model.tabsInSidebarOrder.contains(ids[0]))
    }
}
