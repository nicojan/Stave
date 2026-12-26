import Foundation
import GRDB
import Testing
@testable import StaveCore

struct PageChromeTextTests {
    @Test func progressValueIsClamped() {
        #expect(PageChromeText.progressValue(-0.2) == "0 percent")
        #expect(PageChromeText.progressValue(0.5) == "50 percent")
        #expect(PageChromeText.progressValue(1.7) == "100 percent")
        #expect(PageChromeText.progressValue(.nan) == "0 percent")
        #expect(PageChromeText.progressValue(.infinity) == "100 percent")
        #expect(PageChromeText.progressValue(-.infinity) == "0 percent")
    }

    @Test func fixedTextsAreTheAgreedWords() {
        #expect(PageChromeText.loadingLabel == "Loading")
        #expect(PageChromeText.noSelection == "No tab selected")
        #expect(PageChromeText.dataNotOpen == "Stave's data is not open.")
        #expect(PageChromeText.sidebarWidth == "Sidebar width")
        #expect(PageChromeText.settingsMenuItem == "Settings…")
        #expect(PageChromeText.sidebarWidthValue(260.7) == "260 points")
    }

    @Test func contentBlockingDisabledOnBlank() {
        #expect(!PageMenuState.contentBlockingEnabled(url: "about:blank"))
        #expect(!PageMenuState.contentBlockingEnabled(url: "ABOUT:BLANK"))
        #expect(!PageMenuState.contentBlockingEnabled(url: ""))
        #expect(!PageMenuState.contentBlockingEnabled(url: "   "))
        #expect(!PageMenuState.contentBlockingEnabled(url: "file:///tmp/a.html"))
        #expect(!PageMenuState.contentBlockingEnabled(url: "data:text/html,x"))
        #expect(!PageMenuState.contentBlockingEnabled(url: "https://"))
        #expect(PageMenuState.contentBlockingEnabled(url: "https://example.com/a"))
        #expect(PageMenuState.contentBlockingEnabled(url: "http://example.org"))
        #expect(PageMenuState.blockingState(url: "about:blank", isOn: true) == nil)
        #expect(PageMenuState.blockingState(url: "https://example.com/", isOn: false) == false)
    }

    @Test func launchAlertsNameTheCause() {
        #expect(StoreErrorText.openFailure(StoreError.newerSchema).message.hasPrefix("This copy of Stave is older"))
        #expect(StoreErrorText.openFailure(StoreError.newerSchema).detail == nil)
        // The alert names the cause of a failed copy, and blames disk space only when the disk was full.
        let causes: [BackupError] = [.diskFull, .folderUnavailable, .checkFailed, .renameFailed, .copyFailed("disk I/O error")]
        let details = causes.map { StoreErrorText.openFailure(StoreError.backupFailed($0)).detail ?? "" }
        #expect(Set(details).count == causes.count)
        #expect(details.map { $0.contains("disk space") } == [true, false, false, false, false])
        #expect(details[4].contains("disk I/O error"))
        #expect(details.allSatisfy { $0.hasSuffix("Your data was not changed.") })
        // Damage found on opening, with no update pending, names the backups too.
        let damaged = StoreErrorText.openFailure(DatabaseError(resultCode: .SQLITE_NOTADB))
        #expect(damaged.message == "Stave could not open its data.")
        #expect(damaged.detail?.contains("Backups folder") == true)
        let other = StoreErrorText.openFailure(CocoaError(.fileNoSuchFile))
        #expect(other.message == "Stave could not open its data.")
        #expect(other.detail?.isEmpty == false)
        #expect(StoreErrorText.unusableLaunchArgument("-StaveArcHome").message == "Stave did not start: -StaveArcHome needs an absolute path.")
    }

    @Test func profileMenuButtonTexts() {
        #expect(WorkspaceMenus.profileMenuHelp(profileName: "Work") == "Profile: Work")
        #expect(WorkspaceMenus.profileMenuLabel(profileName: "Work") == "Profile, Work")
    }

    @Test func moveTargetSymbolIsTheWorkspaceSymbolOrNone() {
        let profile = UUID()
        let symbol = Workspace(profileID: profile, name: "A", icon: "briefcase", colorHex: "#FFFFFF", sortIndex: 0)
        let blank = Workspace(profileID: profile, name: "B", icon: "", colorHex: "#FFFFFF", sortIndex: 1)
        let emoji = Workspace(profileID: profile, name: "C", icon: "🎮", colorHex: "#FFFFFF", sortIndex: 2)
        let all = [symbol, blank, emoji]
        func target(_ w: Workspace) -> TabMoveTarget { TabMoveTarget(workspaceID: w.id, title: SidebarMenus.moveTargetTitle(w.name)) }
        #expect(SidebarMenus.moveTargetSymbol(target(symbol), workspaces: all) == "briefcase")
        #expect(SidebarMenus.moveTargetSymbol(target(blank), workspaces: all) == WorkspaceIcon.fallbackSymbol)
        #expect(SidebarMenus.moveTargetSymbol(target(emoji), workspaces: all) == nil)
        #expect(SidebarMenus.moveTargetSymbol(TabMoveTarget(workspaceID: UUID(), title: "Move to Gone"), workspaces: all) == nil)
    }
}
