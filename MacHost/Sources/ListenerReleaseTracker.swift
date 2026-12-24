import Foundation
import Network
import os

/// NWListener.cancel() returns at once but frees the socket later, when the
/// listener reaches `.cancelled`. Restarting the service in quick succession
/// (Start pressed twice, display count changed while streaming) bound the new
/// listeners before the old ones had let go of their ports. `StreamingServer`
/// cancels listeners through here, and `start()` waits for its ports.
enum ListenerReleaseTracker {
    private static let lock = NSLock()
    private static var groups: [UInt16: DispatchGroup] = [:]

    /// Cancels `listener`; its port counts as busy until the listener reports
    /// `.cancelled` (or `.failed`). A listener that never bound has no port to wait for.
    static func cancel(_ listener: NWListener?) {
        guard let listener else { return }
        guard let port = listener.port?.rawValue, port != 0 else {
            listener.cancel()
            return
        }
        let group: DispatchGroup = lock.withLock {
            if let group = groups[port] { return group }
            let group = DispatchGroup()
            groups[port] = group
            return group
        }
        group.enter()
        let left = OSAllocatedUnfairLock(initialState: false)
        listener.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed:
                let first = left.withLock { done -> Bool in
                    defer { done = true }
                    return !done
                }
                if first { group.leave() }
            default:
                break
            }
        }
        listener.cancel()
    }

    /// Returns once every listener cancelled on `ports` has released it, or
    /// after `timeout` (the bind then reports the conflict as before).
    static func waitForRelease(of ports: [UInt16], timeout: TimeInterval) async {
        let pending = lock.withLock { ports.filter { $0 != 0 }.compactMap { groups[$0] } }
        for group in pending {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumed = OSAllocatedUnfairLock(initialState: false)
                let resume: @Sendable () -> Void = {
                    let first = resumed.withLock { done -> Bool in
                        defer { done = true }
                        return !done
                    }
                    if first { continuation.resume() }
                }
                group.notify(queue: .global(), execute: resume)
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: resume)
            }
        }
    }
}
