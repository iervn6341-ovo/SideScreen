import Foundation
import Network

/// Keeps an Apple peer-to-peer (AWDL) link up for a streaming session and finds
/// the Mac's address on it. The link only exists while someone browses or
/// advertises (2026-10-30: a connection made after the browse ended never
/// answered), so the browse runs until `close()` and the Mac's probe
/// advertising is renewed over the LAN.
final class AWDLLink {
    struct Path {
        let host: NWEndpoint.Host
        let interface: NWInterface
    }

    /// The Mac's LAN control port, and the service it advertises on request (P2PProbeResponder).
    private static let probePort: UInt16 = 54320
    private static let udpService = "_sidescreen-v._udp"
    // Typically ready in about 3 s (2026-10-30); the caller then tries the router.
    private static let timeout: TimeInterval = 6
    private static let renewInterval: TimeInterval = 30
    private let queue: DispatchQueue
    private var browser: NWBrowser?
    private var probe: NWConnection?
    private var renewal: DispatchSourceTimer?
    private var completion: ((Result<Path, AWDLLinkError>) -> Void)?

    init(queue: DispatchQueue) { self.queue = queue }

    /// Calls `completion` on `queue` once the Mac echoes over AWDL, or after `timeout`.
    func open(macHost: String, completion: @escaping (Result<Path, AWDLLinkError>) -> Void) {
        self.completion = completion
        let renewal = DispatchSource.makeTimerSource(queue: queue)
        renewal.schedule(deadline: .now(), repeating: Self.renewInterval)
        renewal.setEventHandler { [weak self] in self?.requestAdvertising(macHost: macHost) }
        renewal.resume()
        self.renewal = renewal

        let params = NWParameters()
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: Self.udpService, domain: nil), using: params)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, self.probe == nil else { return }
            for result in results {
                if let awdl = result.interfaces.first(where: { $0.name.hasPrefix("awdl") }) {
                    self.startProbe(to: result.endpoint, over: awdl)
                    return
                }
            }
        }
        browser.start(queue: queue)
        self.browser = browser
        queue.asyncAfter(deadline: .now() + Self.timeout) { [weak self] in
            self?.finish(.failure(AWDLLinkError(message: self?.probe == nil
                ? "找不到 Mac 的 AWDL 服務（Mac 需已按 Start）"
                : "Mac 沒有回應 AWDL 連線")))
        }
    }

    func close() {
        completion = nil
        renewal?.cancel(); renewal = nil
        browser?.cancel(); browser = nil
        probe?.cancel(); probe = nil
    }

    private func requestAdvertising(macHost: String) {
        guard let port = NWEndpoint.Port(rawValue: Self.probePort) else { return }
        let conn = NWConnection(host: NWEndpoint.Host(macHost), port: port, using: .udp)
        conn.stateUpdateHandler = { state in
            if case .ready = state {
                conn.send(content: Data("SSPE".utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        conn.start(queue: queue)
    }

    private func startProbe(to endpoint: NWEndpoint, over awdl: NWInterface) {
        let params = NWParameters.udp
        params.includePeerToPeer = true
        params.requiredInterface = awdl
        let conn = NWConnection(to: endpoint, using: params)
        probe = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn, case .ready = state else { return }
            self.sendEcho(on: conn)
            conn.receiveMessage { [weak self, weak conn] data, _, _, error in
                guard let self, let conn, error == nil, data == Data("SSP1".utf8) else { return }
                if case .hostPort(let host, _)? = conn.currentPath?.remoteEndpoint {
                    self.finish(.success(Path(host: host, interface: awdl)))
                } else {
                    self.finish(.failure(AWDLLinkError(message: "讀不到 Mac 的 AWDL 位址")))
                }
            }
        }
        conn.start(queue: queue)
    }

    /// Repeats until answered: a single datagram can fall between AWDL's
    /// availability windows while the link comes up.
    private func sendEcho(on conn: NWConnection) {
        guard completion != nil, probe === conn else { return }
        conn.send(content: Data("SSP1".utf8), completion: .idempotent)
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self, weak conn] in
            guard let self, let conn else { return }
            self.sendEcho(on: conn)
        }
    }

    private func finish(_ result: Result<Path, AWDLLinkError>) {
        guard let completion else { return }
        self.completion = nil
        probe?.cancel(); probe = nil
        completion(result)
    }
}

struct AWDLLinkError: Error {
    let message: String
}
