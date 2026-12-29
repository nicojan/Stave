import Foundation
import Observation

/// Told when a tab's live page should be dropped or paused. The app's page host adopts it; StaveCore never sees WebKit.
@MainActor
public protocol PageLifecycle: AnyObject {
    /// The tab was archived or removed: its page is gone for good.
    func tabClosed(_ id: UUID)
    /// The tab still exists but no window shows it any more: its page can be unloaded.
    func tabUnloaded(_ id: UUID)
    /// This window stopped showing the tab (selection moved on or cleared).
    func tabDeselected(_ id: UUID)
    /// The tab's stored address and history were replaced from outside its page (Back to Pinned Page): a live page must
    /// follow the store instead of writing its old page back.
    func tabNavigated(_ id: UUID)
    /// The user opened the tab just now (⇧⌘T): the next page made for it is user-opened (`PageRequest.openedByUser`), so it can download
    /// without waiting for a click. Told before the tab is selected.
    func tabOpenedByUser(_ id: UUID)
    /// Another window took the tab's live page over ("Bring It Here"): a question the page's old window had up for it is dropped, so a stale
    /// sheet can't act for a page that window no longer shows. Told to the window that took it. Optional: the default does nothing.
    func tabTakenOver(_ id: UUID)
    /// A window closed, and no window shows these tabs of its workspace now: a JavaScript dialog one of them waits on has nobody left to show
    /// it, so it is answered with its safe value. Optional: the default does nothing.
    func tabsLeftWithoutWindow(_ ids: [UUID])
    /// The tab is about to be archived: its page writes any title still waiting (the archive keeps the last title written). Told before the
    /// store closes the tab. Optional: the default does nothing.
    func tabWillClose(_ id: UUID)
    /// The user wants something that ends the tab's page (closing, removing or resetting it). False: the page asks about unsaved work first, and
    /// `proceed` runs if the user agrees. Optional: the default lets it go ahead.
    func tabMayClose(_ id: UUID, then proceed: @escaping @MainActor () -> Void) -> Bool
    /// The same for several tabs that end together (a workspace being deleted): `proceed` runs once, now or when every page agreed; never if one
    /// is to stay. `ids` is read again after each question, since tabs can be opened meanwhile. Optional: the default runs it at once.
    func tabsMayEnd(_ ids: @escaping @MainActor () -> [UUID], then proceed: @escaping @MainActor () -> Void)
}

extension PageLifecycle {
    public func tabTakenOver(_ id: UUID) {}
    public func tabsLeftWithoutWindow(_ ids: [UUID]) {}
    public func tabWillClose(_ id: UUID) {}
    public func tabMayClose(_ id: UUID, then proceed: @escaping @MainActor () -> Void) -> Bool { true }
    public func tabsMayEnd(_ ids: @escaping @MainActor () -> [UUID], then proceed: @escaping @MainActor () -> Void) { proceed() }
}

/// What one browser window shows and does. Views read it and call it; every write goes through `perform(_:)`,
/// so no method throws after `init` and a failure becomes `lastError` text.
@MainActor @Observable
public final class BrowserWindowModel: CommandBarWindow {
    // MARK: - State

    public let windowID: UUID
    public private(set) var snapshot: SidebarSnapshot
    public private(set) var rows: [SidebarRow]
    public private(set) var workspaces: [Workspace]
    public private(set) var profiles: [Profile]
    public private(set) var containers: [Container]
    public private(set) var selectedTabID: UUID?
    public private(set) var lastError: String? {
        didSet { if lastError != nil { lastErrorID += 1 } }
    }
    /// Bumped on every error, even a repeat of the same text, so a dismissed banner shows again for a new occurrence.
    public private(set) var lastErrorID = 0
    /// The highlighted sidebar row, set by the sidebar. A tab row mirrors the selection; a folder row is only highlighted.
    public var sidebarHighlight: SidebarItemID?
    /// -1, 0 or +1: the direction of the last workspace switch, for the slide animation.
    public private(set) var lastSwitchDirection = 0
    public var frame: String
    /// The compact-mode setting as last read; every window re-reads it with the rest of the store when the revision changes.
    public private(set) var isCompact = false
    /// The History view, while it shows in place of the page (decision 9). In memory only: not part of `windowState`.
    public private(set) var history: HistoryBrowser?
    public var isShowingHistory: Bool { history != nil }
    /// Where the keyboard should go next: the History view's search field when ⌘Y shows it, the page when the view closes. Nil until the
    /// first request. The controller and views honour it; the serial makes each request new.
    public private(set) var focusRequest: WindowFocusRequest?
    @ObservationIgnored private var focusSerial = 0
    /// The tab this window was last on in each workspace (`BrowserWindowModel+LastTab`). In memory only.
    @ObservationIgnored var lastTabs: [UUID: UUID] = [:]
    /// Set by the app: removes website data for Clear History's "Also remove cookies and website data".
    @ObservationIgnored public weak var websiteData: WebsiteDataRemoving?
    /// The saved site icons, emptied when all history is cleared. Nil when there is no icon cache.
    @ObservationIgnored public weak var siteIcons: SiteIconRemoving?
    /// The app's downloads list: Clear History removes the profile's ended rows from the store, and the open list follows.
    @ObservationIgnored public weak var downloads: DownloadList?

    /// The page host, told about closed, unloaded and deselected tabs. Weak: the app owns both.
    @ObservationIgnored public weak var pages: PageLifecycle?
    /// Set by the app: opens an address from the command bar in the tab's live page (judged as typed) and moves focus into it. Returns false
    /// when the tab has no page to take it, and the address is stored instead. A new tab from the command bar is stored with its address and
    /// then handed here too, so the page that loads it is a typed navigation.
    @ObservationIgnored public var loadTyped: ((_ tabID: UUID, _ url: String) -> Bool)?

    @ObservationIgnored let store: OrganizationStore
    @ObservationIgnored private let revision: StoreRevision
    @ObservationIgnored let livePages: LivePageRegistry
    @ObservationIgnored private let base: WindowState
    @ObservationIgnored private var profileID: UUID
    @ObservationIgnored private var workspaceID: UUID
    /// Whether a tab still exists. Injectable so a test can make it fail while the sidebar read succeeds.
    @ObservationIgnored var readTabExists: (UUID) throws -> Bool
    /// The IDs of a workspace's pinned and regular tabs, which its deletion archives. Injectable so a test can make it fail.
    @ObservationIgnored var readWorkspaceTabIDs: (UUID) throws -> [UUID]

    /// Where the selected tab's live page is shown; nil with no selection. Read from the registry, which owns the answer.
    public var placement: LivePlacement? { selectedTabID.map { livePages.placement(of: $0, in: windowID) } }

    public var selectedTab: Tab? { selectedTabID.flatMap { id in Self.allTabs(in: snapshot).first { $0.id == id } } }

    public var windowState: WindowState {
        WindowState(
            id: windowID, profileID: snapshot.profile.id, workspaceID: snapshot.workspace.id,
            selectedTabID: selectedTabID, frame: frame, sortIndex: base.sortIndex, modifiedAt: base.modifiedAt
        )
    }

    // MARK: - Loading

    public init(store: OrganizationStore, revision: StoreRevision, livePages: LivePageRegistry, state: WindowState) throws {
        let loaded = try Self.read(store, profileID: state.profileID, workspaceID: state.workspaceID)
        self.store = store; self.revision = revision; self.livePages = livePages; self.base = state
        readTabExists = { try store.tabExists($0) }
        readWorkspaceTabIDs = { id in
            let workspace = try store.sidebarSnapshot(workspaceID: id)
            return (Self.pinnedTabs(workspace.pinned) + workspace.regular).map(\.id)
        }
        windowID = state.id; frame = state.frame
        snapshot = loaded.snapshot; rows = loaded.rows; workspaces = loaded.workspaces
        profiles = loaded.profiles; containers = loaded.containers
        profileID = loaded.snapshot.profile.id; workspaceID = loaded.snapshot.workspace.id
        isCompact = (try? store.setting(SettingKeys.compactMode)) ?? SettingKeys.compactMode.defaultValue
        selectedTabID = Self.allTabs(in: loaded.snapshot).contains { $0.id == state.selectedTabID } ? state.selectedTabID : nil
        if let selectedTabID { livePages.show(selectedTabID, in: windowID) }
        let listedID = windowID
        livePages.setListing(for: listedID) { [weak self] in
            self.map { Set(Self.allTabs(in: $0.snapshot).map(\.id)) } ?? []
        }
    }

    /// Re-reads the store. A missing workspace falls back to the profile's first, a missing profile to the first profile.
    /// A selected tab that is gone clears the selection and releases this window's claim. A failed read keeps the old snapshot and shows
    /// the failure; so does a failed check of whether a vanished tab still exists, which clears the selection without a deselect.
    public func reload() {
        do {
            let loaded = try Self.read(store, profileID: profileID, workspaceID: workspaceID)
            snapshot = loaded.snapshot; rows = loaded.rows; workspaces = loaded.workspaces
            profiles = loaded.profiles; containers = loaded.containers
            profileID = loaded.snapshot.profile.id; workspaceID = loaded.snapshot.workspace.id
            if let compact = try? store.setting(SettingKeys.compactMode), compact != isCompact { isCompact = compact }
        } catch {
            lastError = StoreErrorText.message(for: error)
            return
        }
        if let id = selectedTabID, !Self.allTabs(in: snapshot).contains(where: { $0.id == id }) {
            // Gone from this window's rows. A tab that still exists was moved away (its page survives), so this window reports it deselected;
            // an archived or removed tab is covered by `tabClosed` instead.
            let stillExists: Bool
            do {
                stillExists = try readTabExists(id)
            } catch {
                lastError = StoreErrorText.message(for: error)
                stillExists = false
            }
            clearSelection(reportDeselect: stillExists)
        }
        dropStaleHighlight()
    }

    /// A highlight whose row is gone (deleted folder, other workspace) would silence ⌘W and ⌫, so it falls back to the selection.
    /// An Essential has no row, so the selected tab's own id is a valid highlight too.
    private func dropStaleHighlight() {
        guard let highlight = sidebarHighlight, !rows.contains(where: { $0.id == highlight }) else { return }
        if case .tab(let id) = highlight, id == selectedTabID { return }
        sidebarHighlight = selectedTabID.map { .tab($0) }
    }

    private struct Loaded {
        var snapshot: SidebarSnapshot
        var rows: [SidebarRow]
        var workspaces: [Workspace]
        var profiles: [Profile]
        var containers: [Container]
    }

    private static func read(_ store: OrganizationStore, profileID: UUID, workspaceID: UUID) throws -> Loaded {
        let profiles = try store.profiles()
        guard let profile = profiles.first(where: { $0.id == profileID }) ?? profiles.first else { throw StoreError.notFound }
        let workspaces = try store.workspaces(profileID: profile.id)
        guard let workspace = workspaces.first(where: { $0.id == workspaceID }) ?? workspaces.first else { throw StoreError.notFound }
        let snapshot = try store.sidebarSnapshot(workspaceID: workspace.id)
        let containers = try store.containers(profileID: profile.id)
        return Loaded(
            snapshot: snapshot, rows: SidebarRows.build(snapshot, containers: containers),
            workspaces: workspaces, profiles: profiles, containers: containers
        )
    }

    static func allTabs(in snapshot: SidebarSnapshot) -> [Tab] {
        snapshot.essentials + pinnedTabs(snapshot.pinned) + snapshot.regular
    }

    static func pinnedTabs(_ items: [PinnedItem]) -> [Tab] {
        items.flatMap { item -> [Tab] in
            switch item {
            case .tab(let tab): [tab]
            case .folder(_, let children): pinnedTabs(children)
            }
        }
    }

    // MARK: - Writes

    /// View ▸ Compact Mode and the command bar's action: flips the setting through the write path, so every window re-reads.
    public func toggleCompactMode() {
        perform { try store.setSetting(SettingKeys.compactMode, !(try store.setting(SettingKeys.compactMode))) }
    }

    /// The one door for writes. Success: clear the error, bump the shared revision, re-read. Failure: show the message, re-read.
    @discardableResult
    private func perform<T>(_ work: () throws -> T) -> T? {
        do {
            let result = try work()
            lastError = nil
            revision.bump()
            reload()
            return result
        } catch {
            let message = StoreErrorText.message(for: error)
            reload()
            lastError = message // a failed re-read must not hide the write's message
            return nil
        }
    }

    // MARK: - Selection

    /// Selects the tab, marks it active and claims its live page. `nil` clears the selection and releases the claim.
    /// `keepsKeyboard`: the user is walking along the sidebar with the arrows, which must keep the keyboard, also when the History view closes.
    public func select(_ tabID: UUID?, keepsKeyboard: Bool = false) {
        guard let tabID else { clearSelection(); return }
        hideHistory(focusPage: !keepsKeyboard) // even the tab already selected: clicking it returns to its page
        guard Self.allTabs(in: snapshot).contains(where: { $0.id == tabID }) else {
            lastError = StoreErrorText.message(for: StoreError.notFound)
            return
        }
        if tabID == selectedTabID { return }
        let previous = selectedTabID
        selectedTabID = tabID
        livePages.show(tabID, in: windowID)
        if let previous { pages?.tabDeselected(previous) }
        // The tab just left counts as viewed until now (idle archiving, decision 34); it may be gone already, which `markSelected` skips. The old tab is stamped first, in the same write.
        // A failed stamp is only logged: the selection stands, and the tab merely looks idle sooner.
        do {
            try store.markSelected(tabID, leaving: previous)
            lastError = nil
            revision.bump()
        } catch {
            NSLog("Stave: could not stamp the tab selection: \(error)")
        }
        reload()
        rememberTab()
    }

    /// Stamps the tab a window stops showing. Best effort: a failed stamp only makes the tab look idle sooner, and never blocks leaving it.
    private func stampLeft(_ tabID: UUID) {
        do { try store.markLeft(tabIDs: [tabID]) } catch { NSLog("Stave: could not stamp a tab as left: \(error)") }
    }

    /// Stamps the selected tab as viewed now; a window closing does this (the saved window set stamps the open windows' tabs itself).
    public func markSelectedTabLeft() {
        if let selectedTabID { stampLeft(selectedTabID) }
    }

    /// A click on a sidebar row. The list selects through `sidebarHighlight`, whose change never fires for the row already highlighted, so
    /// the sidebar also reports each click here: a tab row is selected, which closes the History view even for the selected tab. A folder
    /// row only opens or closes, so the view stays.
    public func clickSidebarRow(_ item: SidebarItemID) {
        guard case .tab(let id) = item else { return }
        selectForUse(id)
    }

    /// Selects a tab the user went to on purpose (a click, ⌘1–9, ⌃Tab, ⇧⌘T) and gives its page the keyboard, as every browser does. Without
    /// that, a key meant for the page (⌘[ in Google Docs) would be Stave's. Arrow keys in the sidebar go through `select`, so the list keeps
    /// the keyboard while the user walks along it.
    func selectForUse(_ id: UUID) {
        select(id)
        if selectedTabID == id { requestFocus(.page) }
    }

    /// Takes the selected tab's live page from the window that shows it.
    public func bringSelectedHere() {
        guard let id = selectedTabID else { return }
        let previous = livePages.owner(of: id)
        livePages.bringHere(id, to: windowID)
        requestFocus(.page)
        // Told only when the page really changed windows, so a question the old window had up for it can be dropped (decision 22).
        if let previous, previous != windowID { pages?.tabTakenOver(id) }
    }

    /// `reportDeselect` is false only for a tab that no longer exists; its close is reported instead.
    private func clearSelection(reportDeselect: Bool = true) {
        guard let previous = selectedTabID else { return }
        selectedTabID = nil
        livePages.release(windowID: windowID)
        stampLeft(previous)
        if reportDeselect { pages?.tabDeselected(previous) }
    }

    // MARK: - Workspaces and profiles

    public func switchWorkspace(to id: UUID) { switchWorkspace(to: id, selectsLastTab: true) }

    /// `selectsLastTab` false: the caller selects a tab of its own there.
    public func switchWorkspace(to id: UUID, selectsLastTab: Bool) {
        if id == snapshot.workspace.id { return }
        guard let target = workspaces.firstIndex(where: { $0.id == id }) else {
            lastError = StoreErrorText.message(for: StoreError.notFound)
            return
        }
        hideHistory()
        rememberTab()
        aim(at: target)
        dropSelectionUnlessEssential()
        reload()
        if selectsLastTab { selectLastTab() }
    }

    /// Points the window at `workspaces[index]` for the next `reload()`, and sets the slide direction. The selection is the caller's.
    private func aim(at index: Int) {
        let current = workspaces.firstIndex { $0.id == snapshot.workspace.id } ?? index
        lastSwitchDirection = index > current ? 1 : (index < current ? -1 : 0)
        workspaceID = workspaces[index].id
    }

    /// 1-based. A number with no workspace does nothing. `number >= 1` is checked first so `Int.min` can't overflow.
    public func switchWorkspace(number: Int) {
        guard number >= 1, workspaces.indices.contains(number - 1) else { return }
        switchWorkspace(to: workspaces[number - 1].id)
    }

    /// Moves by `offset` workspaces without wrapping; past either end does nothing.
    public func switchWorkspace(offset: Int) {
        guard let current = workspaces.firstIndex(where: { $0.id == snapshot.workspace.id }),
              workspaces.indices.contains(current + offset) else { return }
        switchWorkspace(to: workspaces[current + offset].id)
    }

    public func switchProfile(to id: UUID) { switchProfile(to: id, selectsLastTab: true) }

    func switchProfile(to id: UUID, selectsLastTab: Bool) {
        if id == snapshot.profile.id { return }
        guard profiles.contains(where: { $0.id == id }) else {
            lastError = StoreErrorText.message(for: StoreError.notFound)
            return
        }
        rememberTab()
        lastSwitchDirection = 0
        hideHistory() // history is per profile
        profileID = id // the old workspace is not in the new profile, so `reload()` lands on its first workspace
        dropSelectionUnlessEssential()
        reload()
        if selectsLastTab { selectLastTab() }
    }

    /// Essentials are profile-wide, so only an Essential stays selected across a switch. `reload()` drops it if the profile changed.
    private func dropSelectionUnlessEssential() {
        let keepsSelection = selectedTabID.map { id in snapshot.essentials.contains { $0.id == id } } ?? false
        if !keepsSelection { clearSelection() }
    }

    public func createWorkspace(name: String, icon: String, colorHex: String) {
        guard let created = perform({ try store.createWorkspace(profileID: snapshot.profile.id, name: name, icon: icon, colorHex: colorHex) }) else { return }
        switchWorkspace(to: created.id)
    }

    public func updateWorkspace(_ id: UUID, name: String, icon: String, colorHex: String) {
        perform { try store.updateWorkspace(id, name: name, icon: icon, colorHex: colorHex) }
    }

    /// Deleting the current workspace moves the window to its neighbour (next, else previous), only once the delete has succeeded: a
    /// refused delete leaves the window, and its selection, where they were. The tabs it archives are read first, so each one's page hears
    /// `tabGone`; when that read fails, the failure shows and nothing is deleted or switched.
    public func deleteWorkspace(_ id: UUID) {
        let archivedIDs: [UUID]
        do {
            archivedIDs = try readWorkspaceTabIDs(id)
        } catch {
            // As `perform` does with a failed write: re-read (the workspace may be gone already), then show this failure.
            let message = StoreErrorText.message(for: error)
            reload()
            lastError = message
            return
        }
        for tabID in archivedIDs { pages?.tabWillClose(tabID) }
        let neighbour = id == snapshot.workspace.id ? neighbourIndex(ofWorkspace: id) : nil
        let deleted: Void? = perform {
            try store.deleteWorkspace(id)
            // Inside the write's success path, so `perform`'s re-read lands on the neighbour.
            if let neighbour {
                aim(at: neighbour)
                dropSelectionUnlessEssential()
            }
        }
        guard deleted != nil else { return }
        for id in archivedIDs { tabGone(id) }
        if neighbour != nil { selectLastTab() }
    }

    /// The index of the workspace after `id`, else the one before; nil when `id` is alone or unknown.
    private func neighbourIndex(ofWorkspace id: UUID) -> Int? {
        guard let index = workspaces.firstIndex(where: { $0.id == id }) else { return nil }
        if workspaces.indices.contains(index + 1) { return index + 1 }
        return index > 0 ? index - 1 : nil
    }

    public func moveWorkspace(_ id: UUID, after previousID: UUID?) {
        perform { try store.moveWorkspace(id, after: previousID) }
    }

    public func createProfile(name: String) {
        guard let created = perform({ try store.createProfile(name: name) }) else { return }
        switchProfile(to: created.id)
    }

    // MARK: - Tabs

    /// Opens a tab at the edge the `newTabEdge` setting names, in this workspace, and selects it. Nil when the store refused it.
    @discardableResult
    public func openTab(url: String, origin: NewTabOrigin = .commandBar, containerID: UUID? = nil) -> UUID? {
        guard let created = createTab(url: url, origin: origin, containerID: containerID) else { return nil }
        select(created.id)
        return created.id
    }

    /// A link that opens a new tab (target=_blank, window.open, middle-click). It lands by the opener's placement rule and is selected only
    /// when `select` is true, and it keeps the opener's container: the page WebKit makes for it shares the opener's data store, so the stored
    /// tab must too. Nil when the opener is gone.
    @discardableResult
    /// `namesSite` false: another page's script can draw in the tab before it loads, so its row says "New Tab", not the site it is meant for,
    /// until its own page reports a title or address.
    public func openLinkedTab(url: String, opener: UUID, select shouldSelect: Bool, namesSite: Bool = true) -> UUID? {
        guard let openerTab = Self.allTabs(in: snapshot).first(where: { $0.id == opener }),
              let created = createTab(
                  url: url, title: namesSite ? "" : DisplayText.newTabTitle, origin: .link(openerTabID: opener), containerID: openerTab.containerID
              ) else { return nil }
        if shouldSelect { select(created.id) }
        return created.id
    }

    private func createTab(url: String, title: String = "", origin: NewTabOrigin, containerID: UUID?) -> Tab? {
        perform {
            try store.openTab(
                url: url, title: title, workspaceID: snapshot.workspace.id, origin: origin,
                containerID: containerID, edge: try store.setting(SettingKeys.newTabEdge)
            )
        }
    }

    /// Closing the selected tab selects the tab row below it, else the one above, else nothing. An Essential follows grid order instead.
    public func close(_ tabID: UUID) {
        let wasSelected = tabID == selectedTabID
        let next = wasSelected ? neighbour(of: tabID) : nil
        // The archive keeps the title as last written, so a title still waiting in the page is written first (H3).
        pages?.tabWillClose(tabID)
        guard let result = perform({ try store.closeTab(tabID) }) else { return }
        if case .archived = result { tabGone(tabID) }
        if wasSelected { select(next) }
        if case .unloaded = result, livePages.owner(of: tabID) == nil { pages?.tabUnloaded(tabID) }
    }

    /// ⌘W: closes what the highlighted row names; with a folder highlighted it does nothing. While the page has the keyboard the sidebar's
    /// highlight says nothing about what the user means, so it closes the selected tab.
    public func closeSelectedTab(pageHasKeyboard: Bool = false) {
        let highlighted = SidebarKeys.closeShortcutTarget(highlight: sidebarHighlight, selected: selectedTabID)
        guard let id = pageHasKeyboard ? selectedTabID : highlighted else { return }
        guard requestClose(id) else { return }
        if selectedTabID != nil { requestFocus(.page) } // the next tab's page, as in every browser; ⌫ in the list leaves the list its keyboard
    }

    /// ⌫: closes the highlighted tab row; with a folder or nothing highlighted it does nothing.
    public func closeHighlightedTab() {
        guard let id = SidebarKeys.deleteKeyTarget(highlight: sidebarHighlight) else { return }
        requestClose(id)
    }

    /// Runs a sidebar action on a tab or folder. Returns false for the actions that need a name first (`needsTitle`), which the view runs itself.
    @discardableResult
    public func run(_ action: SidebarAction, on item: SidebarItemID) -> Bool {
        switch (action, item) {
        case (.pin, .tab(let id)): pin(id, folderID: nil)
        case (.unpin, .tab(let id)): unpin(id)
        case (.addToEssentials, .tab(let id)): makeEssential(id)
        case (.backToPinnedPage, .tab(let id)): whenPageAgrees(id) { $0.resetPinned(id) }
        case (.closeTab, .tab(let id)): requestClose(id)
        case (.removeFromPinned, .tab(let id)): whenPageAgrees(id) { model in model.remove(id) { model.removePinned($0) } }
        case (.removeFromEssentials, .tab(let id)): whenPageAgrees(id) { model in model.remove(id) { model.removeEssential($0) } }
        case (.moveUp, _), (.moveLeft, _): move(item, by: -1)
        case (.moveDown, _), (.moveRight, _): move(item, by: 1)
        case (.deleteFolder, .folder(let id)): deleteFolder(id)
        default: return false
        }
        return true
    }

    /// Finishes a folder action that asked for a name: New Folder at the top, New Folder Inside the folder `item` names, or Rename it.
    /// A blank rename changes nothing.
    public func run(_ action: SidebarAction, on item: SidebarItemID?, typed: String) {
        guard action.needsTitle, let title = SidebarMenus.folderTitle(typed: typed, action: action) else { return }
        switch (action, item) {
        case (.newFolder, _): createFolder(title: title, parentID: nil)
        case (.newFolderInside, .folder(let id)?): createFolder(title: title, parentID: id)
        case (.renameFolder, .folder(let id)?): renameFolder(id, to: title)
        default: break
        }
    }

    /// Removing the selected tab follows the same selection rule as closing it.
    private func remove(_ id: UUID, using removal: (UUID) -> Void) {
        let wasSelected = id == selectedTabID
        let next = wasSelected ? neighbour(of: id) : nil
        removal(id)
        if wasSelected, !Self.allTabs(in: snapshot).contains(where: { $0.id == id }) { select(next) }
    }

    private func neighbour(of tabID: UUID) -> UUID? {
        let essentialIDs = snapshot.essentials.map(\.id)
        let ids = essentialIDs.contains(tabID) ? essentialIDs : rows.compactMap { row -> UUID? in
            if case .tab(let id) = row.id { id } else { nil }
        }
        guard let index = ids.firstIndex(of: tabID) else { return nil }
        if ids.indices.contains(index + 1) { return ids[index + 1] }
        return index > 0 ? ids[index - 1] : nil
    }

    public func pin(_ tabID: UUID, folderID: UUID?) { perform { try store.pinTab(tabID, folderID: folderID) } }
    public func unpin(_ tabID: UUID) { perform { try store.unpinTab(tabID) } }
    public func makeEssential(_ tabID: UUID) { perform { try store.makeEssential(tabID) } }
    public func removeEssential(_ tabID: UUID) {
        pages?.tabWillClose(tabID)
        if perform({ try store.removeEssential(tabID) }) != nil { tabGone(tabID) }
    }
    public func removePinned(_ tabID: UUID) {
        pages?.tabWillClose(tabID)
        if perform({ try store.removePinnedTab(tabID) }) != nil { tabGone(tabID) }
    }

    /// The tab was archived or removed: drop its claims and tell the page host.
    private func tabGone(_ id: UUID) {
        livePages.tabRemoved(id)
        pages?.tabClosed(id)
    }
    /// Back to Pinned Page: the store takes the pinned address and drops the history; a live page then reloads from the store.
    public func resetPinned(_ tabID: UUID) {
        if perform({ try store.resetPinnedTab(tabID) }) != nil { pages?.tabNavigated(tabID) }
    }

    // MARK: - Moving

    /// Writes a planned move. The tab or folder keeps its identity, so selection and highlight survive. The selected tab moved to another
    /// workspace takes the window with it (decision 30): the window switches there and the tab stays selected, its page untouched. Any other
    /// tab that leaves this workspace simply goes, and the window stays.
    public func apply(_ move: SidebarMove) {
        perform {
            switch move {
            case .tab(let id, let workspaceID, let section, let folderID, let after):
                try store.moveTab(id, toWorkspace: workspaceID, section: section, folderID: folderID, after: after)
                // Inside the write's success path, so `perform`'s re-read lands on the target with the tab still selected.
                if id == selectedTabID, let workspaceID, workspaceID != snapshot.workspace.id,
                   let target = workspaces.firstIndex(where: { $0.id == workspaceID }) {
                    aim(at: target)
                }
            case .folder(let id, let parentID, let after):
                try store.moveFolder(id, toParent: parentID, after: after)
            }
        }
        rememberTab()
    }

    /// What dropping `item` on `target` would do in this window, nil for a refused drop. The views draw an indicator only for a non-nil answer.
    public func plannedMove(dragging item: SidebarItemID, onto target: SidebarDropTarget) -> SidebarMove? {
        SidebarDropPlanner.move(dragging: item, onto: target, snapshot: snapshot, pinnedTail: { [store] id in
            (try? store.sidebarSnapshot(workspaceID: id)).flatMap { SidebarDropPlanner.pinnedRootTail(of: $0) }
        })
    }

    /// Drops `item` on `target`. Returns false (and writes nothing) for a refused drop.
    @discardableResult
    public func drop(_ item: SidebarItemID, onto target: SidebarDropTarget) -> Bool {
        guard let move = plannedMove(dragging: item, onto: target) else { return false }
        apply(move)
        return true
    }

    /// Tab ▸ Move to Workspace and the row's Move to Workspace submenu: exactly the drop on that workspace's icon, so it refuses what the
    /// drop refuses (and returns false, writing nothing).
    @discardableResult
    public func run(_ target: TabMoveTarget, on item: SidebarItemID) -> Bool {
        drop(item, onto: .workspace(target.workspaceID))
    }

    /// The Move to Workspace targets the menus offer for `item` in this window: none where the drop would refuse.
    public func moveTargets(for item: SidebarItemID?) -> [TabMoveTarget] {
        SidebarMenus.moveTargets(highlight: item, snapshot: snapshot, workspaces: workspaces)
    }

    /// One step up (-1) or down (+1) in the item's own list; nothing at either end.
    public func move(_ item: SidebarItemID, by delta: Int) {
        guard let move = SidebarDropPlanner.keyboardMove(item, by: delta, snapshot: snapshot) else { return }
        apply(move)
    }

    /// ⌥⌘↑ / ⌥⌘↓: moves the highlighted row. With nothing highlighted it does nothing (the selection is not a fallback).
    public func moveHighlighted(by delta: Int) {
        guard let item = sidebarHighlight else { return }
        move(item, by: delta)
    }

    /// Whether a workspace button dragged onto `target`'s `side` would move, for the switcher's insertion line.
    public func plannedWorkspaceMove(dragging id: UUID, onto target: UUID, side: DropPosition) -> (id: UUID, after: UUID?)? {
        SidebarDropPlanner.workspaceMove(dragging: id, onto: target, side: side, workspaces: workspaces)
    }

    /// Drops a dragged workspace button between buttons. Returns false (and writes nothing) for a refused drop.
    @discardableResult
    public func dropWorkspace(_ id: UUID, onto target: UUID, side: DropPosition) -> Bool {
        guard let move = plannedWorkspaceMove(dragging: id, onto: target, side: side) else { return false }
        moveWorkspace(move.id, after: move.after)
        return true
    }

    // MARK: - Folders

    public func createFolder(title: String, parentID: UUID?) {
        perform { try store.createFolder(workspaceID: snapshot.workspace.id, parentFolderID: parentID, title: title) }
    }

    public func renameFolder(_ id: UUID, to title: String) { perform { try store.renameFolder(id, to: title) } }
    public func setFolderOpen(_ id: UUID, _ isOpen: Bool) { perform { try store.setFolderOpen(id, isOpen) } }
    public func deleteFolder(_ id: UUID) { perform { try store.deleteFolder(id) } }

    // MARK: - Archive and closing

    public func archivedTabs() -> [ArchivedTab] {
        do {
            return try store.archivedTabs(profileID: snapshot.profile.id)
        } catch {
            lastError = StoreErrorText.message(for: error)
            return []
        }
    }

    /// Restores into this workspace and selects the tab.
    public func restoreArchived(_ id: UUID) {
        restoreArchived(id, openedByUser: false)
        requestFocus(.page)
    }

    /// `openedByUser`: ⇧⌘T. The tab goes back where it stood, and the page host hears it (before the selection makes the page).
    func restoreArchived(_ id: UUID, openedByUser: Bool) {
        guard let tab = perform({ try store.restoreArchivedTab(id, workspaceID: snapshot.workspace.id, atClosedPosition: openedByUser) }) else { return }
        if openedByUser { pages?.tabOpenedByUser(tab.id) }
        select(tab.id)
    }

    // MARK: - Command bar

    /// The profile's candidates plus the actions that apply now: pin, unpin, reset, close and copy only for what is selected, and the content
    /// blocking switch for `pageSite`, the selected live page's site (the app fills it; nil with no page).
    public func commandCandidates(pageSite: PageSite? = nil) -> CommandCandidates {
        var found: CommandCandidates
        do {
            found = try store.commandCandidates(profileID: snapshot.profile.id)
        } catch {
            lastError = StoreErrorText.message(for: error)
            found = CommandCandidates(workspaces: workspaces)
        }
        var actions: [CommandAction] = [.newWorkspace, .newProfile, .newWindow, .toggleCompactMode, .importFromArc, .showArchive]
        if let tab = selectedTab {
            let pinned = Self.pinnedTabs(snapshot.pinned).contains { $0.id == tab.id }
            let essential = snapshot.essentials.contains { $0.id == tab.id }
            if !pinned && !essential { actions.append(.pinTab) }
            if pinned { actions.append(.unpinTab) }
            if tab.isDrifted { actions.append(.resetPinnedTab) }
            actions.append(.closeTab)
            if !tab.url.isEmpty { actions.append(.copyAddress) }
            if CleanLink.cleaned(tab.url) != tab.url { actions.append(.copyCleanAddress) }
        }
        actions += profiles.filter { $0.id != snapshot.profile.id }.map { .switchProfile(id: $0.id, name: $0.name) }
        actions += containers.map { .newTabInContainer(id: $0.id, name: $0.name) }
        if let pageSite { actions.append(.setContentBlocking(on: !pageSite.blockingOn, host: pageSite.host)) }
        found.actions = actions
        found.pageSite = pageSite
        return found
    }

    /// Runs the chosen row. Writes go through the same private door as every other method; what needs UI comes back as an outcome.
    /// `target` is the tab a `.currentTab` address change applies to (the bar captures it when it opens); with no target it is the selected tab.
    /// A target that no longer exists gets a new tab instead.
    public func perform(_ result: CommandResult, mode: CommandBarMode, target: UUID? = nil) -> CommandOutcome {
        if case .action = result {} else { hideHistory() } // a page, tab or workspace takes the content area back
        switch result {
        case .history(let visit): open(url: visit.url, mode: mode, target: target)
        case .open(let url): open(url: url, mode: mode, target: target)
        case .search(let query): return search(query, mode: mode, target: target)
        case .tab(let found):
            if let target = found.workspaceID { switchWorkspace(to: target, selectsLastTab: false) }
            selectForUse(found.tab.id)
        case .archived(let archived):
            restoreArchived(archived.id)
        case .workspace(let workspace): switchWorkspace(to: workspace.id)
        case .action(let action): return run(action)
        }
        return .done
    }

    /// The chosen search engine, nil until one is chosen (or when the setting cannot be read).
    public var searchEngine: SearchEngine? { (try? store.setting(SettingKeys.searchEngine)) ?? nil }

    /// The engine picker's result: saves the engine, then runs the search that was waiting for it. A failed save shows its message and runs nothing.
    public func chooseSearchEngine(_ engine: SearchEngine, thenSearching query: String, mode: CommandBarMode, target: UUID? = nil) {
        guard perform({ try store.setSetting(SettingKeys.searchEngine, engine) }) != nil else { return }
        open(url: engine.searchURL(for: query), mode: mode, target: target)
    }

    private func open(url: String, mode: CommandBarMode, target: UUID?) {
        // A typed `mailto:` or `tel:` goes to the page (which asks) and is never a tab's address: a stored one would only be refused later.
        let isExternal = AddressInput.isExternalLink(url)
        if mode == .currentTab, let id = target ?? selectedTabID, (try? store.tabExists(id)) == true {
            // R1-2: a link for another app aimed at a tab that shows in another window must not be asked there (that window may be hidden):
            // it falls through to a blank tab here. A typed web address keeps going to loadTyped, whose page the other window owns.
            let shownElsewhere = livePages.placement(of: id, in: windowID) != .here
            if !(isExternal && shownElsewhere) {
                // A live page navigates; its commit writes the address (ruling R5), so nothing is stored for a load that fails.
                if loadTyped?(id, url) == true { return }
                if !isExternal {
                    perform { try store.updateNavigation(tabID: id, url: url, title: "", faviconURL: nil, interactionState: nil) }
                    return
                }
            }
        }
        guard let created = createTab(url: isExternal ? "" : url, origin: .commandBar, containerID: nil) else { return }
        select(created.id)
        _ = loadTyped?(created.id, url)
    }

    private func search(_ query: String, mode: CommandBarMode, target: UUID?) -> CommandOutcome {
        let engine: SearchEngine?
        do { engine = try store.setting(SettingKeys.searchEngine) } catch {
            lastError = StoreErrorText.message(for: error)
            return .done
        }
        guard let engine else { return .chooseSearchEngine }
        open(url: engine.searchURL(for: query), mode: mode, target: target)
        return .done
    }

    private func run(_ action: CommandAction) -> CommandOutcome {
        switch action {
        case .newWorkspace: return .newWorkspace
        case .newProfile: return .newProfile
        case .newWindow: return .newWindow
        case .importFromArc: return .showArcImport
        case .showArchive: return .showArchive
        case .toggleCompactMode: toggleCompactMode()
        case .closeTab: if let id = selectedTabID { requestClose(id) }
        case .pinTab: if let id = selectedTabID { pin(id, folderID: nil) }
        case .unpinTab: if let id = selectedTabID { unpin(id) }
        case .resetPinnedTab: if let id = selectedTabID { whenPageAgrees(id) { $0.resetPinned(id) } }
        case .copyAddress: if let tab = selectedTab, !tab.url.isEmpty { return .copy(tab.url) }
        case .copyCleanAddress: if let tab = selectedTab, !tab.url.isEmpty { return .copy(CleanLink.cleaned(tab.url)) }
        case .switchProfile(let id, _): switchProfile(to: id)
        case .newTabInContainer(let id, _): openTab(url: "", containerID: id)
        case .setContentBlocking(let on, _): return .setContentBlocking(on: on)
        }
        return .done
    }

    // MARK: - History

    /// History ▸ Show All History (⌘Y): shows the History view in place of the page, or returns to the page when it shows.
    public func toggleHistory() {
        if isShowingHistory { hideHistory() } else { showHistory() }
    }

    /// Shows the view and asks for its search field, whatever held the focus before.
    public func showHistory() {
        guard history == nil else { return }
        history = HistoryBrowser(store: store, profileID: snapshot.profile.id)
        requestFocus(.historySearch)
    }

    /// Leaves the view and gives the keyboard back to the page, as Safari does. Nothing showing: nothing changes.
    public func hideHistory() { hideHistory(focusPage: true) }

    private func hideHistory(focusPage: Bool) {
        guard history != nil else { return }
        history = nil
        if focusPage { requestFocus(.page) }
    }

    func requestFocus(_ target: WindowFocusTarget) {
        focusSerial += 1
        focusRequest = WindowFocusRequest(target: target, serial: focusSerial)
    }

    /// Return or double-click in the History view: leaves the view and opens the visit in the selected tab (a new tab with none), through
    /// the typed path, so the navigation policy judges it and the user opened it.
    public func openVisit(_ visit: HistoryVisit) {
        hideHistory()
        open(url: visit.url, mode: .currentTab, target: nil)
    }

    /// History ▸ Clear History…: removes this profile's visits in `range` (history rows only) off the main thread, then refreshes the History
    /// view if it shows. With `alsoWebsiteData`, it also removes the website data modified in the range from every persistent store of the
    /// profile (its own and its containers'; never another profile's, never a private session's). Each failure is logged and shown.
    public func clearHistory(_ range: HistoryClearRange, alsoWebsiteData: Bool, now: Date = Date(), calendar: Calendar = .current) async {
        let store = store
        let profileID = snapshot.profile.id
        let since = range.since(now: now, calendar: calendar)
        var historyCleared = false
        var iconsFailed = false
        let cleared = await Task.detached { Result { try store.clearHistory(profileID: profileID, since: since) } }.value
        switch cleared {
        case .success:
            historyCleared = true
            lastError = nil
            downloads?.forgetEnded(owner: .profile(profileID), since: since)
            if range == .all { iconsFailed = await !removeSiteIcons() }
        case .failure(let error):
            NSLog("Stave: could not clear history: \(error)")
            lastError = StoreErrorText.message(for: error)
        }
        history?.reload()
        guard alsoWebsiteData else { return }
        await removeWebsiteData(profileID: profileID, since: since ?? .distantPast, historyCleared: historyCleared, iconsFailed: iconsFailed)
    }

    /// The icons show which sites had tabs. They carry no visit date and aren't kept per profile, so they go only with all history, and all
    /// at once; open tabs ask for theirs again.
    /// False when some are still there.
    private func removeSiteIcons() async -> Bool {
        do {
            try await siteIcons?.removeAllSiteIcons()
            return true
        } catch {
            NSLog("Stave: could not remove the site icons while clearing history: \(error)")
            lastError = HistoryText.siteIconsNotRemoved
            return false
        }
    }

    private func removeWebsiteData(profileID: UUID, since: Date, historyCleared: Bool, iconsFailed: Bool) async {
        let store = store
        do {
            guard let remover = websiteData else { throw StoreError.notFound }
            let storeIDs = try await Task.detached { try store.websiteDataStoreIDs(profileID: profileID) }.value
            try await remover.removeWebsiteData(storeIDs: storeIDs, since: since)
        } catch {
            NSLog("Stave: could not remove website data while clearing history: \(error)")
            lastError = switch (historyCleared, iconsFailed) {
            case (false, _): HistoryText.historyAndWebsiteDataNotRemoved
            case (true, true): HistoryText.siteIconsAndWebsiteDataNotRemoved
            case (true, false): HistoryText.websiteDataNotRemoved
            }
        }
    }

    public func windowWillClose() {
        markSelectedTabLeft() // closing the window leaves its selected tab
        livePages.windowClosed(windowID)
        // R1-3: only tabs no open window lists (an Essential or a shared workspace's tab stays waiting for the window that still lists it).
        let listed = livePages.listedTabs()
        let unshown = Self.allTabs(in: snapshot).map(\.id).filter { livePages.owner(of: $0) == nil && !listed.contains($0) }
        if !unshown.isEmpty { pages?.tabsLeftWithoutWindow(unshown) }
    }
}
