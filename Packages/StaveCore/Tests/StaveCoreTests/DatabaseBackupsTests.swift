import Foundation
import GRDB
import Testing
@testable import StaveCore

@MainActor @Suite struct DatabaseBackupsTests {
    private struct InjectedCheckFailure: Error {}

    private let fixedNow = Date(timeIntervalSince1970: 1_794_312_000) // 2026-11-10 12:00:00 UTC

    private func backupsFolder(beside file: URL) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(BackupPolicy.folderName, isDirectory: true)
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func readOnlyQueue(_ url: URL) throws -> DatabaseQueue {
        var configuration = Configuration()
        configuration.readonly = true
        return try DatabaseQueue(path: url.path, configuration: configuration)
    }

    private func quickCheck(_ url: URL) throws -> String? {
        let queue = try readOnlyQueue(url)
        defer { try? queue.close() }
        return try queue.read { db in try String.fetchOne(db, sql: "PRAGMA quick_check") }
    }

    @Test func backupIsAReadableCopy() async throws {
        let (database, file) = try makeTempDatabase()
        let profile = Profile(name: "Invented", sortIndex: 1)
        try await database.writer.write { db in try profile.insert(db) }
        let folder = backupsFolder(beside: file)
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })

        let url = try await backups.backUpNow().get()

        #expect(url.lastPathComponent == BackupPolicy.fileName(at: fixedNow, kind: .regular))
        #expect(names(in: folder) == [url.lastPathComponent])
        let queue = try readOnlyQueue(url)
        let (names, check, mode) = try await queue.read { db in
            (try Profile.fetchAll(db).map(\.name),
             try String.fetchOne(db, sql: "PRAGMA quick_check"),
             try String.fetchOne(db, sql: "PRAGMA journal_mode"))
        }
        try queue.close()
        #expect(names == ["Invented"])
        #expect(check == "ok")
        #expect(mode?.lowercased() != "wal")
        #expect(!FileManager.default.fileExists(atPath: url.path + "-wal"))
        #expect(!FileManager.default.fileExists(atPath: url.path + "-shm"))
        #expect(backups.consecutiveFailures == 0)
        #expect(backups.lastSuccess == fixedNow)
        #expect(backups.lastFailure == nil)
    }

    @Test func copyOmitsExcludedTables() async throws {
        let (database, file) = try makeTempDatabase()
        try await database.writer.write { db in
            try db.execute(sql: "CREATE TABLE backupTestRows (id INTEGER PRIMARY KEY, value TEXT)")
            try db.execute(sql: "INSERT INTO backupTestRows (value) VALUES ('a'), ('b'), ('c')")
            try Profile(name: "Kept", sortIndex: 1).insert(db)
        }
        let now = fixedNow
        let backups = DatabaseBackups(
            database: database, folder: backupsFolder(beside: file),
            excludedTables: ["backupTestRows", "noSuchTable"], now: { now }
        )

        let url = try await backups.backUpNow().get()

        let queue = try readOnlyQueue(url)
        let (rows, profiles, check) = try await queue.read { db in
            (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM backupTestRows"),
             try Profile.fetchCount(db),
             try String.fetchOne(db, sql: "PRAGMA quick_check"))
        }
        try queue.close()
        #expect(rows == 0)
        #expect(profiles == 1)
        #expect(check == "ok")
        // The live database keeps its rows.
        let live = try await database.writer.read { db in try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM backupTestRows") }
        #expect(live == 3)
    }

    @Test func failedCopyLeavesNoFinalFile() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })

        let result = await backups.backUpNow()

        guard case .failure = result else { Issue.record("expected a failure, got \(result)"); return }
        #expect(names(in: folder).isEmpty)
        #expect(backups.consecutiveFailures == 1)
        #expect(backups.lastFailure != nil)
        #expect(backups.lastSuccess == nil)
    }

    @Test func failedCheckLeavesNoFinalFile() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now }, verify: { _ in throw BackupError.checkFailed })

        let result = await backups.backUpNow()

        #expect(result == .failure(.checkFailed))
        #expect(names(in: folder).isEmpty, "left: \(names(in: folder))")
        #expect(backups.consecutiveFailures == 1)
        // A second failure counts up; a success resets the count.
        _ = await backups.backUpNow()
        #expect(backups.consecutiveFailures == 2)
        let healthy = DatabaseBackups(database: database, folder: folder, now: { now })
        _ = await healthy.backUpNow()
        #expect(healthy.consecutiveFailures == 0)
    }

    @Test func successResetsFailures() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        let failing = LockedFlag(true)
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now }, verify: { url in
            if failing.value { throw InjectedCheckFailure() }
            try DatabaseBackups.quickCheck(url)
        })
        _ = await backups.backUpNow()
        #expect(backups.consecutiveFailures == 1)
        failing.value = false
        _ = try await backups.backUpNow().get()
        #expect(backups.consecutiveFailures == 0)
        #expect(backups.lastFailure == nil)
    }

    @Test func pruneKeepsOnlyOwnFiles() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // 14 old Stave copies half an hour apart on the same UTC day, plus strangers.
        let oldNames = (1...14).map { BackupPolicy.fileName(at: fixedNow.addingTimeInterval(-Double($0) * 1800), kind: .regular) }
        for name in oldNames + ["notes.txt", "stave-old.sqlite", "notes.partial"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })

        let url = try await backups.backUpNow().get()

        let left = Set(names(in: folder))
        #expect(left.contains("notes.txt"))
        #expect(left.contains("stave-old.sqlite"))
        #expect(left.contains("notes.partial"))
        #expect(left.contains(url.lastPathComponent))
        // The new copy plus the 9 newest old ones are the 10 hourly copies.
        #expect(left.subtracting(["notes.txt", "stave-old.sqlite", "notes.partial"]) == Set([url.lastPathComponent] + oldNames.prefix(9)))
    }

    @Test func prunesStalePartials() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stale = "stave-20261110-110000.sqlite.partial"
        for name in [stale, stale + "-wal", "notes.partial"] {
            try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        }
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })

        let url = try await backups.backUpNow().get()

        #expect(Set(names(in: folder)) == [url.lastPathComponent, "notes.partial"])
    }

    @Test func migrationBacksUpFirst() throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        let folder = file.deletingLastPathComponent().appendingPathComponent("older", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let olderFile = folder.appendingPathComponent(StavePaths.databaseFileName)
        let migrations = StaveDatabase.makeMigrator().migrations
        let secondNewest = migrations[migrations.count - 2]
        let queue = try DatabaseQueue(path: olderFile.path)
        try StaveDatabase.makeMigrator().migrate(queue, upTo: secondNewest)
        try queue.write { db in try Profile(name: "Before", sortIndex: 1).insert(db) }
        try queue.close()

        let opened = try StaveDatabase.open(at: olderFile, backupBeforeMigrating: true)

        let backups = folder.appendingPathComponent(BackupPolicy.folderName, isDirectory: true)
        let copies = names(in: backups)
        #expect(copies.count == 1)
        let copyName = try #require(copies.first)
        #expect(BackupPolicy.copy(fromFileName: copyName)?.kind == .premigration)
        let copy = try readOnlyQueue(backups.appendingPathComponent(copyName))
        let (applied, profiles) = try copy.read { db in
            (try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY rowid"),
             try Profile.fetchAll(db).map(\.name))
        }
        try copy.close()
        #expect(applied.last == secondNewest)
        #expect(!applied.contains(migrations.last!))
        #expect(profiles == ["Before"])
        let openedApplied = try opened.writer.read { db in try StaveDatabase.makeMigrator().appliedIdentifiers(db) }
        #expect(openedApplied.contains(migrations.last!))
        try opened.close()

        // Control: a file already at the newest migration gets no copy.
        let reopened = try StaveDatabase.open(at: olderFile, backupBeforeMigrating: true)
        try reopened.close()
        #expect(names(in: backups) == copies)
        let current = try StaveDatabase.open(at: file, backupBeforeMigrating: true)
        try current.close()
        #expect(names(in: backupsFolder(beside: file)).isEmpty)
    }

    @Test func newFileAndDefaultOpenMakeNoCopy() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("StaveTests-\(UUID().uuidString)", isDirectory: true)
        let fresh = try StaveDatabase.open(at: folder.appendingPathComponent(StavePaths.databaseFileName), backupBeforeMigrating: true)
        try fresh.close()
        #expect(names(in: folder.appendingPathComponent(BackupPolicy.folderName)).isEmpty)

        // Without the flag, an older file migrates with no copy (tests and tools keep the default).
        let olderFile = folder.appendingPathComponent("older.sqlite")
        let queue = try DatabaseQueue(path: olderFile.path)
        try StaveDatabase.makeMigrator().migrate(queue, upTo: "v1")
        try queue.close()
        let opened = try StaveDatabase.open(at: olderFile)
        try opened.close()
        #expect(names(in: folder.appendingPathComponent(BackupPolicy.folderName)).isEmpty)
    }

    @Test func newerSchemaRefusedBeforeAnyCopy() throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { _ in }
        migrator.registerMigration("v999") { db in try db.execute(sql: "CREATE TABLE future (id INTEGER)") }
        let queue = try DatabaseQueue(path: file.path)
        try migrator.migrate(queue)
        try queue.close()

        #expect(throws: StoreError.newerSchema) { try StaveDatabase.open(at: file, backupBeforeMigrating: true) }
        #expect(!FileManager.default.fileExists(atPath: backupsFolder(beside: file).path))
    }

    @Test func failedPremigrationCopyRefusesOpen() throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        let folder = file.deletingLastPathComponent().appendingPathComponent("older", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let olderFile = folder.appendingPathComponent(StavePaths.databaseFileName)
        let queue = try DatabaseQueue(path: olderFile.path)
        try StaveDatabase.makeMigrator().migrate(queue, upTo: "v1")
        try queue.close()
        // A plain file where the Backups folder should be: the copy can't be written.
        try Data("x".utf8).write(to: folder.appendingPathComponent(BackupPolicy.folderName))
        let before = try Data(contentsOf: olderFile)

        #expect(throws: StoreError.backupFailed(.folderUnavailable)) { try StaveDatabase.open(at: olderFile, backupBeforeMigrating: true) }

        #expect(try Data(contentsOf: olderFile) == before)
        let check = try quickCheck(olderFile)
        #expect(check == "ok")
        let applied = try readOnlyQueue(olderFile).read { db in try StaveDatabase.makeMigrator().appliedIdentifiers(db) }
        #expect(applied == ["v1"])
    }

    @Test func backupFailedHasAMessage() {
        #expect(StoreErrorText.message(for: StoreError.backupFailed(.diskFull)) == "Stave couldn't back up your data before updating it, so it didn't open it.")
    }

    /// A full disk is told apart from every other failure. SQLite reports a database at its page limit with the same code as a full disk.
    @Test func aFullDiskIsNamed() throws {
        let queue = try DatabaseQueue()
        do {
            try queue.write { db in
                try db.execute(sql: "PRAGMA max_page_count = 2; CREATE TABLE t (x)")
                try db.execute(sql: "INSERT INTO t VALUES (zeroblob(100000))")
            }
            Issue.record("expected the database to be full")
        } catch {
            #expect(DatabaseBackups.failure(error) == .diskFull)
        }
    }

    /// Through the copy itself: each cause keeps its name, and a read error is never called damage.
    @Test func aFailedCopyKeepsItsCause() throws {
        let (database, file) = try makeTempDatabase()
        func cause(_ code: ResultCode) -> BackupError? {
            do {
                _ = try DatabaseBackups.copy(from: database.writer, to: backupsFolder(beside: file), kind: .regular, excludedTables: [], now: fixedNow) { _ in
                    throw DatabaseError(resultCode: code)
                }
                return nil
            } catch { return error as? BackupError }
        }
        #expect(cause(.SQLITE_FULL) == .diskFull)
        #expect(cause(.SQLITE_CORRUPT) == .checkFailed)
        #expect(cause(.SQLITE_NOTADB) == .checkFailed)
        guard case .copyFailed? = cause(.SQLITE_IOERR) else { Issue.record("a read error lost its cause"); return }
    }

    /// SQLite can report a full disk as a failed write or open. With too little room left it is called a full disk; with room, it keeps its cause.
    @Test func aFullDiskReportedAsAnotherErrorIsNamed() throws {
        let (database, file) = try makeTempDatabase()
        func cause(_ code: ResultCode, free: Int64?) -> BackupError? {
            do {
                _ = try DatabaseBackups.copy(
                    from: database.writer, to: backupsFolder(beside: file), kind: .regular, excludedTables: [], now: fixedNow,
                    verify: { _ in throw DatabaseError(resultCode: code) }, freeSpace: { _ in free }
                )
                return nil
            } catch { return error as? BackupError }
        }
        #expect(cause(.SQLITE_IOERR, free: 4096) == .diskFull)
        #expect(cause(.SQLITE_CANTOPEN, free: 0) == .diskFull)
        #expect(cause(.SQLITE_CORRUPT, free: 0) == .checkFailed)
        for free in [Int64.max / 4, nil] {
            guard case .copyFailed? = cause(.SQLITE_IOERR, free: free) else { Issue.record("called a full disk with \(String(describing: free)) free"); return }
        }
        #expect(try #require(DatabaseBackups.freeSpace(file.deletingLastPathComponent())) > 0)
    }

    /// The data itself won't open on a full disk, whatever SQLite calls it: the alert says to free some space.
    @Test func aFullDiskAtLaunchIsNamed() {
        func detail(_ code: ResultCode, free: Int64?) -> String {
            StoreErrorText.openFailure(StaveDatabase.namingAFullDisk(DatabaseError(resultCode: code), free: free)).detail ?? ""
        }
        #expect(detail(.SQLITE_IOERR, free: 4096).contains("enough disk space"))
        #expect(detail(.SQLITE_CANTOPEN, free: 0).contains("enough disk space"))
        #expect(!detail(.SQLITE_IOERR, free: 1_000_000_000).contains("enough disk space"))
        #expect(!detail(.SQLITE_CANTOPEN, free: nil).contains("enough disk space"))
        #expect(!detail(.SQLITE_NOTADB, free: 0).contains("enough disk space"))
    }

    /// Damage past the first page opens fine and is met only while the copy is made: `copy` itself must call it damage.
    @Test func damageMetDuringTheCopyIsCalledDamaged() throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        let folder = file.deletingLastPathComponent()
        let damaged = folder.appendingPathComponent("damaged-page.sqlite")
        let source = try DatabaseQueue(path: damaged.path)
        let pageSize = try source.write { db in
            try db.execute(sql: "CREATE TABLE item (text TEXT)")
            for _ in 0..<200 { try db.execute(sql: "INSERT INTO item VALUES (?)", arguments: [String(repeating: "x", count: 500)]) }
            return try Int.fetchOne(db, sql: "PRAGMA page_size") ?? 4096
        }
        try source.close()
        // Page 2 is the table's root page.
        let handle = try FileHandle(forWritingTo: damaged)
        try handle.seek(toOffset: UInt64(pageSize))
        try handle.write(contentsOf: Data(repeating: 0xFF, count: pageSize))
        try handle.close()

        var readOnly = Configuration()
        readOnly.readonly = true
        let queue = try DatabaseQueue(path: damaged.path, configuration: readOnly)
        let backups = folder.appendingPathComponent("B")
        #expect(throws: BackupError.checkFailed) {
            try DatabaseBackups.copy(from: queue, to: backups, kind: .regular, excludedTables: [], now: fixedNow)
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: backups.path).isEmpty)
    }

    /// A file that is no database at all fails when it is opened, before any copy; that error is called damage too.
    @Test func aFileThatIsNoDatabaseIsCalledDamaged() throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        let folder = file.deletingLastPathComponent()
        let damaged = folder.appendingPathComponent("damaged.sqlite")
        try Data("not a database, whatever its name says".utf8).write(to: damaged)
        var readOnly = Configuration()
        readOnly.readonly = true
        do {
            let queue = try DatabaseQueue(path: damaged.path, configuration: readOnly)
            _ = try DatabaseBackups.copy(from: queue, to: folder.appendingPathComponent("B"), kind: .regular, excludedTables: [], now: fixedNow)
            Issue.record("expected the damaged file to fail")
        } catch {
            #expect(DatabaseBackups.failure(error) == .checkFailed)
        }
    }

    @Test func startMakesALaunchCopyAndStopEnds() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })
        backups.start()
        for _ in 0..<200 where backups.lastSuccess == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        backups.stop()
        #expect(backups.lastSuccess == fixedNow)
        #expect(names(in: folder) == [BackupPolicy.fileName(at: fixedNow, kind: .regular)])
    }

    // MARK: - Launch copy rule (carried fix 1)

    private func poll(_ condition: () -> Bool) async throws {
        for _ in 0..<250 where !condition() { try await Task.sleep(for: .milliseconds(20)) }
    }

    private func plantCopy(in folder: URL, minutesAgo: Double, kind: BackupKind = .regular) throws -> BackupCopy {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let date = fixedNow.addingTimeInterval(-minutesAgo * 60)
        let name = BackupPolicy.fileName(at: date, kind: kind)
        try Data("x".utf8).write(to: folder.appendingPathComponent(name))
        return BackupCopy(fileName: name, date: date, kind: kind)
    }

    @Test func startSkipsTheLaunchCopyWhenARecentOneExists() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        let recent = try plantCopy(in: folder, minutesAgo: 30)
        // A stale partial proves the launch step still prunes.
        let partial = folder.appendingPathComponent(recent.fileName + ".partial")
        try Data("x".utf8).write(to: partial)
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })
        backups.start()
        try await poll { backups.lastSuccess != nil && !FileManager.default.fileExists(atPath: partial.path) }
        backups.stop()

        #expect(names(in: folder) == [recent.fileName])
        #expect(backups.lastSuccess == recent.date)
        #expect(backups.consecutiveFailures == 0)
        #expect(backups.lastFailure == nil)
    }

    @Test func startMakesTheLaunchCopyWhenTheNewestIsTwoHoursOld() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        let old = try plantCopy(in: folder, minutesAgo: 120)
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })
        backups.start()
        try await poll { backups.lastSuccess == now }
        backups.stop()

        #expect(Set(names(in: folder)) == [old.fileName, BackupPolicy.fileName(at: fixedNow, kind: .regular)])
        #expect(backups.lastSuccess == fixedNow)
    }

    @Test func aPremigrationCopyDoesNotSkipTheLaunchCopy() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        let premigration = try plantCopy(in: folder, minutesAgo: 1, kind: .premigration)
        let now = fixedNow
        let backups = DatabaseBackups(database: database, folder: folder, now: { now })
        backups.start()
        try await poll { backups.lastSuccess == now }
        backups.stop()

        #expect(Set(names(in: folder)) == [premigration.fileName, BackupPolicy.fileName(at: fixedNow, kind: .regular)])
    }

    @Test func relaunchesInAnHourAddOneRegularCopy() async throws {
        let (database, file) = try makeTempDatabase()
        let folder = backupsFolder(beside: file)
        let first = fixedNow
        // Each launch is a new instance with its own clock reading, as a relaunch is.
        func launch(minutesAfterFirst: Double) async throws {
            let date = first.addingTimeInterval(minutesAfterFirst * 60)
            let backups = DatabaseBackups(database: database, folder: folder, now: { date })
            backups.start()
            try await poll { backups.lastSuccess != nil }
            backups.stop()
            #expect(backups.consecutiveFailures == 0)
        }
        for minutes in [0.0, 10, 25, 50] { try await launch(minutesAfterFirst: minutes) }
        #expect(names(in: folder) == [BackupPolicy.fileName(at: first, kind: .regular)])

        try await launch(minutesAfterFirst: 61)
        #expect(Set(names(in: folder)) == [
            BackupPolicy.fileName(at: first, kind: .regular),
            BackupPolicy.fileName(at: first.addingTimeInterval(61 * 60), kind: .regular),
        ])
    }

    // MARK: - Opening off the main actor (carried fix 1)

    private func olderFile(in parent: URL, upTo identifier: String? = nil) throws -> URL {
        let folder = parent.deletingLastPathComponent().appendingPathComponent("older-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(StavePaths.databaseFileName)
        let migrations = StaveDatabase.makeMigrator().migrations
        let queue = try DatabaseQueue(path: file.path)
        try StaveDatabase.makeMigrator().migrate(queue, upTo: identifier ?? migrations[migrations.count - 2])
        try queue.write { db in try Profile(name: "Before", sortIndex: 1).insert(db) }
        try queue.close()
        return file
    }

    @Test func openInBackgroundBacksUpThenMigrates() async throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        let older = try olderFile(in: file)

        let opened = try await StaveDatabase.openInBackground(at: older, backupBeforeMigrating: true)

        let backups = backupsFolder(beside: older)
        let copies = names(in: backups)
        #expect(copies.count == 1)
        #expect(copies.first.flatMap(BackupPolicy.copy(fromFileName:))?.kind == .premigration)
        let latest = try #require(StaveDatabase.makeMigrator().migrations.last)
        let applied = try await opened.writer.read { db in try StaveDatabase.makeMigrator().appliedIdentifiers(db) }
        #expect(applied.contains(latest))
        let profiles = try await opened.writer.read { db in try Profile.fetchAll(db).map(\.name) }
        #expect(profiles == ["Before"])
        try opened.close()
    }

    @Test func openInBackgroundRefusesNewerDataUntouched() async throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1") { _ in }
        migrator.registerMigration("v999") { db in try db.execute(sql: "CREATE TABLE future (id INTEGER)") }
        let queue = try DatabaseQueue(path: file.path)
        try migrator.migrate(queue)
        try queue.close()
        let before = try Data(contentsOf: file)

        do {
            _ = try await StaveDatabase.openInBackground(at: file, backupBeforeMigrating: true)
            Issue.record("expected the newer schema to be refused")
        } catch {
            #expect(error as? StoreError == StoreError.newerSchema)
        }
        #expect(try Data(contentsOf: file) == before)
        #expect(!FileManager.default.fileExists(atPath: backupsFolder(beside: file).path))
    }

    @Test func openInBackgroundFailedCopyLeavesTheFileUntouched() async throws {
        let (database, file) = try makeTempDatabase()
        try database.close()
        let older = try olderFile(in: file, upTo: "v1")
        try Data("x".utf8).write(to: backupsFolder(beside: older))
        let before = try Data(contentsOf: older)

        do {
            _ = try await StaveDatabase.openInBackground(at: older, backupBeforeMigrating: true)
            Issue.record("expected the failed copy to refuse the open")
        } catch {
            #expect(error as? StoreError == StoreError.backupFailed(.folderUnavailable))
        }
        #expect(try Data(contentsOf: older) == before)
    }
}

/// A Bool shared with a `@Sendable` closure.
final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}
