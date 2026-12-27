import Foundation
import GRDB

/// The single SQLite store (WAL) behind every Stave record.
public final class StaveDatabase: Sendable {
    /// The number of migrations this build knows; derived, so adding a migration can't leave it stale.
    public static let schemaVersion = makeMigrator().migrations.count
    public var schemaVersion: Int { Self.schemaVersion }

    private let pool: DatabasePool
    public var writer: any DatabaseWriter { pool }

    private init(pool: DatabasePool) { self.pool = pool }

    /// Creates the folder, opens the file in WAL mode and runs migrations.
    /// A file carrying migrations this build does not know is refused before anything is written.
    /// With `backupBeforeMigrating`, a file that already existed, has migrations applied and is missing a known one is first copied to
    /// `<file's folder>/Backups/` as a pre-migration copy (after the newer-schema refusal, before the migration). If that copy fails,
    /// open throws `StoreError.backupFailed` and the file is untouched. The copy and the migration run synchronously on the calling
    /// thread, because the migration must wait for the copy, so the app never calls this on the main actor: it calls
    /// `openInBackground(at:backupBeforeMigrating:)`. The app passes `true`; tests and tools keep the default.
    public static func open(at fileURL: URL, backupBeforeMigrating: Bool = false) throws -> StaveDatabase {
        let fileManager = FileManager.default
        let folder = fileURL.deletingLastPathComponent()
        if fileManager.fileExists(atPath: fileURL.path) {
            let applied = try refuseIfNewer(fileURL)
            let known = makeMigrator().migrations
            if backupBeforeMigrating, !applied.isEmpty, !Set(known).isSubset(of: applied) {
                try copyBeforeMigrating(fileURL)
            }
        } else {
            try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        var configuration = Configuration()
        configuration.foreignKeysEnabled = true
        let pool = try DatabasePool(path: fileURL.path, configuration: configuration)
        try makeMigrator().migrate(pool)
        return StaveDatabase(pool: pool)
    }

    /// `open(at:backupBeforeMigrating:)` on a background thread, so a large database's pre-migration copy and migration never block the
    /// caller's actor (plan 5 decision 2). The result crosses actors as a `StaveDatabase`, which is `Sendable` because its only state is a
    /// `DatabasePool`, GRDB's thread-safe connection pool. Errors are thrown unchanged, but for a full disk (`StoreError.newerSchema`, `.backupFailed`, ...).
    public static func openInBackground(at fileURL: URL, backupBeforeMigrating: Bool = false) async throws -> StaveDatabase {
        try await Task.detached(priority: .userInitiated) {
            do { return try open(at: fileURL, backupBeforeMigrating: backupBeforeMigrating) } catch {
                throw namingAFullDisk(error, free: DatabaseBackups.freeSpace(fileURL.deletingLastPathComponent()))
            }
        }.value
    }

    /// SQLite may call a full disk a failed write or open. With next to nothing free, that is what it was.
    static func namingAFullDisk(_ error: any Error, free: Int64?) -> any Error {
        guard let failure = error as? DatabaseError, [.SQLITE_IOERR, .SQLITE_CANTOPEN].contains(failure.resultCode),
              let free, free < 10_000_000 else { return error }
        return DatabaseError(resultCode: .SQLITE_FULL, message: failure.message, sql: failure.sql)
    }

    public func close() throws { try pool.close() }

    // MARK: - Newer-schema guard

    /// Opening a `DatabasePool` can write (journal-mode switch, WAL setup), so the check uses a separate
    /// read-only connection that never touches the main file. Returns the applied migration identifiers.
    private static func refuseIfNewer(_ fileURL: URL) throws -> Set<String> {
        let queue = try readOnlyQueue(fileURL)
        defer { try? queue.close() }
        let known = Set(makeMigrator().migrations)
        let applied = try queue.read { db in
            try makeMigrator().appliedIdentifiers(db)
        }
        if !applied.isSubset(of: known) { throw StoreError.newerSchema }
        return applied
    }

    // MARK: - Pre-migration copy

    private static func copyBeforeMigrating(_ fileURL: URL) throws {
        let backups = fileURL.deletingLastPathComponent().appendingPathComponent(BackupPolicy.folderName, isDirectory: true)
        do {
            let queue = try readOnlyQueue(fileURL)
            defer { try? queue.close() }
            _ = try DatabaseBackups.copy(
                from: queue, to: backups, kind: .premigration, excludedTables: BackupPolicy.excludedTables, now: Date()
            )
        } catch {
            NSLog("Stave: could not back up the data before updating it: \(error)")
            throw StoreError.backupFailed(DatabaseBackups.failure(error))
        }
    }

    private static func readOnlyQueue(_ fileURL: URL) throws -> DatabaseQueue {
        var readOnly = Configuration()
        readOnly.readonly = true
        return try DatabaseQueue(path: fileURL.path, configuration: readOnly)
    }

    // MARK: - Migrations

    static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1", migrate: createSchemaV1)
        migrator.registerMigration("v2", migrate: createSettingTable)
        migrator.registerMigration("v3", migrate: createImportRecordTable)
        migrator.registerMigration("v4", migrate: createSiteSettingTable)
        migrator.registerMigration("v5", migrate: createHistoryVisitTable)
        migrator.registerMigration("v6", migrate: createSiteValueTable)
        migrator.registerMigration("v7", migrate: createDownloadRecordTable)
        migrator.registerMigration("v8", migrate: addClosedPosition)
        return migrator
    }

    /// Where a closed regular tab stood in its workspace, so ⇧⌘T puts it back there. Null for rows from before, and for any other kind.
    private static func addClosedPosition(_ db: Database) throws {
        try db.alter(table: "archivedTab") { t in t.add(column: "closedPosition", .integer) }
    }

    /// The kept downloads list, per profile (decision 33). `filePath` is the finished file; the row never owns it.
    private static func createDownloadRecordTable(_ db: Database) throws {
        try db.create(table: "downloadRecord") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("filename", .text).notNull()
            t.column("sourceHost", .text)
            t.column("filePath", .text)
            t.column("state", .text).notNull()
            t.column("startedAt", .datetime).notNull()
            t.column("endedAt", .datetime)
        }
        try db.create(index: "downloadRecord_on_profileID_startedAt", on: "downloadRecord", columns: ["profileID", "startedAt"])
    }

    /// Per-site values (zoom, from Task 16 the user agent), shaped like `siteSetting` (decision 12).
    private static func createSiteValueTable(_ db: Database) throws {
        try db.create(table: "siteValue") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("host", .text).notNull()
            t.column("key", .text).notNull()
            t.column("value", .text).notNull()
            t.column("modifiedAt", .datetime).notNull()
            t.uniqueKey(["profileID", "host", "key"])
        }
    }

    private static func createHistoryVisitTable(_ db: Database) throws {
        try db.create(table: "historyVisit") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("url", .text).notNull()
            t.column("title", .text).notNull()
            t.column("visitedAt", .datetime).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        try db.create(index: "historyVisit_on_profileID_visitedAt", on: "historyVisit", columns: ["profileID", "visitedAt"])
    }

    private static func createSiteSettingTable(_ db: Database) throws {
        try db.create(table: "siteSetting") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("host", .text).notNull()
            t.column("key", .text).notNull()
            t.column("decision", .text).notNull()
            t.column("modifiedAt", .datetime).notNull()
            t.uniqueKey(["profileID", "host", "key"])
        }
    }

    private static func createImportRecordTable(_ db: Database) throws {
        try db.create(table: "importRecord") { t in
            t.primaryKey("id", .blob)
            t.column("source", .text).notNull()
            t.column("importedAt", .datetime).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
    }

    private static func createSettingTable(_ db: Database) throws {
        try db.create(table: "setting") { t in
            t.primaryKey("key", .text)
            t.column("value", .text).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
    }

    private static func createSchemaV1(_ db: Database) throws {
        try db.create(table: "profile") { t in
            t.primaryKey("id", .blob)
            t.column("name", .text).notNull()
            t.column("dataStoreID", .blob).notNull()
            t.column("sortIndex", .double).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        try db.create(table: "workspace") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("name", .text).notNull()
            t.column("icon", .text).notNull()
            t.column("colorHex", .text).notNull()
            t.column("sortIndex", .double).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        try db.create(table: "folder") { t in
            t.primaryKey("id", .blob)
            t.column("workspaceID", .blob).notNull().references("workspace", onDelete: .cascade)
            t.column("parentFolderID", .blob).references("folder", onDelete: .setNull)
            t.column("title", .text).notNull()
            t.column("sortIndex", .double).notNull()
            t.column("isOpen", .boolean).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        try db.create(table: "slot") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("workspaceID", .blob).references("workspace", onDelete: .cascade)
            t.column("section", .text).notNull()
            t.column("kind", .text).notNull()
            t.column("folderID", .blob).references("folder", onDelete: .setNull)
            t.column("sortIndex", .double).notNull()
            t.column("modifiedAt", .datetime).notNull()
            // Slot invariants (R21): an Essential has no workspace and every other slot has one; only pinned slots sit in folders.
            t.check(sql: "section IN ('essential', 'pinned', 'regular')")
            t.check(sql: "kind IN ('tab', 'split')")
            t.check(sql: "(section = 'essential') = (workspaceID IS NULL)")
            t.check(sql: "folderID IS NULL OR section = 'pinned'")
        }
        try db.create(table: "container") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("name", .text).notNull()
            t.column("colorHex", .text).notNull()
            t.column("dataStoreID", .blob).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        try db.create(table: "tab") { t in
            t.primaryKey("id", .blob)
            t.column("slotID", .blob).notNull().references("slot", onDelete: .cascade)
            // Default NO ACTION: a container in use cannot be deleted (see Task 8).
            t.column("containerID", .blob).references("container")
            t.column("pinnedURL", .text)
            t.column("pinnedTitle", .text)
            t.column("pinnedFaviconURL", .text)
            t.column("url", .text).notNull()
            t.column("title", .text).notNull()
            t.column("faviconURL", .text)
            t.column("interactionState", .blob)
            t.column("lastActiveAt", .datetime).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        // workspaceID and containerID are plain columns on purpose: archived rows must outlive both.
        try db.create(table: "archivedTab") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("workspaceID", .blob)
            t.column("pinnedURL", .text)
            t.column("pinnedTitle", .text)
            t.column("pinnedFaviconURL", .text)
            t.column("url", .text).notNull()
            t.column("title", .text).notNull()
            t.column("faviconURL", .text)
            t.column("interactionState", .blob)
            t.column("containerID", .blob)
            t.column("closedAt", .datetime).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        try db.create(table: "windowState") { t in
            t.primaryKey("id", .blob)
            t.column("profileID", .blob).notNull().references("profile", onDelete: .cascade)
            t.column("workspaceID", .blob).notNull()
            t.column("selectedTabID", .blob)
            t.column("frame", .text).notNull()
            t.column("sortIndex", .double).notNull()
            t.column("modifiedAt", .datetime).notNull()
        }
        try db.create(index: "slot_on_workspaceID", on: "slot", columns: ["workspaceID"])
        try db.create(index: "tab_on_slotID", on: "tab", columns: ["slotID"])
        try db.create(index: "archivedTab_on_closedAt", on: "archivedTab", columns: ["closedAt"])
    }
}
