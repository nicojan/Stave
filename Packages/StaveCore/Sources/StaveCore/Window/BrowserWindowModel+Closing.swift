import Foundation

extension BrowserWindowModel {
    /// The user closes a tab. Its page may first want to ask about unsaved work ("Leave this page?"); the tab then closes later, when the page
    /// says so (`close`, through the page's own closing). Returns whether it closed now.
    @discardableResult
    public func requestClose(_ id: UUID) -> Bool {
        guard pages?.tabMayClose(id) ?? true else { return false }
        close(id)
        return true
    }
}
