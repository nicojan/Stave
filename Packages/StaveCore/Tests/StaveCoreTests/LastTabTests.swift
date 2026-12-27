import Foundation
import Testing
@testable import StaveCore

/// Switching workspaces comes back to the tab the user was on there.
@MainActor
struct LastTabTests {
    private struct World {
        let store: OrganizationStore
        let clock = TestClock()
        let pages: LivePageRegistry
        let profile: Profile
        let home: Workspace
        let other: Workspace

        @MainActor init() throws {
            pages = LivePageRegistry()
            let clock = clock
            (store, _, _) = try makeTempStore(now: clock.now)
            profile = try store.ensureDefaultProfile()
            home = try #require(try store.workspaces(profileID: profile.id).first)
            other = try store.createWorkspace(profileID: profile.id, name: "Other", icon: "", colorHex: "#FFFFFF")
        }

        @MainActor func window() throws -> BrowserWindowModel {
            try BrowserWindowModel(
                store: store, revision: StoreRevision(), livePages: pages,
                state: WindowState(profileID: profile.id, workspaceID: home.id, selectedTabID: nil, frame: "", sortIndex: 0)
            )
        }

        func tab(_ name: String, in workspace: Workspace) throws -> Tab {
            clock.advance(by: 60)
            return try store.openTab(url: "https://\(name).example/", title: name, workspaceID: workspace.id, origin: .commandBar, containerID: nil, edge: .bottom)
        }
    }

    @Test func comingBackSelectsTheTabLeftThereAndFocusesIt() throws {
        let world = try World()
        let a = try world.tab("a", in: world.home), b = try world.tab("b", in: world.home), c = try world.tab("c", in: world.other)
        let model = try world.window()
        model.select(a.id)
        model.switchWorkspace(to: world.other.id)
        #expect(model.selectedTabID == c.id, "a first visit shows the most recent tab")
        let asked = model.focusRequest
        model.switchWorkspace(to: world.home.id)
        #expect(model.selectedTabID == a.id, "not \(b.id), which is newer")
        #expect(model.focusRequest != asked && model.focusRequest?.target == .page)
    }

    @Test func aClosedTabAnEmptyWorkspaceAndAnotherWindowsTab() throws {
        let world = try World()
        let a = try world.tab("a", in: world.home), b = try world.tab("b", in: world.home)
        let model = try world.window()
        model.select(a.id)
        model.switchWorkspace(to: world.other.id)
        #expect(model.selectedTabID == nil, "nothing to show in an empty workspace")
        model.close(a.id)
        // `b` is on screen in another window, which keeps it.
        let second = try world.window()
        second.select(b.id)
        model.switchWorkspace(to: world.home.id)
        #expect(model.selectedTabID == nil)
        #expect(world.pages.owner(of: b.id) == second.windowID)
        second.select(nil)
        model.switchWorkspace(to: world.other.id)
        model.switchWorkspace(to: world.home.id)
        #expect(model.selectedTabID == b.id)
    }

    /// An Essential stays on screen across workspaces, and going to one particular tab doesn't first load another.
    @Test func anEssentialStaysAndAChosenTabIsTheOnlyOneShown() throws {
        let world = try World()
        let a = try world.tab("a", in: world.home), b = try world.tab("b", in: world.home), c = try world.tab("c", in: world.other)
        let model = try world.window()
        model.makeEssential(a.id)
        model.select(a.id)
        model.switchWorkspace(to: world.other.id)
        #expect(model.selectedTabID == a.id)
        model.select(c.id)
        model.switchWorkspace(to: world.home.id)
        #expect(model.selectedTabID == b.id, "the Essential was never the workspace's own tab")
        #expect(model.reveal(c.id, profileID: nil) && model.selectedTabID == c.id)
    }
}
