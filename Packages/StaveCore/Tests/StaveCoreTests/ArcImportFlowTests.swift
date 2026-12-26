import Foundation
import Testing
@testable import StaveCore

/// A flag a `@Sendable` test closure can flip.
final class FailSwitch: @unchecked Sendable {
    private let lock = NSLock()
    private var flag: Bool
    init(_ value: Bool) { flag = value }
    var value: Bool {
        get { lock.withLock { flag } }
        set { lock.withLock { flag = newValue } }
    }
}

@MainActor
struct ArcImportFlowTests {
    private func makeStore() throws -> OrganizationStore {
        let clock = TestClock()
        return try makeTempStore(now: clock.now).0
    }

    /// A throwaway folder; the caller never touches the real Arc folder.
    private func tempFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("stave-flow-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeHome(fixture: String = "basic") throws -> URL {
        let home = try tempFolder()
        let arc = home.appendingPathComponent("Library/Application Support/Arc", isDirectory: true)
        try FileManager.default.createDirectory(at: arc, withIntermediateDirectories: true)
        try arcFixture(fixture).write(to: arc.appendingPathComponent("StorableSidebar.json"))
        return home
    }

    private func workspaceCount(_ store: OrganizationStore) throws -> Int {
        try store.profiles().reduce(0) { $0 + (try store.workspaces(profileID: $1.id).count) }
    }

    private func flow(_ store: OrganizationStore, _ revision: StoreRevision, home: URL) -> ArcImportFlow {
        ArcImportFlow(store: store, revision: revision, source: .arcOnThisMac(home: home))
    }

    private func hasRegularTabs(_ summary: ArcImportSummary) -> Bool {
        summary.imported.contains { !$0.contains("pinned") && ($0.hasSuffix(" tab") || $0.hasSuffix(" tabs")) }
    }

    @Test func importsFromAHome() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let home = try makeHome()
        let flow = flow(store, revision, home: home)
        #expect(flow.phase == .ready)
        #expect(flow.previousImport == nil)
        await flow.start()
        guard case .finished(let summary) = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
        #expect(summary.imported == ["2 workspaces", "1 folder", "4 pinned tabs", "2 Essentials"])
        #expect(revision.value == 1)
        #expect(try store.lastImport(source: .arc) != nil)
    }

    @Test func repeatAsksFirst() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let home = try makeHome()
        await flow(store, revision, home: home).start()
        let first = try #require(try store.lastImport(source: .arc))
        let before = try workspaceCount(store)

        let second = flow(store, revision, home: home)
        #expect(second.previousImport == first)
        await second.start()
        #expect(second.phase == .confirmRepeat(previous: first))
        second.cancelRepeat()
        #expect(second.phase == .ready)
        #expect(try workspaceCount(store) == before)
        #expect(revision.value == 1)

        await second.start()
        await second.confirmRepeat()
        guard case .finished = second.phase else { Issue.record("phase was \(second.phase)"); return }
        #expect(try workspaceCount(store) > before)
        #expect(revision.value == 2)
    }

    @Test func laterStartOnTheSameFlowUsesTheNewDate() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let flow = flow(store, revision, home: try makeHome())
        await flow.start()
        let date = try #require(try store.lastImport(source: .arc))
        #expect(flow.previousImport == date)
        await flow.start()
        #expect(flow.phase == .confirmRepeat(previous: date))
    }

    @Test func confirmRepeatOutsideConfirmationStillRuns() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let flow = flow(store, revision, home: try makeHome())
        await flow.confirmRepeat()
        guard case .finished = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
    }

    @Test func startWhileImportingIsIgnored() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let flow = flow(store, revision, home: try makeHome())
        async let a: Void = flow.start()
        async let b: Void = flow.start()
        _ = await (a, b)
        // Whichever call ran first imported; the other either no-oped or asked to confirm. Never two imports.
        #expect(revision.value == 1)
        // basic.json brings 2 workspaces on top of the profile's Home workspace.
        let reference = try makeStore()
        let referenceReport = try ArcImporter.run(sidebar: try arcFixture("basic"), localState: nil, options: .init(), into: reference)
        #expect(try workspaceCount(store) == (try workspaceCount(reference)))
        #expect(referenceReport.imported.workspaces == 2)
    }

    @Test func confirmRepeatWhileImportingIsIgnored() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let flow = flow(store, revision, home: try makeHome())
        async let a: Void = flow.start()
        async let b: Void = flow.confirmRepeat()
        _ = await (a, b)
        #expect(revision.value == 1)
        let reference = try makeStore()
        _ = try ArcImporter.run(sidebar: try arcFixture("basic"), localState: nil, options: .init(), into: reference)
        #expect(try workspaceCount(store) == (try workspaceCount(reference)))
    }

    /// Two sheets opened before either imported both saw no earlier import. The check inside the import's transaction lets one through
    /// and refuses the other, which writes nothing and asks to confirm next time.
    @Test func repeatImportCheckedInsideTheTransaction() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let home = try makeHome()
        let first = flow(store, revision, home: home), second = flow(store, revision, home: home)
        async let a: Void = first.start()
        async let b: Void = second.start()
        _ = await (a, b)

        let phases = [first.phase, second.phase]
        #expect(phases.filter { if case .finished = $0 { true } else { false } }.count == 1)
        #expect(phases.contains(.failed(ArcImportCopy.errorMessage(for: StoreError.importChanged))))
        #expect(revision.value == 1)
        let reference = try makeStore()
        _ = try ArcImporter.run(sidebar: try arcFixture("basic"), localState: nil, options: .init(), into: reference)
        #expect(try workspaceCount(store) == (try workspaceCount(reference)))

        let refused = summary(of: first.phase) == nil ? first : second
        let date = try #require(try store.lastImport(source: .arc))
        #expect(refused.previousImport == date)
        await refused.start()
        #expect(refused.phase == .confirmRepeat(previous: date))
    }

    private func summary(of phase: ArcImportFlow.Phase) -> ArcImportSummary? {
        if case .finished(let summary) = phase { summary } else { nil }
    }

    @Test func refusedImportHasItsOwnMessage() {
        #expect(ArcImportCopy.errorMessage(for: StoreError.importChanged) == StoreErrorText.message(for: StoreError.importChanged))
        #expect(StoreErrorText.message(for: StoreError.importChanged) == "Stave imported from Arc while this was open, so it didn't import a second time. Nothing was changed.")
    }

    private struct ReadFailure: Error {}

    @Test func unreadableHistoryFailsSafe() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let flow = ArcImportFlow(store: store, revision: revision, source: .arcOnThisMac(home: try makeHome()), readLastImport: { _ in throw ReadFailure() })
        let before = try workspaceCount(store)
        await flow.start()
        #expect(flow.phase == .failed(ArcImportCopy.historyUnreadable))
        await flow.confirmRepeat()
        #expect(flow.phase == .failed(ArcImportCopy.historyUnreadable))
        #expect(try workspaceCount(store) == before)
        #expect(revision.value == 0)
        #expect(try store.lastImport(source: .arc) == nil)
    }

    @Test func confirmRepeatBeforeStartWithUnreadableHistoryFailsSafe() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let flow = ArcImportFlow(store: store, revision: revision, source: .arcOnThisMac(home: try makeHome()), readLastImport: { _ in throw ReadFailure() })
        let before = try workspaceCount(store)
        await flow.confirmRepeat() // no start() first: the unknown history must still block the import
        #expect(flow.phase == .failed(ArcImportCopy.historyUnreadable))
        #expect(try workspaceCount(store) == before)
        #expect(revision.value == 0)
        #expect(try store.lastImport(source: .arc) == nil)
    }

    @Test func historyReadableAgainAllowsTheImport() async throws {
        let store = try makeStore()
        let broken = FailSwitch(true)
        let flow = ArcImportFlow(store: store, revision: StoreRevision(), source: .arcOnThisMac(home: try makeHome()), readLastImport: {
            if broken.value { throw ReadFailure() }
            return try $0.lastImport(source: .arc)
        })
        await flow.start()
        #expect(flow.phase == .failed(ArcImportCopy.historyUnreadable))
        broken.value = false
        await flow.start()
        guard case .finished = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
    }

    @Test func historyUnreadableAfterSuccessStillAsksNextTime() async throws {
        let store = try makeStore()
        let calls = FailSwitch(false)
        let flow = ArcImportFlow(store: store, revision: StoreRevision(), source: .arcOnThisMac(home: try makeHome()), readLastImport: {
            // The init read succeeds (no history); every later read fails.
            if calls.value { throw ReadFailure() }
            calls.value = true
            return try $0.lastImport(source: .arc)
        })
        await flow.start()
        guard case .finished = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
        #expect(flow.previousImport != nil)
        await flow.start()
        let previous = try #require(flow.previousImport)
        #expect(flow.phase == .confirmRepeat(previous: previous))
    }

    /// The date kept when the re-read after an import failed is only a stand-in: once the history can be read, the confirmed import uses the
    /// real one instead of being refused as "imported while this was open".
    @Test func confirmedRepeatAfterAFailedReReadImports() async throws {
        let clock = TestClock()
        let (store, _, _) = try makeTempStore(now: clock.now)
        let broken = FailSwitch(false)
        let flow = ArcImportFlow(store: store, revision: StoreRevision(), source: .arcOnThisMac(home: try makeHome()), readLastImport: {
            if broken.value {
                clock.advance(by: 60)
                throw ReadFailure()
            }
            return try $0.lastImport(source: .arc)
        })
        broken.value = true
        // The first read, at init, worked; the one after the import fails, a minute after the import's own date.
        await flow.start()
        guard case .finished = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
        await flow.start()
        guard case .confirmRepeat = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
        broken.value = false
        await flow.confirmRepeat()
        guard case .finished = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
    }

    @Test func historyCopy() {
        #expect(ArcImportCopy.historyUnreadable == "Stave couldn't check whether you've imported from Arc before, so it didn't import.")
    }

    @Test func unpinnedOptionIsPassed() async throws {
        let store = try makeStore()
        let flow = flow(store, StoreRevision(), home: try makeHome())
        flow.includeUnpinnedTabs = true
        await flow.start()
        guard case .finished(let summary) = flow.phase else { Issue.record("phase was \(flow.phase)"); return }
        #expect(hasRegularTabs(summary))

        let off = try makeStore()
        let offFlow = self.flow(off, StoreRevision(), home: try makeHome())
        await offFlow.start()
        guard case .finished(let offSummary) = offFlow.phase else { Issue.record("phase was \(offFlow.phase)"); return }
        #expect(!hasRegularTabs(offSummary))
    }

    @Test func pickedFileImportsAndFailureLeavesNoRecord() async throws {
        let store = try makeStore()
        let revision = StoreRevision()
        let folder = try tempFolder()
        let bad = folder.appendingPathComponent("picked.json")
        try Data("{}".utf8).write(to: bad)
        let flow = ArcImportFlow(store: store, revision: revision, source: .pickedFile(bad))
        let before = try workspaceCount(store)
        await flow.start()
        #expect(flow.phase == .failed("This file doesn't contain an Arc sidebar."))
        #expect(try store.lastImport(source: .arc) == nil)
        #expect(revision.value == 0)
        #expect(try workspaceCount(store) == before)
    }

    @Test func missingFileFails() async throws {
        let store = try makeStore()
        let missing = try tempFolder().appendingPathComponent("nope.json")
        let revision = StoreRevision()
        let flow = ArcImportFlow(store: store, revision: revision, source: .pickedFile(missing))
        let before = try workspaceCount(store)
        await flow.start()
        #expect(flow.phase == .failed("Stave couldn't read this file."))
        #expect(revision.value == 0)
        #expect(try store.lastImport(source: .arc) == nil)
        #expect(try workspaceCount(store) == before)
    }

    @Test func offerRules() async throws {
        let home = try makeHome()
        let empty = try tempFolder()

        let store = try makeStore()
        #expect(try ArcImportFlow.shouldOfferOnFirstRun(arcHome: home, store: store))
        #expect(try !ArcImportFlow.shouldOfferOnFirstRun(arcHome: empty, store: store))

        try store.setSetting(SettingKeys.firstRunCompleted, true)
        #expect(try !ArcImportFlow.shouldOfferOnFirstRun(arcHome: home, store: store))

        let imported = try makeStore()
        await flow(imported, StoreRevision(), home: home).start()
        #expect(try !ArcImportFlow.shouldOfferOnFirstRun(arcHome: home, store: imported))
    }
}
