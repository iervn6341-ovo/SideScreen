import XCTest
import Network
@testable import SideScreen

final class ListenerReleaseTrackerTests: XCTestCase {
    /// Stop followed at once by a start on the same ports (what a restart or a
    /// quick second Start does) must bind, and the new server must be the one
    /// that accepts connections.
    func testRestartOnSamePortsBindsAfterStop() async throws {
        let port = UInt16.random(in: 47_000...48_000) & ~3
        let first = StreamingServer(port: port)
        first.expectedAuthToken = WirelessAuth.generateToken()
        try await first.start()
        first.stop()

        let second = StreamingServer(port: port)
        second.expectedAuthToken = WirelessAuth.generateToken()
        try await second.start(startupTimeout: 3)
        defer { second.stop() }
        XCTAssertEqual(second.boundPort, port)

        let connected = expectation(description: "TCP connect to the restarted server")
        let client = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        client.stateUpdateHandler = { if case .ready = $0 { connected.fulfill() } }
        client.start(queue: .global())
        defer { client.cancel() }
        await fulfillment(of: [connected], timeout: 3)
    }

    func testWaitReturnsOnceCancelledListenerReleasesItsPort() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listener ready")
        listener.newConnectionHandler = { $0.cancel() }
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: .global())
        await fulfillment(of: [ready], timeout: 3)
        let port = try XCTUnwrap(listener.port?.rawValue)

        ListenerReleaseTracker.cancel(listener)
        let start = Date()
        await ListenerReleaseTracker.waitForRelease(of: [port], timeout: 5)
        XCTAssertLessThan(Date().timeIntervalSince(start), 4, "waited for the timeout instead of the release")
        let rebound = try NWListener(using: .tcp, on: NWEndpoint.Port(rawValue: port)!)
        let reboundReady = expectation(description: "port free again")
        rebound.newConnectionHandler = { $0.cancel() }
        rebound.stateUpdateHandler = { if case .ready = $0 { reboundReady.fulfill() } }
        rebound.start(queue: .global())
        defer { rebound.cancel() }
        await fulfillment(of: [reboundReady], timeout: 3)
    }
}
