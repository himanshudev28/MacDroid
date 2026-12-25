import AppKit
import Foundation
import Network

/// Tells the core when the Mac's network path changes or the Mac wakes from sleep (`net_changed`).
///
/// The core's adverts (DroidDock and Quick Share over mDNS) carry this Mac's addresses and used to notice a
/// change only on a 30 s poll, and its timers do not advance while the Mac sleeps, so after a wake the old
/// address could stay on the air for most of that poll. With this the core re-reads the interfaces and
/// tests the phone link right away. Event-driven: nothing here runs while the network is quiet.
final class CoreNetWatch: @unchecked Sendable {
    static let shared = CoreNetWatch()

    private let queue = DispatchQueue(label: "droiddock.netwatch", qos: .utility)
    private var monitor: NWPathMonitor?
    private var wakeObserver: NSObjectProtocol?
    private var pending: DispatchWorkItem?
    private var sawInitialPath = false

    private init() {}

    /// Idempotent. Called once the core is running.
    func start() {
        queue.async { [self] in
            guard monitor == nil else { return }
            let m = NWPathMonitor()
            m.pathUpdateHandler = { [weak self] _ in self?.pathChanged() }
            m.start(queue: queue)
            monitor = m
            wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didWakeNotification, object: nil, queue: nil
            ) { [weak self] _ in
                // Wi-Fi needs a moment to re-associate after a wake.
                self?.schedule(reason: "wake", after: 2.0)
            }
        }
    }

    /// Runs on `queue`. The first callback only reports the path as it is at launch.
    private func pathChanged() {
        guard sawInitialPath else { sawInitialPath = true; return }
        schedule(reason: "path", after: 1.0)
    }

    /// One call to the core per burst: a Wi-Fi switch raises several path updates in a row.
    private func schedule(reason: String, after delay: TimeInterval) {
        queue.async { [self] in
            pending?.cancel()
            let work = DispatchWorkItem {
                guard Core.shared.isStarted else { return }
                Task { try? await Core.shared.netChanged(reason: reason) }
            }
            pending = work
            queue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }
}
