import AppKit
import SwiftUI
import StaveCore

/// The sidebar of one window: address field, Essentials, the pinned tree, a New Tab row and the regular tabs over the sidebar material,
/// tinted by the workspace colour. State here is layout and focus only; every rule lives in StaveCore.
struct SidebarView: View {
    @Bindable var model: BrowserWindowModel
    let presenter: SidebarPresenter
    let openCommandBar: (CommandBarMode) -> Void
    /// The selected tab's live address, when its page is shown here; the address field follows it.
    let liveURL: (UUID) -> String?
    /// The per-site panel for the selected tab, given what closes it (the popover on the site button shows it).
    let makeSitePanel: (@escaping () -> Void) -> SitePanel
    /// The app's downloads; the bottom bar shows this profile's.
    let downloads: DownloadList
    /// Each tab's sound, for the speaker on its row or tile.
    let sound: TabSoundControl

    @FocusState private var listFocused: Bool
    @State private var dismissedErrorID: Int?
    @State private var prompt: FolderPrompt?
    @State private var slide: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// How far the new workspace's list starts from its resting place, and how far it travels in 0.2 s (decision 18).
    private static let slideDistance: CGFloat = 40
    private static let slideDuration = 0.2

    private var drag: SidebarDragState { presenter.drag }

    /// A folder action waiting for a name.
    private struct FolderPrompt: Identifiable {
        let id = UUID()
        let action: SidebarAction
        let item: SidebarItemID?
        let currentTitle: String
    }

    var body: some View {
        VStack(spacing: 0) {
            // The swipe catcher covers everything above the bottom bar, so a swipe that starts on the workspace strip only scrolls the strip.
            VStack(spacing: 0) {
                AddressField(tab: addressTab, open: { openCommandBar(.currentTab) }, sitePanel: sitePanelAccess)
                    .padding(.horizontal, 10).padding(.bottom, 8)
                if !model.snapshot.essentials.isEmpty {
                    EssentialsGrid(
                        model: model, drag: drag, sound: sound,
                        select: { model.clickSidebarRow(.tab($0)) }, perform: { request($0, on: .tab($1)) }
                    )
                    .padding(.horizontal, 10).padding(.bottom, 8)
                } else if drag.isDraggingTab {
                    EssentialsEmptyDrop(model: model, drag: drag)
                        .padding(.horizontal, 10).padding(.bottom, 8)
                }
                list
                    .offset(x: slide)
                    .opacity(1 - 0.6 * Double(abs(slide) / Self.slideDistance))
                    .clipped()
                errorBanner
            }
            .background { SwipeCatcher { model.switchWorkspace(offset: $0) } }
            bottomBar
        }
        .defaultFocus($listFocused, !model.isCompact)
        .onChange(of: presenter.sidebarFocusRequest) {
            // Clear, then set on the next turn, as after the command bar: a stale-true flag would give nothing the focus.
            listFocused = false
            Task { @MainActor in listFocused = true }
        }
        .onChange(of: model.isCompact) { _, compact in
            // A hidden sidebar must not keep the keyboard; showing it again gives the list the focus back.
            // A page the user is typing in keeps the keyboard either way.
            if presenter.pageHasKeyboard(), presenter.focusSelectedPage() { return }
            listFocused = !compact
        }
        .onChange(of: model.snapshot.workspace.id) {
            presenter.showDownloads = false // the popover belongs to the window's profile; a switch closes it
            slideIn()
        }
        .onChange(of: sitePanelHost) {
            // The button is gone (a blank tab) or belongs to another site: a held-open flag would pin the compact sidebar and reopen the popover later (R2-M2).
            presenter.showSitePanel = false
        }
        .onChange(of: presenter.actionRequest) { _, request in
            if let request { self.request(request.action, on: request.item) }
        }
        .onChange(of: presenter.commandBar == nil) { _, closed in
            guard closed, presenter.returnsFocusToList else { return }
            // Escape, a click outside or a performed row: back to the list. The flag can still read true while the text field held the real
            // focus, so it is cleared first and set on the next turn.
            listFocused = false
            Task { @MainActor in listFocused = true }
        }
        .padding(.top, CompactLayout.sidebarTop(isCompact: model.isCompact)) // clears the traffic lights when they sit over the sidebar
        .background { SidebarBackground(tintHex: model.snapshot.workspace.colorHex) }
        .ignoresSafeArea()
        .sheet(item: $prompt) { prompt in
            NamePromptSheet(
                title: prompt.action.promptTitle, fieldLabel: SidebarText.folderName,
                prefill: SidebarMenus.promptPrefill(action: prompt.action, currentTitle: prompt.currentTitle),
                placeholder: SidebarMenus.promptPlaceholder(action: prompt.action, currentTitle: prompt.currentTitle),
                confirmTitle: SidebarText.promptConfirm(for: prompt.action),
                confirm: { typed in
                    model.run(prompt.action, on: prompt.item, typed: typed)
                    self.prompt = nil
                },
                cancel: { self.prompt = nil }
            )
        }
    }

    /// The web site the button would open the panel for; nil when it shows no button.
    private var sitePanelHost: String? {
        model.selectedTab.flatMap { liveURL($0.id) }.flatMap(SitePanelSite.host(forPageURL:))
    }

    /// The site button's wiring: only when this window shows the page and its address (the field the panel reads too) has a web site.
    private var sitePanelAccess: SitePanelAccess? {
        guard sitePanelHost != nil else { return nil }
        return SitePanelAccess(
            open: { presenter.openSitePanel($0) },
            showing: Binding(get: { presenter.showSitePanel }, set: { presenter.showSitePanel = $0 }),
            panel: { makeSitePanel { presenter.showSitePanel = false } }
        )
    }

    /// The selected tab as the address field shows it: with the address of the document on screen, never the one a pending load would bring,
    /// else (nothing committed yet) the live page's address. An empty one stays empty: the stored address of a tab a page opened is only where
    /// it is meant to go.
    private var addressTab: StaveCore.Tab? {
        guard let tab = model.selectedTab else { return nil }
        guard let live = liveURL(tab.id) else { return tab }
        var shown = tab
        shown.url = live
        return shown
    }

    private var list: some View {
        List(selection: $model.sidebarHighlight) {
            Section {
                ForEach(model.rows.filter { !$0.isRegular }) { rowView($0) }
                if drag.isDraggingItem { pinnedEndZone }
            } header: {
                Text(SidebarText.pinnedHeader)
                    .sidebarActions(SidebarMenus.pinnedHeaderActions) { request($0, on: nil) }
            }
            newTabRow
            ForEach(model.rows.filter(\.isRegular)) { rowView($0) }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .focused($listFocused)
        .accessibilityLabel(SidebarText.tabs)
        .onDeleteCommand { model.closeHighlightedTab() }
        .onKeyPress(.leftArrow) { arrow(.left) }
        .onKeyPress(.rightArrow) { arrow(.right) }
        .onAppear {
            Task { listFocused = !model.isCompact } // after the window has made its first view key; a compact window starts with the sidebar hidden
            model.sidebarHighlight = model.selectedTabID.map { .tab($0) }
        }
        .onChange(of: model.sidebarHighlight) { _, new in
            if case .tab(let id)? = new { model.select(id, keepsKeyboard: true) }
        }
        .onChange(of: model.selectedTabID) { _, new in
            if let new { model.sidebarHighlight = .tab(new) } else if case .tab? = model.sidebarHighlight { model.sidebarHighlight = nil }
        }
    }

    private func rowView(_ row: SidebarRow) -> some View {
        SidebarRowView(
            row: row, actions: SidebarMenus.actions(for: row, in: model.snapshot), moves: moveMenu(for: row.id),
            sound: sound, setFolderOpen: { model.setFolderOpen($0, $1) }, clicked: { model.clickSidebarRow(row.id) }, perform: { request($0, on: $1) }
        )
        .tag(row.id)
        .sidebarRowDrop(model: model, drag: drag, row: row)
    }

    /// A gap after the last pinned row, present only while something is dragged so the resting list has no extra space: the place to drop to put something at the end of the pinned root, also when it is empty.
    private var pinnedEndZone: some View {
        Color.clear
            .frame(height: 12)
            .overlay { if drag.target == .pinnedEnd { InsertionLine() } }
            .listRowSeparator(.hidden)
            .selectionDisabled()
            .onDrop(of: SidebarDragState.acceptedTypes, delegate: FixedDropDelegate(model: model, drag: drag, target: .pinnedEnd))
            .accessibilityHidden(true)
    }

    private var newTabRow: some View {
        Button { openCommandBar(.newTab) } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus").foregroundStyle(.secondary).frame(width: 16).accessibilityHidden(true)
                Text(SidebarText.newTabRow)
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(SidebarText.newTabRow)
        .overlay { if drag.target == .regularTop { InsertionLine().frame(maxHeight: .infinity, alignment: .bottom) } }
        .onDrop(of: SidebarDragState.acceptedTypes, delegate: FixedDropDelegate(model: model, drag: drag, target: .regularTop))
    }

    private var bottomBar: some View {
        HStack {
            Button {
                // A mouse event behind the press means a click (popover); a key event or an accessibility press means the sheet.
                let pointer = NSApp.currentEvent.map { [.leftMouseDown, .leftMouseUp].contains($0.type) } ?? false
                presenter.openArchive(ArchivePresentation.trigger(eventIsPointer: pointer))
            } label: { Image(systemName: "archivebox") }
                .buttonStyle(.borderless)
                .help(SidebarText.archiveButton)
                .accessibilityLabel(SidebarText.archiveButton)
                .popover(isPresented: Binding(get: { presenter.showArchive }, set: { presenter.showArchive = $0 }), arrowEdge: .trailing) {
                    ArchivePopover(load: { model.archivedTabs() }, restore: { id in
                        presenter.showArchive = false
                        model.restoreArchived(id)
                    })
                }
            DownloadsButton(
                downloads: downloads, owner: .profile(model.snapshot.profile.id),
                showing: Binding(get: { presenter.showDownloads }, set: { presenter.showDownloads = $0 })
            )
            if WorkspaceMenus.showsProfileMenu(profileCount: model.profiles.count) {
                ProfileMenu(model: model, presenter: presenter)
            }
            WorkspaceSwitcher(model: model, presenter: presenter, drag: drag)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .sheet(isPresented: Binding(get: { presenter.showArchiveSheet }, set: { presenter.showArchiveSheet = $0 })) {
            ArchiveSheet(load: { model.archivedTabs() }, restore: { id in
                presenter.showArchiveSheet = false
                model.restoreArchived(id)
            }, close: { presenter.showArchiveSheet = false })
        }
        .sheet(isPresented: Binding(get: { presenter.showNewProfile }, set: { presenter.showNewProfile = $0 })) {
            NamePromptSheet(
                title: WorkspaceMenus.newProfilePrompt, fieldLabel: WorkspaceMenus.profileName, confirmTitle: WorkspaceMenus.createProfileButton,
                confirm: { typed in
                    if let name = WorkspaceMenus.profileName(typed: typed) { model.createProfile(name: name) }
                    presenter.showNewProfile = false
                },
                cancel: { presenter.showNewProfile = false }
            )
        }
    }

    /// Slides the new workspace's list in from the direction of travel; nothing under Reduce Motion, and nothing for a profile switch (direction 0).
    private func slideIn() {
        let direction = model.lastSwitchDirection
        guard !reduceMotion, direction != 0 else { return }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { slide = CGFloat(direction) * Self.slideDistance }
        Task { @MainActor in // next turn, so the start offset is drawn before the animation to rest
            withAnimation(.easeOut(duration: Self.slideDuration)) { slide = 0 }
        }
    }

    private func arrow(_ key: SidebarArrow) -> KeyPress.Result {
        guard let change = SidebarKeys.folderChange(highlight: model.sidebarHighlight, key: key, rows: model.rows) else { return .ignored }
        model.setFolderOpen(change.folderID, change.isOpen)
        return .handled
    }

    /// Runs the action, or asks for a name first when it needs one.
    /// The row's Move to Workspace submenu: the same targets as Tab ▸ Move to Workspace, run through the workspace drop.
    private func moveMenu(for item: SidebarItemID) -> MoveToWorkspaceMenu {
        MoveToWorkspaceMenu(
            targets: model.moveTargets(for: item),
            symbol: { [workspaces = model.workspaces] in SidebarMenus.moveTargetSymbol($0, workspaces: workspaces) },
            perform: { [model] in _ = model.run($0, on: item) }
        )
    }

    private func request(_ action: SidebarAction, on item: SidebarItemID?) {
        guard action.needsTitle else {
            if let item { model.run(action, on: item) }
            return
        }
        let current = model.rows.first { $0.id == item }?.title ?? ""
        prompt = FolderPrompt(action: action, item: item, currentTitle: current)
    }

    @ViewBuilder
    private var errorBanner: some View {
        if let message = model.lastError, model.lastErrorID != dismissedErrorID {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
                Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { dismissedErrorID = model.lastErrorID } label: { Image(systemName: "xmark") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(SidebarText.dismissMessage)
            }
            .padding(10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            .padding(8)
            .accessibilityElement(children: .contain)
        }
    }
}

/// The sidebar material with the workspace colour at 12% over it.
private struct SidebarBackground: View {
    let tintHex: String

    var body: some View {
        ZStack {
            VisualEffect(material: .sidebar)
            Color(hex: tintHex).opacity(0.12)
        }
    }
}

private struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = .followsWindowActiveState
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) { view.material = material }
}
