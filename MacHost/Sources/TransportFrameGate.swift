import Foundation

/// Thread-safe pressure signal from the send queue to raw-frame submission.
/// Dropping raw captures is safe; dropping encoded P-frames breaks references.
final class TransportFrameGate {
    private let lock = NSLock()
    private var open = true
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return open }
    @discardableResult
    func update(tcpFrames: Int, pending: Bool, udp: Bool, udpFrames: Int = 0, capacity: Int = 4) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let next = udp ? udpFrames < 2 : (tcpFrames < capacity && !pending)
        let reopened = !open && next
        open = next
        return reopened
    }
}
