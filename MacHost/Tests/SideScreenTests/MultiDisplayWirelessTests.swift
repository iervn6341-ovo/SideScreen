import XCTest
import Network
@testable import SideScreen

final class MultiDisplayWirelessTests: XCTestCase {
    func testTwoIndependentDisplayServersRemainConnectedTogether() async throws {
        let host = "127.0.0.1" // local sockets avoid XCTest LAN privacy permissions
        let servers = [StreamingServer(port: 0), StreamingServer(port: 0)]
        defer { servers.forEach { $0.stop() } }
        let connected = expectation(description: "two separate displays connected")
        connected.expectedFulfillmentCount = 2
        let pong = expectation(description: "both clients remain usable simultaneously")
        pong.expectedFulfillmentCount = 2
        var clients: [NWConnection] = []
        defer { clients.forEach { $0.cancel() } }
        for (index, server) in servers.enumerated() {
            // Validate independent session ownership on ephemeral local TCP ports.
            // Physical Wi-Fi/authentication is outside this regression test.
            try await server.start()
            server.onClientConnected = { connected.fulfill() }
            let client = NWConnection(host: NWEndpoint.Host(host),
                port: NWEndpoint.Port(rawValue: try XCTUnwrap(server.boundPort))!, using: .tcp)
            clients.append(client)
            var buffer = Data()
            func receive() {
                client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
                    if complete || error != nil { return }
                    if let data { buffer.append(data) }
                    while let type = buffer.first {
                        let count = type == 1 ? 13 : 9
                        guard buffer.count >= count else { break }
                        XCTAssertTrue(type == 1 || type == 5)
                        buffer = Data(buffer.dropFirst(count))
                        if type == 5 { pong.fulfill(); return }
                    }
                    receive()
                }
            }
            client.stateUpdateHandler = { state in
                if case .ready = state {
                    let request = Data([8])
                    client.send(content: request, completion: .contentProcessed { _ in })
                    receive()
                }
            }
            client.start(queue: DispatchQueue(label: "test.dualWireless.\(index)"))
        }
        await fulfillment(of: [connected], timeout: 4)
        for client in clients {
            client.send(content: Data([4, 0, 0, 0, 0, 0, 0, 0, 0]), completion: .contentProcessed { _ in })
        }
        await fulfillment(of: [pong], timeout: 3)
    }
}
