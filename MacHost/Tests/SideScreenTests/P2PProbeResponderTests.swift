import XCTest
import Network
@testable import SideScreen

final class P2PProbeResponderTests: XCTestCase {
    func testEchoesPingsAndAcknowledgesAdvertiseRequest() async throws {
        let port = UInt16.random(in: 49_000...50_000)
        let responder = P2PProbeResponder(port: port)
        responder.start()
        defer { responder.stop() }
        try await Task.sleep(nanoseconds: 200_000_000)

        let conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .udp)
        defer { conn.cancel() }
        let echoed = expectation(description: "ping echoed")
        let acked = expectation(description: "advertise acknowledged")
        let ping = Data("SSP1".utf8) + Data([1, 2, 3, 4, 5, 6, 7, 8])
        conn.stateUpdateHandler = { state in
            guard case .ready = state else { return }
            conn.send(content: ping, completion: .idempotent)
            conn.receiveMessage { data, _, _, _ in
                XCTAssertEqual(data, ping)
                echoed.fulfill()
                conn.send(content: Data("SSPE".utf8), completion: .idempotent)
                conn.receiveMessage { data, _, _, _ in
                    XCTAssertEqual(data, Data("SSPA".utf8))
                    acked.fulfill()
                }
            }
        }
        conn.start(queue: .global())
        await fulfillment(of: [echoed, acked], timeout: 3, enforceOrder: true)
    }
}
