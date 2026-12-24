import Combine
import Foundation
import Network
import SideScreenPairing

struct PairingCodeTarget: Equatable {
    let port: UInt16
    let token: Data
    let name: String
}

struct PairingCodeDisplay {
    var available = false
    var code: String?
    var expiresAt: Date?
    var remaining = 0
    var message = "Starting code pairing…"
}

/// One bounded pairing listener per live wireless display; no capture or stream
/// client is replaced while a phone is entering its code.
final class PairingCodeRegistry: ObservableObject {
    static let shared = PairingCodeRegistry()
    @Published private(set) var displays: [UInt16: PairingCodeDisplay] = [:]
    var portsChanged: (() -> Void)? // main thread
    private let queue = DispatchQueue(label: "com.sidescreen.code-pairing.server", qos: .userInitiated)
    private var endpoints: [UInt16: Endpoint] = [:]

    private final class Endpoint {
        let target: PairingCodeTarget
        let gate = PairingCodeGate()
        var verifier: CodeVerifier?
        var listener: NWListener?
        var ready = false
        var message = "Generate a code to pair without a camera."
        var expiryTask: DispatchWorkItem?
        var generation = UUID()
        var connections: [UUID: NWConnection] = [:]
        init(_ target: PairingCodeTarget) { self.target = target }
        func stop() {
            gate.invalidate(); verifier = nil
            generation = UUID()
            expiryTask?.cancel(); expiryTask = nil
            connections.values.forEach { $0.cancel() }; connections.removeAll()
            ListenerReleaseTracker.cancel(listener); listener = nil; ready = false
        }
    }

    func configure(_ targets: [PairingCodeTarget]) {
        queue.async { [self] in
            for (port, endpoint) in endpoints where !targets.contains(endpoint.target) {
                endpoint.stop(); endpoints.removeValue(forKey: port)
            }
            for target in targets where endpoints[target.port] == nil && target.port <= 65532 {
                let endpoint = Endpoint(target); endpoints[target.port] = endpoint
                do {
                    let parameters = NWParameters.tcp
                    parameters.allowLocalEndpointReuse = true
                    let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: target.port + 3)!)
                    endpoint.listener = listener
                    listener.newConnectionHandler = { [weak self, weak endpoint] connection in
                        guard let self, let endpoint else { connection.cancel(); return }
                        self.accept(connection, endpoint: endpoint)
                    }
                    listener.stateUpdateHandler = { [weak self, weak endpoint] state in
                        guard let self, let endpoint, self.endpoints[target.port] === endpoint else { return }
                        switch state {
                        case .ready: endpoint.ready = true; self.publish(portsChanged: true)
                        case .failed:
                            endpoint.stop(); endpoint.message = "Code pairing is unavailable. QR pairing is still available."
                            self.publish(portsChanged: true)
                        default: break
                        }
                    }
                    listener.start(queue: queue)
                } catch {
                    endpoint.message = "Code pairing port is unavailable. QR pairing is still available."
                }
            }
            publish()
        }
    }

    func generate(port: UInt16) {
        queue.async { [self] in
            guard let endpoint = endpoints[port], endpoint.ready else { return }
            // Replacing a code also invalidates all in-progress exchanges.
            endpoint.connections.values.forEach { $0.cancel() }; endpoint.connections.removeAll()
            do {
                endpoint.expiryTask?.cancel()
                endpoint.generation = UUID()
                let generation = endpoint.generation
                endpoint.verifier = try CodeVerifier(code: endpoint.gate.generate())
                endpoint.message = "Enter this code on Android or iOS. Valid for 2 minutes, once only."
                let expiry = DispatchWorkItem { [weak self, weak endpoint] in
                    guard let self, let endpoint, self.endpoints[port] === endpoint,
                          endpoint.generation == generation else { return }
                    endpoint.gate.invalidate(); endpoint.verifier = nil
                    endpoint.message = "Code expired. Generate a new code to pair."
                    self.publish()
                }
                endpoint.expiryTask = expiry
                queue.asyncAfter(deadline: .now() + 120, execute: expiry)
            } catch { endpoint.gate.invalidate(); endpoint.verifier = nil }
            publish()
        }
    }

    func stop() { configure([]) }

    private func publish(portsChanged: Bool = false) {
        let snapshot = endpoints.mapValues { endpoint in
            PairingCodeDisplay(available: endpoint.ready, code: endpoint.gate.code,
                expiresAt: endpoint.gate.expiresAt, remaining: endpoint.gate.remaining, message: endpoint.message)
        }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.displays = snapshot
            if portsChanged { self.portsChanged?() }
        }
    }

    private func accept(_ connection: NWConnection, endpoint: Endpoint) {
        guard endpoint.ready, endpoints[endpoint.target.port] === endpoint, endpoint.connections.count < 8 else {
            connection.cancel(); return
        }
        let id = UUID()
        endpoint.connections[id] = connection
        let close: () -> Void = { [weak endpoint, weak connection] in
            endpoint?.connections.removeValue(forKey: id); connection?.cancel()
        }
        let deadline = DispatchWorkItem(block: close)
        queue.asyncAfter(deadline: .now() + 10, execute: deadline)
        func reject(_ error: Error) {
            let reason = (error as? CodePairingError) ?? .invalidMessage
            PairingWire.send(["v": "1", "error": reason.rawValue], on: connection) { _ in deadline.cancel(); close() }
        }
        connection.stateUpdateHandler = { [weak self, weak endpoint, weak connection] state in
            guard let self, let endpoint, let connection else { return }
            switch state {
            case .ready:
                connection.stateUpdateHandler = nil
                PairingWire.receive(on: connection) { result in
                    do {
                        guard self.endpoints[endpoint.target.port] === endpoint,
                              endpoint.connections[id] === connection else { throw CodePairingError.unavailable }
                        let hello = try result.get()
                        let ticket = try endpoint.gate.reserve()
                        self.publish()
                        guard let verifier = endpoint.verifier else { throw CodePairingError.unavailable }
                        let challenge = try verifier.challenge(hello, port: endpoint.target.port,
                            pair: CodePairing.pairingID(endpoint.target.token))
                        PairingWire.send(challenge.response, on: connection) { error in
                            if let error { reject(error); return }
                            PairingWire.receive(on: connection) { proof in
                                do {
                                    guard self.endpoints[endpoint.target.port] === endpoint,
                                          endpoint.connections[id] === connection else { throw CodePairingError.unavailable }
                                    let clientProof = try challenge.verify(proof.get())
                                    // Authorize the Mac's actual local address, not the public
                                    // discovery address. A relaying discovery spoof must not
                                    // receive the later legacy streaming token handshake.
                                    var address: String?
                                    if case .hostPort(let host, _) = connection.currentPath?.localEndpoint {
                                        switch host {
                                        case .ipv4(let ip): address = ip.debugDescription
                                        case .ipv6(let ip):
                                            let text = ip.debugDescription
                                            if !text.contains("%") && !text.lowercased().hasPrefix("fe80:") { address = text }
                                        default: break
                                        }
                                    }
                                    guard let host = address ?? LANAddressResolver.primaryIPv4() else { throw CodePairingError.network }
                                    let grant = try challenge.grant(token: endpoint.target.token, host: host, port: endpoint.target.port,
                                        name: endpoint.target.name, clientProof: clientProof)
                                    // Only one peer can consume a code, including parallel valid proofs.
                                    try endpoint.gate.consume(ticket)
                                    endpoint.generation = UUID()
                                    endpoint.expiryTask?.cancel(); endpoint.expiryTask = nil
                                    endpoint.verifier = nil; endpoint.message = "Code used. Generate a new code for another device."
                                    self.publish()
                                    PairingWire.send(grant, on: connection) { _ in deadline.cancel(); close() }
                                } catch { reject(error) }
                            }
                        }
                    } catch { reject(error) }
                }
            case .failed, .cancelled: deadline.cancel(); close()
            default: break
            }
        }
        connection.start(queue: queue)
    }
}
