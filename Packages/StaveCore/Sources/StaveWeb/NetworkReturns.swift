import Foundation
import Network
import Observation

/// Counts how many times the network came back after being away, so what failed while the Mac was offline is asked for again. It reads only
/// whether a network path exists; it contacts nothing.
@MainActor @Observable
public final class NetworkReturns {
    /// The app's one watcher, started on first use.
    public static let shared: NetworkReturns = {
        let returns = NetworkReturns()
        returns.watch()
        return returns
    }()

    /// A new value means the network came back.
    public private(set) var count = 0
    @ObservationIgnored private var wasAway = false
    @ObservationIgnored private var monitor: NWPathMonitor?
    @ObservationIgnored private var settling: Task<Void, Never>?
    /// A path is reported before names resolve on it, and may drop again at once, so a return counts only once it has lasted this long.
    @ObservationIgnored private let settleTime: Duration

    init(settleTime: Duration = .seconds(2)) { self.settleTime = settleTime }

    /// One report of whether a network path exists, in the order they come. Only a change from away to back counts, once it has settled; the
    /// first report at launch does not, and a return that drops again before it settled leaves the network away.
    func pathChanged(isAvailable: Bool) {
        settling?.cancel()
        settling = nil
        guard isAvailable else {
            wasAway = true
            return
        }
        guard wasAway else { return }
        settling = Task { [weak self, settleTime] in
            do { try await Task.sleep(for: settleTime) } catch { return }
            // The sleep may have ended just before a newer report cancelled this one.
            guard !Task.isCancelled else { return }
            self?.settled()
        }
    }

    private func settled() {
        settling = nil
        wasAway = false
        count += 1
    }

    private func watch() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let isAvailable = path.status == .satisfied
            MainActor.assumeIsolated { self?.pathChanged(isAvailable: isAvailable) }
        }
        // The main queue keeps the reports in order.
        monitor.start(queue: .main)
        self.monitor = monitor
    }
}
