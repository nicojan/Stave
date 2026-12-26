import Foundation
import GRDB

/// What closing a tab did. `.archived` carries the new `ArchivedTab`'s id; `.unloaded` means a pinned or essential tab was only unloaded.
public enum CloseResult: Sendable, Equatable { case archived(UUID), unloaded }

extension OrganizationStore {
    static let secondsPerDay: TimeInterval = 86_400
    /// Below this gap between neighbouring sort indices the workspace's regular slots are renumbered.
    static let minimumIndexGap = 1e-9

    // MARK: - Opening

    /// Creates the slot and the tab in one transaction, placed by `TabPlacement`.
    public func openTab(
        url: String, title: String, workspaceID: UUID, origin: NewTabOrigin,
        containerID: UUID?, edge: NewTabEdge
    ) throws -> Tab {
        try database.writer.write { db in
            guard let workspace = try Workspace.fetchOne(db, key: workspaceID) else { throw StoreError.notFound }
            if let containerID {
                guard let container = try Container.fetchOne(db, key: containerID) else { throw StoreError.notFound }
                guard container.profileID == workspace.profileID else { throw StoreError.crossProfileMove }
            }
            return try insertRegularTab(
                url: url, title: title, workspace: workspace, origin: origin,
                containerID: containerID, edge: edge, faviconURL: nil, interactionState: nil, in: db
            )
        }
    }

    // MARK: - Updating

    /// Update-only: a write for a closed tab throws `.notFound` and never re-creates it.
    public func updateNavigation(tabID: UUID, url: String, title: String, faviconURL: String?, interactionState: Data?) throws {
        try writeNavigation(tabID: tabID, url: url, title: title, faviconURL: faviconURL, interactionState: .some(interactionState))
    }

    /// A live page's navigation write: like `updateNavigation`, but the stored `interactionState` is kept (the page writes it separately,
    /// throttled), so a crash between the two writes never loses the tab's history. Update-only.
    public func updatePageNavigation(tabID: UUID, url: String, title: String, faviconURL: String?) throws {
        try writeNavigation(tabID: tabID, url: url, title: title, faviconURL: faviconURL, interactionState: nil)
    }

    /// `interactionState` nil keeps the stored state; `.some(x)` replaces it with `x`.
    private func writeNavigation(tabID: UUID, url: String, title: String, faviconURL: String?, interactionState: Data??) throws {
        try database.writer.write { db in
            guard var tab = try Tab.fetchOne(db, key: tabID) else { throw StoreError.notFound }
            // A pinned page saved without an icon adopts the first one that arrives while the tab is still on that page; an existing icon is never replaced.
            // Drift is judged on the incoming url (the tab's stored url is about to be replaced).
            if let pinnedURL = tab.pinnedURL, Tab.isSamePage(pinnedURL, url), tab.pinnedFaviconURL == nil, let faviconURL {
                tab.pinnedFaviconURL = faviconURL
            }
            tab.url = url
            tab.title = title
            tab.faviconURL = faviconURL
            if let interactionState { tab.interactionState = interactionState }
            tab.modifiedAt = now()
            try tab.update(db)
        }
    }

    public func tabExists(_ id: UUID) throws -> Bool {
        try database.writer.read { db in try Tab.fetchOne(db, key: id) != nil }
    }

    public func markActive(tabID: UUID) throws {
        try database.writer.write { db in
            guard var tab = try Tab.fetchOne(db, key: tabID) else { throw StoreError.notFound }
            let stamp = now()
            tab.lastActiveAt = stamp
            tab.modifiedAt = stamp
            try tab.update(db)
        }
    }

    // MARK: - Closing and the archive

    /// Regular tabs are archived and their slot deleted in one transaction. Pinned and essential tabs are left untouched (`.unloaded`).
    public func closeTab(_ id: UUID) throws -> CloseResult {
        try database.writer.write { db in
            guard let tab = try Tab.fetchOne(db, key: id),
                  let slot = try Slot.fetchOne(db, key: tab.slotID) else { throw StoreError.notFound }
            guard slot.section == .regular else { return .unloaded }
            let stamp = now()
            let position = try slot.workspaceID.flatMap { try regularSlots(workspaceID: $0, in: db).firstIndex { $0.id == slot.id } }
            return .archived(try archiveRegularTab(tab: tab, slot: slot, position: position, closedAt: stamp, modifiedAt: stamp, in: db))
        }
    }

    /// The one archive step for a regular tab, shared by `closeTab` and `archiveIdleTabs`: the archive row is inserted and the slot deleted
    /// (the tab row goes with it, ON DELETE CASCADE). `modifiedAt` equals `closedAt` for a tab the user closed; an idle archive passes the
    /// tab's own last-modified time, which is how `ArchivedTab.wasAutoArchived` tells the two apart.
    func archiveRegularTab(tab: Tab, slot: Slot, position: Int? = nil, closedAt: Date, modifiedAt: Date, in db: Database) throws -> UUID {
        var archived = makeArchivedTab(slot: slot, tab: tab, closedAt: closedAt)
        archived.modifiedAt = modifiedAt
        archived.closedPosition = position
        try archived.insert(db)
        _ = try slot.delete(db)
        return archived.id
    }

    /// Newest first by `closedAt`; rows archived together share a `closedAt`, so ties break on `rowid` descending (later-inserted first).
    public func archivedTabs(profileID: UUID) throws -> [ArchivedTab] {
        try database.writer.read { db in
            try ArchivedTab
                .filter(Column("profileID") == profileID)
                .order(Column("closedAt").desc, Column("rowid").desc)
                .fetchAll(db)
        }
    }

    /// Moves the archived tab back into the workspace, keeping its container and interaction state: at the top (the `.commandBar` rule), or
    /// with `atClosedPosition` (⇧⌘T, as in Safari and Chrome) where it stood when it was closed there. A position past the end is the end.
    public func restoreArchivedTab(_ id: UUID, workspaceID: UUID, atClosedPosition: Bool = false) throws -> Tab {
        try database.writer.write { db in
            guard let archived = try ArchivedTab.fetchOne(db, key: id),
                  let workspace = try Workspace.fetchOne(db, key: workspaceID) else { throw StoreError.notFound }
            guard archived.profileID == workspace.profileID else { throw StoreError.crossProfileMove }
            // A container that no longer exists is left to Task 8 (R12); one that exists must be this profile's.
            if let containerID = archived.containerID,
               let container = try Container.fetchOne(db, key: containerID),
               container.profileID != workspace.profileID { throw StoreError.crossProfileMove }
            // Restoring makes a regular tab, which has no pinned page: a drifted row's pinned page is archived first, so it is never lost.
            try archivePinnedPage(of: archived, closedAt: now(), in: db)
            let position = atClosedPosition && archived.workspaceID == workspaceID ? archived.closedPosition : nil
            let tab = try insertRegularTab(
                url: archived.url, title: archived.title, workspace: workspace, origin: .commandBar,
                containerID: archived.containerID, edge: .top,
                faviconURL: archived.faviconURL, interactionState: archived.interactionState, position: position, in: db
            )
            _ = try archived.delete(db)
            return tab
        }
    }

    /// Removes archive rows closed before `now()` minus `days` days. Returns the number removed.
    @discardableResult
    public func trimArchive(olderThan days: Int = 30) throws -> Int {
        let cutoff = now().addingTimeInterval(-Double(days) * Self.secondsPerDay)
        return try database.writer.write { db in
            try ArchivedTab.filter(Column("closedAt") < cutoff).deleteAll(db)
        }
    }

    /// Run once at launch: trims the archive to the last 30 days, and history by the "Remove history items" setting (history rows only;
    /// never a tab or archived tab). A history trim that fails is logged and launch goes on; the next daily trim tries again.
    public func launchMaintenance() throws {
        _ = try trimArchive(olderThan: 30)
        do {
            try trimHistoryBySetting()
        } catch {
            NSLog("Stave: could not trim history at launch: \(error)")
        }
    }

    // MARK: - Reading

    public func regularTabs(workspaceID: UUID) throws -> [Tab] {
        try database.writer.read { db in try regularTabs(workspaceID: workspaceID, in: db) }
    }

    func regularTabs(workspaceID: UUID, in db: Database) throws -> [Tab] {
        let slots = try regularSlots(workspaceID: workspaceID, in: db)
        let bySlot = try tabsBySlot(slots, in: db)
        return slots.compactMap { bySlot[$0.id] }
    }

    /// The title, or the URL's host when the title is empty, or the URL itself, or "New Tab".
    public func displayTitle(for tab: Tab) -> String {
        DisplayText.title(for: tab)
    }

    // MARK: - Helpers

    /// The archive row for a closing tab (shared by `closeTab`, `removePinnedTab`, `removeEssential` and `deleteWorkspace`),
    /// carrying the pinned page so a drifted pinned tab or Essential loses neither. Not inserted.
    func makeArchivedTab(slot: Slot, tab: Tab, closedAt: Date) -> ArchivedTab {
        ArchivedTab(
            profileID: slot.profileID, workspaceID: slot.workspaceID,
            pinnedURL: tab.pinnedURL, pinnedTitle: tab.pinnedTitle, pinnedFaviconURL: tab.pinnedFaviconURL,
            url: tab.url, title: tab.title, faviconURL: tab.faviconURL,
            interactionState: tab.interactionState, containerID: tab.containerID,
            closedAt: closedAt, modifiedAt: closedAt
        )
    }

    /// A pinned tab or Essential that has drifted is about to become regular, which clears its pinned page. Archives that page first (its pinned URL
    /// and title) in the caller's transaction, so moving or unpinning never loses it. A tab on its pinned page loses nothing and archives nothing.
    func archivePinnedPageIfDrifted(slot: Slot, tab: Tab, closedAt: Date, in db: Database) throws {
        guard let pinnedURL = tab.pinnedURL, !Tab.isSamePage(pinnedURL, tab.url) else { return }
        try ArchivedTab(
            profileID: slot.profileID, workspaceID: slot.workspaceID,
            url: pinnedURL, title: tab.pinnedTitle ?? "", faviconURL: tab.pinnedFaviconURL,
            containerID: tab.containerID, closedAt: closedAt, modifiedAt: closedAt
        ).insert(db)
    }

    /// The archive-row twin of `archivePinnedPageIfDrifted`: a restored row that carries a pinned page different from its url archives that page.
    func archivePinnedPage(of archived: ArchivedTab, closedAt: Date, in db: Database) throws {
        guard let pinnedURL = archived.pinnedURL, !Tab.isSamePage(pinnedURL, archived.url) else { return }
        try ArchivedTab(
            profileID: archived.profileID, workspaceID: archived.workspaceID,
            url: pinnedURL, title: archived.pinnedTitle ?? "", faviconURL: archived.pinnedFaviconURL,
            containerID: archived.containerID, closedAt: closedAt, modifiedAt: closedAt
        ).insert(db)
    }

    /// The sort index for a new regular slot in the workspace by `origin` and `edge`, renumbering first if crowded (R10).
    func regularIndex(workspaceID: UUID, origin: NewTabOrigin, edge: NewTabEdge, in db: Database) throws -> Double {
        try uncrowdedIndex(
            siblings: { try regularSlots(workspaceID: workspaceID, in: db).map(Child.slot) },
            propose: { try placementIndex(slots: $0.compactMap(\.slot), origin: origin, edge: edge, in: db) },
            in: db
        )
    }

    /// The sort index that puts a new regular slot below the first `position` ones.
    private func regularIndex(workspaceID: UUID, position: Int, in db: Database) throws -> Double {
        try uncrowdedIndex(
            siblings: { try regularSlots(workspaceID: workspaceID, in: db).map(Child.slot) },
            propose: { siblings in
                let above = min(max(position, 0), siblings.count)
                return index(after: above == 0 ? nil : above - 1, among: siblings.map(\.sortIndex))
            },
            in: db
        )
    }

    func regularSlots(workspaceID: UUID, in db: Database) throws -> [Slot] {
        try Slot
            .filter(Column("workspaceID") == workspaceID && Column("section") == SlotSection.regular.rawValue)
            .order(Column("sortIndex"), Column("rowid"))
            .fetchAll(db)
    }

    private func insertRegularTab(
        url: String, title: String, workspace: Workspace, origin: NewTabOrigin,
        containerID: UUID?, edge: NewTabEdge, faviconURL: String?, interactionState: Data?, position: Int? = nil, in db: Database
    ) throws -> Tab {
        let index = try position.map { try regularIndex(workspaceID: workspace.id, position: $0, in: db) }
            ?? regularIndex(workspaceID: workspace.id, origin: origin, edge: edge, in: db)
        let stamp = now()
        let slot = Slot(
            profileID: workspace.profileID, workspaceID: workspace.id, section: .regular,
            kind: .tab, sortIndex: index, modifiedAt: stamp
        )
        try slot.insert(db)
        let tab = Tab(
            slotID: slot.id, containerID: containerID, url: url, title: title,
            faviconURL: faviconURL, interactionState: interactionState, lastActiveAt: stamp, modifiedAt: stamp
        )
        try tab.insert(db)
        return tab
    }

    /// `TabPlacement` finds the opener by tab id, so the map holds one tab per slot plus the opener itself:
    /// the opener may be a later tab of a split slot, which stands for the slot's index like its first tab does.
    private func placementIndex(slots: [Slot], origin: NewTabOrigin, edge: NewTabEdge, in db: Database) throws -> Double {
        let indexBySlot = Dictionary(uniqueKeysWithValues: slots.map { ($0.id, $0.sortIndex) })
        var tabs = Array(try tabsBySlot(slots, in: db).values)
        if case .link(let openerID) = origin, let opener = try Tab.fetchOne(db, key: openerID), indexBySlot[opener.slotID] != nil {
            tabs.append(opener)
        }
        let indices = Dictionary(tabs.compactMap { tab in indexBySlot[tab.slotID].map { (tab.id, $0) } }, uniquingKeysWith: { first, _ in first })
        return TabPlacement.sortIndex(origin: origin, regularIndices: indices, edge: edge)
    }

    /// True when `index` is not strictly between its neighbours, or is within `minimumIndexGap` of either.
    func isCrowded(_ index: Double, among existing: [Double]) -> Bool {
        let below = existing.filter { $0 <= index }.max()
        let above = existing.filter { $0 >= index }.min()
        // Equal to a neighbour is a zero gap, so the gap checks below cover it; a collapsed double lands here.
        if let below, index - below < Self.minimumIndexGap { return true }
        if let above, above - index < Self.minimumIndexGap { return true }
        return !index.isFinite
    }
}

extension OrganizationStore {
    /// True when no tab exists in any section.
    func isTabless() throws -> Bool {
        try database.writer.read { db in try Tab.fetchCount(db) == 0 }
    }
}
