import Foundation

/// Coming back to a workspace shows the tab the user was on there, as in Arc and Zen, instead of an empty page area.
extension BrowserWindowModel {
    /// Notes the selected tab as the shown workspace's: whenever one is selected or takes the window along, and before the window leaves. An Essential belongs to every workspace and is no one's.
    func rememberTab() {
        guard let id = selectedTabID, !snapshot.essentials.contains(where: { $0.id == id }) else { return }
        lastTabs[snapshot.workspace.id] = id
    }

    /// Selects the shown workspace's last tab when nothing is selected: the one this window left there, else (first visit since launch) the one
    /// viewed most recently. A tab on screen in another window is passed over, so switching never takes a page from it.
    func selectLastTab() {
        guard selectedTabID == nil else { return }
        let tabs = (Self.pinnedTabs(snapshot.pinned) + snapshot.regular).filter { livePages.placement(of: $0.id, in: windowID) == .here }
        let last = tabs.first { $0.id == lastTabs[snapshot.workspace.id] } ?? tabs.max { $0.lastActiveAt < $1.lastActiveAt }
        if let last { selectForUse(last.id) }
    }
}
