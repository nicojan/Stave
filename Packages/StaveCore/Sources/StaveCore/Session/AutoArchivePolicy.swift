import Foundation

/// "Archive idle tabs after" (decision 34, question 27): off by default, following Arc.
public enum AutoArchiveAfter: String, Codable, Sendable, CaseIterable {
    case never, hours12, day1, days7, days30

    /// The setting's label in Settings ▸ Tabs.
    public static let settingTitle = "Archive idle tabs after"

    public var title: String {
        switch self {
        case .never: "Never"
        case .hours12: "12 hours"
        case .day1: "1 day"
        case .days7: "7 days"
        case .days30: "30 days"
        }
    }

    /// How long a tab may go unviewed; nil for `.never`, which archives nothing.
    public var interval: TimeInterval? {
        let hour: TimeInterval = 3600
        switch self {
        case .never: return nil
        case .hours12: return 12 * hour
        case .day1: return 24 * hour
        case .days7: return 7 * 24 * hour
        case .days30: return 30 * 24 * hour
        }
    }
}

/// What the policy needs to know about one tab; read from the store by `archiveIdleTabs`.
public struct AutoArchiveCandidate: Sendable, Equatable {
    public let tabID: UUID
    public let section: SlotSection
    public let slotKind: SlotKind
    public let lastActiveAt: Date

    public init(tabID: UUID, section: SlotSection, slotKind: SlotKind, lastActiveAt: Date) {
        self.tabID = tabID; self.section = section; self.slotKind = slotKind; self.lastActiveAt = lastActiveAt
    }
}

/// Which tabs go to the archive when idle. Pure.
public enum AutoArchivePolicy {
    /// Only a regular tab in a plain slot, not viewed for longer than the limit. Never a pinned tab, an Essential, a tab shown in any
    /// window, or a busy one (playing media, holding pop-ups, downloading, a JavaScript dialog waiting). A split slot stays out until
    /// split-slot archiving (2.x): `closeTab` deletes the whole slot and would take the partner tab with it, unarchived. Nothing for `.never`.
    public static func toArchive(
        _ candidates: [AutoArchiveCandidate], now: Date, limit: AutoArchiveAfter, shown: Set<UUID>, busy: Set<UUID>
    ) -> [UUID] {
        guard let interval = limit.interval else { return [] }
        return candidates
            .filter { candidate in
                candidate.section == .regular && candidate.slotKind == .tab
                    && now.timeIntervalSince(candidate.lastActiveAt) > interval
                    && !shown.contains(candidate.tabID) && !busy.contains(candidate.tabID)
            }
            .map(\.tabID)
    }
}

/// Orders the check against launch: one asked for before the saved windows are restored (and their selected tabs registered with
/// `LivePageRegistry`) runs nothing, and is run once, when launch completes. The app's timer calls it, so the ordering is tested without the app.
@MainActor
public final class AutoArchiveSchedule {
    /// How often the check runs while Stave is open.
    public static let interval: TimeInterval = 900

    private let check: @MainActor () -> Void
    private var isLaunchComplete = false
    private var isCheckWaiting = false

    public init(check: @escaping @MainActor () -> Void) {
        self.check = check
    }

    /// Runs the check now, or (before launch completes) remembers to run it then.
    public func requestCheck() {
        guard isLaunchComplete else { isCheckWaiting = true; return }
        check()
    }

    /// The saved windows are restored. Runs a check that was asked for earlier, once; later calls run nothing.
    public func launchCompleted() {
        guard !isLaunchComplete else { return }
        isLaunchComplete = true
        guard isCheckWaiting else { return }
        isCheckWaiting = false
        check()
    }
}

/// Notices a wall clock that jumped between two checks (the user changed it, or a bad network time arrived), because idle time is measured
/// with the wall clock and a jump forward would make every tab look old at once. The monotonic clock is the reference: it keeps counting
/// through sleep, so a Mac that slept overnight is not a jump (sleep still counts as idle, decision 34). A jump skips that check and the
/// next one starts from the new reading. Pure: the caller passes both clocks in.
public struct ClockJumpGuard: Sendable {
    public enum Verdict: Sendable, Equatable {
        case proceed
        case skip(Reason)
    }

    public enum Reason: Sendable, Equatable {
        case wallClockWentBack
        case wallClockJumpedForward
        /// The first check since the Mac started: there is nothing to compare the clock with yet.
        case noReference
    }

    /// How much more the wall clock may advance than the monotonic clock before it counts as a jump.
    public static let allowedExtra: TimeInterval = 3600

    private(set) var lastWall: Date?
    private var lastInstant: ContinuousClock.Instant?

    /// Whether the next verdict has an earlier reading to measure from.
    var hasReference: Bool { lastWall != nil }

    public init() {}

    /// Before the first check since launch: takes the reading the last run stored as the reference, if the Mac hasn't restarted since (`now`'s
    /// uptime can only be compared within one start). After a restart there is no reference, and the first check archives nothing.
    public mutating func resume(from stored: ClockReading?, now: ClockReading, instant: ContinuousClock.Instant) {
        guard lastWall == nil, let stored, stored.bootID == now.bootID, stored.uptime <= now.uptime else { return }
        lastWall = stored.wall
        lastInstant = instant.advanced(by: .seconds(stored.uptime - now.uptime))
    }

    /// The verdict for a check at these two readings, which also become the reference for the next one. The first check has no reference and
    /// is skipped: a Mac can start with a wrong clock and correct it minutes later, which the next check then sees.
    public mutating func verdict(wall: Date, instant: ContinuousClock.Instant) -> Verdict {
        defer { lastWall = wall; lastInstant = instant }
        guard let lastWall, let lastInstant else { return .skip(.noReference) }
        let wallElapsed = wall.timeIntervalSince(lastWall)
        if wallElapsed < 0 { return .skip(.wallClockWentBack) }
        let (seconds, attoseconds) = lastInstant.duration(to: instant).components
        let continuousElapsed = TimeInterval(seconds) + TimeInterval(attoseconds) / 1e18
        if wallElapsed > continuousElapsed + Self.allowedExtra { return .skip(.wallClockJumpedForward) }
        return .proceed
    }
}

/// The wall clock beside the time since the Mac started, which nobody can set. Kept across launches (`SettingKeys.autoArchiveClock`).
public struct ClockReading: Codable, Sendable, Equatable {
    /// Names this start of the Mac; `uptime` means nothing in another one.
    public let bootID: String
    public let wall: Date
    /// Seconds since the Mac started, sleep included.
    public let uptime: TimeInterval

    public init(bootID: String, wall: Date, uptime: TimeInterval) {
        self.bootID = bootID; self.wall = wall; self.uptime = uptime
    }

    /// Both clocks now; nil when macOS doesn't name its start.
    public static func current(wall: Date) -> ClockReading? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return nil }
        let bootID = String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
        // CLOCK_MONOTONIC_RAW keeps counting through sleep on macOS, as `ContinuousClock` does.
        return ClockReading(bootID: bootID, wall: wall, uptime: TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9)
    }
}

/// The clock went back past a time Stave had seen. Until it passes that time again it may be the one that is wrong, so each restart of the Mac
/// starts the idle count again. A time years ahead was simply wrong and is never reached: after `limit` restarts the count is left alone, until
/// the clock does pass that time (it was behind all along), which starts it a last time.
public struct ClockDoubt: Codable, Sendable, Equatable {
    public static let limit = 5

    public let until: Date
    public let restarts: Int

    public init(until: Date, restarts: Int = 0) {
        self.until = until; self.restarts = restarts
    }

    /// Whether this restart of the Mac starts the idle count again.
    func restartsCount(wall: Date) -> Bool { wall >= until || restarts < Self.limit }

    /// What is left of the doubt after a restart that did: nil once the clock has passed the time.
    func afterRestart(wall: Date) -> ClockDoubt? {
        wall >= until ? nil : ClockDoubt(until: until, restarts: restarts + 1)
    }
}
