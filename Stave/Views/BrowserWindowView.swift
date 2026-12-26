import SwiftUI
import StaveCore
import StaveWeb

/// One window's content: the sidebar beside the content area, with a draggable divider; in compact mode the sidebar overlays the content instead.
/// The window controller re-reads the model when any window writes to the store.
/// The sidebar width is the app-wide `SidebarWidthModel`, so every window shows the same width.
struct BrowserWindowView: View {
    let model: BrowserWindowModel
    let presenter: SidebarPresenter
    let pageHost: PageHost
    let downloads: DownloadList
    let pageViewState: PageViewState
    let pageActions: PageAreaActions
    let sidebarWidth: SidebarWidthModel
    let shortcuts: WorkspaceShortcutsSetting
    let completeFirstRun: (SearchEngine, Bool) -> Void
    let chooseAnotherFile: (ArcImportSession) -> Void

    @State private var dragStartWidth: Double?
    @FocusState private var dividerFocused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The command bar's fade (decision 18); none under Reduce Motion.
    private static let fadeDuration = 0.12

    var body: some View {
        CompactContainer(
            isCompact: model.isCompact, sidebarWidth: sidebarWidth, presenter: presenter,
            sidebar: { SidebarView(model: model, presenter: presenter, openCommandBar: { presenter.openCommandBar($0, for: model) }, liveURL: liveURL, committedURL: committedURL, makeSitePanel: sitePanel, downloads: downloads) },
            divider: { divider },
            content: { PageArea(model: model, pageHost: pageHost, state: pageViewState, actions: pageActions) }
        )
        .fileDrop(pageActions.openDroppedFile)
        .overlay { commandBarLayer }
        .sheet(isPresented: Binding(get: { presenter.showSitePanelSheet }, set: { presenter.showSitePanelSheet = $0 })) {
            sitePanel(done: { presenter.showSitePanelSheet = false })
        }
        .sheet(item: Binding(get: { presenter.sheet }, set: { presenter.sheet = $0 })) { sheet in
            switch sheet {
            case .firstRun(let request):
                FirstRunView(offersArcImport: request.offersArcImport, shortcuts: shortcuts, onContinue: completeFirstRun)
            case .arcImport(let session):
                ArcImportSheet(
                    session: session, chooseAnotherFile: { chooseAnotherFile(session) },
                    close: { presenter.sheet = nil }
                )
            }
        }
        // The bar acts on the window it opened in; a workspace or profile change (a menu shortcut, a swipe) closes it.
        .onChange(of: model.snapshot.workspace.id) { presenter.closeCommandBar() }
        .onChange(of: model.snapshot.profile.id) { presenter.closeCommandBar() }
        // The panel belongs to the tab it opened on (popover and sheet): another tab selected closes it (R2-L4).
        .onChange(of: model.selectedTabID) { presenter.closeSitePanel() }
    }

    /// The per-site panel for the selected tab, for the popover and the sheet alike; it closes itself when the page leaves its site.
    private func sitePanel(done: @escaping () -> Void) -> SitePanel {
        SitePanel(
            make: { model.selectedTab.flatMap { pageHost.sitePanelModel(for: $0.id) } },
            currentHost: { model.selectedTab.flatMap { liveURL($0.id) }.flatMap(SitePanelSite.host(forPageURL:)) },
            done: done
        )
    }

    /// The address the selected tab's page shows right now, when this window shows the page.
    private func liveURL(_ tabID: UUID) -> String? {
        guard model.placement == .here else { return nil }
        return pageHost.existingPage(tabID)?.status.url
    }

    /// The address of the document on screen, when this window shows the page and one has committed.
    private func committedURL(_ tabID: UUID) -> String? {
        guard model.placement == .here else { return nil }
        return pageHost.existingPage(tabID)?.status.committedURL
    }

    /// The bar's layer. The fade animates this layer only, never the window's content.
    private var commandBarLayer: some View {
        ZStack {
            if let bar = presenter.commandBar {
                CommandBarView(bar: bar, activate: { presenter.activate(in: model) }, close: { presenter.closeCommandBar() })
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: Self.fadeDuration), value: presenter.commandBar != nil)
    }

    /// A 1 pt line with a wider invisible handle. Drag it, or focus it and use the arrow keys, or use it as a slider with VoiceOver.
    private var divider: some View {
        Rectangle()
            .fill(dividerFocused ? Color.accentColor : Color(nsColor: .separatorColor))
            .frame(width: dividerFocused ? 3 : 1)
            .overlay {
                Color.clear
                    .frame(width: 9)
                    .contentShape(Rectangle())
                    .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { drag in
                                let start = dragStartWidth ?? sidebarWidth.width
                                dragStartWidth = start
                                sidebarWidth.set(start + drag.translation.width)
                            }
                            .onEnded { _ in dragStartWidth = nil }
                    )
            }
            .focusable()
            .focused($dividerFocused)
            .focusEffectDisabled()
            .onKeyPress(.leftArrow) { sidebarWidth.nudge(by: -SidebarWidthModel.step); return .handled }
            .onKeyPress(.rightArrow) { sidebarWidth.nudge(by: SidebarWidthModel.step); return .handled }
            .accessibilityRepresentation {
                Slider(
                    value: Binding(get: { sidebarWidth.width }, set: { sidebarWidth.set($0) }),
                    in: SidebarWidthModel.range, step: SidebarWidthModel.step
                ) { Text(PageChromeText.sidebarWidth) }
                .labelsHidden()
                .accessibilityLabel(PageChromeText.sidebarWidth)
                .accessibilityValue(PageChromeText.sidebarWidthValue(sidebarWidth.width))
            }
    }
}
