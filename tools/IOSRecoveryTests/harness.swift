import Foundation
final class NWConnection {}
final class Decoder { var needsSync = true }
final class Assembly { var needsSync = true }
final class Harness {
    let queue = DispatchQueue(label: "recovery-test")
    var connection: NWConnection? = NWConnection()
    var authenticated = true
    var lastRecoveryNs: UInt64 = 0
    var recoveryRetry: DispatchWorkItem?
    var recoveryStartedNs: UInt64 = 0
    let decoder = Decoder(), assembly = Assembly()
    var udp: NWConnection? = NWConnection()
    var udpAwaitingSync = true
    var udpDisabled = false
    var requests = 0, fallbacks = 0
    func send(_ data: Data, on conn: NWConnection) { requests += 1 }
    func fallbackToTCP(on conn: NWConnection) { fallbacks += 1; udp = nil; udpDisabled = true }
    // RECOVERY_METHOD
}
let stalled = Harness(), recovered = Harness(), replaced = Harness()
for h in [stalled, recovered, replaced] { h.queue.sync { h.requestRecovery(on: h.connection!) } }
recovered.queue.sync { recovered.decoder.needsSync = false; recovered.assembly.needsSync = false; recovered.udpAwaitingSync = false }
replaced.queue.sync { replaced.connection = NWConnection() }
Thread.sleep(forTimeInterval: 1.4)
stalled.queue.sync { precondition(stalled.fallbacks == 1 && stalled.requests >= 4, "Silent loss must retry then fall back") }
recovered.queue.sync { precondition(recovered.fallbacks == 0 && recovered.requests == 1, "Recovered streams must stop retrying") }
replaced.queue.sync { precondition(replaced.fallbacks == 0 && replaced.requests == 1, "Old connection retry must not affect replacement") }
print("PASS: silent loss recovery, recovery cancellation, stale connection isolation")
