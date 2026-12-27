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

    /// Whether the tab is one of the shown workspace's, or an Essential of the profile.
    public func holds(_ tabID: UUID) -> Bool { Self.allTabs(in: snapshot).contains { $0.id == tabID } }
}
