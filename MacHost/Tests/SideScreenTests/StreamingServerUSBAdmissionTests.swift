import XCTest
import Darwin
@testable import SideScreen

final class StreamingServerUSBAdmissionTests: XCTestCase {
    func testGracefulVideoEOFNotifiesReceiverDisconnect() async throws {
        let port = try availablePort()
        let server = StreamingServer(port: port)
        let connected = expectation(description: "stream admitted")
        let disconnected = expectation(description: "EOF parks capture")
        server.onClientConnected = { connected.fulfill() }
        server.onClientDisconnected = { disconnected.fulfill() }
        try await server.start()
        defer { server.stop() }
        let client = try connect(port)
        defer { close(client) }
        var capability: UInt8 = 8
        XCTAssertEqual(send(client, &capability, 1, 0), 1)
        wait(for: [connected], timeout: 2)
        XCTAssertEqual(shutdown(client, SHUT_WR), 0)
        await fulfillment(of: [disconnected], timeout: 2)
        // Let the delayed startup callback fire; it must not resurrect EOF.
        try await Task.sleep(nanoseconds: 200_000_000)
    }

    private func availablePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else { throw POSIXError(.EADDRINUSE) }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    private func connect(_ port: UInt16) throws -> Int32 {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        for _ in 0..<50 {
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var timeout = timeval(tv_sec: 1, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result == 0 { return fd }
            close(fd)
            usleep(20_000)
        }
        throw POSIXError(.ECONNREFUSED)
    }

    private func probe(_ port: UInt16) throws {
        let fd = try connect(port)
        defer { close(fd) }
        var byte: UInt8 = 0
        XCTAssertEqual(recv(fd, &byte, 1, 0), 1)
        XCTAssertEqual(byte, 1)
    }

    private func expectPong(on fd: Int32) {
        var ping: [UInt8] = [4, 1, 2, 3, 4, 5, 6, 7, 8]
        XCTAssertEqual(send(fd, &ping, ping.count, 0), ping.count)
        var response = [UInt8](repeating: 0, count: 9)
        var readCount = 0
        while readCount < response.count {
            let remaining = response.count - readCount
            let count = response.withUnsafeMutableBytes {
                recv(fd, $0.baseAddress!.advanced(by: readCount), remaining, 0)
            }
            guard count > 0 else { XCTFail("Control socket closed before pong"); return }
            readCount += count
        }
        XCTAssertEqual(response, [5, 1, 2, 3, 4, 5, 6, 7, 8])
    }

    func testChecklistProbeDoesNotBecomeOrEvictStreamClient() async throws {
        let port = try availablePort()
        let server = StreamingServer(port: port)
        let lock = NSLock()
        var connects = 0
        var disconnects = 0
        server.onClientConnected = { lock.lock(); connects += 1; lock.unlock() }
        server.onClientDisconnected = { lock.lock(); disconnects += 1; lock.unlock() }
        try await server.start()
        defer { server.stop() }

        try probe(port)
        usleep(400_000)
        lock.lock()
        XCTAssertEqual(connects, 0)
        XCTAssertEqual(disconnects, 0)
        lock.unlock()

        // A checklist socket can still be waiting when the user taps Connect.
        // Its presence must not make the real client look like another probe.
        let overlappingProbe = try connect(port)
        usleep(130_000)
        let real = try connect(port)
        defer { close(real) }
        var capability: UInt8 = 8
        XCTAssertEqual(send(real, &capability, 1, 0), 1)
        var probeByte: UInt8 = 0
        XCTAssertEqual(recv(overlappingProbe, &probeByte, 1, 0), 1)
        XCTAssertEqual(probeByte, 1)
        close(overlappingProbe)
        usleep(250_000)
        lock.lock()
        XCTAssertEqual(connects, 1)
        XCTAssertEqual(disconnects, 0)
        lock.unlock()

        try probe(port)
        usleep(400_000)
        lock.lock()
        XCTAssertEqual(connects, 1)
        XCTAssertEqual(disconnects, 0)
        lock.unlock()
    }

    func testLegacyClientRemainsConnectedAfterChecklistWindow() async throws {
        let port = try availablePort()
        let server = StreamingServer(port: port)
        let connected = expectation(description: "legacy stream admitted")
        server.onClientConnected = { connected.fulfill() }
        try await server.start()
        defer { server.stop() }

        let legacy = try connect(port)
        defer { close(legacy) }
        var byte: UInt8 = 0
        XCTAssertEqual(recv(legacy, &byte, 1, 0), 1)
        XCTAssertEqual(byte, 1)
        wait(for: [connected], timeout: 2)
    }

    func testControlSocketAcceptedDuringVideoAdmissionSurvivesPromotion() async throws {
        let port = try availablePort()
        let server = StreamingServer(port: port)
        let connected = expectation(description: "video stream admitted")
        server.onClientConnected = { connected.fulfill() }
        try await server.start()
        defer { server.stop() }

        let video = try connect(port)
        defer { close(video) }
        let control = try connect(port + 1)
        defer { close(control) }
        expectPong(on: control)

        var capability: UInt8 = 8
        XCTAssertEqual(send(video, &capability, 1, 0), 1)
        wait(for: [connected], timeout: 2)
        expectPong(on: control)
    }
}
