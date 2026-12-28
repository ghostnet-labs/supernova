import Network

/// Calls `action` each time the network comes back, so that what failed without it is repeated at once.
/// Once for each return: a server that fails while the network is up is not asked again.
@MainActor
final class NetworkReturn {
    private let monitor = NWPathMonitor()
    private let action: () -> Void
    private var isDown = false

    init(_ action: @escaping () -> Void) {
        self.action = action
        monitor.pathUpdateHandler = { [weak self] path in
            let isUp = path.status == .satisfied
            MainActor.assumeIsolated { self?.changed(isUp: isUp) }
        }
        monitor.start(queue: .main)
    }

    func changed(isUp: Bool) {
        if isUp && isDown { action() }
        isDown = !isUp
    }
}
