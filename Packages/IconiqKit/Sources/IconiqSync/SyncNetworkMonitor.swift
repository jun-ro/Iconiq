import Foundation
import Network

/// Whether the phone is currently on Wi-Fi. Injected into `SyncManager` so tests can fake it.
public protocol SyncNetworkMonitoring: Sendable {
    func isOnWiFi() async -> Bool
}

/// `NWPathMonitor`-backed monitor. Reports Wi-Fi only when the current path is Wi-Fi
/// (an unknown/expensive path counts as not Wi-Fi, which is the safe side for the Wi-Fi-only rule).
public final class PathSyncNetworkMonitor: SyncNetworkMonitoring, @unchecked Sendable {
    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "iconiq.sync.network")
    private let lock = NSLock()
    private var onWiFi = false

    public init(start: Bool = true) {
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            self.lock.withLock { self.onWiFi = wifi }
        }
        if start { monitor.start(queue: queue) }
    }

    public func isOnWiFi() async -> Bool {
        lock.withLock { onWiFi }
    }
}
