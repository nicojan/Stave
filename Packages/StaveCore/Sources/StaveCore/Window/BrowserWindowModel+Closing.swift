import Foundation

extension BrowserWindowModel {
    /// The user closes a tab. Its page may first want to ask about unsaved work ("Leave this page?"); the tab then closes later, if the user
    /// agrees. Returns whether it closed now.
    @discardableResult
    public func requestClose(_ id: UUID) -> Bool {
        // A pinned tab or Essential on screen in another window keeps its page there, so there is nothing to ask about.
        if let owner = livePages.owner(of: id), owner != windowID, !snapshot.regular.contains(where: { $0.id == id }) {
            close(id)
            return true
        }
        return whenPageAgrees(id) { $0.close(id) }
    }

    /// Runs `act`, which ends the tab's page, now or once the page (and the user) agree. Returns whether it ran now.
    @discardableResult
    func whenPageAgrees(_ id: UUID, _ act: @escaping @MainActor (BrowserWindowModel) -> Void) -> Bool {
        let later: @MainActor () -> Void = { [weak self] in if let self { act(self) } }
        guard pages?.tabMayClose(id, then: later) ?? true else { return false }
        act(self)
        return true
    }

    /// The user confirmed deleting a workspace: its live pages may hold unsaved work and are asked first. A workspace whose tabs can't be read
    /// goes on to `deleteWorkspace`, which reports it.
    public func requestDeleteWorkspace(_ id: UUID) {
        let tabs = (try? readWorkspaceTabIDs(id)) ?? []
        guard let pages else { return deleteWorkspace(id) }
        pages.tabsMayEnd(tabs) { [weak self] in self?.deleteWorkspace(id) }
    }

    /// Brings the tab on screen in this window, switching to its profile and workspace when it is elsewhere, so its page's question can be
    /// answered. False when the tab can't be found.
    public func reveal(_ tabID: UUID, profileID tabProfile: UUID?) -> Bool {
        if !holds(tabID) {
            if let tabProfile { switchProfile(to: tabProfile) }
            let found = (try? store.commandCandidates(profileID: snapshot.profile.id))?.tabs.first { $0.tab.id == tabID }
            if let workspace = found?.workspaceID { switchWorkspace(to: workspace) }
        }
        guard holds(tabID) else { return false }
        if selectedTabID != tabID { select(tabID, keepsKeyboard: true) }
        return true
    }

    /// Whether the tab is one of the shown workspace's, or an Essential of the profile.
    public func holds(_ tabID: UUID) -> Bool { Self.allTabs(in: snapshot).contains { $0.id == tabID } }
}
