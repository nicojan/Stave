/// Choosing Settings while the database is still opening (carried fix 4). As in Chrome, the item stays enabled: choosing it then shows
/// nothing at once, and Settings opens once when launch completes, however many times it was chosen. A failed launch drops the request;
/// the failure alert is what the user sees. After launch the app's menu holds SwiftUI's own Settings item, so `chosen(launchCompleted: true)`
/// is only the safety net for a choice that races the menu's rebuild.
public struct SettingsOpenRequest: Equatable, Sendable {
    public enum Action: Sendable, Equatable { case openNow, wait, none }

    /// Whether Settings was chosen during the open and has not been opened or dropped yet.
    public let isPending: Bool

    public init(isPending: Bool = false) { self.isPending = isPending }

    /// The user chose Settings, while the database was opening or after launch completed.
    public func chosen(launchCompleted: Bool) -> (action: Action, request: SettingsOpenRequest) {
        launchCompleted ? (.openNow, SettingsOpenRequest()) : (.wait, SettingsOpenRequest(isPending: true))
    }

    /// The launch completed: a waiting request opens (once); with nothing waiting, nothing happens.
    public func launchCompleted() -> (action: Action, request: SettingsOpenRequest) {
        isPending ? (.openNow, SettingsOpenRequest()) : (.none, self)
    }

    /// The launch failed: the request is dropped.
    public func launchFailed() -> SettingsOpenRequest { SettingsOpenRequest() }
}
