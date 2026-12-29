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
        guard let pages else { return deleteWorkspace(id) }
        // Read again each time: another window can open a tab in it while a question waits.
        pages.tabsMayEnd({ [weak self] in (try? self?.readWorkspaceTabIDs(id)) ?? [] }) { [weak self] in self?.deleteWorkspace(id) }
    }

    /// Brings the tab on screen in this window, switching to its profile and workspace when it is elsewhere, so its page's question can be
    /// answered. False when the tab can't be found.
    public func reveal(_ tabID: UUID, profileID tabProfile: UUID?) -> Bool {
        if !holds(tabID) {
            if let tabProfile { switchProfile(to: tabProfile, selectsLastTab: false) }
            let found = (try? store.commandCandidates(profileID: snapshot.profile.id))?.tabs.first { $0.tab.id == tabID }
            if let workspace = found?.workspaceID { switchWorkspace(to: workspace, selectsLastTab: false) }
        }
        guard holds(tabID) else { return false }
        if selectedTabID != tabID { select(tabID, keepsKeyboard: true) }
        return true
    }

    /// Where the window is, to come back to after a question took it elsewhere.
    public struct Place: Equatable, Sendable {
        let profileID: UUID
        let workspaceID: UUID
        let tabID: UUID?
    }

    public var place: Place { Place(profileID: snapshot.profile.id, workspaceID: snapshot.workspace.id, tabID: selectedTabID) }

    /// Back to `place`, as far as it still exists.
    public func go(to place: Place) {
        guard place != self.place else { return }
        if profiles.contains(where: { $0.id == place.profileID }) { switchProfile(to: place.profileID, selectsLastTab: false) }
        if workspaces.contains(where: { $0.id == place.workspaceID }) { switchWorkspace(to: place.workspaceID, selectsLastTab: false) }
        if let tab = place.tabID, holds(tab) { select(tab, keepsKeyboard: true) }
    }

    /// Whether the tab is one of the shown workspace's, or an Essential of the profile.
    public func holds(_ tabID: UUID) -> Bool { Self.allTabs(in: snapshot).contains { $0.id == tabID } }
}
