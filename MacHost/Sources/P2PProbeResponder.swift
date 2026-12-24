import Foundation
import Network

/// Apple peer-to-peer Wi-Fi (AWDL) diagnostic for the iPad client.
///
/// A LAN UDP control port (`port`, default 54320) answers the iPad:
///   "SSPE"            → advertise the probe services with peer-to-peer for
///                       `advertiseSeconds`, reply "SSPA"
///   "SSP1" + payload  → echoed unchanged (RTT ping)
///   "SSPR" + JSON     → the iPad's result report, written to the debug log
/// While advertising it also offers the echo on a peer-to-peer UDP listener
/// and browses for the iPad's own advertisement, so both directions are tested.
/// Advertising stays off otherwise: an active AWDL link costs the
/// infrastructure Wi-Fi that streaming uses.
final class P2PProbeResponder {
    static let defaultPort: UInt16 = 54320
    static let udpService = "_sidescreen-v._udp"
    static let tcpService = "_sidescreen._tcp"
    static let iPadService = "_sidescreen-ipad._tcp"
    static let advertiseSeconds: TimeInterval = 90

    private let port: UInt16
    private let queue = DispatchQueue(label: "com.sidescreen.p2p-probe")
    private var control: NWListener?
    private var advertisers: [NWListener] = []
    private var browser: NWBrowser?
    private var advertiseUntil: DispatchWorkItem?

    init(port: UInt16 = P2PProbeResponder.defaultPort) { self.port = port }

    func start() {
        queue.async { [self] in
            guard control == nil, let nwPort = NWEndpoint.Port(rawValue: port),
                  let listener = try? NWListener(using: .udp, on: nwPort) else { return }
            listener.newConnectionHandler = { [weak self] in self?.serve($0, label: "lan") }
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state { debugLog("P2PDiag: control port \(nwPort) failed: \(error)") }
            }
            listener.start(queue: queue)
            control = listener
        }
    }

    func stop() {
        queue.async { [self] in
            stopAdvertising(reason: "stopped")
            ListenerReleaseTracker.cancel(control)
            control = nil
        }
    }

    private func serve(_ conn: NWConnection, label: String) {
        if label != "lan" {
            debugLog("P2PDiag: incoming \(label) from \(conn.endpoint)")
            conn.stateUpdateHandler = { [weak conn] state in
                let via = conn?.currentPath?.availableInterfaces.map(\.name).joined(separator: ",") ?? "?"
                debugLog("P2PDiag: \(label) connection \(state) via [\(via)]")
            }
        }
        conn.start(queue: queue)
        receive(on: conn, label: label)
    }

    private func receive(on conn: NWConnection, label: String) {
        conn.receiveMessage { [weak self, weak conn] data, _, _, error in
            guard let self, let conn, error == nil, let data, data.count >= 4 else { return }
            switch String(decoding: data.prefix(4), as: UTF8.self) {
            case "SSP1":
                conn.send(content: data, completion: .idempotent)
            case "SSPE":
                self.startAdvertising()
                conn.send(content: Data("SSPA".utf8), completion: .idempotent)
            case "SSPR":
                debugLog("P2PDiag report (\(label) from \(conn.endpoint)): \(String(decoding: data.dropFirst(4), as: UTF8.self))")
            default:
                break
            }
            self.receive(on: conn, label: label)
        }
    }

    /// queue only
    private func startAdvertising() {
        advertiseUntil?.cancel()
        let expiry = DispatchWorkItem { [weak self] in self?.stopAdvertising(reason: "timeout") }
        advertiseUntil = expiry
        queue.asyncAfter(deadline: .now() + Self.advertiseSeconds, execute: expiry)
        guard advertisers.isEmpty else { return }
        let name = "\(Host.current().localizedName ?? "Mac")-\(port)"
        for (type, params) in [(Self.udpService, NWParameters.udp), (Self.tcpService, NWParameters.tcp)] {
            params.includePeerToPeer = true
            guard let listener = try? NWListener(using: params) else { continue }
            listener.service = NWListener.Service(name: name, type: type)
            listener.newConnectionHandler = { [weak self] in self?.serve($0, label: "p2p \(type)") }
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: debugLog("P2PDiag: advertising \(type) on port \(listener.port?.rawValue ?? 0)")
                case .failed(let error), .waiting(let error): debugLog("P2PDiag: advertise \(type) \(state): \(error)")
                default: break
                }
            }
            listener.serviceRegistrationUpdateHandler = { change in
                debugLog("P2PDiag: \(type) registration \(change)")
            }
            listener.start(queue: queue)
            advertisers.append(listener)
        }
        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.iPadService, domain: nil), using: params)
        browser.stateUpdateHandler = { state in debugLog("P2PDiag: Mac browse \(Self.iPadService) \(state)") }
        browser.browseResultsChangedHandler = { results, _ in
            let found = results.map { "\($0.endpoint) via [\($0.interfaces.map(\.name).joined(separator: ","))]" }
            debugLog("P2PDiag: Mac sees iPad service: \(found.isEmpty ? "none" : found.joined(separator: "; "))")
        }
        browser.start(queue: queue)
        self.browser = browser
        debugLog("P2PDiag: peer-to-peer advertising on for \(Int(Self.advertiseSeconds)) s")
    }

    /// queue only
    private func stopAdvertising(reason: String) {
        advertiseUntil?.cancel(); advertiseUntil = nil
        guard !advertisers.isEmpty || browser != nil else { return }
        advertisers.forEach { ListenerReleaseTracker.cancel($0) }
        advertisers.removeAll()
        browser?.cancel(); browser = nil
        debugLog("P2PDiag: peer-to-peer advertising off (\(reason))")
    }
}
