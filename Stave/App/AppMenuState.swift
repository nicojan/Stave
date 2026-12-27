import Foundation
import Observation
import StaveCore

/// What the menus and the Settings window read from the app: the Workspaces menu's items for the key browser window, and the ⌃1–9 setting.
/// The app delegate keeps it current; SwiftUI's `.commands` and the Settings scene observe it.
@MainActor @Observable
final class AppMenuState {
    /// True once launch has completed. Until then the app menu's Settings item is Stave's button that records the request; after it, nothing replaces SwiftUI's own Settings item.
    var launchCompleted = false
    var workspaceItems: [WorkspaceSwitchItem] = []
    /// Nil until the store is open.
    var shortcuts: WorkspaceShortcutsSetting?
    /// Nil until the store is open.
    var compactMode: CompactModeSetting?
    /// Nil until the store is open.
    var searchEngine: SearchEngineSetting?
    /// Nil until the store is open.
    var externalLinks: ExternalLinkSetting?
    /// Profiles, containers, websites and General for Settings; nil until the store is open.
    var settings: SettingsModel?
    /// The rolling backups, for Settings ▸ Advanced; nil until the store is open.
    var backups: DatabaseBackups?
    /// Whether macOS opens `http` links with this build; read when Settings appears and when Stave becomes active.
    var isDefaultBrowser = false
    /// The other browsers installed (View ▸ Open in …); looked up when Stave becomes active, never while a menu is evaluated.
    var installedBrowsers: [OpenElsewhereApp] = []
    /// The key browser window's compact state, for the View ▸ Compact Mode checkmark.
    var isCompact = false
    /// Workspaces ▸ Edit / Move / Delete for the key window's current workspace; empty with no browser window key.
    var workspaceActions: [WorkspaceMenuItem] = []
    /// Tab ▸ the actions for the highlighted sidebar row or Essential, then New Folder (`SidebarMenus.menuActions`).
    var tabActions: [SidebarAction] = []
    /// Tab ▸ Move to Workspace for the highlighted tab (`SidebarMenus.moveTargets`), and each target's symbol where its icon is one.
    var moveTargets: [TabMoveTarget] = []
    var moveSymbols: [UUID: String] = [:]
    /// Whether ⌥⌘↑ and ⌥⌘↓ have somewhere to move the highlighted item.
    var canMoveUp = false
    var canMoveDown = false
    /// The key browser window has a sheet up (or about to be), so every command `MenuCommandGate` does not allow then is disabled.
    var isBusy = false
    /// View ▸ Back, Forward, Reload Page and Stop for the key window's shown page.
    var pageMenu = PageMenuState.disabled
    /// Edit ▸ Find for the key window's shown page (`FindMenuState`).
    var findMenu = FindMenuState.disabled
    /// History ▸ Show All History and Clear History…: a free browser window is key (`HistoryText.isShowAllHistoryEnabled`).
    var canShowHistory = false
    /// Nil until the store is open.
    var historyRetention: HistoryRetentionSetting?
    /// Nil until the store is open.
    var downloadRetention: DownloadListRetentionSetting?
    var autoArchive: AutoArchiveSetting?
    /// ⌘1–9, ⌃Tab, ⇧⌘T and ⌥⌘L for the key window (`TabShortcutMenuState`); ⌘D is `pageMenu.canPinSelected`.
    var tabKeys = TabShortcutMenuState.disabled
    /// Tab ▸ Mute Tab or Unmute Tab for the key window's shown page, and whether it can be.
    var tabSound = TabSound.silent
    var canMuteTab = false
    /// Debug ▸ Crash Page Process: a page is shown and WebKit has the method.
    var canCrashPage = false
    func isEnabled(_ command: MenuCommand) -> Bool { MenuCommandGate.isEnabled(command, busy: isBusy) }
}
