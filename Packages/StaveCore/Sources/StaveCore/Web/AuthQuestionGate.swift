import Foundation

/// What one sign-in question is about: the protection space (host and port as `AuthChallenge.host` names them, scheme, realm, method, proxy
/// or not). Challenges with the same space are one question; `http` and `https` never share an answer.
public struct AuthSpace: Hashable, Sendable {
    public let host: String
    /// The protection space's `protocol`, lowercased (`http`, `https`; empty for none).
    public let scheme: String
    public let realm: String?
    public let method: String
    public let isProxy: Bool

    public init(host: String, scheme: String?, realm: String?, method: String, isProxy: Bool) {
        self.host = host
        self.scheme = scheme?.lowercased() ?? ""
        self.realm = realm
        self.method = method
        self.isProxy = isProxy
    }
}

/// Keeps a page's sign-in challenges from locking its window (plan 5, Task 11), one gate per page, like `PageDialogGate` for dialogs.
///
/// - Challenges for the same space that arrive while its question is open join it: one sheet answers them all, and every waiter gets the
///   same answer.
/// - At most `waitingLimit` different questions are open at once; a challenge beyond that is refused without asking.
/// - After `cancelLimit` questions the user cancelled on one site (`site`, the page's committed site), every later challenge there is
///   refused without asking until the user reloads the page or enters an address (`userLoad` changes), or signs in on that site. The count
///   lives through the page's own navigations, so a 401 page that reloads itself can't ask for ever: Firefox's rule
///   (`PromptAbuseHelper` in `LoginManagerAuthPrompter.sys.mjs`; Chrome has no count). Only the user's Cancel counts: a question the
///   system dropped (stale page, commit, failed load, closed tab) has no reply (nil) and costs nothing.
///
/// A refused, dropped or cancelled challenge all give nil: the caller sends `.rejectProtectionSpace`.
@MainActor
public final class AuthQuestionGate {
    public static let cancelLimit = 3
    public static let waitingLimit = 5

    private var open: [AuthSpace: [CheckedContinuation<AuthReply?, Never>]] = [:]
    private var userLoad: Int?
    private var cancels: [String: Int] = [:]

    public init() {}

    /// How many different questions are open now (for tests).
    public var openCount: Int { open.count }

    /// The answer for `space`. `perform` asks the user (it is called only for the question's first challenge): the user's reply, or nil when
    /// the system dropped the question. `userLoad` counts the loads the user started in this page (`LivePage.userLoadCount`).
    public func ask(_ space: AuthSpace, site: String, userLoad: Int, perform: @MainActor () async -> AuthReply?) async -> AuthAnswer? {
        guard let reply = await reply(space, site: site, userLoad: userLoad, perform: perform), case .signedIn(let answer) = reply else { return nil }
        return answer
    }

    private func reply(_ space: AuthSpace, site: String, userLoad current: Int, perform: @MainActor () async -> AuthReply?) async -> AuthReply? {
        if userLoad != current {
            userLoad = current
            cancels = [:]
        }
        guard cancels[site, default: 0] < Self.cancelLimit else { return nil }
        if open[space] != nil {
            return await withCheckedContinuation { open[space]?.append($0) }
        }
        guard open.count < Self.waitingLimit else { return nil }
        open[space] = []
        let reply = await perform()
        // A reply to a question from before the user's latest load says nothing about that load.
        if userLoad == current {
            switch reply {
            case .cancelled: cancels[site, default: 0] += 1
            case .signedIn: cancels[site] = nil
            case nil: break
            }
        }
        let joined = open.removeValue(forKey: space) ?? []
        for waiter in joined { waiter.resume(returning: reply) }
        return reply
    }
}
